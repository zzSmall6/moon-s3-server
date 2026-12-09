///|
struct RequestBody {
  path : String?
  mut data : Bytes
  mut buffered_size : Int32
  mut staged_size : Int32
  mut md5 : String
  mut sha256 : String
  mut crc32 : String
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
fn crc32_update(checksum : UInt32, body : Bytes) -> UInt32 {
  let mut checksum = checksum
  for byte in body {
    checksum = checksum ^ byte.to_uint()
    for _ in 0..<8 {
      checksum = if (checksum & 1U) == 1U {
        (checksum >> 1) ^ 0xedb88320U
      } else {
        checksum >> 1
      }
    }
  }
  checksum
}

///|
fn crc32_encoded(checksum : UInt32) -> String {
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
  let checksum_requested = request.headers.contains(
      @http.CaseInsensitiveString("x-amz-checksum-crc32"),
    ) ||
    header(request.headers, "x-amz-sdk-checksum-algorithm") == "CRC32" ||
    declared_trailer_names(request).contains("x-amz-checksum-crc32")
  let mut crc32 = 0xffffffffU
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
      if line.length() > 1024 || line.contains(";") {
        conn.trace.close_after = true
        send_error(
          conn,
          400,
          "InvalidRequest",
          "Signed aws-chunked framing is not supported.",
          config.cors_origin,
        )
        return false
      }
      let chunk_size = match parse_aws_chunk_size(line.trim()) {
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
        if checksum_requested {
          crc32 = crc32_update(crc32, chunk)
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
      if checksum_requested {
        crc32 = crc32_update(crc32, chunk)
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
  self.crc32 = crc32_encoded(crc32)
  true
}
