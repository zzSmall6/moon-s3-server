///|
fn parse_copy_source(value : String) -> (String, String)? {
  if value.contains("?") || value.contains("#") {
    return None
  }
  let (bucket, key) = @core.split_bucket_key(value)
  match (bucket, key) {
    (Some(bucket), Some(key)) =>
      if @core.valid_bucket_name(bucket) && !key.is_empty() {
        Some((bucket, key))
      } else {
        None
      }
    _ => None
  }
}

///|
fn parse_versioned_copy_source(value : String) -> (String, String, String?)? {
  let (path, query) = @core.split_raw_path(value)
  if !valid_target(if path.has_prefix("/") { value } else { "/" + value }) {
    return None
  }
  let (bucket, key) = match parse_copy_source(path) {
    Some(pair) => pair
    None => return None
  }
  if !valid_object_key(key) {
    return None
  }
  if query.is_empty() {
    return Some((bucket, key, None))
  }
  let params = @core.query_pairs(query)
  if params.length() != 1 ||
    params[0].name != "versionId" ||
    !valid_version_id(params[0].value) {
    return None
  }
  Some((bucket, key, Some(params[0].value)))
}

///|
fn copy_source_authorized(config : Config, request : @http.Request) -> Bool {
  if config.credentials is None {
    return true
  }
  let (_, query) = @core.split_raw_path(request.path)
  let params = @core.query_pairs(query)
  let signed = if has_query_auth(params) {
    @core.query_value(params, "X-Amz-SignedHeaders").unwrap_or("")
  } else {
    match @core.parse_authorization(header(request.headers, "authorization")) {
      Some(auth) => auth.signed_headers
      None => ""
    }
  }
  let names = signed.split(";").to_array()
  for name, _ in request.headers {
    let name = name.to_string().to_lower()
    if (
        name.has_prefix("x-amz-copy-") ||
        name.has_prefix("x-amz-meta-") ||
        name == "x-amz-metadata-directive" ||
        name == "x-amz-tagging" ||
        name == "x-amz-tagging-directive" ||
        name == "cache-control" ||
        name == "content-disposition" ||
        name == "content-encoding" ||
        name == "content-language" ||
        name == "expires"
      ) &&
      !names.any(signed => signed == name) {
      return false
    }
  }
  true
}

///|
async fn copy_object(
  config : Config,
  request : @http.Request,
  bucket : String,
  key : String,
  body : Bytes,
  conn : ResponseConnection,
) -> Unit {
  if !copy_source_authorized(config, request) {
    send_error(
      conn,
      403,
      "AccessDenied",
      "Copy headers must be signed.",
      config.cors_origin,
    )
    return
  }
  let (source_bucket, source_key, source_version) = match
    parse_versioned_copy_source(header(request.headers, "x-amz-copy-source")) {
    Some(source) => source
    None => {
      send_error(
        conn,
        400,
        "InvalidArgument",
        "Expected an encoded bucket/key copy source with an optional versionId.",
        config.cors_origin,
      )
      return
    }
  }
  let directive = match header(request.headers, "x-amz-metadata-directive") {
    "" | "COPY" => "COPY"
    "REPLACE" => "REPLACE"
    _ => {
      send_error(
        conn,
        400,
        "InvalidArgument",
        "Metadata directive must be COPY or REPLACE.",
        config.cors_origin,
      )
      return
    }
  }
  let tag_directive = match header(request.headers, "x-amz-tagging-directive") {
    "" | "COPY" => "COPY"
    "REPLACE" => "REPLACE"
    _ => {
      send_error(
        conn,
        400,
        "InvalidArgument",
        "Tagging directive must be COPY or REPLACE.",
        config.cors_origin,
      )
      return
    }
  }
  let requested_acl = match request_acl(request) {
    (_, Some(acl)) => acl_value(acl)
    (_, None) => {
      send_error(
        conn,
        400,
        "InvalidArgument",
        "Unknown canned ACL.",
        config.cors_origin,
      )
      return
    }
  }
  let checksum_algorithm = header(request.headers, "x-amz-checksum-algorithm")
  if !body.is_empty() {
    send_error(
      conn,
      400,
      "InvalidRequest",
      "CopyObject does not accept a request body.",
      config.cors_origin,
    )
    return
  }
  for name, _ in request.headers {
    let name = name.to_string().to_lower()
    if name == "x-amz-copy-source-range" ||
      name.has_prefix("x-amz-server-side-encryption") ||
      name.has_prefix("x-amz-copy-source-server-side-encryption") {
      send_error(
        conn,
        501,
        "NotImplemented",
        "This copy option is not supported.",
        config.cors_origin,
      )
      return
    }
  }
  if !@fs.exists(objects_dir(config, bucket)) ||
    !@fs.exists(objects_dir(config, source_bucket)) {
    send_error(
      conn,
      404,
      "NoSuchBucket",
      "The source or destination bucket does not exist.",
      config.cors_origin,
    )
    return
  }
  recover_object(config, source_bucket, source_key)
  let versions = all_key_versions(config, source_bucket, source_key)
  let candidates = match source_version {
    Some(id) => versions.filter(version => version.id == id)
    None => versions
  }
  if candidates.is_empty() {
    send_error(
      conn,
      404,
      if source_version is Some(_) {
        "NoSuchVersion"
      } else {
        "NoSuchKey"
      },
      "The source object does not exist.",
      config.cors_origin,
    )
    return
  }
  let selected = candidates[0]
  if selected.marker {
    send_error(
      conn,
      if source_version is Some(_) {
        400
      } else {
        404
      },
      if source_version is Some(_) {
        "InvalidRequest"
      } else {
        "NoSuchKey"
      },
      "The copy source is a delete marker.",
      config.cors_origin,
    )
    return
  }
  let source_path = version_content(config, source_bucket, source_key, selected)
  if source_version is Some(_) ||
    !selected.storage.is_empty() ||
    versioning_status(config, source_bucket) != "" {
    conn.operation_headers[@http.CaseInsensitiveString(
      "x-amz-copy-source-version-id",
    )] = selected.id
  }
  let source = @fs.open(source_path, mode=ReadOnly)
  defer source.close()
  if source.size() > 5368709120L {
    send_error(
      conn,
      400,
      "EntityTooLarge",
      "CopyObject supports sources up to 5 GiB.",
      config.cors_origin,
    )
    return
  }
  let source_etag = selected.etag
  let source_content_type = selected.content_type
  let condition = read_precondition(
    header(request.headers, "x-amz-copy-source-if-match"),
    header(request.headers, "x-amz-copy-source-if-none-match"),
    source_etag,
    if_modified_since=header(
      request.headers,
      "x-amz-copy-source-if-modified-since",
    ),
    if_unmodified_since=header(
      request.headers,
      "x-amz-copy-source-if-unmodified-since",
    ),
    modified=selected.modified,
  )
  if condition != 200 {
    send_error(
      conn,
      412,
      "PreconditionFailed",
      "The copy source does not satisfy the conditions.",
      config.cors_origin,
    )
    return
  }
  if bucket == source_bucket &&
    key == source_key &&
    directive == "COPY" &&
    tag_directive == "COPY" &&
    source_version is None {
    send_error(
      conn,
      400,
      "InvalidRequest",
      "Copying an object onto itself requires REPLACE metadata or tags.",
      config.cors_origin,
    )
    return
  }
  let content_type = if directive == "COPY" {
    source_content_type
  } else {
    match header(request.headers, "content-type") {
      "" => "application/octet-stream"
      value => value
    }
  }
  let http_metadata = if directive == "COPY" {
    selected.http_metadata
  } else {
    request_object_http_metadata(request)
  }
  if !valid_object_http_metadata(http_metadata) {
    send_error(
      conn,
      400,
      "InvalidArgument",
      "Cache-Control, Content-Disposition, Content-Encoding, Content-Language and Expires must be printable with at most 8192 bytes in total.",
      config.cors_origin,
    )
    return
  }
  if !check_object_quota(config, bucket, key, source.size(), conn) {
    return
  }
  if !check_upload_disk(config, source.size(), conn) {
    return
  }
  prepare_object(config, bucket, key)
  let destination = @fs.create(object_file(config, bucket, key) + ".pending")
  defer destination.close()
  let digest = @crypto.MD5::new()
  let sha256 = @crypto.SHA256::new()
  let mut crc32 = 0xffffffffU
  let mut crc32c = 0xffffffffU
  let mut crc64nvme = 0xffffffffffffffffUL
  while source.read_some(max_len=65536) is Some(chunk) {
    if !check_upload_disk(config, chunk.length().to_int64(), conn) {
      return
    }
    digest.update(chunk)
    if checksum_algorithm == "SHA256" {
      sha256.update(chunk)
    } else if checksum_algorithm == "CRC32" {
      crc32 = crc32_update(crc32, chunk)
    } else if checksum_algorithm == "CRC32C" {
      crc32c = crc32c_update(crc32c, chunk)
    } else if checksum_algorithm == "CRC64NVME" {
      crc64nvme = crc64nvme_update(crc64nvme, chunk)
    }
    destination.write(chunk)
  }
  destination.sync()
  let etag = @crypto.bytes_to_hex_string(digest.finalize())
  let checksum = if checksum_algorithm == "SHA256" {
    @base64.encode(Bytes::from_array(sha256.finalize()).clamped_view())
  } else if checksum_algorithm == "CRC32" {
    crc32_encoded(crc32)
  } else if checksum_algorithm == "CRC32C" {
    crc32c_encoded(crc32c)
  } else if checksum_algorithm == "CRC64NVME" {
    crc64nvme_encoded(crc64nvme)
  } else {
    ""
  }
  let object_checksum : ObjectChecksum = if checksum.is_empty() {
    empty_object_checksum()
  } else {
    {
      algorithm: checksum_algorithm,
      value: checksum,
      checksum_type: "FULL_OBJECT",
    }
  }
  let modified = destination.mtime().0
  conn.set_version(
    commit_object(
      config,
      bucket,
      key,
      etag,
      content_type,
      tags=if tag_directive == "COPY" {
        selected.tags
      } else {
        request_tags(request).unwrap()
      },
      user_metadata=if directive == "COPY" {
        selected.user_metadata
      } else {
        request_user_metadata(request).unwrap()
      },
      acl=requested_acl,
      http_metadata~,
      object_checksum~,
      parts=[],
      event_name="ObjectCreated:Copy",
    ),
  )
  send_xml(
    conn,
    200,
    "OK",
    "<CopyObjectResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><LastModified>" +
    iso_time(modified) +
    "</LastModified><ETag>\"" +
    etag +
    "\"</ETag>" +
    (if object_checksum.value.is_empty() {
      ""
    } else {
      let name = object_checksum_xml_name(object_checksum.algorithm)
      "<" +
      name +
      ">" +
      object_checksum.value +
      "</" +
      name +
      "><ChecksumType>" +
      object_checksum.checksum_type +
      "</ChecksumType>"
    }) +
    "</CopyObjectResult>",
    config.cors_origin,
  )
}
