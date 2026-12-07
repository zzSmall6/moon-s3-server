///|
struct AclGrant {
  grantee : String
  permission : String
}

///|
struct AccessControl {
  grants : Array[AclGrant]
}

///|
fn acl_owner_id() -> String {
  "moonbit"
}

///|
fn valid_acl_permission(value : String) -> Bool {
  ["FULL_CONTROL", "READ", "WRITE", "READ_ACP", "WRITE_ACP"].contains(value)
}

///|
fn valid_acl_grantee(value : String) -> Bool {
  ["owner", "all-users", "authenticated-users"].contains(value)
}

///|
fn normalize_acl(grants : Array[AclGrant]) -> AccessControl? {
  let seen : Map[String, Bool] = Map([])
  let rest : Array[AclGrant] = []
  for grant in grants {
    if !valid_acl_grantee(grant.grantee) ||
      !valid_acl_permission(grant.permission) {
      return None
    }
    if grant.grantee == "owner" {
      continue
    }
    let identity = grant.grantee + ":" + grant.permission
    if !seen.contains(identity) {
      seen[identity] = true
      rest.push(grant)
    }
  }
  rest.sort_by((left, right) => {
    let order = left.grantee[:].lexical_compare(right.grantee)
    if order == 0 {
      left.permission[:].lexical_compare(right.permission)
    } else {
      order
    }
  })
  let normalized : Array[AclGrant] = [
    { grantee: "owner", permission: "FULL_CONTROL", },
  ]
  for grant in rest {
    normalized.push(grant)
  }
  Some({ grants: normalized, })
}

///|
fn owner_acl() -> AccessControl {
  { grants: [{ grantee: "owner", permission: "FULL_CONTROL", }], }
}

///|
fn public_read_acl() -> AccessControl {
  {
    grants: [
      { grantee: "owner", permission: "FULL_CONTROL", },
      { grantee: "all-users", permission: "READ", },
    ],
  }
}

///|
fn canned_acl(value : String) -> AccessControl? {
  match value {
    "private"
    | "bucket-owner-read"
    | "bucket-owner-full-control"
    | "aws-exec-read" => Some(owner_acl())
    "public-read" => Some(public_read_acl())
    "public-read-write" =>
      Some({
        grants: [
          { grantee: "owner", permission: "FULL_CONTROL", },
          { grantee: "all-users", permission: "READ", },
          { grantee: "all-users", permission: "WRITE", },
        ],
      })
    "authenticated-read" =>
      Some({
        grants: [
          { grantee: "owner", permission: "FULL_CONTROL", },
          { grantee: "authenticated-users", permission: "READ", },
        ],
      })
    _ => None
  }
}

///|
fn acl_value(acl : AccessControl) -> String {
  let normalized = normalize_acl(acl.grants).unwrap()
  let parts : Array[String] = []
  for grant in normalized.grants {
    parts.push(grant.grantee + ":" + grant.permission)
  }
  parts.join(",")
}

///|
fn parse_acl_value(value : String) -> AccessControl? {
  let grants : Array[AclGrant] = []
  if value.is_empty() {
    return Some(owner_acl())
  }
  for part in value.split(",") {
    let (grantee, permission) = match part.split_once(":") {
      Some(pair) => pair
      None => return None
    }
    grants.push({
      grantee: grantee.to_owned(),
      permission: permission.to_owned(),
    })
  }
  normalize_acl(grants)
}

///|
fn acl_from_value(value : String) -> AccessControl raise {
  match parse_acl_value(value) {
    Some(acl) => acl
    None => raise Failure("Invalid ACL record")
  }
}

///|
fn acl_record(value : String) -> String {
  if value.is_empty() {
    ""
  } else {
    "acl=" + value + "\n"
  }
}

///|
fn stored_acl(text : String) -> String raise {
  let mut found = false
  let mut result = ""
  for line in text.split("\n") {
    if line.strip_prefix("acl=") is Some(value) {
      if found || value.is_empty() {
        raise Failure("Invalid duplicate ACL record")
      }
      found = true
      result = value.to_owned()
      match parse_acl_value(result) {
        Some(acl) =>
          if acl_value(acl) != result {
            raise Failure("Non-canonical ACL record")
          }
        None => raise Failure("Invalid ACL record")
      }
    }
  }
  result
}

///|
async fn replace_acl_record(path : String, value : String) -> Unit {
  if @fs.file_size(path) > 65536L {
    raise Failure("Metadata record exceeds 64 KiB")
  }
  let text = @utf8.decode(@fs.read_file(path).binary().clamped_view())
  let mut result = ""
  for line in text.split("\n") {
    if !line.is_empty() && !line.has_prefix("acl=") {
      result += line.to_owned() + "\n"
    }
  }
  result += acl_record(value)
  if @utf8.encode(result).length() > 65536 {
    raise Failure("Metadata record exceeds 64 KiB")
  }
  @fs.write_file(path + ".acl.tmp", result, sync=Full)
  @fs.rename(path + ".acl.tmp", path, replace=true)
  let (parent, _) = path.rev_split_once("/").unwrap()
  sync_directory(parent.to_owned())
}

///|
async fn apply_acl_transaction(
  config : Config,
  bucket : String,
  key : String,
  id : String,
  value : String,
) -> Unit {
  let versions = all_key_versions(config, bucket, key)
  let selected = match versions.filter(version => version.id == id).get(0) {
    Some(version) if !version.marker => version
    _ => raise Failure("ACL transaction references a missing version")
  }
  if !selected.storage.is_empty() {
    replace_acl_record(
      version_dir(config, bucket, key) + "/" + selected.storage + "/record",
      value,
    )
  }
  if versions[0].id == id {
    replace_acl_record(meta_file(config, bucket, key), value)
  }
}

///|
fn acl_value_public_read(value : String) -> Bool {
  let acl = match parse_acl_value(value) {
    Some(acl) => acl
    None => return false
  }
  acl.grants.any(grant => {
    grant.grantee == "all-users" &&
    (grant.permission == "READ" || grant.permission == "FULL_CONTROL")
  })
}

///|
fn request_acl(request : @http.Request) -> (Bool, AccessControl?) {
  let canned_present = request.headers.contains(
    @http.CaseInsensitiveString("x-amz-acl"),
  )
  let grant_headers : Array[(String, String)] = []
  for name, value in request.headers {
    let lower = name.to_string().to_lower()
    if lower.strip_prefix("x-amz-grant-") is Some(permission) {
      grant_headers.push((permission.to_owned(), value))
    }
  }
  if !canned_present && grant_headers.is_empty() {
    return (false, Some(owner_acl()))
  }
  if canned_present && !grant_headers.is_empty() {
    return (true, None)
  }
  if canned_present {
    return (true, canned_acl(header(request.headers, "x-amz-acl")))
  }
  let grants = owner_acl().grants
  for (permission_name, value) in grant_headers {
    let permission = match permission_name {
      "full-control" => "FULL_CONTROL"
      "read" => "READ"
      "write" => "WRITE"
      "read-acp" => "READ_ACP"
      "write-acp" => "WRITE_ACP"
      _ => return (true, None)
    }
    for item in value.split(",") {
      let (kind, raw) = match item.trim().split_once("=") {
        Some(pair) => pair
        None => return (true, None)
      }
      let raw = raw.trim().to_owned()
      let decoded = if raw.has_prefix("\"") &&
        raw.has_suffix("\"") &&
        raw.length() >= 2 {
        raw[1:raw.length() - 1].to_owned()
      } else {
        raw
      }
      let grantee = match kind.trim() {
        "id" if decoded == acl_owner_id() => "owner"
        "uri" =>
          match decoded {
            "http://acs.amazonaws.com/groups/global/AllUsers" => "all-users"
            "http://acs.amazonaws.com/groups/global/AuthenticatedUsers" =>
              "authenticated-users"
            _ => return (true, None)
          }
        _ => return (true, None)
      }
      grants.push({ grantee, permission, })
    }
  }
  (true, normalize_acl(grants))
}

///|
fn acl_headers_authorized(config : Config, request : @http.Request) -> Bool {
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
    let lower = name.to_string().to_lower()
    if (lower == "x-amz-acl" || lower.has_prefix("x-amz-grant-")) &&
      !names.any(signed => signed == lower) {
      return false
    }
  }
  true
}

///|
fn acl_operation(
  request : @http.Request,
  path : String,
  params : Array[@core.QueryParam],
) -> Bool {
  let (_, key) = @core.split_bucket_key(path)
  let acl = @core.query_value(params, "acl") is Some(_)
  match request.meth {
    Put =>
      if key is None {
        if acl {
          true
        } else {
          params.all(param => param.name == "x-id")
        }
      } else if acl {
        !is_multipart_request(params)
      } else {
        !is_multipart_request(params) &&
        @core.query_value(params, "tagging") is None &&
        @core.query_value(params, "attributes") is None
      }
    Post =>
      key is Some(_) &&
      @core.query_value(params, "uploads") is Some(_) &&
      @core.query_value(params, "uploadId") is None
    _ => false
  }
}

///|
fn xml_open_with_attributes(
  text : StringView,
  name : String,
) -> (String, String)? {
  let source = text.trim()
  let marker = "<" + name
  if !source.has_prefix(marker) {
    return None
  }
  let rest = source[marker.length():].to_owned()
  if rest.is_empty() {
    return None
  }
  let first = rest[0:1]
  if first != ">" &&
    first != " " &&
    first != "\t" &&
    first != "\n" &&
    first != "\r" {
    return None
  }
  let (opening, tail) = match source.split_once(">") {
    Some(pair) => pair
    None => return None
  }
  let attributes = opening[marker.length():].to_owned()
  Some((attributes.trim().to_owned(), tail.to_owned()))
}

///|
fn acl_root_attributes_valid(attributes : String) -> Bool {
  attributes.is_empty() ||
  attributes == "xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"" ||
  attributes == "xmlns='http://s3.amazonaws.com/doc/2006-03-01/'"
}

///|
fn acl_grantee_type(attributes : String) -> String? {
  if attributes.contains("CanonicalUser") {
    Some("CanonicalUser")
  } else if attributes.contains("Group") {
    Some("Group")
  } else {
    None
  }
}

///|
fn parse_acl_owner(text : String) -> String? {
  let (fields, trailing) = match xml_element(text.trim(), "Owner") {
    Some(pair) => pair
    None => return None
  }
  ignore(trailing)
  let mut remaining = fields.trim().to_owned()
  let mut id : String? = None
  let mut display_name = false
  while !remaining.is_empty() {
    if remaining.has_prefix("<ID>") && id is None {
      let (value, rest) = match xml_element(remaining, "ID") {
        Some(pair) => pair
        None => return None
      }
      id = Some(value.trim().to_owned())
      remaining = rest.trim().to_owned()
    } else if remaining.has_prefix("<DisplayName>") && !display_name {
      let (_, rest) = match xml_element(remaining, "DisplayName") {
        Some(pair) => pair
        None => return None
      }
      display_name = true
      remaining = rest.trim().to_owned()
    } else {
      return None
    }
  }
  id
}

///|
fn parse_acl_grant(text : String) -> AclGrant? {
  let (fields, trailing) = match xml_element(text.trim(), "Grant") {
    Some(pair) => pair
    None => return None
  }
  ignore(trailing)
  let (attributes, tail) = match xml_open_with_attributes(fields, "Grantee") {
    Some(pair) => pair
    None => return None
  }
  let grantee_type = match acl_grantee_type(attributes) {
    Some(value) => value
    None => return None
  }
  let (grantee_fields, rest) = match tail.split_once("</Grantee>") {
    Some(pair) => pair
    None => return None
  }
  let grantee = match grantee_type {
    "CanonicalUser" => {
      let (id, rest) = match xml_element(grantee_fields.trim(), "ID") {
        Some(pair) => pair
        None => return None
      }
      if id.trim() != acl_owner_id() {
        return None
      }
      let rest = rest.trim().to_owned()
      if rest.has_prefix("<DisplayName>") {
        let (_, trailing) = match xml_element(rest, "DisplayName") {
          Some(pair) => pair
          None => return None
        }
        if !trailing.trim().is_empty() {
          return None
        }
      } else if !rest.is_empty() {
        return None
      }
      "owner"
    }
    "Group" => {
      let (uri, trailing) = match xml_element(grantee_fields.trim(), "URI") {
        Some(pair) => pair
        None => return None
      }
      if !trailing.trim().is_empty() {
        return None
      }
      match uri.trim() {
        "http://acs.amazonaws.com/groups/global/AllUsers" => "all-users"
        "http://acs.amazonaws.com/groups/global/AuthenticatedUsers" =>
          "authenticated-users"
        _ => return None
      }
    }
    _ => return None
  }
  let (permission, trailing) = match xml_element(rest.trim(), "Permission") {
    Some(pair) => pair
    None => return None
  }
  if !trailing.trim().is_empty() ||
    !valid_acl_permission(permission.trim().to_owned()) {
    return None
  }
  Some({ grantee, permission: permission.trim().to_owned(), })
}

///|
fn parse_acl_xml(text : String) -> AccessControl? {
  let mut source = text.trim().to_owned()
  if source.has_prefix("<?xml ") {
    source = match source.split_once("?>") {
      Some((_, rest)) => rest.trim().to_owned()
      None => return None
    }
  }
  let (attributes, tail) = match
    xml_open_with_attributes(source, "AccessControlPolicy") {
    Some(pair) => pair
    None => return None
  }
  if !acl_root_attributes_valid(attributes) {
    return None
  }
  let (contents, trailing) = match tail.split_once("</AccessControlPolicy>") {
    Some(pair) => pair
    None => return None
  }
  if !trailing.trim().is_empty() {
    return None
  }
  let mut remaining = contents.trim().to_owned()
  let owner = match parse_acl_owner(remaining) {
    Some(owner) => owner
    None => return None
  }
  if owner != acl_owner_id() {
    return None
  }
  let owner_element = match xml_element(remaining, "Owner") {
    Some((_, rest)) => rest.trim().to_owned()
    None => return None
  }
  remaining = owner_element
  let (acl_fields, trailing) = match
    xml_element(remaining, "AccessControlList") {
    Some(pair) => pair
    None => return None
  }
  if !trailing.trim().is_empty() {
    return None
  }
  let grants : Array[AclGrant] = []
  remaining = acl_fields.trim().to_owned()
  while !remaining.is_empty() {
    let grant = match parse_acl_grant(remaining) {
      Some(grant) => grant
      None => return None
    }
    grants.push(grant)
    remaining = match xml_element(remaining, "Grant") {
      Some((_, rest)) => rest.trim().to_owned()
      None => return None
    }
  }
  normalize_acl(grants)
}

///|
fn acl_xml(acl : AccessControl) -> String {
  let grants = match normalize_acl(acl.grants) {
    Some(acl) => acl.grants
    None => owner_acl().grants
  }
  let mut xml = "<AccessControlPolicy xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">" +
    "<Owner><ID>" +
    acl_owner_id() +
    "</ID><DisplayName>" +
    acl_owner_id() +
    "</DisplayName></Owner><AccessControlList>"
  for grant in grants {
    xml += "<Grant><Grantee xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\" xsi:type=\"" +
      (if grant.grantee == "owner" { "CanonicalUser" } else { "Group" }) +
      "\">"
    if grant.grantee == "owner" {
      xml += "<ID>" +
        acl_owner_id() +
        "</ID><DisplayName>" +
        acl_owner_id() +
        "</DisplayName>"
    } else {
      xml += "<URI>" +
        (if grant.grantee == "all-users" {
          "http://acs.amazonaws.com/groups/global/AllUsers"
        } else {
          "http://acs.amazonaws.com/groups/global/AuthenticatedUsers"
        }) +
        "</URI>"
    }
    xml += "</Grantee><Permission>" + grant.permission + "</Permission></Grant>"
  }
  xml + "</AccessControlList></AccessControlPolicy>"
}

///|
fn bucket_acl_path(config : Config, bucket : String) -> String {
  bucket_dir(config, bucket) + "/.acl"
}

///|
async fn load_bucket_acl(config : Config, bucket : String) -> AccessControl {
  let path = bucket_acl_path(config, bucket)
  if !@fs.exists(path) {
    return owner_acl()
  }
  if @fs.file_size(path) > 65536L {
    raise Failure("Bucket ACL exceeds 64 KiB")
  }
  let text = @utf8.decode(@fs.read_file(path).binary().clamped_view())
  let value = text.trim().to_owned()
  if value.is_empty() {
    raise Failure("Bucket ACL is empty")
  }
  let acl = acl_from_value(value)
  if acl_value(acl) != value {
    raise Failure("Bucket ACL is not canonical")
  }
  acl
}

///|
async fn save_bucket_acl(
  config : Config,
  bucket : String,
  acl : AccessControl,
) -> Unit {
  let path = bucket_acl_path(config, bucket)
  @fs.write_file(path + ".tmp", acl_value(acl), sync=Full)
  @fs.rename(path + ".tmp", path, replace=true)
  sync_directory(bucket_dir(config, bucket))
}

///|
async fn handle_bucket_acl(
  config : Config,
  request : @http.Request,
  bucket : String,
  key : String?,
  params : Array[@core.QueryParam],
  body : Bytes,
  conn : ResponseConnection,
) -> Unit {
  if key is Some(_) ||
    @core.query_value(params, "acl") != Some("") ||
    is_multipart_request(params) ||
    @core.query_value(params, "versionId") is Some(_) ||
    params.any(param => {
      !["acl", "x-id"].contains(param.name) && !param.name.has_prefix("X-Amz-")
    }) ||
    params.filter(param => param.name == "acl").length() != 1 ||
    !(request.meth is Get || request.meth is Put) {
    send_error(
      conn,
      400,
      "InvalidRequest",
      "Bucket ACL requires GET or PUT on a bucket subresource.",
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
  recover_bucket(config, bucket)
  if request.meth is Get {
    if !body.is_empty() {
      send_error(
        conn,
        400,
        "InvalidRequest",
        "GetBucketAcl does not accept a body.",
        config.cors_origin,
      )
      return
    }
    send_xml(
      conn,
      200,
      "OK",
      acl_xml(load_bucket_acl(config, bucket)),
      config.cors_origin,
    )
    return
  }
  let (header_present, header_acl) = request_acl(request)
  let acl = if header_present {
    if !body.is_empty() {
      send_error(
        conn,
        400,
        "InvalidRequest",
        "A canned ACL cannot be combined with an ACL body.",
        config.cors_origin,
      )
      return
    }
    match header_acl {
      Some(acl) => acl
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
  } else {
    if body.is_empty() || body.length() > 65536 {
      send_error(
        conn,
        400,
        "MalformedACLError",
        "Expected a non-empty ACL XML document up to 64 KiB.",
        config.cors_origin,
      )
      return
    }
    let text = @utf8.decode(body.clamped_view()) catch {
      _ => {
        send_error(
          conn,
          400,
          "MalformedACLError",
          "ACL XML must be UTF-8.",
          config.cors_origin,
        )
        return
      }
    }
    match parse_acl_xml(text) {
      Some(acl) => acl
      None => {
        send_error(
          conn,
          400,
          "MalformedACLError",
          "The ACL document is invalid or unsupported.",
          config.cors_origin,
        )
        return
      }
    }
  }
  save_bucket_acl(config, bucket, acl) catch {
    error => {
      storage_error(config, conn, error)
      return
    }
  }
  conn.send_response(200, "OK", extra_headers={
    "Access-Control-Allow-Origin": config.cors_origin,
  })
  conn.end_response()
}

///|
async fn handle_object_acl(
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
        "Object ACL requires an object key.",
        config.cors_origin,
      )
      return
    }
  }
  if @core.query_value(params, "acl") != Some("") ||
    is_multipart_request(params) ||
    params.any(param => {
      !["acl", "versionId", "x-id"].contains(param.name) &&
      !param.name.has_prefix("X-Amz-")
    }) ||
    params.filter(param => param.name == "acl").length() != 1 ||
    params.filter(param => param.name == "versionId").length() > 1 ||
    (
      @core.query_value(params, "versionId") is Some(id) &&
      !valid_version_id(id)
    ) ||
    !(request.meth is Get || request.meth is Put) ||
    request.headers.contains(@http.CaseInsensitiveString("x-amz-copy-source")) {
    send_error(
      conn,
      400,
      "InvalidRequest",
      "Object ACL requires GET or PUT with an optional versionId.",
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
        "ACLs require an existing data version.",
        config.cors_origin,
      )
      return
    }
  }
  if id is Some(_) || !version.storage.is_empty() {
    conn.set_version(Some(version.id))
  }
  if request.meth is Get {
    if !body.is_empty() {
      send_error(
        conn,
        400,
        "InvalidRequest",
        "GetObjectAcl does not accept a body.",
        config.cors_origin,
      )
      return
    }
    send_xml(
      conn,
      200,
      "OK",
      acl_xml(acl_from_value(version.acl)),
      config.cors_origin,
    )
    return
  }
  let (header_present, header_acl) = request_acl(request)
  let acl = if header_present {
    if !body.is_empty() {
      send_error(
        conn,
        400,
        "InvalidRequest",
        "A canned ACL cannot be combined with an ACL body.",
        config.cors_origin,
      )
      return
    }
    match header_acl {
      Some(acl) => acl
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
  } else {
    if body.is_empty() || body.length() > 65536 {
      send_error(
        conn,
        400,
        "MalformedACLError",
        "Expected a non-empty ACL XML document up to 64 KiB.",
        config.cors_origin,
      )
      return
    }
    let text = @utf8.decode(body.clamped_view()) catch {
      _ => {
        send_error(
          conn,
          400,
          "MalformedACLError",
          "ACL XML must be UTF-8.",
          config.cors_origin,
        )
        return
      }
    }
    match parse_acl_xml(text) {
      Some(acl) => acl
      None => {
        send_error(
          conn,
          400,
          "MalformedACLError",
          "The ACL document is invalid or unsupported.",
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
    "acl\n" + version.id + "\n" + acl_value(acl) + "\n",
  )
  conn.send_response(200, "OK", extra_headers={
    "Access-Control-Allow-Origin": config.cors_origin,
  })
  conn.end_response()
}
