///|
fn utf16_code_units(value : String) -> Int32 {
  let mut size = 0
  for character in value.to_array() {
    size += if character.to_int() > 65535 { 2 } else { 1 }
  }
  size
}

///|
fn valid_tags(values : Map[String, String]) -> Bool {
  if values.length() > 10 {
    return false
  }
  for key, value in values {
    if key.is_empty() ||
      utf16_code_units(key) > 128 ||
      utf16_code_units(value) > 256 ||
      key.to_lower().has_prefix("aws:") ||
      [key, value].any(text => {
        text
        .to_array()
        .any(character => {
          character.to_int() < 32 ||
          character.to_int() == 127 ||
          character.to_int() == 65534 ||
          character.to_int() == 65535
        })
      }) {
      return false
    }
  }
  true
}

///|
fn tags_values(text : String) -> Map[String, String] raise {
  if text.is_empty() {
    return Map([])
  }
  if @utf8.encode(text).length() > 32768 {
    raise Failure("Tags record exceeds 32 KiB")
  }
  let fields = match
    @json.parse(text, max_nesting_depth=2, reject_duplicate_keys=true) {
    Object(fields) => fields
    _ => raise Failure("Invalid object tags")
  }
  let values : Map[String, String] = Map([])
  for name, value in fields {
    values[name] = match value {
      String(value) => value
      _ => raise Failure("Invalid tag value")
    }
  }
  if !valid_tags(values) {
    raise Failure("Invalid object tags")
  }
  values
}

///|
fn tags_json(values : Map[String, String]) -> String {
  let fields : Map[String, Json] = Map([])
  for key, value in values {
    fields[key] = Json::string(value)
  }
  if fields.is_empty() {
    ""
  } else {
    Json::object(fields).stringify()
  }
}

///|
fn tags_record(text : String) -> String {
  if text.is_empty() {
    ""
  } else {
    "tags=" + text + "\n"
  }
}

///|
async fn stored_tags(path : String) -> String {
  if !@fs.exists(path) {
    return ""
  }
  if @fs.file_size(path) > 65536L {
    raise Failure("Metadata record exceeds 64 KiB")
  }
  let mut found = false
  let mut result = ""
  let text = @utf8.decode(@fs.read_file(path).binary().clamped_view())
  for line in text.split("\n") {
    if line.strip_prefix("tags=") is Some(value) {
      if found || value.is_empty() {
        raise Failure("Invalid duplicate tags record")
      }
      found = true
      result = value.to_owned()
    }
  }
  ignore(tags_values(result))
  result
}

///|
fn request_tags(request : @http.Request) -> String? {
  let text = header(request.headers, "x-amz-tagging")
  if text.is_empty() {
    return Some("")
  }
  let values : Map[String, String] = Map([])
  for field in text.split("&") {
    let (key, value) = match field.split_once("=") {
      Some(pair) => pair
      None => return None
    }
    let key = strict_decode(key.to_owned().replace_all(old="+", new="%20"))
    let value = strict_decode(value.to_owned().replace_all(old="+", new="%20"))
    match (key, value) {
      (Some(key), Some(value)) if !values.contains(key) => values[key] = value
      _ => return None
    }
  }
  if valid_tags(values) {
    Some(tags_json(values))
  } else {
    None
  }
}

///|
fn parse_tags_xml(text : String) -> String? {
  let mut source = text.trim().to_owned()
  if source.has_prefix("<?xml ") {
    source = match source.split_once("?>") {
      Some((_, rest)) => rest.trim().to_owned()
      None => return None
    }
  }
  let (opening, contents) = match source.split_once(">") {
    Some(pair) => pair
    None => return None
  }
  let attributes = match opening.strip_prefix("<Tagging") {
    Some(value) => value
    None => return None
  }
  if !attributes.is_empty() &&
    ![" ", "\t", "\n", "\r"].any(space => attributes.has_prefix(space)) {
    return None
  }
  let attributes = attributes.trim()
  if attributes != "" &&
    attributes != "xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"" &&
    attributes != "xmlns='http://s3.amazonaws.com/doc/2006-03-01/'" {
    return None
  }
  let (contents, trailing) = match contents.split_once("</Tagging>") {
    Some(pair) => pair
    None => return None
  }
  if !trailing.trim().is_empty() {
    return None
  }
  source = contents.trim().to_owned()
  if source == "<TagSet/>" || source == "<TagSet />" {
    return Some("")
  }
  let (fields, trailing) = match xml_element(source, "TagSet") {
    Some(pair) => pair
    None => return None
  }
  if !trailing.trim().is_empty() {
    return None
  }
  source = fields.trim().to_owned()
  let values : Map[String, String] = Map([])
  while !source.is_empty() {
    let (fields, rest) = match xml_element(source, "Tag") {
      Some(pair) => pair
      None => return None
    }
    source = rest.trim().to_owned()
    let mut fields = fields.trim().to_owned()
    let mut key : String? = None
    let mut value : String? = None
    while !fields.is_empty() {
      if fields.has_prefix("<Key>") && key is None {
        let (text, rest) = match delete_xml_field(fields, "Key") {
          Some(pair) => pair
          None => return None
        }
        key = Some(text)
        fields = rest
      } else if fields.has_prefix("<Value>") && value is None {
        let (text, rest) = match delete_xml_field(fields, "Value") {
          Some(pair) => pair
          None => return None
        }
        value = Some(text)
        fields = rest
      } else if (
          fields.has_prefix("<Value/>") || fields.has_prefix("<Value />")
        ) &&
        value is None {
        let end = if fields.has_prefix("<Value/>") { 8 } else { 9 }
        fields = fields[end:].trim().to_owned()
        value = Some("")
      } else {
        return None
      }
    }
    match (key, value) {
      (Some(key), Some(value)) if !values.contains(key) => values[key] = value
      _ => return None
    }
    if !valid_tags(values) {
      return None
    }
  }
  Some(tags_json(values))
}

///|
async fn replace_tags_record(path : String, tags : String) -> Unit {
  if @fs.file_size(path) > 65536L {
    raise Failure("Metadata record exceeds 64 KiB")
  }
  let text = @utf8.decode(@fs.read_file(path).binary().clamped_view())
  let mut result = ""
  for line in text.split("\n") {
    if !line.is_empty() && !line.has_prefix("tags=") {
      result += line.to_owned() + "\n"
    }
  }
  result += tags_record(tags)
  if @utf8.encode(result).length() > 65536 {
    raise Failure("Metadata record exceeds 64 KiB")
  }
  @fs.write_file(path + ".tags.tmp", result, sync=Full)
  @fs.rename(path + ".tags.tmp", path, replace=true)
  let (parent, _) = path.rev_split_once("/").unwrap()
  sync_directory(parent.to_owned())
}

///|
async fn apply_tags_transaction(
  config : Config,
  bucket : String,
  key : String,
  id : String,
  tags : String,
) -> Unit {
  let versions = all_key_versions(config, bucket, key)
  let selected = match versions.filter(version => version.id == id).get(0) {
    Some(version) if !version.marker => version
    _ => raise Failure("Tag transaction references a missing version")
  }
  if !selected.storage.is_empty() {
    replace_tags_record(
      version_dir(config, bucket, key) + "/" + selected.storage + "/record",
      tags,
    )
  }
  if versions[0].id == id {
    replace_tags_record(meta_file(config, bucket, key), tags)
  }
}

///|
async fn handle_object_tags(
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
        "Object tags require an object key.",
        config.cors_origin,
      )
      return
    }
  }
  if @core.query_value(params, "tagging") != Some("") ||
    !(request.meth is Get || request.meth is Put || request.meth is Delete) {
    send_error(
      conn,
      400,
      "InvalidRequest",
      "Invalid object tagging operation.",
      config.cors_origin,
    )
    return
  }
  if request.headers.contains(@http.CaseInsensitiveString("x-amz-copy-source")) ||
    ["if-match", "if-none-match", "if-modified-since", "if-unmodified-since"].any(name => {
        !header(request.headers, name).is_empty()
      },
    ) ||
    (request.meth is Get && !body.is_empty()) {
    send_error(
      conn,
      400,
      "InvalidRequest",
      "Tagging does not accept copy headers, conditions or a GET body.",
      config.cors_origin,
    )
    return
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
        "Tags require an existing data version.",
        config.cors_origin,
      )
      return
    }
  }
  if id is Some(_) || !version.storage.is_empty() {
    conn.set_version(Some(version.id))
  }
  if request.meth is Get {
    let values = tags_values(version.tags)
    let keys = values.keys().to_array()
    keys.sort()
    let mut xml = "<Tagging xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><TagSet>"
    for key in keys {
      xml += "<Tag><Key>" +
        @core.xml_escape(key) +
        "</Key><Value>" +
        @core.xml_escape(values.get(key).unwrap()) +
        "</Value></Tag>"
    }
    send_xml(conn, 200, "OK", xml + "</TagSet></Tagging>", config.cors_origin)
    return
  }
  let tags = if request.meth is Delete {
    if !body.is_empty() {
      send_error(
        conn,
        400,
        "InvalidRequest",
        "DeleteObjectTagging does not accept a body.",
        config.cors_origin,
      )
      return
    }
    ""
  } else {
    if body.length() > 65536 {
      send_error(
        conn,
        400,
        "MalformedXML",
        "Tagging XML exceeds 64 KiB.",
        config.cors_origin,
      )
      return
    }
    let parsed = parse_tags_xml(@utf8.decode(body.clamped_view())) catch {
      _ => None
    }
    match parsed {
      Some(tags) => tags
      None => {
        send_error(
          conn,
          400,
          "MalformedXML",
          "Invalid tag set or restricted tagging XML.",
          config.cors_origin,
        )
        return
      }
    }
  }
  publish_transaction(
    config,
    bucket,
    key,
    "tags\n" +
    version.id +
    "\n" +
    (if tags.is_empty() { "{}" } else { tags }) +
    "\n",
  )
  conn.send_response(if request.meth is Delete { 204 } else { 200 }, "OK", extra_headers={
    "Access-Control-Allow-Origin": config.cors_origin,
  })
  conn.end_response()
}
