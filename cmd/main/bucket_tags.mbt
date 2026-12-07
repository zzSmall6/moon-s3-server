///|
fn bucket_tags_path(config : Config, bucket : String) -> String {
  bucket_dir(config, bucket) + "/.bucket-tags"
}

///|
async fn load_bucket_tags(config : Config, bucket : String) -> String {
  let path = bucket_tags_path(config, bucket)
  if !@fs.exists(path) {
    return ""
  }
  if @fs.file_size(path) > 65536L {
    raise Failure("Bucket tags exceed 64 KiB")
  }
  let text = @utf8.decode(@fs.read_file(path).binary().clamped_view())
  ignore(tags_values(text))
  text
}

///|
async fn save_bucket_tags(
  config : Config,
  bucket : String,
  tags : String,
) -> Unit {
  let path = bucket_tags_path(config, bucket)
  @fs.write_file(path + ".tmp", tags, sync=Full)
  @fs.rename(path + ".tmp", path, replace=true)
  sync_directory(bucket_dir(config, bucket))
}

///|
async fn handle_bucket_tags(
  config : Config,
  request : @http.Request,
  bucket : String,
  key : String?,
  params : Array[@core.QueryParam],
  body : Bytes,
  conn : ResponseConnection,
) -> Unit {
  if key is Some(_) ||
    @core.query_value(params, "tagging") != Some("") ||
    is_multipart_request(params) ||
    params.any(param => {
      !["tagging", "x-id"].contains(param.name) &&
      !param.name.has_prefix("X-Amz-")
    }) ||
    params.filter(param => param.name == "tagging").length() != 1 ||
    !(request.meth is Get || request.meth is Put || request.meth is Delete) {
    send_error(
      conn,
      400,
      "InvalidRequest",
      "Bucket tagging requires GET, PUT or DELETE on a bucket subresource.",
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
  let path = bucket_tags_path(config, bucket)
  match request.meth {
    Get => {
      if !body.is_empty() {
        send_error(
          conn,
          400,
          "InvalidRequest",
          "GetBucketTagging does not accept a body.",
          config.cors_origin,
        )
        return
      }
      if !@fs.exists(path) {
        send_error(
          conn,
          404,
          "NoSuchTagSet",
          "The bucket does not have a tag set.",
          config.cors_origin,
        )
        return
      }
      let values = tags_values(load_bucket_tags(config, bucket))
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
    }
    Put => {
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
      let text = @utf8.decode(body.clamped_view()) catch {
        _ => {
          send_error(
            conn,
            400,
            "MalformedXML",
            "Tagging XML must be UTF-8.",
            config.cors_origin,
          )
          return
        }
      }
      let tags = match parse_tags_xml(text) {
        Some(tags) => tags
        None => {
          send_error(
            conn,
            400,
            "MalformedXML",
            "Invalid bucket tag set.",
            config.cors_origin,
          )
          return
        }
      }
      save_bucket_tags(config, bucket, tags) catch {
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
    Delete => {
      if !body.is_empty() {
        send_error(
          conn,
          400,
          "InvalidRequest",
          "DeleteBucketTagging does not accept a body.",
          config.cors_origin,
        )
        return
      }
      @fs.remove(path, allow_missing=true)
      sync_directory(bucket_dir(config, bucket))
      conn.send_response(204, "No Content", extra_headers={
        "Access-Control-Allow-Origin": config.cors_origin,
      })
      conn.end_response()
    }
    _ => ()
  }
}
