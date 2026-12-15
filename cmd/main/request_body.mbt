///|
struct RequestBody {
  path : String?
  mut data : Bytes
  mut buffered_size : Int32
  mut staged_size : Int32
  mut md5 : String
  mut sha256 : String
  mut crc32 : String
  mut crc32c : String
  mut crc64nvme : String
  trailers : Map[@http.CaseInsensitiveString, String]
}

///|
fn RequestBody::new(
  config : Config,
  request : @http.Request,
  params : Array[@core.QueryParam],
  identifier : Int64,
) -> RequestBody {
  let (path, _) = @core.split_raw_path(request.path)
  let (bucket, key) = @core.split_bucket_key(path)
  let streaming = request.meth is Put &&
    bucket is Some(_) &&
    key is Some(_) &&
    @core.query_value(params, "tagging") is None &&
    @core.query_value(params, "acl") is None &&
    @core.query_value(params, "attributes") is None &&
    !request.headers.contains(@http.CaseInsensitiveString("x-amz-copy-source")) &&
    !unsupported_query(params) &&
    valid_operation_query(request, params)
  {
    path: if streaming {
      Some(config.root + "/.request-" + identifier.to_string() + ".tmp")
    } else {
      None
    },
    data: b"",
    buffered_size: 0,
    staged_size: 0,
    md5: "",
    sha256: "",
    crc32: "",
    crc32c: "",
    crc64nvme: "",
    trailers: Map([]),
  }
}

///|
fn parse_aws_chunk_size(value : StringView) -> Int64? {
  let bytes = @utf8.encode(value)
  if bytes.length() == 0 || bytes.length() > 16 {
    return None
  }
  let mut size = 0L
  for byte in bytes {
    let digit = if byte >= b'0' && byte <= b'9' {
      (byte.to_int() - 48).to_int64()
    } else if byte >= b'a' && byte <= b'f' {
      (byte.to_int() - 87).to_int64()
    } else if byte >= b'A' && byte <= b'F' {
      (byte.to_int() - 55).to_int64()
    } else {
      return None
    }
    if size > (9223372036854775807L - digit) / 16L {
      return None
    }
    size = size * 16L + digit
  }
  Some(size)
}

///|
fn valid_chunk_signature(value : StringView) -> Bool {
  let bytes = @utf8.encode(value.to_owned())
  bytes.length() == 64 &&
  bytes
  .iter()
  .all(byte => {
    (byte >= b'0' && byte <= b'9') ||
    (byte >= b'a' && byte <= b'f') ||
    (byte >= b'A' && byte <= b'F')
  })
}

///|
fn parse_signed_aws_chunk_line(line : StringView) -> (String, String)? {
  let (size, extension) = match line.split_once(";") {
    Some(pair) => pair
    None => return None
  }
  let extension = extension.trim()
  if extension.contains(";") || !extension.has_prefix("chunk-signature=") {
    return None
  }
  let signature = extension[16:].trim()
  if !valid_chunk_signature(signature) {
    return None
  }
  Some((size.trim().to_owned(), signature.to_owned()))
}

///|
fn parse_aws_trailer_signature_line(line : StringView) -> String? {
  let (name, value) = match line.split_once(":") {
    Some(pair) => pair
    None => return None
  }
  if name.trim().to_lower() != "x-amz-trailer-signature" ||
    !valid_chunk_signature(value.trim()) {
    return None
  }
  Some(value.trim().to_owned())
}

///|
fn chunk_signature_equal(left : StringView, right : StringView) -> Bool {
  if left.length() != right.length() {
    return false
  }
  let mut difference = 0
  for index in 0..<left.length() {
    difference = difference | (left[index].to_int() ^ right[index].to_int())
  }
  difference == 0
}

///|
fn streaming_chunk_signature(
  key : FixedArray[Byte],
  amz_date : String,
  scope : String,
  previous : String,
  chunk_sha256 : String,
) -> String {
  let empty_sha256 = @core.sha256_hex(@utf8.encode("").clamped_view())
  let string_to_sign = "AWS4-HMAC-SHA256-PAYLOAD\n" +
    amz_date +
    "\n" +
    scope +
    "\n" +
    previous +
    "\n" +
    empty_sha256 +
    "\n" +
    chunk_sha256
  @core.hmac_sha256_hex(
    Bytes::from_array(key[:]).clamped_view(),
    @utf8.encode(string_to_sign).clamped_view(),
  )
}

///|
fn streaming_trailer_signature(
  key : FixedArray[Byte],
  amz_date : String,
  scope : String,
  previous : String,
  trailer_sha256 : String,
) -> String {
  let string_to_sign = "AWS4-HMAC-SHA256-TRAILER\n" +
    amz_date +
    "\n" +
    scope +
    "\n" +
    previous +
    "\n" +
    trailer_sha256
  @core.hmac_sha256_hex(
    Bytes::from_array(key[:]).clamped_view(),
    @utf8.encode(string_to_sign).clamped_view(),
  )
}

///|
fn crc_update(checksum : UInt32, body : Bytes, polynomial : UInt32) -> UInt32 {
  let mut checksum = checksum
  for byte in body {
    checksum = checksum ^ byte.to_uint()
    for _ in 0..<8 {
      checksum = if (checksum & 1U) == 1U {
        (checksum >> 1) ^ polynomial
      } else {
        checksum >> 1
      }
    }
  }
  checksum
}

///|
fn crc32_update(checksum : UInt32, body : Bytes) -> UInt32 {
  crc_update(checksum, body, 0xedb88320U)
}

///|
fn crc32c_update(checksum : UInt32, body : Bytes) -> UInt32 {
  crc_update(checksum, body, 0x82f63b78U)
}

///|
fn crc_encoded(checksum : UInt32) -> String {
  let checksum = checksum ^ 0xffffffffU
  @base64.encode(
    Bytes::from_array([
      (checksum >> 24).to_byte(),
      (checksum >> 16).to_byte(),
      (checksum >> 8).to_byte(),
      checksum.to_byte(),
    ]).clamped_view(),
  )
}

///|
fn crc32_encoded(checksum : UInt32) -> String {
  crc_encoded(checksum)
}

///|
fn crc32c_encoded(checksum : UInt32) -> String {
  crc_encoded(checksum)
}

///|
fn crc64_update(checksum : UInt64, body : Bytes, polynomial : UInt64) -> UInt64 {
  let mut checksum = checksum
  for byte in body {
    checksum = checksum ^ byte.to_uint64()
    for _ in 0..<8 {
      checksum = if (checksum & 1UL) == 1UL {
        (checksum >> 1) ^ polynomial
      } else {
        checksum >> 1
      }
    }
  }
  checksum
}

///|
fn crc64nvme_update(checksum : UInt64, body : Bytes) -> UInt64 {
  crc64_update(checksum, body, 0x9a6c9329ac4bc9b5UL)
}

///|
fn crc64_encoded(checksum : UInt64) -> String {
  let checksum = checksum ^ 0xffffffffffffffffUL
  @base64.encode(
    Bytes::from_array([
      (checksum >> 56).to_byte(),
      (checksum >> 48).to_byte(),
      (checksum >> 40).to_byte(),
      (checksum >> 32).to_byte(),
      (checksum >> 24).to_byte(),
      (checksum >> 16).to_byte(),
      (checksum >> 8).to_byte(),
      checksum.to_byte(),
    ]).clamped_view(),
  )
}

///|
fn crc64nvme_encoded(checksum : UInt64) -> String {
  crc64_encoded(checksum)
}

///|
fn checksum_requested(
  request : @http.Request,
  header_name : String,
  algorithm : String,
) -> Bool {
  request.headers.contains(@http.CaseInsensitiveString(header_name)) ||
  header(request.headers, "x-amz-sdk-checksum-algorithm") == algorithm ||
  declared_trailer_names(request).contains(header_name)
}

///|
async fn RequestBody::receive(
  self : RequestBody,
  config : Config,
  request : @http.Request,
  body : &@io.Reader,
  conn : ResponseConnection,
) -> Bool {
  if self.path is Some(_) &&
    !check_upload_disk(config, request_body_length(request), conn) {
    return false
  }
  let file = match self.path {
    Some(path) =>
      Some(
        @fs.open(path, mode=WriteOnly, create_mode=CreateNew, permission=0o600),
      )
    None => None
  }
  defer (if file is Some(file) { file.close() })
  let window = if self.path is Some(_) {
    if config.max_request_bytes < 16384 {
      config.max_request_bytes
    } else {
      16384
    }
  } else {
    0
  }
  if window > config.max_buffered_bytes - config.runtime.buffered_bytes {
    conn.trace.close_after = true
    send_error(
      conn,
      503,
      "SlowDown",
      "No upload buffer window is available.",
      config.cors_origin,
    )
    return false
  }
  config.runtime.buffered_bytes += window
  defer {
    config.runtime.buffered_bytes -= window
  }
  let md5 = @crypto.MD5::new()
  let sha256 = @crypto.SHA256::new()
  let crc32_requested = checksum_requested(
    request, "x-amz-checksum-crc32", "CRC32",
  )
  let crc32c_requested = checksum_requested(
    request, "x-amz-checksum-crc32c", "CRC32C",
  )
  let crc64nvme_requested = checksum_requested(
    request, "x-amz-checksum-crc64nvme", "CRC64NVME",
  )
  let signed_chunks = signed_aws_chunked_upload(request)
  let signed_trailer = signed_aws_chunked_trailer(request)
  let mut chunk_signing_key : FixedArray[Byte] = []
  let mut chunk_scope = ""
  let mut chunk_amz_date = ""
  let mut previous_chunk_signature = ""
  if signed_chunks {
    match config.credentials {
      None => ()
      Some(credentials) => {
        let auth = match
          @core.parse_authorization(header(request.headers, "authorization")) {
          Some(auth) => auth
          None => {
            conn.trace.close_after = true
            send_error(
              conn,
              403,
              "SignatureDoesNotMatch",
              "Signed aws-chunked uploads require a SigV4 authorization header.",
              config.cors_origin,
            )
            return false
          }
        }
        let secret = match credentials.get(auth.access_key) {
          Some(credential) => credential.secret
          None => {
            conn.trace.close_after = true
            send_error(
              conn,
              403,
              "SignatureDoesNotMatch",
              "Signed aws-chunked uploads require a valid access key.",
              config.cors_origin,
            )
            return false
          }
        }
        chunk_signing_key = @core.signing_key(
          secret,
          auth.date,
          auth.region,
          auth.service,
        )
        chunk_scope = auth.date +
          "/" +
          auth.region +
          "/" +
          auth.service +
          "/aws4_request"
        chunk_amz_date = header(request.headers, "x-amz-date")
        previous_chunk_signature = auth.signature
      }
    }
  }
  let mut crc32 = 0xffffffffU
  let mut crc32c = 0xffffffffU
  let mut crc64nvme = 0xffffffffffffffffUL
  let buffer = Buffer()
  let mut size = 0
  if valid_aws_chunked_upload(request) {
    for ;; {
      let line = match body.read_until("\r\n") {
        Some(line) => line
        None => {
          conn.trace.close_after = true
          send_error(
            conn,
            400,
            "InvalidRequest",
            "The aws-chunked request ended before its trailer.",
            config.cors_origin,
          )
          return false
        }
      }
      if line.length() > 1024 {
        conn.trace.close_after = true
        send_error(
          conn,
          400,
          "InvalidRequest",
          "The aws-chunked frame is too large.",
          config.cors_origin,
        )
        return false
      }
      let (size_text, chunk_signature) = if signed_chunks {
        match parse_signed_aws_chunk_line(line) {
          Some(pair) => pair
          None => {
            conn.trace.close_after = true
            send_error(
              conn,
              400,
              "InvalidRequest",
              "The signed aws-chunked frame signature is invalid.",
              config.cors_origin,
            )
            return false
          }
        }
      } else {
        if line.contains(";") {
          conn.trace.close_after = true
          send_error(
            conn,
            400,
            "InvalidRequest",
            "The unsigned aws-chunked frame has an unexpected extension.",
            config.cors_origin,
          )
          return false
        }
        (line.trim().to_owned(), "")
      }
      let chunk_size = match parse_aws_chunk_size(size_text) {
        Some(size) => size
        None => {
          conn.trace.close_after = true
          send_error(
            conn,
            400,
            "InvalidRequest",
            "The aws-chunked frame size is invalid.",
            config.cors_origin,
          )
          return false
        }
      }
      if chunk_size == 0L {
        if signed_chunks {
          let empty_sha256 = @core.sha256_hex(@utf8.encode("").clamped_view())
          if chunk_signing_key.length() > 0 {
            let expected = streaming_chunk_signature(
              chunk_signing_key, chunk_amz_date, chunk_scope, previous_chunk_signature,
              empty_sha256,
            )
            if !chunk_signature_equal(expected, chunk_signature) {
              conn.trace.close_after = true
              send_error(
                conn,
                403,
                "SignatureDoesNotMatch",
                "The final aws-chunked chunk signature does not match.",
                config.cors_origin,
              )
              return false
            }
            previous_chunk_signature = expected
          } else {
            previous_chunk_signature = chunk_signature
          }
        }
        if signed_trailer {
          let trailer_text = Buffer()
          let mut trailer_bytes = 0
          let mut trailer_count = 0
          let declared = declared_trailer_names(request)
          for ;; {
            let trailer = match body.read_until("\n") {
              Some(line) => line
              None => {
                conn.trace.close_after = true
                send_error(
                  conn,
                  400,
                  "InvalidRequest",
                  "The signed aws-chunked trailer is incomplete.",
                  config.cors_origin,
                )
                return false
              }
            }
            if trailer == "\r" {
              break
            }
            trailer_bytes += trailer.length() + 1
            if trailer.length() > 8192 ||
              trailer.contains("\r") ||
              trailer_bytes > 16384 {
              conn.trace.close_after = true
              send_error(
                conn,
                400,
                "InvalidRequest",
                "The signed aws-chunked trailer is invalid or too large.",
                config.cors_origin,
              )
              return false
            }
            let (name, value) = match trailer.split_once(":") {
              Some(pair) => pair
              None => {
                conn.trace.close_after = true
                send_error(
                  conn,
                  400,
                  "InvalidRequest",
                  "The signed aws-chunked trailer has no name separator.",
                  config.cors_origin,
                )
                return false
              }
            }
            let name = name.trim().to_lower().to_owned()
            if name.is_empty() ||
              name
              .to_array()
              .any(character => {
                character.to_int() <= 32 ||
                character.to_int() >= 127 ||
                character == ':'
              }) ||
              !declared.contains(name) {
              conn.trace.close_after = true
              send_error(
                conn,
                400,
                "InvalidRequest",
                "The signed aws-chunked trailer name is invalid or undeclared.",
                config.cors_origin,
              )
              return false
            }
            let key = @http.CaseInsensitiveString(name)
            if self.trailers.contains(key) {
              conn.trace.close_after = true
              send_error(
                conn,
                400,
                "InvalidRequest",
                "The signed aws-chunked trailer is duplicated.",
                config.cors_origin,
              )
              return false
            }
            self.trailers[key] = value.trim().to_owned()
            trailer_text.write_string_utf8(trailer)
            trailer_text.write_string_utf8("\n")
            trailer_count += 1
          }
          let signature_line = match body.read_until("\r\n") {
            Some(line) => line
            None => {
              conn.trace.close_after = true
              send_error(
                conn,
                400,
                "InvalidRequest",
                "The signed aws-chunked trailer signature is missing.",
                config.cors_origin,
              )
              return false
            }
          }
          let trailer_signature = parse_aws_trailer_signature_line(
            signature_line,
          )
          let trailer_signature = match trailer_signature {
            Some(signature) => signature
            None => {
              conn.trace.close_after = true
              send_error(
                conn,
                400,
                "InvalidRequest",
                "The signed aws-chunked trailer signature is invalid.",
                config.cors_origin,
              )
              return false
            }
          }
          let ending = body.read_exactly(2) catch {
            _ => {
              conn.trace.close_after = true
              send_error(
                conn,
                400,
                "InvalidRequest",
                "The signed aws-chunked trailer terminator is missing.",
                config.cors_origin,
              )
              return false
            }
          }
          if trailer_count == 0 || ending != b"\r\n" {
            conn.trace.close_after = true
            send_error(
              conn,
              400,
              "InvalidRequest",
              "The signed aws-chunked trailer terminator is invalid.",
              config.cors_origin,
            )
            return false
          }
          if chunk_signing_key.length() > 0 {
            let trailer_digest = @core.sha256_hex(
              trailer_text.to_bytes().clamped_view(),
            )
            let expected = streaming_trailer_signature(
              chunk_signing_key, chunk_amz_date, chunk_scope, previous_chunk_signature,
              trailer_digest,
            )
            if !chunk_signature_equal(expected, trailer_signature) {
              conn.trace.close_after = true
              send_error(
                conn,
                403,
                "SignatureDoesNotMatch",
                "The aws-chunked trailer signature does not match.",
                config.cors_origin,
              )
              return false
            }
          }
        } else {
          let mut trailer_bytes = 0
          for ;; {
            let trailer = match body.read_until("\r\n") {
              Some(line) => line
              None => {
                conn.trace.close_after = true
                send_error(
                  conn,
                  400,
                  "InvalidRequest",
                  "The aws-chunked trailer is incomplete.",
                  config.cors_origin,
                )
                return false
              }
            }
            if trailer.length() == 0 {
              break
            }
            if signed_chunks {
              conn.trace.close_after = true
              send_error(
                conn,
                400,
                "InvalidRequest",
                "Signed aws-chunked payloads do not support trailers.",
                config.cors_origin,
              )
              return false
            }
            trailer_bytes += trailer.length()
            if trailer_bytes > 16384 || trailer.length() > 8192 {
              conn.trace.close_after = true
              send_error(
                conn,
                400,
                "InvalidRequest",
                "The aws-chunked trailer is too large.",
                config.cors_origin,
              )
              return false
            }
            let (name, value) = match trailer.split_once(":") {
              Some(pair) => pair
              None => {
                conn.trace.close_after = true
                send_error(
                  conn,
                  400,
                  "InvalidRequest",
                  "The aws-chunked trailer has no name separator.",
                  config.cors_origin,
                )
                return false
              }
            }
            let name = name.trim().to_lower().to_owned()
            if name.is_empty() ||
              name
              .to_array()
              .any(character => {
                character.to_int() <= 32 ||
                character.to_int() >= 127 ||
                character == ':'
              }) {
              conn.trace.close_after = true
              send_error(
                conn,
                400,
                "InvalidRequest",
                "The aws-chunked trailer name is invalid.",
                config.cors_origin,
              )
              return false
            }
            let key = @http.CaseInsensitiveString(name)
            let value = value.trim().to_owned()
            self.trailers[key] = match self.trailers.get(key) {
              Some(existing) => existing + "," + value
              None => value
            }
          }
        }
        break
      }
      if chunk_size > (config.max_request_bytes - size).to_int64() {
        conn.trace.close_after = true
        send_error(
          conn,
          413,
          "EntityTooLarge",
          "The decoded aws-chunked body exceeds the configured limit.",
          config.cors_origin,
        )
        return false
      }
      let mut remaining = chunk_size.to_int()
      let chunk_sha256 = @crypto.SHA256::new()
      while remaining > 0 {
        let length = if remaining > (if window > 0 { window } else { 16384 }) {
          if window > 0 {
            window
          } else {
            16384
          }
        } else {
          remaining
        }
        let chunk = match body.read_some(max_len=length) {
          Some(chunk) => chunk
          None => {
            conn.trace.close_after = true
            send_error(
              conn,
              400,
              "InvalidRequest",
              "The aws-chunked body ended inside a frame.",
              config.cors_origin,
            )
            return false
          }
        }
        let too_large = chunk.length() > config.max_request_bytes - size
        let exhausted = if file is Some(_) {
          chunk.length() > config.max_staged_bytes - config.runtime.staged_bytes
        } else {
          chunk.length() >
          config.max_buffered_bytes - config.runtime.buffered_bytes
        }
        if too_large || exhausted {
          conn.trace.close_after = true
          send_error(
            conn,
            if too_large {
              413
            } else {
              503
            },
            if too_large {
              "EntityTooLarge"
            } else {
              "SlowDown"
            },
            "Request body exceeds the request or shared resource limit.",
            config.cors_origin,
          )
          return false
        }
        size += chunk.length()
        remaining -= chunk.length()
        md5.update(chunk)
        sha256.update(chunk)
        chunk_sha256.update(chunk)
        if crc32_requested {
          crc32 = crc32_update(crc32, chunk)
        }
        if crc32c_requested {
          crc32c = crc32c_update(crc32c, chunk)
        }
        if crc64nvme_requested {
          crc64nvme = crc64nvme_update(crc64nvme, chunk)
        }
        match file {
          Some(file) => {
            if !check_upload_disk(config, chunk.length().to_int64(), conn) {
              return false
            }
            self.staged_size += chunk.length()
            config.runtime.staged_bytes += chunk.length()
            config.runtime.disk_writes_pending += chunk.length().to_int64()
            defer {
              config.runtime.disk_writes_pending -= chunk.length().to_int64()
            }
            file.write(chunk)
          }
          None => {
            self.buffered_size += chunk.length()
            config.runtime.buffered_bytes += chunk.length()
            buffer.write_bytesview(chunk.clamped_view())
          }
        }
      }
      if signed_chunks {
        if chunk_signing_key.length() > 0 {
          let chunk_digest = @crypto.bytes_to_hex_string(
            chunk_sha256.finalize(),
          )
          let expected = streaming_chunk_signature(
            chunk_signing_key, chunk_amz_date, chunk_scope, previous_chunk_signature,
            chunk_digest,
          )
          if !chunk_signature_equal(expected, chunk_signature) {
            conn.trace.close_after = true
            send_error(
              conn,
              403,
              "SignatureDoesNotMatch",
              "The aws-chunked chunk signature does not match.",
              config.cors_origin,
            )
            return false
          }
          previous_chunk_signature = expected
        } else {
          previous_chunk_signature = chunk_signature
        }
      }
      let ending = body.read_exactly(2) catch {
        _ => {
          conn.trace.close_after = true
          send_error(
            conn,
            400,
            "InvalidRequest",
            "The aws-chunked frame terminator is missing.",
            config.cors_origin,
          )
          return false
        }
      }
      if ending != b"\r\n" {
        conn.trace.close_after = true
        send_error(
          conn,
          400,
          "InvalidRequest",
          "The aws-chunked frame terminator is invalid.",
          config.cors_origin,
        )
        return false
      }
    }
    let expected = range_number(
      header(request.headers, "x-amz-decoded-content-length"),
    ).unwrap_or(-1L)
    if size.to_int64() != expected {
      conn.trace.close_after = true
      send_error(
        conn,
        400,
        "InvalidRequest",
        "The decoded aws-chunked length does not match x-amz-decoded-content-length.",
        config.cors_origin,
      )
      return false
    }
    if body.read_some(max_len=1) is Some(_) {
      conn.trace.close_after = true
      send_error(
        conn,
        400,
        "InvalidRequest",
        "The aws-chunked body has data after its final trailer.",
        config.cors_origin,
      )
      return false
    }
  } else {
    while body.read_some(max_len=if window > 0 { window } else { 16384 })
          is Some(chunk) {
      let too_large = chunk.length() > config.max_request_bytes - size
      let exhausted = if file is Some(_) {
        chunk.length() > config.max_staged_bytes - config.runtime.staged_bytes
      } else {
        chunk.length() >
        config.max_buffered_bytes - config.runtime.buffered_bytes
      }
      if too_large || exhausted {
        conn.trace.close_after = true
        send_error(
          conn,
          if too_large {
            413
          } else {
            503
          },
          if too_large {
            "EntityTooLarge"
          } else {
            "SlowDown"
          },
          "Request body exceeds the request or shared resource limit.",
          config.cors_origin,
        )
        return false
      }
      size += chunk.length()
      md5.update(chunk)
      sha256.update(chunk)
      if crc32_requested {
        crc32 = crc32_update(crc32, chunk)
      }
      if crc32c_requested {
        crc32c = crc32c_update(crc32c, chunk)
      }
      if crc64nvme_requested {
        crc64nvme = crc64nvme_update(crc64nvme, chunk)
      }
      match file {
        Some(file) => {
          if !check_upload_disk(config, chunk.length().to_int64(), conn) {
            return false
          }
          self.staged_size += chunk.length()
          config.runtime.staged_bytes += chunk.length()
          config.runtime.disk_writes_pending += chunk.length().to_int64()
          defer {
            config.runtime.disk_writes_pending -= chunk.length().to_int64()
          }
          file.write(chunk)
        }
        None => {
          self.buffered_size += chunk.length()
          config.runtime.buffered_bytes += chunk.length()
          buffer.write_bytesview(chunk.clamped_view())
        }
      }
    }
  }
  if file is Some(file) {
    file.sync()
  } else {
    self.data = buffer.to_bytes()
  }
  self.md5 = @crypto.bytes_to_hex_string(md5.finalize())
  self.sha256 = @crypto.bytes_to_hex_string(sha256.finalize())
  self.crc32 = if crc32_requested { crc32_encoded(crc32) } else { "" }
  self.crc32c = if crc32c_requested { crc32c_encoded(crc32c) } else { "" }
  self.crc64nvme = if crc64nvme_requested {
    crc64nvme_encoded(crc64nvme)
  } else {
    ""
  }
  true
}
