///|
struct MultipartUpload {
  id : String
  key : String
  content_type : String
  checksum_algorithm : String
  checksum_type : String
  user_metadata : String
  tags : String
  acl : String
  http_metadata : ObjectHttpMetadata
  initiated : Int64
}

///|
fn stored_checksum_algorithm(text : String) -> String raise {
  let value = meta_value(text, "checksum-algorithm")
  if value.is_empty() || valid_object_checksum_algorithm(value) {
    value
  } else {
    raise Failure("Invalid multipart checksum algorithm record")
  }
}

///|
fn stored_checksum_type(text : String, algorithm : String) -> String raise {
  let value = meta_value(text, "checksum-type")
  if value.is_empty() {
    if algorithm.is_empty() {
      ""
    } else {
      default_multipart_checksum_type(algorithm)
    }
  } else if !valid_multipart_checksum_type(algorithm, value) {
    raise Failure("Invalid multipart checksum type record")
  } else {
    value
  }
}

///|
fn is_multipart_request(params : Array[@core.QueryParam]) -> Bool {
  params.any(param => {
    param.name == "uploads" ||
    param.name == "uploadId" ||
    param.name == "partNumber"
  })
}

///|
fn valid_upload_id(id : String) -> Bool {
  if id.length() != 64 {
    return false
  }
  id
  .to_array()
  .all(digit => (digit >= '0' && digit <= '9') || (digit >= 'a' && digit <= 'f'))
}

///|
fn upload_dir(config : Config, bucket : String, id : String) -> String {
  bucket_dir(config, bucket) + "/.uploads/" + id
}

///|
async fn load_upload(
  config : Config,
  bucket : String,
  id : String,
) -> MultipartUpload? {
  if !valid_upload_id(id) {
    return None
  }
  let text = read_text(upload_dir(config, bucket, id) + "/manifest")
  let key = match @core.filename_to_key(meta_value(text, "key")) {
    Some(key) => key
    None => return None
  }
  let initiated = match range_number(meta_value(text, "initiated")) {
    Some(initiated) => initiated
    None => return None
  }
  let checksum_algorithm = stored_checksum_algorithm(text)
  let checksum_type = stored_checksum_type(text, checksum_algorithm)
  Some({
    id,
    key,
    initiated,
    content_type: meta_value(text, "content-type"),
    checksum_algorithm,
    checksum_type,
    tags: stored_tags(upload_dir(config, bucket, id) + "/manifest"),
    user_metadata: stored_user_metadata(
      upload_dir(config, bucket, id) + "/manifest",
    ),
    acl: stored_acl(text),
    http_metadata: stored_object_http_metadata(text),
  })
}

///|
async fn cleanup_multipart(config : Config) -> Unit {
  let now = (@env.now() / 1000UL).reinterpret_as_int64()
  if now < config.multipart_cleanup_at {
    return
  }
  for bucket in @fs.readdir(config.root, include_hidden=false) {
    if !@core.valid_bucket_name(bucket) {
      continue
    }
    let base = bucket_dir(config, bucket) + "/.uploads"
    if !@fs.exists(base) {
      continue
    }
    for id in @fs.readdir(base, include_hidden=false) {
      if !valid_upload_id(id) {
        continue
      }
      match load_upload(config, bucket, id) {
        Some(upload) =>
          if upload.initiated <= now - config.multipart_ttl {
            let inventory_valid = config.inventory_valid
            config.inventory_valid = false
            @fs.rmdir(
              upload_dir(config, bucket, id),
              recursive=true,
              allow_missing=true,
            )
            inventory_update_upload(config, bucket, id)
            config.inventory_valid = inventory_valid
          }
        None =>
          if @fs.mtime(upload_dir(config, bucket, id)).0 <=
            now - config.multipart_ttl {
            let inventory_valid = config.inventory_valid
            config.inventory_valid = false
            @fs.rmdir(
              upload_dir(config, bucket, id),
              recursive=true,
              allow_missing=true,
            )
            inventory_update_upload(config, bucket, id)
            config.inventory_valid = inventory_valid
          }
      }
    }
  }
  config.multipart_cleanup_at = now + 3600L
}

///|
#derive(Eq, Debug)
struct PartDigest {
  etag : String
  size : Int64
  md5 : FixedArray[Byte]
  checksum : String
}

///|
async fn part_digest(path : String, checksum_algorithm : String) -> PartDigest {
  let file = @fs.open(path, mode=ReadOnly)
  defer file.close()
  let hash = @crypto.MD5::new()
  let sha256 = @crypto.SHA256::new()
  let mut crc32 = 0xffffffffU
  let mut crc32c = 0xffffffffU
  let mut crc64nvme = 0xffffffffffffffffUL
  while file.read_some(max_len=65536) is Some(chunk) {
    hash.update(chunk)
    if checksum_algorithm == "SHA256" {
      sha256.update(chunk)
    } else if checksum_algorithm == "CRC32" {
      crc32 = crc32_update(crc32, chunk)
    } else if checksum_algorithm == "CRC32C" {
      crc32c = crc32c_update(crc32c, chunk)
    } else if checksum_algorithm == "CRC64NVME" {
      crc64nvme = crc64nvme_update(crc64nvme, chunk)
    }
  }
  let digest = hash.finalize()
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
  {
    etag: @crypto.bytes_to_hex_string(digest),
    size: file.size(),
    md5: digest,
    checksum,
  }
}

///|
async fn crc32_file(path : String) -> String {
  let file = @fs.open(path, mode=ReadOnly)
  defer file.close()
  let mut crc32 = 0xffffffffU
  while file.read_some(max_len=65536) is Some(chunk) {
    crc32 = crc32_update(crc32, chunk)
  }
  crc32_encoded(crc32)
}

///|
async fn crc32c_file(path : String) -> String {
  let file = @fs.open(path, mode=ReadOnly)
  defer file.close()
  let mut crc32c = 0xffffffffU
  while file.read_some(max_len=65536) is Some(chunk) {
    crc32c = crc32c_update(crc32c, chunk)
  }
  crc32c_encoded(crc32c)
}

///|
async fn crc64nvme_file(path : String) -> String {
  let file = @fs.open(path, mode=ReadOnly)
  defer file.close()
  let mut crc64nvme = 0xffffffffffffffffUL
  while file.read_some(max_len=65536) is Some(chunk) {
    crc64nvme = crc64nvme_update(crc64nvme, chunk)
  }
  crc64nvme_encoded(crc64nvme)
}

///|
fn bytes_sha256_base64(body : Bytes) -> String {
  let hash = @crypto.SHA256::new()
  hash.update(body)
  @base64.encode(Bytes::from_array(hash.finalize()).clamped_view())
}

///|
fn bytes_crc32_base64(body : Bytes) -> String {
  crc32_encoded(crc32_update(0xffffffffU, body))
}

///|
fn bytes_crc32c_base64(body : Bytes) -> String {
  crc32c_encoded(crc32c_update(0xffffffffU, body))
}

///|
fn bytes_crc64nvme_base64(body : Bytes) -> String {
  crc64nvme_encoded(crc64nvme_update(0xffffffffffffffffUL, body))
}

///|
async fn initiate_upload(
  config : Config,
  request : @http.Request,
  bucket : String,
  key : String,
  conn : ResponseConnection,
) -> Unit {
  let random = match @env.rand(32) {
    Some(random) => random
    None => {
      send_error(
        conn,
        500,
        "InternalError",
        "Could not create an upload identifier.",
        config.cors_origin,
      )
      return
    }
  }
  let id = @crypto.bytes_to_hex_string(random)
  let checksum_algorithm = header(request.headers, "x-amz-checksum-algorithm")
  if !checksum_algorithm.is_empty() &&
    !valid_object_checksum_algorithm(checksum_algorithm) {
    send_error(
      conn,
      501,
      "NotImplemented",
      "Multipart checksums support CRC32, CRC32C, CRC64NVME and SHA256 only.",
      config.cors_origin,
    )
    return
  }
  let requested_checksum_type = header(request.headers, "x-amz-checksum-type")
  if !requested_checksum_type.is_empty() &&
    !valid_object_checksum_type(requested_checksum_type) {
    send_error(
      conn,
      400,
      "InvalidArgument",
      "x-amz-checksum-type must be COMPOSITE or FULL_OBJECT.",
      config.cors_origin,
    )
    return
  }
  let checksum_type = if checksum_algorithm.is_empty() {
    if !requested_checksum_type.is_empty() {
      send_error(
        conn,
        400,
        "InvalidRequest",
        "x-amz-checksum-type requires x-amz-checksum-algorithm.",
        config.cors_origin,
      )
      return
    }
    ""
  } else if requested_checksum_type.is_empty() {
    default_multipart_checksum_type(checksum_algorithm)
  } else if !valid_multipart_checksum_type(
      checksum_algorithm, requested_checksum_type,
    ) {
    send_error(
      conn,
      400,
      "InvalidRequest",
      "The checksum type is not supported for the selected checksum algorithm.",
      config.cors_origin,
    )
    return
  } else {
    requested_checksum_type
  }
  let base = bucket_dir(config, bucket) + "/.uploads"
  @fs.mkdir(base, allow_exist=true)
  let directory = upload_dir(config, bucket, id)
  @fs.mkdir(directory)
  let content_type = match header(request.headers, "content-type") {
    "" => "application/octet-stream"
    value => value
  }
  let http_metadata = request_object_http_metadata(request)
  if !valid_object_http_metadata(http_metadata) {
    @fs.rmdir(directory, recursive=true, allow_missing=true)
    send_error(
      conn,
      400,
      "InvalidArgument",
      "Cache-Control, Content-Disposition, Content-Encoding, Content-Language and Expires must be printable with at most 8192 bytes in total.",
      config.cors_origin,
    )
    return
  }
  @fs.write_file(
    directory + "/manifest",
    "key=" +
    @core.key_to_filename(key) +
    "\ncontent-type=" +
    content_type +
    "\ninitiated=" +
    (@env.now() / 1000UL).to_string() +
    "\n" +
    (if checksum_algorithm.is_empty() {
      ""
    } else {
      "checksum-algorithm=" +
      checksum_algorithm +
      "\nchecksum-type=" +
      checksum_type +
      "\n"
    }) +
    user_metadata_record(request_user_metadata(request).unwrap()) +
    tags_record(request_tags(request).unwrap()) +
    acl_record(
      match request_acl(request) {
        (_, Some(acl)) => acl_value(acl)
        (_, None) => ""
      },
    ) +
    object_http_metadata_record(http_metadata),
    sync=Full,
  )
  if !checksum_algorithm.is_empty() {
    conn.operation_headers[@http.CaseInsensitiveString(
      "x-amz-checksum-algorithm",
    )] = checksum_algorithm
    conn.operation_headers[@http.CaseInsensitiveString("x-amz-checksum-type")] = checksum_type
  }
  send_xml(
    conn,
    200,
    "OK",
    "<?xml version=\"1.0\" encoding=\"UTF-8\"?><InitiateMultipartUploadResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><Bucket>" +
    @core.xml_escape(bucket) +
    "</Bucket><Key>" +
    @core.xml_escape(key) +
    "</Key><UploadId>" +
    id +
    "</UploadId>" +
    (if checksum_algorithm.is_empty() {
      ""
    } else {
      "<ChecksumAlgorithm>" + checksum_algorithm + "</ChecksumAlgorithm>"
    }) +
    "</InitiateMultipartUploadResult>",
    config.cors_origin,
  )
}

///|
async fn upload_part(
  config : Config,
  bucket : String,
  upload : MultipartUpload,
  number : Int32,
  body : Bytes,
  conn : ResponseConnection,
  staged? : RequestBody,
) -> Unit {
  let path = upload_dir(config, bucket, upload.id) +
    "/part." +
    number.to_string()
  let temporary = path + ".tmp"
  if config.bucket_quotas.contains(bucket) {
    let used = bucket_usage(config, bucket)
    let old = if @fs.exists(path) { @fs.file_size(path) } else { 0L }
    let size = match staged {
      Some(staged) => staged.staged_size.to_int64()
      None => body.length().to_int64()
    }
    if !check_quota(config, bucket, used, used - old + size, conn) {
      return
    }
  }
  let etag = match staged {
    Some(staged) => staged.md5
    None => @core.md5_hex(body.clamped_view())
  }
  let checksum = match upload.checksum_algorithm {
    "SHA256" =>
      match staged {
        Some(staged) => sha256_base64(staged.sha256).unwrap_or("")
        None => bytes_sha256_base64(body)
      }
    "CRC32" =>
      match staged {
        Some(staged) =>
          if staged.crc32.is_empty() {
            match staged.path {
              Some(path) => crc32_file(path)
              None => bytes_crc32_base64(staged.data)
            }
          } else {
            staged.crc32
          }
        None => bytes_crc32_base64(body)
      }
    "CRC32C" =>
      match staged {
        Some(staged) =>
          if staged.crc32c.is_empty() {
            match staged.path {
              Some(path) => crc32c_file(path)
              None => bytes_crc32c_base64(staged.data)
            }
          } else {
            staged.crc32c
          }
        None => bytes_crc32c_base64(body)
      }
    "CRC64NVME" =>
      match staged {
        Some(staged) =>
          if staged.crc64nvme.is_empty() {
            match staged.path {
              Some(path) => crc64nvme_file(path)
              None => bytes_crc64nvme_base64(staged.data)
            }
          } else {
            staged.crc64nvme
          }
        None => bytes_crc64nvme_base64(body)
      }
    _ => ""
  }
  match staged {
    Some(staged) =>
      match staged.path {
        Some(path) => {
          @fs.rename(path, temporary, replace=true)
          sync_directory(config.root)
        }
        None => @fs.write_file(temporary, staged.data, sync=Full)
      }
    None => @fs.write_file(temporary, body, sync=Full)
  }
  let inventory_valid = config.inventory_valid
  config.inventory_valid = false
  @fs.rename(temporary, path, replace=true)
  sync_directory(upload_dir(config, bucket, upload.id))
  inventory_update_upload(config, bucket, upload.id)
  config.inventory_valid = inventory_valid
  let headers : Map[@http.CaseInsensitiveString, String] = {
    "ETag": "\"" + etag + "\"",
    "Access-Control-Allow-Origin": config.cors_origin,
    "Access-Control-Expose-Headers": "ETag",
  }
  if !checksum.is_empty() {
    let name = object_checksum_header_name(upload.checksum_algorithm)
    headers[@http.CaseInsensitiveString(name)] = checksum
    headers[@http.CaseInsensitiveString("Access-Control-Expose-Headers")] = "ETag, " +
      name
  }
  conn.send_response(200, "OK", extra_headers=headers)
  conn.end_response()
}

///|
async fn list_parts(
  config : Config,
  bucket : String,
  upload : MultipartUpload,
  params : Array[@core.QueryParam],
  conn : ResponseConnection,
) -> Unit {
  let maximum = parse_list_number(@core.query_value(params, "max-parts"), 1000)
  let marker = parse_list_number(
    @core.query_value(params, "part-number-marker"),
    0,
  )
  let (maximum, marker) = match (maximum, marker) {
    (Some(maximum), Some(marker)) =>
      (if maximum > 1000 { 1000 } else { maximum }, marker)
    _ => {
      send_error(
        conn,
        400,
        "InvalidArgument",
        "Invalid part pagination parameters.",
        config.cors_origin,
      )
      return
    }
  }
  let directory = upload_dir(config, bucket, upload.id)
  let numbers : Array[Int32] = []
  for entry in @fs.readdir(directory, include_hidden=false) {
    if entry.has_prefix("part.") {
      match parse_list_number(Some(entry[5:].to_owned()), 0) {
        Some(number) =>
          if number > marker && number <= 10000 {
            numbers.push(number)
          }
        None => ()
      }
    }
  }
  numbers.sort()
  let count = if maximum < numbers.length() {
    maximum
  } else {
    numbers.length()
  }
  let truncated = maximum > 0 && count < numbers.length()
  let next = if count == 0 { marker } else { numbers[count - 1] }
  let mut xml = "<ListPartsResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><Bucket>" +
    @core.xml_escape(bucket) +
    "</Bucket><Key>" +
    @core.xml_escape(upload.key) +
    "</Key><UploadId>" +
    upload.id +
    "</UploadId><PartNumberMarker>" +
    marker.to_string() +
    "</PartNumberMarker><NextPartNumberMarker>" +
    next.to_string() +
    "</NextPartNumberMarker><MaxParts>" +
    maximum.to_string() +
    "</MaxParts><IsTruncated>" +
    truncated.to_string() +
    "</IsTruncated>" +
    (if upload.checksum_algorithm.is_empty() {
      ""
    } else {
      "<ChecksumAlgorithm>" +
      upload.checksum_algorithm +
      "</ChecksumAlgorithm><ChecksumType>" +
      upload.checksum_type +
      "</ChecksumType>"
    })
  for index in 0..<count {
    let number = numbers[index]
    let path = directory + "/part." + number.to_string()
    let digest = part_digest(path, upload.checksum_algorithm)
    xml += "<Part><PartNumber>" +
      number.to_string() +
      "</PartNumber><LastModified>" +
      iso_time(file_modified(path)) +
      "</LastModified><ETag>\"" +
      digest.etag +
      "\"</ETag><Size>" +
      digest.size.to_string() +
      "</Size>"
    if !digest.checksum.is_empty() {
      let name = object_checksum_xml_name(upload.checksum_algorithm)
      xml += "<" + name + ">" + digest.checksum + "</" + name + ">"
    }
    xml += "</Part>"
  }
  send_xml(conn, 200, "OK", xml + "</ListPartsResult>", config.cors_origin)
}

///|
async fn complete_upload(
  config : Config,
  bucket : String,
  upload : MultipartUpload,
  request : @http.Request,
  body : Bytes,
  conn : ResponseConnection,
) -> Unit {
  for
    item in [
      ("x-amz-checksum-crc32", "CRC32"),
      ("x-amz-checksum-crc32c", "CRC32C"),
      ("x-amz-checksum-crc64nvme", "CRC64NVME"),
      ("x-amz-checksum-sha256", "SHA256"),
    ] {
    let (name, algorithm) = item
    if request.headers.contains(@http.CaseInsensitiveString(name)) &&
      algorithm != upload.checksum_algorithm {
      send_error(
        conn,
        400,
        "InvalidRequest",
        "The multipart completion checksum algorithm must match the upload.",
        config.cors_origin,
      )
      return
    }
  }
  let requested_checksum_type = header(request.headers, "x-amz-checksum-type")
  if !requested_checksum_type.is_empty() &&
    requested_checksum_type != upload.checksum_type {
    send_error(
      conn,
      400,
      "BadDigest",
      "The multipart checksum type does not match the upload.",
      config.cors_origin,
    )
    return
  }
  let parts = if body.length() <= 2097152 {
    parse_completed_parts(@utf8.decode_lossy(body.clamped_view()))
  } else {
    None
  }
  let parts = match parts {
    Some(parts) => parts
    None => {
      send_error(
        conn,
        400,
        "MalformedXML",
        "Expected a non-empty CompleteMultipartUpload part list.",
        config.cors_origin,
      )
      return
    }
  }
  let directory = upload_dir(config, bucket, upload.id)
  let digests : Array[Byte] = []
  let checksum_digests : Array[Byte] = []
  let part_metadata : Array[ObjectPart] = []
  let collect_composite = !upload.checksum_algorithm.is_empty() &&
    upload.checksum_type == "COMPOSITE"
  let mut previous = 0
  let mut total = 0L
  for part in parts {
    if part.number <= previous {
      send_error(
        conn,
        400,
        "InvalidPartOrder",
        "Parts must be in ascending order without duplicates.",
        config.cors_origin,
      )
      return
    }
    previous = part.number
  }
  for index in 0..<parts.length() {
    let part = parts[index]
    let path = directory + "/part." + part.number.to_string()
    if !@fs.exists(path) {
      send_error(
        conn,
        400,
        "InvalidPart",
        "A requested part is missing.",
        config.cors_origin,
      )
      return
    }
    let digest = part_digest(path, upload.checksum_algorithm)
    if part.etag != digest.etag {
      send_error(
        conn,
        400,
        "InvalidPart",
        "A requested part ETag does not match.",
        config.cors_origin,
      )
      return
    }
    if !part.checksum_algorithm.is_empty() &&
      (
        upload.checksum_algorithm.is_empty() ||
        part.checksum_algorithm != upload.checksum_algorithm ||
        part.checksum != digest.checksum
      ) {
      send_error(
        conn,
        400,
        "InvalidPart",
        "A requested part checksum does not match.",
        config.cors_origin,
      )
      return
    }
    if index < parts.length() - 1 && digest.size < 5242880L {
      send_error(
        conn,
        400,
        "EntityTooSmall",
        "All parts except the last must be at least 5 MiB.",
        config.cors_origin,
      )
      return
    }
    total += digest.size
    if total > 5497558138880L {
      send_error(
        conn,
        400,
        "EntityTooLarge",
        "The completed object exceeds 5 TiB.",
        config.cors_origin,
      )
      return
    }
    for byte in digest.md5 {
      digests.push(byte)
    }
    if collect_composite {
      let checksum = @base64.decode(digest.checksum) catch {
        _ => {
          send_error(
            conn,
            500,
            "InternalError",
            "The multipart part checksum could not be read.",
            config.cors_origin,
          )
          return
        }
      }
      for byte in checksum {
        checksum_digests.push(byte)
      }
    }
    part_metadata.push({
      number: part.number,
      etag: digest.etag,
      size: digest.size,
      checksum_algorithm: upload.checksum_algorithm,
      checksum: digest.checksum,
    })
  }
  let etag = @core.md5_hex(Bytes::from_array(digests).clamped_view()) +
    "-" +
    parts.length().to_string()
  let composite_checksum = if upload.checksum_algorithm.is_empty() {
    ""
  } else if !collect_composite {
    ""
  } else if upload.checksum_algorithm == "SHA256" {
    bytes_sha256_base64(Bytes::from_array(checksum_digests))
  } else if upload.checksum_algorithm == "CRC32" {
    crc32_encoded(
      crc32_update(0xffffffffU, Bytes::from_array(checksum_digests)),
    )
  } else if upload.checksum_algorithm == "CRC32C" {
    crc32c_encoded(
      crc32c_update(0xffffffffU, Bytes::from_array(checksum_digests)),
    )
  } else {
    ""
  }
  let checksum_header = if upload.checksum_algorithm.is_empty() {
    ""
  } else {
    object_checksum_header_name(upload.checksum_algorithm)
  }
  let supplied_checksum = if checksum_header.is_empty() {
    ""
  } else {
    header(request.headers, checksum_header)
  }
  let supplied_checksum_present = !checksum_header.is_empty() &&
    request.headers.contains(@http.CaseInsensitiveString(checksum_header))
  if collect_composite &&
    supplied_checksum_present &&
    supplied_checksum != composite_checksum {
    send_error(
      conn,
      400,
      "BadDigest",
      "The multipart composite checksum does not match.",
      config.cors_origin,
    )
    return
  }
  let assembled = directory + "/assembled"
  if !check_object_quota(
      config,
      bucket,
      upload.key,
      total,
      conn,
      released=upload_payload_bytes(config, bucket, upload.id),
    ) {
    return
  }
  if !check_upload_disk(config, total, conn) {
    return
  }
  let mut full_crc32 = 0xffffffffU
  let mut full_crc32c = 0xffffffffU
  let mut full_crc64nvme = 0xffffffffffffffffUL
  let full_sha256 = @crypto.SHA256::new()
  let file = @fs.create(assembled, allow_existing=true)
  let mut assembled_published = false
  defer {
    file.close()
    if !assembled_published {
      @fs.remove(assembled, allow_missing=true)
    }
  }
  for part in parts {
    let source = @fs.open(
      directory + "/part." + part.number.to_string(),
      mode=ReadOnly,
    )
    defer source.close()
    while source.read_some(max_len=65536) is Some(chunk) {
      if !check_upload_disk(config, chunk.length().to_int64(), conn) {
        return
      }
      if upload.checksum_type == "FULL_OBJECT" {
        if upload.checksum_algorithm == "SHA256" {
          full_sha256.update(chunk)
        } else if upload.checksum_algorithm == "CRC32" {
          full_crc32 = crc32_update(full_crc32, chunk)
        } else if upload.checksum_algorithm == "CRC32C" {
          full_crc32c = crc32c_update(full_crc32c, chunk)
        } else if upload.checksum_algorithm == "CRC64NVME" {
          full_crc64nvme = crc64nvme_update(full_crc64nvme, chunk)
        }
      }
      file.write(chunk)
    }
  }
  file.sync()
  let object_checksum_value = if upload.checksum_algorithm.is_empty() {
    ""
  } else if upload.checksum_type == "FULL_OBJECT" {
    if upload.checksum_algorithm == "SHA256" {
      @base64.encode(Bytes::from_array(full_sha256.finalize()).clamped_view())
    } else if upload.checksum_algorithm == "CRC32" {
      crc32_encoded(full_crc32)
    } else if upload.checksum_algorithm == "CRC32C" {
      crc32c_encoded(full_crc32c)
    } else if upload.checksum_algorithm == "CRC64NVME" {
      crc64nvme_encoded(full_crc64nvme)
    } else {
      ""
    }
  } else {
    composite_checksum
  }
  if upload.checksum_type == "FULL_OBJECT" &&
    supplied_checksum_present &&
    supplied_checksum != object_checksum_value {
    send_error(
      conn,
      400,
      "BadDigest",
      "The multipart full object checksum does not match.",
      config.cors_origin,
    )
    return
  }
  prepare_object(config, bucket, upload.key)
  @fs.rename(
    assembled,
    object_file(config, bucket, upload.key) + ".pending",
    replace=true,
  )
  assembled_published = true
  sync_directory(directory)
  let object_checksum : ObjectChecksum = if object_checksum_value.is_empty() {
    empty_object_checksum()
  } else {
    {
      algorithm: upload.checksum_algorithm,
      value: object_checksum_value,
      checksum_type: upload.checksum_type,
    }
  }
  let version = commit_object(
    config,
    bucket,
    upload.key,
    etag,
    upload.content_type,
    user_metadata=upload.user_metadata,
    tags=upload.tags,
    acl=upload.acl,
    http_metadata=upload.http_metadata,
    object_checksum~,
    parts=part_metadata,
    upload_id=upload.id,
    event_name="ObjectCreated:CompleteMultipartUpload",
  )
  conn.set_version(version)
  if !object_checksum_value.is_empty() {
    conn.operation_headers[@http.CaseInsensitiveString(checksum_header)] = object_checksum_value
  }
  let checksum_xml = if object_checksum_value.is_empty() {
    ""
  } else {
    let name = object_checksum_xml_name(upload.checksum_algorithm)
    "<" +
    name +
    ">" +
    object_checksum_value +
    "</" +
    name +
    "><ChecksumType>" +
    upload.checksum_type +
    "</ChecksumType>"
  }
  send_xml(
    conn,
    200,
    "OK",
    "<CompleteMultipartUploadResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><Location>/" +
    @core.xml_escape(bucket) +
    "/" +
    @core.xml_escape(@core.uri_encode(upload.key, allow_slash=true)) +
    "</Location><Bucket>" +
    @core.xml_escape(bucket) +
    "</Bucket><Key>" +
    @core.xml_escape(upload.key) +
    "</Key><ETag>\"" +
    etag +
    "\"</ETag>" +
    checksum_xml +
    "</CompleteMultipartUploadResult>",
    config.cors_origin,
  )
}

///|
async fn list_uploads(
  config : Config,
  bucket : String,
  params : Array[@core.QueryParam],
  conn : ResponseConnection,
) -> Unit {
  if @core.query_value(params, "delimiter").unwrap_or("") != "" {
    send_error(
      conn,
      501,
      "NotImplemented",
      "Multipart upload listing does not support delimiter.",
      config.cors_origin,
    )
    return
  }
  let maximum = match
    parse_list_number(@core.query_value(params, "max-uploads"), 1000) {
    Some(value) => if value > 1000 { 1000 } else { value }
    None => {
      send_error(
        conn,
        400,
        "InvalidArgument",
        "Invalid max-uploads.",
        config.cors_origin,
      )
      return
    }
  }
  let prefix = @core.query_value(params, "prefix").unwrap_or("")
  let key_marker = @core.query_value(params, "key-marker").unwrap_or("")
  let id_marker = @core.query_value(params, "upload-id-marker").unwrap_or("")
  let directory = bucket_dir(config, bucket) + "/.uploads"
  let uploads : Array[MultipartUpload] = []
  let now = (@env.now() / 1000UL).reinterpret_as_int64()
  if @fs.exists(directory) {
    for id in @fs.readdir(directory, include_hidden=false) {
      match load_upload(config, bucket, id) {
        Some(upload) => {
          if upload.initiated <= now - config.multipart_ttl {
            continue
          }
          let key_order = @utf8.encode(upload.key)
            .clamped_view()
            .lexical_compare(@utf8.encode(key_marker).clamped_view())
          if upload.key.has_prefix(prefix) &&
            (
              key_order > 0 ||
              (
                key_order == 0 &&
                !id_marker.is_empty() &&
                upload.id[:].lexical_compare(id_marker) > 0
              )
            ) {
            uploads.push(upload)
          }
        }
        None => ()
      }
    }
  }
  uploads.sort_by((left, right) => {
    let order = @utf8.encode(left.key)
      .clamped_view()
      .lexical_compare(@utf8.encode(right.key).clamped_view())
    if order == 0 {
      left.id[:].lexical_compare(right.id)
    } else {
      order
    }
  })
  let count = if maximum < uploads.length() {
    maximum
  } else {
    uploads.length()
  }
  let truncated = maximum > 0 && count < uploads.length()
  let mut xml = "<ListMultipartUploadsResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><Bucket>" +
    @core.xml_escape(bucket) +
    "</Bucket><Prefix>" +
    @core.xml_escape(prefix) +
    "</Prefix><KeyMarker>" +
    @core.xml_escape(key_marker) +
    "</KeyMarker><UploadIdMarker>" +
    @core.xml_escape(id_marker) +
    "</UploadIdMarker><MaxUploads>" +
    maximum.to_string() +
    "</MaxUploads><IsTruncated>" +
    truncated.to_string() +
    "</IsTruncated>"
  if truncated {
    let next = uploads[count - 1]
    xml += "<NextKeyMarker>" +
      @core.xml_escape(next.key) +
      "</NextKeyMarker><NextUploadIdMarker>" +
      next.id +
      "</NextUploadIdMarker>"
  }
  for index in 0..<count {
    let upload = uploads[index]
    xml += "<Upload><Key>" +
      @core.xml_escape(upload.key) +
      "</Key><UploadId>" +
      upload.id +
      "</UploadId><Initiated>" +
      iso_time(upload.initiated) +
      "</Initiated><StorageClass>STANDARD</StorageClass>" +
      (if upload.checksum_algorithm.is_empty() {
        ""
      } else {
        "<ChecksumAlgorithm>" +
        upload.checksum_algorithm +
        "</ChecksumAlgorithm><ChecksumType>" +
        upload.checksum_type +
        "</ChecksumType>"
      }) +
      "</Upload>"
  }
  send_xml(
    conn,
    200,
    "OK",
    xml + "</ListMultipartUploadsResult>",
    config.cors_origin,
  )
}

///|
async fn handle_multipart(
  config : Config,
  request : @http.Request,
  bucket : String,
  key : String?,
  params : Array[@core.QueryParam],
  body : Bytes,
  conn : ResponseConnection,
  staged? : RequestBody,
) -> Unit {
  if request.headers.contains(@http.CaseInsensitiveString("x-amz-copy-source")) &&
    (
      !(request.meth is Put) ||
      @core.query_value(params, "partNumber") is None ||
      @core.query_value(params, "uploadId") is None
    ) {
    send_error(
      conn,
      400,
      "InvalidRequest",
      "Part copying requires PUT with uploadId and partNumber.",
      config.cors_origin,
    )
    return
  }
  match key {
    Some(key) => recover_object(config, bucket, key)
    None => recover_bucket(config, bucket)
  }
  cleanup_multipart(config)
  let seen : Map[String, Bool] = Map([])
  for param in params {
    if seen.contains(param.name) {
      send_error(
        conn,
        400,
        "InvalidArgument",
        "Duplicate multipart query parameters.",
        config.cors_origin,
      )
      return
    }
    seen[param.name] = true
  }
  if !@fs.exists(objects_dir(config, bucket)) {
    send_error(
      conn,
      404,
      "NoSuchBucket",
      "The bucket does not exist.",
      config.cors_origin,
    )
    return
  }
  let has_uploads = @core.query_value(params, "uploads") is Some(_)
  let id = @core.query_value(params, "uploadId")
  let part_number = @core.query_value(params, "partNumber")
  if has_uploads && id is None && part_number is None {
    match (request.meth, key) {
      (Post, Some(key)) => initiate_upload(config, request, bucket, key, conn)
      (Get, None) => list_uploads(config, bucket, params, conn)
      _ =>
        send_error(
          conn,
          405,
          "MethodNotAllowed",
          "Invalid multipart operation.",
          config.cors_origin,
        )
    }
    return
  }
  let (id, key) = match (id, key) {
    (Some(id), Some(key)) => (id, key)
    _ => {
      send_error(
        conn,
        400,
        "InvalidArgument",
        "uploadId and an object key are required.",
        config.cors_origin,
      )
      return
    }
  }
  if has_uploads {
    send_error(
      conn,
      400,
      "InvalidArgument",
      "uploads and uploadId cannot be combined.",
      config.cors_origin,
    )
    return
  }
  let upload = match load_upload(config, bucket, id) {
    Some(upload) => upload
    None => {
      send_error(
        conn,
        404,
        "NoSuchUpload",
        "The multipart upload does not exist.",
        config.cors_origin,
      )
      return
    }
  }
  if upload.key != key {
    send_error(
      conn,
      404,
      "NoSuchUpload",
      "The multipart upload does not exist for this key.",
      config.cors_origin,
    )
    return
  }
  if upload.initiated <=
    (@env.now() / 1000UL).reinterpret_as_int64() - config.multipart_ttl {
    let inventory_valid = config.inventory_valid
    config.inventory_valid = false
    @fs.rmdir(
      upload_dir(config, bucket, id),
      recursive=true,
      allow_missing=true,
    )
    inventory_update_upload(config, bucket, id)
    config.inventory_valid = inventory_valid
    send_error(
      conn,
      404,
      "NoSuchUpload",
      "The multipart upload has expired.",
      config.cors_origin,
    )
    return
  }
  if request.meth is Put {
    let number = match parse_list_number(part_number, 0) {
      Some(number) => number
      None => 0
    }
    if number < 1 || number > 10000 {
      send_error(
        conn,
        400,
        "InvalidArgument",
        "partNumber must be between 1 and 10000.",
        config.cors_origin,
      )
      return
    }
    if request.headers.contains(
        @http.CaseInsensitiveString("x-amz-copy-source"),
      ) {
      copy_part(config, request, bucket, upload, number, body, conn)
    } else {
      upload_part(config, bucket, upload, number, body, conn, staged?)
    }
    return
  }
  if part_number is Some(_) {
    send_error(
      conn,
      400,
      "InvalidArgument",
      "partNumber is only valid for UploadPart.",
      config.cors_origin,
    )
    return
  }
  match request.meth {
    Get => list_parts(config, bucket, upload, params, conn)
    Post => complete_upload(config, bucket, upload, request, body, conn)
    Delete => {
      let inventory_valid = config.inventory_valid
      config.inventory_valid = false
      @fs.rmdir(
        upload_dir(config, bucket, id),
        recursive=true,
        allow_missing=true,
      )
      inventory_update_upload(config, bucket, id)
      config.inventory_valid = inventory_valid
      conn.send_response(204, "No Content", extra_headers={
        "Access-Control-Allow-Origin": config.cors_origin,
      })
      conn.end_response()
    }
    _ =>
      send_error(
        conn,
        405,
        "MethodNotAllowed",
        "Invalid multipart operation.",
        config.cors_origin,
      )
  }
}
