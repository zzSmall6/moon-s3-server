///|
fn copy_range(value : String, size : Int64) -> (Int64, Int64)? {
  if value.is_empty() {
    return Some((0L, size))
  }
  let range = match value.strip_prefix("bytes=") {
    Some(range) => range
    None => return None
  }
  let (first, last) = match range.split_once("-") {
    Some(pair) => pair
    None => return None
  }
  match (range_number(first), range_number(last)) {
    (Some(first), Some(last)) if first <= last && last < size =>
      Some((first, last - first + 1L))
    _ => None
  }
}

///|
async fn copy_part(
  config : Config,
  request : @http.Request,
  bucket : String,
  upload : MultipartUpload,
  number : Int32,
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
  let requested_algorithm = header(request.headers, "x-amz-checksum-algorithm")
  if !requested_algorithm.is_empty() &&
    requested_algorithm != upload.checksum_algorithm {
    send_error(
      conn,
      400,
      "InvalidRequest",
      "The requested checksum algorithm must match the multipart upload.",
      config.cors_origin,
    )
    return
  }
  if !body.is_empty() {
    send_error(
      conn,
      400,
      "InvalidRequest",
      "UploadPartCopy does not accept a body.",
      config.cors_origin,
    )
    return
  }
  if !header(request.headers, "x-amz-metadata-directive").is_empty() {
    send_error(
      conn,
      400,
      "InvalidRequest",
      "Part copying does not replace object metadata.",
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
        "Invalid copy source.",
        config.cors_origin,
      )
      return
    }
  }
  if !@fs.exists(objects_dir(config, source_bucket)) {
    send_error(
      conn,
      404,
      "NoSuchBucket",
      "The source bucket does not exist.",
      config.cors_origin,
    )
    return
  }
  recover_object(config, source_bucket, source_key)
  let versions = all_key_versions(config, source_bucket, source_key)
  let selected = match source_version {
    Some(id) => versions.filter(version => version.id == id).get(0)
    None => versions.get(0)
  }
  let version = match selected {
    Some(version) if !version.marker => version
    _ => {
      send_error(
        conn,
        if selected is Some(_) && source_version is Some(_) {
          400
        } else {
          404
        },
        if selected is Some(_) && source_version is Some(_) {
          "InvalidRequest"
        } else if source_version is Some(_) && selected is None {
          "NoSuchVersion"
        } else {
          "NoSuchKey"
        },
        "The source is missing or is a delete marker.",
        config.cors_origin,
      )
      return
    }
  }
  if read_precondition(
      header(request.headers, "x-amz-copy-source-if-match"),
      header(request.headers, "x-amz-copy-source-if-none-match"),
      version.etag,
      if_modified_since=header(
        request.headers,
        "x-amz-copy-source-if-modified-since",
      ),
      if_unmodified_since=header(
        request.headers,
        "x-amz-copy-source-if-unmodified-since",
      ),
      modified=version.modified,
    ) !=
    200 {
    send_error(
      conn,
      412,
      "PreconditionFailed",
      "Copy source conditions failed.",
      config.cors_origin,
    )
    return
  }
  let (offset, size) = match
    copy_range(header(request.headers, "x-amz-copy-source-range"), version.size) {
    Some(range) => range
    None => {
      let value = header(request.headers, "x-amz-copy-source-range")
      let outside = match value.strip_prefix("bytes=") {
        Some(range) =>
          match range.split_once("-") {
            Some((first, last)) =>
              match (range_number(first), range_number(last)) {
                (Some(first), Some(last)) =>
                  first <= last && last >= version.size
                _ => false
              }
            None => false
          }
        None => false
      }
      send_error(
        conn,
        400,
        if outside {
          "InvalidRange"
        } else {
          "InvalidArgument"
        },
        "Copy range must be bytes=first-last within the source.",
        config.cors_origin,
      )
      return
    }
  }
  if size > 5368709120L {
    send_error(
      conn,
      400,
      "EntityTooLarge",
      "A copied part cannot exceed 5 GiB.",
      config.cors_origin,
    )
    return
  }
  let path = upload_dir(config, bucket, upload.id) +
    "/part." +
    number.to_string()
  if config.bucket_quotas.contains(bucket) {
    let used = bucket_usage(config, bucket)
    let old = if @fs.exists(path) { @fs.file_size(path) } else { 0L }
    if !check_quota(config, bucket, used, used - old + size, conn) {
      return
    }
  }
  if !check_upload_disk(config, size, conn) {
    return
  }
  let source = @fs.open(
    version_content(config, source_bucket, source_key, version),
    mode=ReadOnly,
  )
  defer source.close()
  let temporary = path + ".tmp"
  defer @fs.remove(temporary, allow_missing=true)
  let destination = @fs.create(temporary, allow_existing=true)
  defer destination.close()
  let digest = @crypto.MD5::new()
  let sha256 = @crypto.SHA256::new()
  let mut crc32 = 0xffffffffU
  let mut crc32c = 0xffffffffU
  let mut crc64nvme = 0xffffffffffffffffUL
  let mut copied = 0L
  while copied < size {
    let count = if size - copied > 65536L {
      65536
    } else {
      (size - copied).to_int()
    }
    let chunk = source.read_exactly_at(count, position=offset + copied)
    if !check_upload_disk(config, count.to_int64(), conn) {
      return
    }
    digest.update(chunk)
    if upload.checksum_algorithm == "SHA256" {
      sha256.update(chunk)
    } else if upload.checksum_algorithm == "CRC32" {
      crc32 = crc32_update(crc32, chunk)
    } else if upload.checksum_algorithm == "CRC32C" {
      crc32c = crc32c_update(crc32c, chunk)
    } else if upload.checksum_algorithm == "CRC64NVME" {
      crc64nvme = crc64nvme_update(crc64nvme, chunk)
    }
    destination.write(chunk)
    copied += count.to_int64()
  }
  destination.sync()
  let inventory_valid = config.inventory_valid
  config.inventory_valid = false
  @fs.rename(temporary, path, replace=true)
  sync_directory(upload_dir(config, bucket, upload.id))
  inventory_update_upload(config, bucket, upload.id)
  config.inventory_valid = inventory_valid
  if source_version is Some(_) ||
    !version.storage.is_empty() ||
    versioning_status(config, source_bucket) != "" {
    conn.operation_headers[@http.CaseInsensitiveString(
      "x-amz-copy-source-version-id",
    )] = version.id
  }
  let etag = @crypto.bytes_to_hex_string(digest.finalize())
  let checksum = if upload.checksum_algorithm == "SHA256" {
    @base64.encode(Bytes::from_array(sha256.finalize()).clamped_view())
  } else if upload.checksum_algorithm == "CRC32" {
    crc32_encoded(crc32)
  } else if upload.checksum_algorithm == "CRC32C" {
    crc32c_encoded(crc32c)
  } else if upload.checksum_algorithm == "CRC64NVME" {
    crc64nvme_encoded(crc64nvme)
  } else {
    ""
  }
  let checksum_xml = if checksum.is_empty() {
    ""
  } else {
    let name = object_checksum_xml_name(upload.checksum_algorithm)
    "<" + name + ">" + checksum + "</" + name + ">"
  }
  send_xml(
    conn,
    200,
    "OK",
    "<CopyPartResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><LastModified>" +
    iso_time(file_modified(path)) +
    "</LastModified><ETag>\"" +
    etag +
    "\"</ETag>" +
    checksum_xml +
    "</CopyPartResult>",
    config.cors_origin,
  )
}
