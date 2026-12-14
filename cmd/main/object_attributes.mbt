///|
fn hex_digit(character : Char) -> Int32? {
  if character >= '0' && character <= '9' {
    Some(character.to_int() - '0'.to_int())
  } else if character >= 'a' && character <= 'f' {
    Some(character.to_int() - 'a'.to_int() + 10)
  } else if character >= 'A' && character <= 'F' {
    Some(character.to_int() - 'A'.to_int() + 10)
  } else {
    None
  }
}

///|
fn hex_bytes(value : String) -> Bytes? {
  if value.length() % 2 != 0 {
    return None
  }
  let bytes : Array[Byte] = []
  let mut index = 0
  while index < value.length() {
    let pair = value[index:index + 2].to_owned()
    let characters = pair.to_array()
    let high = match hex_digit(characters[0]) {
      Some(number) => number
      None => return None
    }
    let low = match hex_digit(characters[1]) {
      Some(number) => number
      None => return None
    }
    bytes.push((high * 16 + low).to_byte())
    index += 2
  }
  Some(Bytes::from_array(bytes))
}

///|
fn sha256_base64(value : String) -> String? {
  match hex_bytes(value) {
    Some(bytes) => Some(@base64.encode(bytes.clamped_view()))
    None => None
  }
}

///|
fn requested_object_attributes(value : String) -> Array[String]? {
  if value.trim().is_empty() {
    return None
  }
  let attributes : Array[String] = []
  for item in value.split(",") {
    let name = item.trim().to_lower().to_owned()
    if !["etag", "checksum", "objectparts", "storageclass", "objectsize"].contains(
        name,
      ) ||
      attributes.contains(name) {
      return None
    }
    attributes.push(name)
  }
  Some(attributes)
}

///|
async fn handle_object_attributes(
  config : Config,
  request : @http.Request,
  bucket : String,
  key : String?,
  params : Array[@core.QueryParam],
  body : Bytes,
  conn : ResponseConnection,
) -> Unit {
  let key = match key {
    Some(key) => key
    None => {
      send_error(
        conn,
        400,
        "InvalidRequest",
        "GetObjectAttributes requires an object key.",
        config.cors_origin,
      )
      return
    }
  }
  if @core.query_value(params, "attributes") != Some("") ||
    is_multipart_request(params) ||
    params.any(param => {
      !["attributes", "versionId", "x-id"].contains(param.name) &&
      !param.name.has_prefix("X-Amz-")
    }) ||
    params.filter(param => param.name == "attributes").length() != 1 ||
    params.filter(param => param.name == "versionId").length() > 1 ||
    (
      @core.query_value(params, "versionId") is Some(id) &&
      !valid_version_id(id)
    ) ||
    !(request.meth is Get) ||
    !body.is_empty() {
    send_error(
      conn,
      400,
      "InvalidRequest",
      "GetObjectAttributes requires GET with an optional versionId.",
      config.cors_origin,
    )
    return
  }
  let attributes = match
    requested_object_attributes(
      header(request.headers, "x-amz-object-attributes"),
    ) {
    Some(attributes) => attributes
    None => {
      send_error(
        conn,
        400,
        "InvalidArgument",
        "x-amz-object-attributes must request ETag, Checksum, ObjectParts, StorageClass and/or ObjectSize.",
        config.cors_origin,
      )
      return
    }
  }
  let max_parts_header = header(request.headers, "x-amz-max-parts")
  let max_parts = match
    parse_list_number(
      if max_parts_header.is_empty() {
        None
      } else {
        Some(max_parts_header)
      },
      1000,
    ) {
    Some(value) if value <= 10000 => value
    _ => {
      send_error(
        conn,
        400,
        "InvalidArgument",
        "x-amz-max-parts must be between 0 and 10000.",
        config.cors_origin,
      )
      return
    }
  }
  let part_marker_header = header(request.headers, "x-amz-part-number-marker")
  let part_marker = match
    parse_list_number(
      if part_marker_header.is_empty() {
        None
      } else {
        Some(part_marker_header)
      },
      0,
    ) {
    Some(value) if value <= 10000 => value
    _ => {
      send_error(
        conn,
        400,
        "InvalidArgument",
        "x-amz-part-number-marker must be between 0 and 10000.",
        config.cors_origin,
      )
      return
    }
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
  recover_object(config, bucket, key)
  let versions = all_key_versions(config, bucket, key)
  let id = @core.query_value(params, "versionId")
  let selected = match id {
    Some(id) => versions.filter(version => version.id == id).get(0)
    None => versions.get(0)
  }
  if selected is Some(version) && (id is Some(_) || !version.storage.is_empty()) {
    conn.set_version(Some(version.id))
  }
  if selected is Some(version) && version.marker {
    conn.operation_headers[@http.CaseInsensitiveString("x-amz-delete-marker")] = "true"
    if id is Some(_) {
      conn.operation_headers[@http.CaseInsensitiveString("Last-Modified")] = http_time(
        version.modified,
      )
    }
  }
  let version = match selected {
    Some(version) if !version.marker => version
    _ => {
      send_error(
        conn,
        if selected is Some(_) && id is Some(_) {
          405
        } else {
          404
        },
        if selected is Some(_) && id is Some(_) {
          "MethodNotAllowed"
        } else if id is Some(_) {
          "NoSuchVersion"
        } else {
          "NoSuchKey"
        },
        "Object attributes require an existing data version.",
        config.cors_origin,
      )
      return
    }
  }
  conn.operation_headers[@http.CaseInsensitiveString("Last-Modified")] = http_time(
    version.modified,
  )
  let mut xml = "<GetObjectAttributesOutput xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">"
  if attributes.contains("etag") {
    xml += "<ETag>\"" + version.etag + "\"</ETag>"
  }
  if attributes.contains("checksum") {
    if !version.object_checksum.value.is_empty() {
      let name = object_checksum_xml_name(version.object_checksum.algorithm)
      xml += "<Checksum><" +
        name +
        ">" +
        version.object_checksum.value +
        "</" +
        name +
        "><ChecksumType>" +
        version.object_checksum.checksum_type +
        "</ChecksumType></Checksum>"
    } else if !version.sha256.is_empty() {
      match sha256_base64(version.sha256) {
        Some(checksum) =>
          xml += "<Checksum><ChecksumSHA256>" +
            checksum +
            "</ChecksumSHA256><ChecksumType>FULL_OBJECT</ChecksumType></Checksum>"
        None => ()
      }
    }
  }
  if attributes.contains("objectparts") {
    let parts_count = etag_parts_count(version.etag).unwrap_or(1)
    let stored_parts = stored_version_parts(config, bucket, key, version)
    let (parts, truncated, next_marker) = paginate_object_parts(
      stored_parts, part_marker, max_parts,
    )
    xml += "<ObjectParts><PartsCount>" +
      parts_count.to_string() +
      "</PartsCount><PartNumberMarker>" +
      part_marker.to_string() +
      "</PartNumberMarker><NextPartNumberMarker>" +
      next_marker.to_string() +
      "</NextPartNumberMarker><MaxParts>" +
      max_parts.to_string() +
      "</MaxParts><IsTruncated>" +
      truncated.to_string() +
      "</IsTruncated>"
    for part in parts {
      xml += "<Part><PartNumber>" +
        part.number.to_string() +
        "</PartNumber><Size>" +
        part.size.to_string() +
        "</Size>"
      if !part.checksum.is_empty() {
        let name = if part.checksum_algorithm == "SHA256" {
          "ChecksumSHA256"
        } else if part.checksum_algorithm == "CRC32C" {
          "ChecksumCRC32C"
        } else {
          "ChecksumCRC32"
        }
        xml += "<" + name + ">" + part.checksum + "</" + name + ">"
      }
      xml += "</Part>"
    }
    xml += "</ObjectParts>"
  }
  if attributes.contains("storageclass") {
    xml += "<StorageClass>STANDARD</StorageClass>"
  }
  if attributes.contains("objectsize") {
    xml += "<ObjectSize>" + version.size.to_string() + "</ObjectSize>"
  }
  send_xml(
    conn,
    200,
    "OK",
    xml + "</GetObjectAttributesOutput>",
    config.cors_origin,
  )
}
