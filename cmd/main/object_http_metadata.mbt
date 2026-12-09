///|
struct ObjectHttpMetadata {
  cache_control : String
  content_disposition : String
  content_encoding : String
  content_language : String
  expires : String
}

///|
fn empty_object_http_metadata() -> ObjectHttpMetadata {
  {
    cache_control: "",
    content_disposition: "",
    content_encoding: "",
    content_language: "",
    expires: "",
  }
}

///|
fn valid_object_http_metadata(metadata : ObjectHttpMetadata) -> Bool {
  let values = [
    metadata.cache_control,
    metadata.content_disposition,
    metadata.content_encoding,
    metadata.content_language,
    metadata.expires,
  ]
  let mut size = 0
  for value in values {
    if value
      .to_array()
      .any(character => character.to_int() < 32 || character.to_int() == 127) {
      return false
    }
    size += @utf8.encode(value).length()
  }
  size <= 8192
}

///|
fn request_object_http_metadata(request : @http.Request) -> ObjectHttpMetadata {
  {
    cache_control: header(request.headers, "cache-control"),
    content_disposition: header(request.headers, "content-disposition"),
    content_encoding: content_encoding_without_aws_chunked(
      header(request.headers, "content-encoding"),
    ),
    content_language: header(request.headers, "content-language"),
    expires: header(request.headers, "expires"),
  }
}

///|
fn object_http_metadata_record(metadata : ObjectHttpMetadata) -> String {
  let mut result = ""
  for
    (name, value) in [
      ("cache-control", metadata.cache_control),
      ("content-disposition", metadata.content_disposition),
      ("content-encoding", metadata.content_encoding),
      ("content-language", metadata.content_language),
      ("expires", metadata.expires),
    ] {
    if !value.is_empty() {
      result += name + "=" + value + "\n"
    }
  }
  result
}

///|
fn stored_object_http_metadata(text : String) -> ObjectHttpMetadata raise {
  let fields : Map[String, String] = Map([])
  for line in text.split("\n") {
    let (name, value) = match line.split_once("=") {
      Some(pair) => pair
      None => continue
    }
    let name = name.to_owned()
    if ![
        "cache-control", "content-disposition", "content-encoding", "content-language",
        "expires",
      ].contains(name) {
      continue
    }
    if fields.contains(name) {
      raise Failure("Duplicate HTTP metadata field")
    }
    fields[name] = value.to_owned()
  }
  let metadata : ObjectHttpMetadata = {
    cache_control: fields.get("cache-control").unwrap_or(""),
    content_disposition: fields.get("content-disposition").unwrap_or(""),
    content_encoding: fields.get("content-encoding").unwrap_or(""),
    content_language: fields.get("content-language").unwrap_or(""),
    expires: fields.get("expires").unwrap_or(""),
  }
  if !valid_object_http_metadata(metadata) {
    raise Failure("Invalid HTTP metadata record")
  }
  metadata
}

///|
fn apply_object_http_metadata_headers(
  conn : ResponseConnection,
  metadata : ObjectHttpMetadata,
) -> Unit {
  for
    (name, value) in [
      ("Cache-Control", metadata.cache_control),
      ("Content-Disposition", metadata.content_disposition),
      ("Content-Encoding", metadata.content_encoding),
      ("Content-Language", metadata.content_language),
      ("Expires", metadata.expires),
    ] {
    if !value.is_empty() {
      conn.operation_headers[@http.CaseInsensitiveString(name)] = value
    }
  }
}

///|
fn response_header_overrides(
  params : Array[@core.QueryParam],
) -> (String, ObjectHttpMetadata)? {
  let content_type = @core.query_value(params, "response-content-type").unwrap_or(
    "",
  )
  let metadata : ObjectHttpMetadata = {
    cache_control: @core.query_value(params, "response-cache-control").unwrap_or(
      "",
    ),
    content_disposition: @core.query_value(
      params, "response-content-disposition",
    ).unwrap_or(""),
    content_encoding: @core.query_value(params, "response-content-encoding").unwrap_or(
      "",
    ),
    content_language: @core.query_value(params, "response-content-language").unwrap_or(
      "",
    ),
    expires: @core.query_value(params, "response-expires").unwrap_or(""),
  }
  if !valid_object_http_metadata(metadata) ||
    @utf8.encode(content_type).length() > 1024 ||
    content_type
    .to_array()
    .any(character => character.to_int() < 32 || character.to_int() == 127) {
    return None
  }
  Some((content_type, metadata))
}
