///|
struct Config {
  root : String
  listen : String
  credentials : Map[String, Credential]?
  bucket_quotas : Map[String, Int64]
  mut inventory_ready : Bool
  mut inventory_valid : Bool
  cors_origin : String
  mutation_lock : @async.Mutex
  multipart_ttl : Int64
  mut multipart_cleanup_at : Int64
  webhook_url : String?
  webhook_secret : String?
  webhook_timeout : Int32
  shutdown_timeout : Int32
  runtime : Runtime
  max_request_bytes : Int32
  max_buffered_bytes : Int32
  max_staged_bytes : Int32
  min_free_disk_bytes : Int64
  max_connections : Int32
  request_timeout : Int32
}

///|
async fn load_config() -> Config {
  let settings = match @env.get_env_var("MOON_S3_CONFIG") {
    None => Map([])
    Some(path) => {
      let file = @fs.open(path, mode=ReadOnly)
      defer file.close()
      let size = file.size()
      if size > 65536L {
        raise Failure("Configuration file exceeds 64 KiB")
      }
      let data = file.read_exactly(size.to_int())
      parse_settings(@utf8.decode(data.clamped_view()))
    }
  }
  fn setting(name : String, fallback : String) -> String {
    @env.get_env_var("MOON_S3_" + name.to_upper()).unwrap_or(
      settings.get(name).unwrap_or(fallback),
    )
  }
  fn optional(name : String) -> String? {
    match @env.get_env_var("MOON_S3_" + name.to_upper()) {
      Some(value) => Some(value)
      None => settings.get(name)
    }
  }
  Config::{
    inventory_ready: false,
    inventory_valid: false,
    root: setting("root", "./data"),
    bucket_quotas: parse_bucket_quotas(
      @json.parse(
        setting("bucket_quotas", "{}"),
        max_nesting_depth=2,
        reject_duplicate_keys=true,
      ),
    ),
    listen: setting("listen", "127.0.0.1:9000"),
    credentials: load_credentials(
      optional("credentials"),
      optional("access_key"),
      optional("secret_key"),
    ),
    cors_origin: setting("cors_origin", "*"),
    mutation_lock: @async.Mutex(),
    multipart_ttl: range_number(setting("multipart_ttl_seconds", "604800")).unwrap_or(
      0L,
    ),
    multipart_cleanup_at: 0L,
    webhook_url: optional("webhook_url"),
    webhook_secret: optional("webhook_secret"),
    webhook_timeout: bounded_setting(
      setting("webhook_timeout_ms", "5000"),
      100,
      60000,
    ),
    shutdown_timeout: bounded_setting(
      setting("shutdown_timeout_ms", "10000"),
      100,
      300000,
    ),
    runtime: Runtime::new(),
    min_free_disk_bytes: match
      range_number(setting("min_free_disk_bytes", "67108864")) {
      Some(value) if value <= 1099511627776L => value
      _ => -1L
    },
    max_request_bytes: bounded_setting(
      setting("max_request_bytes", "67108864"),
      1,
      536870912,
    ),
    max_buffered_bytes: bounded_setting(
      setting("max_buffered_bytes", "134217728"),
      16384,
      536870912,
    ),
    max_connections: bounded_setting(setting("max_connections", "128"), 1, 4096),
    max_staged_bytes: bounded_setting(
      setting("max_staged_bytes", "536870912"),
      1,
      536870912,
    ),
    request_timeout: bounded_setting(
      setting("request_timeout_ms", "30000"),
      100,
      3600000,
    ),
  }
}

///|
fn header(
  headers : Map[@http.CaseInsensitiveString, String],
  name : String,
) -> String {
  match headers.get(@http.CaseInsensitiveString(name)) {
    Some(value) => value
    None => ""
  }
}

///|
fn parsed_trailer_names(request : @http.Request) -> Array[String]? {
  let value = header(request.headers, "x-amz-trailer")
  if value.is_empty() {
    if request.headers.contains(@http.CaseInsensitiveString("x-amz-trailer")) {
      return None
    }
    return Some([])
  }
  let names : Array[String] = []
  for item in value.split(",") {
    let name = item.trim().to_lower().to_owned()
    if name.is_empty() || names.contains(name) {
      return None
    }
    names.push(name)
  }
  Some(names)
}

///|
fn declared_trailer_names(request : @http.Request) -> Array[String] {
  match parsed_trailer_names(request) {
    Some(names) => names
    None => []
  }
}

///|
fn request_checksum_algorithm(request : @http.Request) -> String {
  let trailers = declared_trailer_names(request)
  if request.headers.contains(
      @http.CaseInsensitiveString("x-amz-checksum-crc32"),
    ) ||
    trailers.contains("x-amz-checksum-crc32") {
    "CRC32"
  } else if request.headers.contains(
      @http.CaseInsensitiveString("x-amz-checksum-crc32c"),
    ) ||
    trailers.contains("x-amz-checksum-crc32c") {
    "CRC32C"
  } else if request.headers.contains(
      @http.CaseInsensitiveString("x-amz-checksum-sha256"),
    ) ||
    trailers.contains("x-amz-checksum-sha256") {
    "SHA256"
  } else {
    ""
  }
}

///|
fn method_name(verb : @http.RequestMethod) -> String {
  match verb {
    Get => "GET"
    Head => "HEAD"
    Post => "POST"
    Put => "PUT"
    Delete => "DELETE"
    Options => "OPTIONS"
    Patch => "PATCH"
    _ => "OTHER"
  }
}

///|
fn expects_continue(request : @http.Request) -> Bool {
  header(request.headers, "expect")
  .split(",")
  .any(item => item.trim().to_lower() == "100-continue")
}

///|
fn request_has_body(request : @http.Request) -> Bool {
  !header(request.headers, "transfer-encoding").is_empty() ||
  range_number(header(request.headers, "content-length")).unwrap_or(0L) > 0L
}

///|
async fn send_xml(
  conn : ResponseConnection,
  status : Int32,
  reason : String,
  body : String,
  cors_origin : String,
) -> Unit {
  conn.send_response(status, reason, extra_headers={
    "Content-Type": "application/xml",
    "Access-Control-Allow-Origin": cors_origin,
  })
  conn.write(body)
  conn.end_response()
}

///|
async fn send_error(
  conn : ResponseConnection,
  status : Int32,
  code : String,
  message : String,
  cors_origin : String,
) -> Unit {
  let body = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>" +
    "<Error><Code>" +
    @core.xml_escape(code) +
    "</Code><Message>" +
    @core.xml_escape(message) +
    "</Message><RequestId>moon-s3-server</RequestId></Error>"
  send_xml(conn, status, code, body, cors_origin)
}

///|
fn authorize(
  config : Config,
  request : @http.Request,
  raw_path : String,
  params : Array[@core.QueryParam],
  body : Bytes,
  digest? : String,
) -> Bool {
  let actual_hash = digest.unwrap_or_else(() => {
    @core.sha256_hex(body.clamped_view())
  })
  let (access_key, secret_key) = match config.credentials {
    None => return true
    Some(credentials) => {
      let identifier = if has_query_auth(params) {
        match @core.query_value(params, "X-Amz-Credential") {
          Some(value) => value.split("/").next().unwrap_or("").to_owned()
          None => return false
        }
      } else {
        match
          @core.parse_authorization(header(request.headers, "authorization")) {
          Some(auth) => auth.access_key
          None => return false
        }
      }
      match credentials.get(identifier) {
        Some(credential) => (identifier, credential.secret)
        None => return false
      }
    }
  }
  if has_query_auth(params) {
    return authorize_presigned(
      request,
      raw_path,
      params,
      body,
      access_key,
      secret_key,
      (@env.now() / 1000UL).reinterpret_as_int64(),
      digest=actual_hash,
    )
  }
  if !signature_time_valid(
      header(request.headers, "x-amz-date"),
      (@env.now() / 1000UL).reinterpret_as_int64(),
    ) {
    return false
  }
  let auth_value = header(request.headers, "authorization")
  if auth_value.is_empty() {
    return false
  }
  match @core.parse_authorization(auth_value) {
    None => false
    Some(auth) => {
      let pairs : Array[(String, String)] = []
      for item in auth.signed_headers.split(";") {
        let name = item.to_owned()
        if request.headers.contains(@http.CaseInsensitiveString(name)) {
          pairs.push((name, header(request.headers, name)))
        }
      }
      let payload_hash = match header(request.headers, "x-amz-content-sha256") {
        "" => actual_hash
        value => value
      }
      let streaming_payload = payload_hash ==
        "STREAMING-UNSIGNED-PAYLOAD-TRAILER" ||
        payload_hash == "STREAMING-AWS4-HMAC-SHA256-PAYLOAD" ||
        payload_hash == "STREAMING-AWS4-HMAC-SHA256-PAYLOAD-TRAILER"
      if streaming_payload && !aws_chunked_headers_present(request) {
        return false
      }
      if payload_hash != "UNSIGNED-PAYLOAD" &&
        !streaming_payload &&
        payload_hash != actual_hash {
        return false
      }
      @core.verify_sigv4(
        method_name(request.meth),
        raw_path,
        params,
        pairs,
        payload_hash,
        auth_value,
        access_key,
        secret_key,
      )
    }
  }
}

///|
fn bucket_dir(config : Config, bucket : String) -> String {
  config.root + "/" + bucket
}

///|
fn objects_dir(config : Config, bucket : String) -> String {
  bucket_dir(config, bucket) + "/objects"
}

///|
fn object_file(config : Config, bucket : String, key : String) -> String {
  objects_dir(config, bucket) + "/" + storage_filename(key) + ".object"
}

///|
fn meta_file(config : Config, bucket : String, key : String) -> String {
  objects_dir(config, bucket) + "/" + storage_filename(key) + ".meta"
}

///|
async fn read_text(path : String) -> String {
  let data = @fs.read_file(path) catch { _ => return "" }
  @utf8.decode_lossy(data.binary().clamped_view())
}

///|
fn meta_value(text : String, name : String) -> String {
  let prefix = name + "="
  for line in text.split("\n") {
    if line.has_prefix(prefix) {
      return line[prefix.length():].to_owned()
    }
  }
  ""
}

///|
async fn object_meta(
  config : Config,
  bucket : String,
  key : String,
) -> (String, String) {
  let path = meta_file(config, bucket, key)
  if !(@fs.exists(path) catch { _ => false }) {
    return ("", "application/octet-stream")
  }
  let text = @utf8.decode_lossy(@fs.read_file(path).binary().clamped_view())
  (meta_value(text, "etag"), meta_value(text, "content-type"))
}

///|
fn put_object_checksum(
  request : @http.Request,
  staged : RequestBody?,
  body : Bytes,
) -> ObjectChecksum {
  let algorithm = request_checksum_algorithm(request)
  if algorithm.is_empty() {
    return empty_object_checksum()
  }
  let value = match staged {
    Some(staged) =>
      if algorithm == "SHA256" {
        sha256_base64(staged.sha256).unwrap_or("")
      } else if algorithm == "CRC32" {
        staged.crc32
      } else if algorithm == "CRC32C" {
        staged.crc32c
      } else {
        ""
      }
    None => bytes_object_checksum(algorithm, body)
  }
  if value.is_empty() {
    empty_object_checksum()
  } else {
    { algorithm, value, checksum_type: "FULL_OBJECT", }
  }
}

///|
async fn put_object(
  config : Config,
  request : @http.Request,
  bucket : String,
  key : String,
  body : Bytes,
  acl : String,
  conn : ResponseConnection,
  staged? : RequestBody,
) -> Unit {
  if !@fs.exists(bucket_dir(config, bucket)) {
    send_error(
      conn,
      404,
      "NoSuchBucket",
      "The bucket does not exist.",
      config.cors_origin,
    )
    return
  }
  let etag = match staged {
    Some(staged) => staged.md5
    None => @core.md5_hex(body.clamped_view())
  }
  let content_type = match header(request.headers, "content-type") {
    "" => "application/octet-stream"
    value => value
  }
  let http_metadata = request_object_http_metadata(request)
  let object_checksum = put_object_checksum(request, staged, body)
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
  try {
    let size = match staged {
      Some(staged) => staged.staged_size.to_int64()
      None => body.length().to_int64()
    }
    if !check_object_quota(config, bucket, key, size, conn) {
      return
    }
    prepare_object(config, bucket, key)
    match staged {
      Some(staged) => {
        @fs.rename(
          staged.path.unwrap(),
          object_file(config, bucket, key) + ".pending",
          replace=true,
        )
        sync_directory(config.root)
      }
      None =>
        @fs.write_file(
          object_file(config, bucket, key) + ".pending",
          body,
          sync=Full,
        )
    }
    conn.set_version(
      commit_object(
        config,
        bucket,
        key,
        etag,
        content_type,
        user_metadata=request_user_metadata(request).unwrap(),
        tags=request_tags(request).unwrap(),
        acl~,
        http_metadata~,
        object_checksum~,
        parts=[],
      ),
    )
  } catch {
    error => {
      storage_error(config, conn, error)
      return
    }
  }
  let headers : Map[@http.CaseInsensitiveString, String] = {
    "ETag": "\"" + etag + "\"",
    "Access-Control-Allow-Origin": config.cors_origin,
  }
  if !object_checksum.value.is_empty() {
    let name = "x-amz-checksum-" + object_checksum.algorithm.to_lower()
    headers[@http.CaseInsensitiveString(name)] = object_checksum.value
    headers[@http.CaseInsensitiveString("Access-Control-Expose-Headers")] = "ETag, " +
      name
  }
  conn.send_response(200, "OK", extra_headers=headers)
  conn.end_response()
}

///|
async fn check_read_precondition(
  config : Config,
  request : @http.Request,
  etag : String,
  modified : Int64,
  conn : ResponseConnection,
) -> Bool {
  let status = read_precondition(
    header(request.headers, "if-match"),
    header(request.headers, "if-none-match"),
    etag,
    if_modified_since=header(request.headers, "if-modified-since"),
    if_unmodified_since=header(request.headers, "if-unmodified-since"),
    modified~,
  )
  if status == 200 {
    return true
  }
  let headers : Map[@http.CaseInsensitiveString, String] = {
    "ETag": "\"" + etag + "\"",
    "Last-Modified": http_time(modified),
    "Access-Control-Expose-Headers": "ETag, Last-Modified, Content-Range, Accept-Ranges",
    "Access-Control-Allow-Origin": config.cors_origin,
  }
  let error_body = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><Error><Code>PreconditionFailed</Code><Message>At least one precondition failed.</Message><RequestId>moon-s3-server</RequestId></Error>"
  if status == 412 {
    headers["Content-Type"] = "application/xml"
    headers["Content-Length"] = @utf8.encode(error_body).length().to_string()
  }
  conn.send_response(
    status,
    if status == 304 {
      "Not Modified"
    } else {
      "Precondition Failed"
    },
    extra_headers=headers,
  )
  if status == 412 && !(request.meth is Head) {
    conn.write(error_body)
  }
  conn.end_response()
  false
}

///|
async fn get_object(
  config : Config,
  request : @http.Request,
  bucket : String,
  key : String,
  conn : ResponseConnection,
) -> Unit {
  let snapshot = open_versioned_read(config, request, bucket, key, conn) catch {
    error => {
      storage_error(config, conn, error)
      return
    }
  }
  let snapshot = match snapshot {
    Some(snapshot) => snapshot
    None => return
  }
  let (_, query_text) = @core.split_raw_path(request.path)
  let (response_content_type, response_metadata) = match
    response_header_overrides(@core.query_pairs(query_text)) {
    Some(overrides) => overrides
    None => {
      snapshot.file.close()
      send_error(
        conn,
        400,
        "InvalidArgument",
        "Response header overrides contain invalid or excessive values.",
        config.cors_origin,
      )
      return
    }
  }
  let file = snapshot.file
  let etag = snapshot.etag
  let content_type = if response_content_type.is_empty() {
    snapshot.content_type
  } else {
    response_content_type
  }
  if snapshot.tag_count > 0 {
    conn.operation_headers[@http.CaseInsensitiveString("x-amz-tagging-count")] = snapshot.tag_count.to_string()
  }
  for name, value in user_metadata_values(snapshot.user_metadata) {
    conn.operation_headers[@http.CaseInsensitiveString("x-amz-meta-" + name)] = value
  }
  defer file.close()
  let modified = snapshot.modified
  if !check_read_precondition(config, request, etag, modified, conn) {
    return
  }
  apply_object_http_metadata_headers(conn, snapshot.http_metadata)
  apply_object_http_metadata_headers(conn, response_metadata)
  let size = file.size()
  let if_range = header(request.headers, "if-range")
  let selected_range = if request.meth is Get &&
    if_range_matches(if_range, etag, modified) {
    download_range(header(request.headers, "range"), size)
  } else {
    Full
  }
  match selected_range {
    Full => ()
    Unsatisfiable => {
      let error_body = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><Error><Code>InvalidRange</Code><Message>The requested range is not satisfiable.</Message><RequestId>moon-s3-server</RequestId></Error>"
      conn.send_response(416, "Requested Range Not Satisfiable", extra_headers={
        "Content-Range": "bytes */" + size.to_string(),
        "Content-Type": "application/xml",
        "Content-Length": @utf8.encode(error_body).length().to_string(),
        "Access-Control-Allow-Origin": config.cors_origin,
      })
      conn.write(error_body)
      conn.end_response()
      return
    }
    Partial(start, end) => {
      conn.send_response(206, "Partial Content", extra_headers={
        "Last-Modified": http_time(modified),
        "Access-Control-Expose-Headers": "ETag, Last-Modified, Content-Range, Accept-Ranges",
        "Content-Type": content_type,
        "ETag": "\"" + etag + "\"",
        "Content-Length": (end - start + 1L).to_string(),
        "Content-Range": "bytes " +
        start.to_string() +
        "-" +
        end.to_string() +
        "/" +
        size.to_string(),
        "Accept-Ranges": "bytes",
        "Access-Control-Allow-Origin": config.cors_origin,
      })
      let mut position = start
      while position <= end {
        let remaining = end - position + 1L
        let length = if remaining > 65536L { 65536 } else { remaining.to_int() }
        conn.write(file.read_exactly_at(length, position~))
        position += length.to_int64()
      }
      conn.end_response()
      return
    }
  }
  if header(request.headers, "x-amz-checksum-mode") == "ENABLED" {
    if !snapshot.object_checksum.value.is_empty() {
      conn.operation_headers[@http.CaseInsensitiveString(
        "x-amz-checksum-" + snapshot.object_checksum.algorithm.to_lower(),
      )] = snapshot.object_checksum.value
      conn.operation_headers[@http.CaseInsensitiveString("x-amz-checksum-type")] = snapshot.object_checksum.checksum_type
    } else if !snapshot.sha256.is_empty() {
      match sha256_base64(snapshot.sha256) {
        Some(checksum) => {
          conn.operation_headers[@http.CaseInsensitiveString(
            "x-amz-checksum-sha256",
          )] = checksum
          conn.operation_headers[@http.CaseInsensitiveString(
            "x-amz-checksum-type",
          )] = "FULL_OBJECT"
        }
        None => ()
      }
    }
  }
  conn.send_response(200, "OK", extra_headers={
    "Last-Modified": http_time(modified),
    "Access-Control-Expose-Headers": "ETag, Last-Modified, Content-Range, Accept-Ranges",
    "Content-Type": content_type,
    "ETag": "\"" + etag + "\"",
    "Content-Length": size.to_string(),
    "Accept-Ranges": "bytes",
    "Access-Control-Allow-Origin": config.cors_origin,
  })
  if request.meth is Get {
    conn.write_reader(file)
  }
  conn.end_response()
}

///|
async fn head_object(
  config : Config,
  request : @http.Request,
  bucket : String,
  key : String,
  conn : ResponseConnection,
) -> Unit {
  get_object(config, request, bucket, key, conn)
}

///|
async fn delete_object(
  config : Config,
  request : @http.Request,
  bucket : String,
  key : String,
  conn : ResponseConnection,
) -> Unit {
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
  let handled = delete_version(config, request, bucket, key, conn) catch {
    error => {
      storage_error(config, conn, error)
      return
    }
  }
  if handled {
    return
  }
  remove_unversioned_object(config, bucket, key) catch {
    error => {
      storage_error(config, conn, error)
      return
    }
  }
  conn.send_response(204, "No Content", extra_headers={
    "Access-Control-Allow-Origin": config.cors_origin,
  })
  conn.end_response()
}

///|
async fn remove_unversioned_object(
  config : Config,
  bucket : String,
  key : String,
) -> Unit {
  if @fs.exists(objects_dir(config, bucket)) {
    prepare_object(config, bucket, key)
    let path = object_file(config, bucket, key)
    let event = if config.webhook_url is Some(_) && @fs.exists(path) {
      let (etag, _) = object_meta(config, bucket, key)
      object_event(
        config,
        bucket,
        key,
        "ObjectRemoved:Delete",
        None,
        etag,
        @fs.file_size(path),
      )
    } else {
      None
    }
    publish_transaction(config, bucket, key, "delete\n", event?)
  }
}

///|
async fn create_bucket(
  config : Config,
  bucket : String,
  acl : String,
  conn : ResponseConnection,
) -> Unit {
  if !@core.valid_bucket_name(bucket) {
    send_error(
      conn,
      400,
      "InvalidBucketName",
      "The bucket name is not valid.",
      config.cors_origin,
    )
    return
  }
  let path = bucket_dir(config, bucket)
  if @fs.exists(path) {
    send_error(
      conn,
      409,
      "BucketAlreadyExists",
      "The bucket already exists.",
      config.cors_origin,
    )
    return
  }
  @fs.mkdir(path, recursive=true, allow_exist=true)
  @fs.mkdir(objects_dir(config, bucket), recursive=true, allow_exist=true)
  @fs.write_file(path + "/.created", (@env.now() / 1000UL).to_string())
  if acl != "" {
    let parsed = match parse_acl_value(acl) {
      Some(parsed) => parsed
      None => {
        send_error(
          conn,
          400,
          "InvalidArgument",
          "Invalid bucket ACL.",
          config.cors_origin,
        )
        return
      }
    }
    save_bucket_acl(config, bucket, parsed) catch {
      error => {
        storage_error(config, conn, error)
        return
      }
    }
  }
  conn.send_response(200, "OK", extra_headers={
    "Access-Control-Allow-Origin": config.cors_origin,
  })
  conn.end_response()
}

///|
async fn delete_bucket(
  config : Config,
  bucket : String,
  conn : ResponseConnection,
) -> Unit {
  let dir = bucket_dir(config, bucket)
  recover_bucket(config, bucket) catch {
    error => {
      storage_error(config, conn, error)
      return
    }
  }
  if !@fs.exists(dir) {
    send_error(
      conn,
      404,
      "NoSuchBucket",
      "The bucket does not exist.",
      config.cors_origin,
    )
    return
  }
  let objects = @fs.readdir(
    objects_dir(config, bucket),
    include_hidden=false,
    sort=true,
  )
  if !objects.is_empty() {
    send_error(
      conn,
      409,
      "BucketNotEmpty",
      "The bucket is not empty.",
      config.cors_origin,
    )
    return
  }
  let uploads = bucket_dir(config, bucket) + "/.uploads"
  let history = bucket_dir(config, bucket) + "/.versions"
  if @fs.exists(history) {
    for encoded in @fs.readdir(history, include_hidden=false) {
      if !@fs.readdir(history + "/" + encoded, include_hidden=false).is_empty() {
        send_error(
          conn,
          409,
          "BucketNotEmpty",
          "The bucket contains object versions or delete markers.",
          config.cors_origin,
        )
        return
      }
    }
  }
  if @fs.exists(uploads) &&
    !@fs.readdir(uploads, include_hidden=false).is_empty() {
    send_error(
      conn,
      409,
      "BucketNotEmpty",
      "The bucket has incomplete multipart uploads.",
      config.cors_origin,
    )
    return
  }
  let inventory_valid = config.inventory_valid
  config.inventory_valid = false
  @fs.rmdir(dir, recursive=true, allow_missing=true)
  ignore(
    inventory_sql(
      "DELETE FROM objects WHERE bucket='" +
      bucket +
      "'; DELETE FROM uploads WHERE bucket='" +
      bucket +
      "'; DELETE FROM totals WHERE bucket='" +
      bucket +
      "';",
    ),
  )
  config.inventory_valid = inventory_valid
  conn.send_response(204, "No Content", extra_headers={
    "Access-Control-Allow-Origin": config.cors_origin,
  })
  conn.end_response()
}

///|
fn parse_list_number(value : String?, fallback : Int32) -> Int32? {
  match value {
    None => Some(fallback)
    Some(text) => {
      if text.is_empty() {
        return None
      }
      let mut result = 0
      for digit in text.to_array() {
        if digit < '0' || digit > '9' {
          return None
        }
        let value = digit.to_int() - '0'.to_int()
        if result > (2147483647 - value) / 10 {
          return None
        }
        result = result * 10 + value
      }
      Some(result)
    }
  }
}

///|
async fn list_objects(
  config : Config,
  bucket : String,
  params : Array[@core.QueryParam],
  conn : ResponseConnection,
) -> Unit {
  let dir = objects_dir(config, bucket)
  if !@fs.exists(dir) {
    send_error(
      conn,
      404,
      "NoSuchBucket",
      "The bucket does not exist.",
      config.cors_origin,
    )
    return
  }
  let prefix = match @core.query_value(params, "prefix") {
    Some(value) => value
    None => ""
  }
  let max_keys = match
    parse_list_number(@core.query_value(params, "max-keys"), 1000) {
    Some(value) => if value > 1000 { 1000 } else { value }
    None => {
      send_error(
        conn,
        400,
        "InvalidArgument",
        "max-keys must be a non-negative integer.",
        config.cors_origin,
      )
      return
    }
  }
  let delimiter = @core.query_value(params, "delimiter").unwrap_or("")
  let v2 = @core.query_value(params, "list-type") == Some("2")
  let owner = match @core.query_value(params, "fetch-owner") {
    None => !v2
    Some("false") => false
    Some("true") => true
    _ => {
      send_error(
        conn,
        400,
        "InvalidArgument",
        "fetch-owner must be true or false.",
        config.cors_origin,
      )
      return
    }
  }
  if @core.query_value(params, "list-type") is Some(value) && value != "2" {
    send_error(
      conn,
      400,
      "InvalidArgument",
      "list-type must be 2.",
      config.cors_origin,
    )
    return
  }
  if (v2 && @core.query_value(params, "marker") is Some(_)) ||
    (
      !v2 &&
      ["start-after", "continuation-token", "fetch-owner"].any(name => {
        @core.query_value(params, name) is Some(_)
      })
    ) {
    send_error(
      conn,
      400,
      "InvalidArgument",
      "Listing parameters do not match the selected API version.",
      config.cors_origin,
    )
    return
  }
  let start_after = @core.query_value(
    params,
    if v2 {
      "start-after"
    } else {
      "marker"
    },
  ).unwrap_or("")
  let url_encoded = match @core.query_value(params, "encoding-type") {
    None => false
    Some("url") => true
    Some(_) => {
      send_error(
        conn,
        400,
        "InvalidArgument",
        "encoding-type must be url.",
        config.cors_origin,
      )
      return
    }
  }
  let token = @core.query_value(params, "continuation-token")
  let cursor = match token {
    Some(token) => listing_cursor(token)
    None => None
  }
  let offset = match
    (if cursor is Some(_) { Some(0) } else { parse_list_number(token, 0) }) {
    Some(value) => value
    None => {
      send_error(
        conn,
        400,
        "InvalidArgument",
        "The continuation token is invalid.",
        config.cors_origin,
      )
      return
    }
  }
  let entries = inventory_entries(
    config, bucket, prefix, delimiter, start_after, cursor, offset, max_keys,
  )
  let start = 0
  let end = if max_keys >= entries.length() {
    entries.length()
  } else {
    max_keys
  }
  let mut body = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>" +
    "<ListBucketResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">" +
    "<Name>" +
    @core.xml_escape(bucket) +
    "</Name><Prefix>" +
    list_xml_value(prefix, url_encoded) +
    "</Prefix>" +
    (if v2 {
      "<KeyCount>" + (end - start).to_string() + "</KeyCount>"
    } else {
      "<Marker>" + list_xml_value(start_after, url_encoded) + "</Marker>"
    }) +
    "<MaxKeys>" +
    max_keys.to_string() +
    "</MaxKeys>"
  if !delimiter.is_empty() {
    body += "<Delimiter>" +
      list_xml_value(delimiter, url_encoded) +
      "</Delimiter>"
  }
  if @core.query_value(params, "start-after") is Some(_) {
    body += "<StartAfter>" +
      list_xml_value(start_after, url_encoded) +
      "</StartAfter>"
  }
  if url_encoded {
    body += "<EncodingType>url</EncodingType>"
  }
  if @core.query_value(params, "continuation-token") is Some(token) {
    body += "<ContinuationToken>" +
      @core.xml_escape(token) +
      "</ContinuationToken>"
  }
  let truncated = max_keys > 0 && end < entries.length()
  let truncated_text = if truncated { "true" } else { "false" }
  body += "<IsTruncated>" + truncated_text + "</IsTruncated>"
  if truncated {
    body += if v2 {
      "<NextContinuationToken>" +
      (if entries[end - 1].1 { "p-" } else { "o-" }) +
      inventory_key(entries[end - 1].0) +
      "</NextContinuationToken>"
    } else {
      "<NextMarker>" +
      list_xml_value(entries[end - 1].0, url_encoded) +
      "</NextMarker>"
    }
  }
  for i in start..<end {
    let (key, common_prefix) = entries[i]
    if common_prefix {
      body += "<CommonPrefixes><Prefix>" +
        list_xml_value(key, url_encoded) +
        "</Prefix></CommonPrefixes>"
      continue
    }
    let path = object_file(config, bucket, key)
    let (etag, _) = object_meta(config, bucket, key)
    body += "<Contents><Key>" +
      list_xml_value(key, url_encoded) +
      "</Key>" +
      "<LastModified>" +
      iso_time(current_modified(config, bucket, key)) +
      "</LastModified>" +
      "<ETag>\"" +
      etag +
      "\"</ETag><Size>" +
      @fs.file_size(path).to_string() +
      "</Size><StorageClass>STANDARD</StorageClass>" +
      (if owner {
        "<Owner><ID>moonbit</ID><DisplayName>moonbit</DisplayName></Owner>"
      } else {
        ""
      }) +
      "</Contents>"
  }
  body += "</ListBucketResult>"
  send_xml(conn, 200, "OK", body, config.cors_origin)
}

///|
async fn list_buckets(config : Config, conn : ResponseConnection) -> Unit {
  let mut body = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>" +
    "<ListAllMyBucketsResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><Owner><ID>moonbit</ID><DisplayName>moonbit</DisplayName></Owner><Buckets>"
  for name in @fs.readdir(config.root, include_hidden=false, sort=true) {
    if @core.valid_bucket_name(name) {
      body += "<Bucket><Name>" +
        @core.xml_escape(name) +
        "</Name><CreationDate>" +
        iso_time(bucket_created(config, name)) +
        "</CreationDate></Bucket>"
    }
  }
  body += "</Buckets></ListAllMyBucketsResult>"
  send_xml(conn, 200, "OK", body, config.cors_origin)
}

///|
async fn handle_request(
  config : Config,
  request : @http.Request,
  body : &@io.Reader,
  raw_conn : @http.ServerConnection,
  trace : RequestTrace,
) -> Unit {
  let initial : ResponseConnection = {
    raw: raw_conn,
    cors_headers: Map([]),
    operation_headers: Map([]),
    head: request.meth is Head,
    trace,
  }
  if !valid_target(request.path) || !valid_request_headers(request) {
    trace.close_after = true
    send_error(
      initial,
      400,
      "InvalidRequest",
      "Invalid UTF-8 target, header value, framing or metadata size.",
      config.cors_origin,
    )
    return
  }
  let cors = request_cors(config, request) catch {
    error => {
      let conn : ResponseConnection = {
        raw: raw_conn,
        cors_headers: Map([]),
        operation_headers: Map([]),
        head: request.meth is Head,
        trace,
      }
      storage_error(config, conn, error)
      return
    }
  }
  let conn : ResponseConnection = {
    raw: raw_conn,
    cors_headers: cors.headers,
    operation_headers: Map([]),
    head: request.meth is Head,
    trace,
  }
  let (raw_path, query_text) = @core.split_raw_path(request.path)
  if raw_path == "/healthz" && (request.meth is Get || request.meth is Head) {
    trace.close_after = true
    conn.send_response(200, "OK", extra_headers={ "Content-Type": "text/plain" })
    conn.write("ok\n")
    conn.end_response()
    return
  }
  let params = @core.query_pairs(query_text)
  if method_name(request.meth) == "OPTIONS" {
    if cors.status == 204 {
      conn.send_response(204, "No Content")
      conn.end_response()
    } else {
      send_error(
        conn,
        cors.status,
        cors.code,
        "CORS preflight is not allowed for this request.",
        config.cors_origin,
      )
    }
    return
  }
  if request_body_length(request) > config.max_request_bytes.to_int64() {
    trace.close_after = true
    send_error(
      conn,
      413,
      "EntityTooLarge",
      "Request body exceeds the configured limit.",
      config.cors_origin,
    )
    return
  }
  if expects_continue(request) && request_has_body(request) {
    conn.raw.send_response(100, "Continue")
    conn.raw.end_response()
  }
  let payload = RequestBody::new(config, request, params, trace.id)
  defer {
    config.runtime.buffered_bytes -= payload.buffered_size
    config.runtime.staged_bytes -= payload.staged_size
    if payload.path is Some(path) {
      @fs.remove(path, allow_missing=true)
    }
  }
  let accepted = payload.receive(config, request, body, conn) catch {
    error => {
      trace.close_after = true
      storage_error(config, conn, error)
      return
    }
  }
  if !accepted {
    return
  }
  let request_body = payload.data
  let authenticated = authorize(
    config,
    request,
    raw_path,
    params,
    request_body,
    digest=payload.sha256,
  )
  let public_object = !authenticated &&
    public_read_candidate(config, request, raw_path, params)
  let public_bucket = !authenticated &&
    public_bucket_candidate(config, request, raw_path, params)
  if !authenticated && !public_object && !public_bucket {
    send_error(
      conn,
      403,
      "AccessDenied",
      "Signature verification failed.",
      config.cors_origin,
    )
    return
  }
  if !public_object &&
    !public_bucket &&
    !request_permission(config, request, raw_path, params) {
    send_error(
      conn,
      403,
      "AccessDenied",
      "The access key is not permitted to perform this operation.",
      config.cors_origin,
    )
    return
  }
  let metadata = request_user_metadata(request)
  let tagging = request_tags(request)
  let has_tag_headers = request.headers.contains(
      @http.CaseInsensitiveString("x-amz-tagging"),
    ) ||
    request.headers.contains(
      @http.CaseInsensitiveString("x-amz-tagging-directive"),
    )
  let copy = request.headers.contains(
    @http.CaseInsensitiveString("x-amz-copy-source"),
  )
  if has_tag_headers && !copy_source_authorized(config, request) {
    send_error(
      conn,
      403,
      "AccessDenied",
      "Tagging headers must be signed.",
      config.cors_origin,
    )
    return
  }
  if tagging is None ||
    (
      has_tag_headers &&
      (
        !user_metadata_operation(request, raw_path, params) ||
        @core.query_value(params, "tagging") is Some(_) ||
        (
          !copy &&
          !header(request.headers, "x-amz-tagging-directive").is_empty()
        )
      )
    ) {
    send_error(
      conn,
      400,
      "InvalidTag",
      "Invalid tags or tagging header operation.",
      config.cors_origin,
    )
    return
  }
  if metadata is Some(value) &&
    !value.is_empty() &&
    !user_metadata_operation(request, raw_path, params) {
    send_error(
      conn,
      400,
      "InvalidRequest",
      "User metadata is only supported on object upload, copy and multipart initiation.",
      config.cors_origin,
    )
    return
  }
  if metadata is None {
    send_error(
      conn,
      400,
      "InvalidArgument",
      "User metadata requires lowercase token names and printable ASCII values, totaling at most 2048 bytes.",
      config.cors_origin,
    )
    return
  }
  let (acl_header_present, requested_acl) = request_acl(request)
  if !acl_headers_authorized(config, request) {
    send_error(
      conn,
      403,
      "AccessDenied",
      "ACL headers must be signed.",
      config.cors_origin,
    )
    return
  }
  if acl_header_present && !acl_operation(request, raw_path, params) {
    send_error(
      conn,
      400,
      "InvalidRequest",
      "A canned ACL is not valid for this operation.",
      config.cors_origin,
    )
    return
  }
  let request_acl_value = match requested_acl {
    Some(acl) => acl_value(acl)
    None => {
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
  if unsupported_query(params) || unsupported_headers(request) {
    send_error(
      conn,
      501,
      "NotImplemented",
      "The requested S3 subresource or option is not supported.",
      config.cors_origin,
    )
    return
  }
  if !valid_operation_query(request, params) {
    send_error(
      conn,
      400,
      "InvalidRequest",
      "Query parameters do not match the requested operation.",
      config.cors_origin,
    )
    return
  }
  if request.headers.contains(@http.CaseInsensitiveString("content-md5")) {
    let digest = @base64.decode(header(request.headers, "content-md5")) catch {
      _ => {
        send_error(
          conn,
          400,
          "InvalidDigest",
          "Content-MD5 must be a Base64 MD5 digest.",
          config.cors_origin,
        )
        return
      }
    }
    if digest.length() != 16 {
      send_error(
        conn,
        400,
        "InvalidDigest",
        "Content-MD5 must contain 16 bytes.",
        config.cors_origin,
      )
      return
    }
    if @crypto.bytes_to_hex_string(digest) != payload.md5 {
      send_error(
        conn,
        400,
        "BadDigest",
        "Content-MD5 does not match the request body.",
        config.cors_origin,
      )
      return
    }
  }
  let trailers : Map[@http.CaseInsensitiveString, String] = Map([])
  for name, value in conn.raw.trailer() {
    trailers[name] = value
  }
  for name, value in payload.trailers {
    trailers[name] = value
  }
  let declared_trailers = match parsed_trailer_names(request) {
    Some(names) => names
    None => {
      send_error(
        conn,
        400,
        "InvalidRequest",
        "x-amz-trailer must be a comma-separated list of unique checksum names.",
        config.cors_origin,
      )
      return
    }
  }
  for name in declared_trailers {
    if trailers.get(@http.CaseInsensitiveString(name)) is None {
      send_error(
        conn,
        400,
        "InvalidRequest",
        "A declared checksum trailer is missing.",
        config.cors_origin,
      )
      return
    }
  }
  for name, _ in trailers {
    let name = name.to_string().to_lower()
    if name.has_prefix("x-amz-checksum-") && !declared_trailers.contains(name) {
      send_error(
        conn,
        400,
        "InvalidRequest",
        "An undeclared checksum trailer was received.",
        config.cors_origin,
      )
      return
    }
  }
  let crc32_header_present = request.headers.contains(
    @http.CaseInsensitiveString("x-amz-checksum-crc32"),
  )
  let crc32_header = header(request.headers, "x-amz-checksum-crc32")
  let crc32_trailer = trailers.get(
    @http.CaseInsensitiveString("x-amz-checksum-crc32"),
  )
  let sdk_algorithm = header(request.headers, "x-amz-sdk-checksum-algorithm")
  let multipart_completion = request.meth is Post &&
    @core.query_value(params, "uploadId") is Some(_) &&
    @core.query_value(params, "partNumber") is None
  if !multipart_completion &&
    crc32_header_present &&
    crc32_header != payload.crc32 {
    send_error(
      conn,
      400,
      "BadDigest",
      "CRC32 does not match the request body.",
      config.cors_origin,
    )
    return
  }
  if !multipart_completion {
    match crc32_trailer {
      Some(value) =>
        if value != payload.crc32 {
          send_error(
            conn,
            400,
            "BadDigest",
            "CRC32 trailer does not match the request body.",
            config.cors_origin,
          )
          return
        }
      None => ()
    }
  }
  if sdk_algorithm == "CRC32" && !crc32_header_present && crc32_trailer is None {
    send_error(
      conn,
      400,
      "BadDigest",
      "CRC32 does not match the request body.",
      config.cors_origin,
    )
    return
  }
  let crc32c_header_present = request.headers.contains(
    @http.CaseInsensitiveString("x-amz-checksum-crc32c"),
  )
  let crc32c_header = header(request.headers, "x-amz-checksum-crc32c")
  let crc32c_trailer = trailers.get(
    @http.CaseInsensitiveString("x-amz-checksum-crc32c"),
  )
  if !multipart_completion &&
    crc32c_header_present &&
    crc32c_header != payload.crc32c {
    send_error(
      conn,
      400,
      "BadDigest",
      "CRC32C does not match the request body.",
      config.cors_origin,
    )
    return
  }
  if !multipart_completion {
    match crc32c_trailer {
      Some(value) =>
        if value != payload.crc32c {
          send_error(
            conn,
            400,
            "BadDigest",
            "CRC32C trailer does not match the request body.",
            config.cors_origin,
          )
          return
        }
      None => ()
    }
  }
  if sdk_algorithm == "CRC32C" &&
    !crc32c_header_present &&
    crc32c_trailer is None {
    send_error(
      conn,
      400,
      "BadDigest",
      "CRC32C does not match the request body.",
      config.cors_origin,
    )
    return
  }
  let sha256_header_present = request.headers.contains(
    @http.CaseInsensitiveString("x-amz-checksum-sha256"),
  )
  let sha256_header = header(request.headers, "x-amz-checksum-sha256")
  let sha256_trailer = trailers.get(
    @http.CaseInsensitiveString("x-amz-checksum-sha256"),
  )
  let expected_sha256 = sha256_base64(payload.sha256).unwrap_or("")
  if expected_sha256.is_empty() ||
    (sha256_header_present && sha256_header != expected_sha256) {
    send_error(
      conn,
      400,
      "BadDigest",
      "SHA-256 checksum does not match the request body.",
      config.cors_origin,
    )
    return
  }
  match sha256_trailer {
    Some(value) =>
      if value != expected_sha256 {
        send_error(
          conn,
          400,
          "BadDigest",
          "SHA-256 trailer does not match the request body.",
          config.cors_origin,
        )
        return
      }
    None => ()
  }
  if sdk_algorithm == "SHA256" &&
    !sha256_header_present &&
    sha256_trailer is None {
    send_error(
      conn,
      400,
      "BadDigest",
      "SHA-256 checksum does not match the request body.",
      config.cors_origin,
    )
    return
  }
  if raw_path == "/metrics" {
    if !(request.meth is Get || request.meth is Head) || !params.is_empty() {
      send_error(
        conn,
        405,
        "MethodNotAllowed",
        "Metrics requires GET or HEAD without query parameters.",
        config.cors_origin,
      )
      return
    }
    config.mutation_lock.acquire()
    defer config.mutation_lock.release()
    let text = (metrics(config.runtime) +
    disk_metrics(config) +
    quota_metrics(config)) catch {
      error => {
        storage_error(config, conn, error)
        return
      }
    }
    conn.send_response(200, "OK", extra_headers={
      "Content-Type": "text/plain; version=0.0.4; charset=utf-8",
    })
    conn.write(text)
    conn.end_response()
    return
  }
  let (bucket, key) = @core.split_bucket_key(raw_path)
  let multipart = is_multipart_request(params)
  let locked = multipart ||
    @core.query_value(params, "tagging") is Some(_) ||
    @core.query_value(params, "acl") is Some(_) ||
    @core.query_value(params, "attributes") is Some(_) ||
    !(request.meth is Get && key is Some(_))
  if locked {
    config.mutation_lock.acquire()
  }
  defer (if locked { config.mutation_lock.release() })
  if bucket is None &&
    params.any(param => {
      [
        "cors", "versioning", "versions", "versionId", "policy", "policyStatus",
        "location", "delete", "tagging", "acl", "attributes",
      ].contains(param.name)
    }) {
    send_error(
      conn,
      400,
      "InvalidRequest",
      "The selected subresource requires a bucket.",
      config.cors_origin,
    )
    return
  }
  match bucket {
    None =>
      if request.meth is Get {
        list_buckets(config, conn)
      } else {
        send_error(
          conn,
          405,
          "MethodNotAllowed",
          "Method not allowed.",
          config.cors_origin,
        )
      }
    Some(name) => {
      if !@core.valid_bucket_name(name) {
        send_error(
          conn,
          400,
          "InvalidBucketName",
          "The bucket name is not valid.",
          config.cors_origin,
        )
        return
      }
      if name == "healthz" || name == "metrics" {
        send_error(
          conn,
          400,
          "InvalidBucketName",
          "This bucket name is reserved for server operations.",
          config.cors_origin,
        )
        return
      }
      if public_bucket {
        let allowed = load_bucket_acl(config, name) catch {
          error => {
            storage_error(config, conn, error)
            return
          }
        }
        if !acl_value_public_read(acl_value(allowed)) {
          send_error(
            conn,
            403,
            "AccessDenied",
            "Anonymous bucket listing is not permitted.",
            config.cors_origin,
          )
          return
        }
      }
      if key is Some(object_key) && !valid_object_key(object_key) {
        send_error(
          conn,
          400,
          "KeyTooLongError",
          "Object keys must contain 1-1024 UTF-8 bytes.",
          config.cors_origin,
        )
        return
      }
      if @core.query_value(params, "acl") is Some(_) {
        if key is Some(_) {
          handle_object_acl(
            config, request, name, key, params, request_body, conn,
          ) catch {
            error => storage_error(config, conn, error)
          }
        } else {
          handle_bucket_acl(
            config, request, name, key, params, request_body, conn,
          ) catch {
            error => storage_error(config, conn, error)
          }
        }
        return
      }
      if @core.query_value(params, "attributes") is Some(_) {
        if key is None {
          send_error(
            conn,
            400,
            "InvalidRequest",
            "Object attributes require an object key.",
            config.cors_origin,
          )
        } else {
          handle_object_attributes(
            config, request, name, key, params, request_body, conn,
          ) catch {
            error => storage_error(config, conn, error)
          }
        }
        return
      }
      if @core.query_value(params, "tagging") is Some(_) {
        if key is None {
          handle_bucket_tags(
            config, request, name, key, params, request_body, conn,
          ) catch {
            error => storage_error(config, conn, error)
          }
          return
        }
        if params.any(param => {
            !["tagging", "versionId", "x-id"].contains(param.name) &&
            !param.name.has_prefix("X-Amz-")
          }) ||
          params.filter(param => param.name == "tagging").length() != 1 ||
          params.filter(param => param.name == "versionId").length() > 1 ||
          (
            @core.query_value(params, "versionId") is Some(id) &&
            !valid_version_id(id)
          ) {
          send_error(
            conn,
            400,
            "InvalidRequest",
            "Conflicting tagging parameters.",
            config.cors_origin,
          )
          return
        }
        handle_object_tags(
          config, request, name, key, params, request_body, conn,
        ) catch {
          error => storage_error(config, conn, error)
        }
        return
      }
      if (request.meth is Put || request.meth is Post || request.meth is Delete) &&
        key is Some(object_key) {
        let conditional = !header(request.headers, "if-match").is_empty() ||
          !header(request.headers, "if-none-match").is_empty()
        if !header(request.headers, "if-modified-since").is_empty() ||
          !header(request.headers, "if-unmodified-since").is_empty() ||
          (
            conditional &&
            multipart &&
            !(request.meth is Post &&
            @core.query_value(params, "uploadId") is Some(_) &&
            @core.query_value(params, "partNumber") is None)
          ) {
          send_error(
            conn,
            501,
            "NotImplemented",
            "These conditions are not supported for this write operation.",
            config.cors_origin,
          )
          return
        }
        if !check_write_precondition(config, request, name, object_key, conn) {
          return
        }
      }
      let selectors = params.filter(param => {
        [
          "cors", "versioning", "versions", "versionId", "policy", "policyStatus",
          "location", "delete", "acl",
        ].contains(param.name)
      })
      if selectors.length() > 1 ||
        selectors.any(param => param.name != "versionId" && param.value != "") {
        send_error(
          conn,
          400,
          "InvalidRequest",
          "Conflicting or duplicate subresource parameters.",
          config.cors_origin,
        )
        return
      }
      if @core.query_value(params, "versionId") is Some(id) {
        if key is None ||
          !valid_version_id(id) ||
          multipart ||
          !(request.meth is Get ||
          request.meth is Head ||
          request.meth is Delete) {
          send_error(
            conn,
            400,
            "InvalidArgument",
            "Invalid version identifier or operation.",
            config.cors_origin,
          )
          return
        }
      }
      if @core.query_value(params, "delete") is Some(_) {
        if key is Some(_) || multipart || !(request.meth is Post) {
          send_error(
            conn,
            400,
            "InvalidRequest",
            "Batch deletion requires a bucket POST.",
            config.cors_origin,
          )
        } else if [
            "if-match", "if-none-match", "if-modified-since", "if-unmodified-since",
          ].any(name => !header(request.headers, name).is_empty()) {
          send_error(
            conn,
            501,
            "NotImplemented",
            "Conditional batch deletion is not supported.",
            config.cors_origin,
          )
        } else {
          delete_objects(config, name, request_body, conn)
        }
        return
      }
      if @core.query_value(params, "location") is Some(_) {
        if key is Some(_) || multipart || !(request.meth is Get) {
          send_error(
            conn,
            400,
            "InvalidRequest",
            "Location requires a bucket GET.",
            config.cors_origin,
          )
        } else if !@fs.exists(bucket_dir(config, name)) {
          send_error(
            conn,
            404,
            "NoSuchBucket",
            "Bucket not found.",
            config.cors_origin,
          )
        } else {
          send_xml(
            conn,
            200,
            "OK",
            "<LocationConstraint xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"/>",
            config.cors_origin,
          )
        }
        return
      }
      if @core.query_value(params, "versioning") is Some(_) {
        if multipart {
          send_error(
            conn,
            400,
            "InvalidRequest",
            "Conflicting subresources.",
            config.cors_origin,
          )
          return
        }
        handle_versioning(config, request, name, key, request_body, conn) catch {
          error => storage_error(config, conn, error)
        }
        return
      }
      if @core.query_value(params, "policy") is Some(_) {
        handle_bucket_policy(
          config, request, name, key, params, request_body, conn,
        ) catch {
          error => storage_error(config, conn, error)
        }
        return
      }
      if @core.query_value(params, "policyStatus") is Some(_) {
        handle_bucket_policy_status(
          config, request, name, key, params, request_body, conn,
        ) catch {
          error => storage_error(config, conn, error)
        }
        return
      }
      if @core.query_value(params, "versions") is Some(_) {
        if multipart {
          send_error(
            conn,
            400,
            "InvalidRequest",
            "Conflicting subresources.",
            config.cors_origin,
          )
          return
        }
        list_versions(config, request, name, key, params, conn) catch {
          error => storage_error(config, conn, error)
        }
        return
      }
      if @core.query_value(params, "cors") is Some(_) {
        handle_cors(config, request, name, key, params, request_body, conn) catch {
          error => storage_error(config, conn, error)
        }
        return
      }
      if multipart {
        handle_multipart(
          config,
          request,
          name,
          key,
          params,
          request_body,
          conn,
          staged=payload,
        ) catch {
          error => {
            ignore(error)
            log_event("error", "multipart_failed", "Multipart request failed.")
            send_error(
              conn,
              500,
              "InternalError",
              "The multipart operation could not be completed.",
              config.cors_origin,
            )
          }
        }
        return
      }
      match key {
        None =>
          match request.meth {
            Get =>
              list_objects(config, name, params, conn) catch {
                error => storage_error(config, conn, error)
              }
            Head => {
              if @fs.exists(bucket_dir(config, name)) {
                conn.send_response(200, "OK", extra_headers={
                  "Access-Control-Allow-Origin": config.cors_origin,
                })
              } else {
                conn.send_response(404, "NotFound", extra_headers={
                  "Access-Control-Allow-Origin": config.cors_origin,
                })
              }
              conn.end_response()
            }
            Put => create_bucket(config, name, request_acl_value, conn)
            Delete => delete_bucket(config, name, conn)
            _ =>
              send_error(
                conn,
                405,
                "MethodNotAllowed",
                "Method not allowed.",
                config.cors_origin,
              )
          }
        Some(object_key) => {
          if object_key.is_empty() {
            send_error(
              conn,
              400,
              "InvalidRequest",
              "The object key is empty.",
              config.cors_origin,
            )
            return
          }
          match request.meth {
            Put =>
              if request.headers.contains(
                  @http.CaseInsensitiveString("x-amz-copy-source"),
                ) {
                copy_object(
                  config, request, name, object_key, request_body, conn,
                ) catch {
                  error => storage_error(config, conn, error)
                }
              } else {
                put_object(
                  config,
                  request,
                  name,
                  object_key,
                  request_body,
                  request_acl_value,
                  conn,
                  staged=payload,
                )
              }
            Get => get_object(config, request, name, object_key, conn)
            Head => head_object(config, request, name, object_key, conn)
            Delete => delete_object(config, request, name, object_key, conn)
            _ =>
              send_error(
                conn,
                405,
                "MethodNotAllowed",
                "Method not allowed.",
                config.cors_origin,
              )
          }
        }
      }
    }
  }
}

///|
async fn start_server() -> Unit {
  @signal.set_global_cancellation_signals([SIGINT, SIGTERM])
  let config = load_config() catch {
    _ => {
      log_event(
        "error", "configuration_invalid", "Cannot load configuration: expected known settings and valid types. Legacy credentials must both be set and non-empty, or both unset; do not combine them with credentials.",
      )
      @env.exit(1)
    }
  }
  if config.max_request_bytes == 0 ||
    config.min_free_disk_bytes < 0L ||
    config.max_staged_bytes == 0 ||
    config.max_buffered_bytes == 0 ||
    config.max_connections == 0 ||
    config.request_timeout == 0 {
    log_event(
      "error", "configuration_invalid", "Invalid request resource limits: expected positive bounded limits and max_buffered_bytes >= 16384.",
    )
    @env.exit(1)
  }
  if config.root.trim().is_empty() || config.shutdown_timeout == 0 {
    log_event(
      "error", "configuration_invalid", "Data root must be nonempty; MOON_S3_SHUTDOWN_TIMEOUT_MS must be between 100 and 300000.",
    )
    @env.exit(1)
  }
  if (config.webhook_url is Some(url) && webhook_address(url) is None) ||
    (
      config.webhook_secret is Some(secret) &&
      (secret.is_empty() || config.webhook_url is None)
    ) ||
    config.webhook_timeout < 100 ||
    config.webhook_timeout > 60000 {
    log_event(
      "error", "configuration_invalid", "Invalid webhook configuration: expected an HTTP(S) URL, an optional nonempty secret, and timeout 100-60000 ms.",
    )
    @env.exit(1)
  }
  if config.multipart_ttl < 1L || config.multipart_ttl > 31536000L {
    log_event(
      "error", "configuration_invalid", "MOON_S3_MULTIPART_TTL_SECONDS must be between 1 and 31536000.",
    )
    @env.exit(1)
  }
  @fs.mkdir(config.root, recursive=true, allow_exist=true)
  let storage_lock = @fs.open(
    config.root + "/.lock",
    mode=ReadWrite,
    create_mode=OpenOrCreate,
  )
  defer storage_lock.close()
  if !storage_lock.try_lock(Exclusive) {
    log_event(
      "error",
      "storage_locked",
      "Data directory is already in use: \{config.root}",
    )
    @env.exit(1)
  }
  recover_storage(config) catch {
    error => {
      log_event("error", "recovery_failed", "Storage recovery failed: \{error}")
      @env.exit(1)
    }
  }
  recover_events(config) catch {
    error => {
      log_event("error", "recovery_failed", "Event recovery failed: \{error}")
      @env.exit(1)
    }
  }
  cleanup_multipart(config)
  inventory_start(config)
  defer inventory_close()
  let listen = @socket.Addr::parse(config.listen) catch {
    _ => {
      log_event(
        "error",
        "configuration_invalid",
        "invalid MOON_S3_LISTEN: \{config.listen}",
      )
      @env.exit(1)
    }
  }
  let server = @http.Server(listen, reuse_addr=true)
  log_event(
    "info",
    "server_started",
    "moon-s3-server listening on \{config.listen}, root=\{config.root}",
  )
  serve(config, server)
}

///|
async fn main {
  start_server() catch {
    _ => {
      log_event(
        "error", "startup_failed", "Server startup failed; check data permissions and listen address availability.",
      )
      @env.exit(1)
    }
  }
}
