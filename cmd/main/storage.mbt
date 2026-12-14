///|
#derive(Eq, Debug)
enum StorageTransaction {
  ReplaceObject(String?)
  RemoveObject
  PublishVersion(String, String?)
  RemoveVersion(String)
  SetObjectTags(String, String)
  SetObjectAcl(String, String)
}

///|
async fn storage_error(
  config : Config,
  conn : ResponseConnection,
  error : Error,
) -> Unit {
  ignore(error)
  log_event("error", "storage_failed", "Storage operation failed.")
  send_error(
    conn,
    500,
    "InternalError",
    "The storage operation could not be completed.",
    config.cors_origin,
  )
}

///|
fn parse_transaction(text : String) -> StorageTransaction? {
  if text == "put\n" {
    return Some(ReplaceObject(None))
  }
  if text == "delete\n" {
    return Some(RemoveObject)
  }
  let lines = text.split("\n").to_array()
  if lines.length() == 4 &&
    lines[0] == "acl" &&
    valid_version_id(lines[1].to_owned()) &&
    lines[3] == "" {
    let value = lines[2].to_owned()
    if !value.is_empty() {
      match parse_acl_value(value) {
        Some(acl) =>
          return Some(SetObjectAcl(lines[1].to_owned(), acl_value(acl)))
        None => ()
      }
    }
  }
  if lines.length() == 4 &&
    lines[0] == "tags" &&
    valid_version_id(lines[1].to_owned()) &&
    lines[3] == "" {
    let tags = tags_json(tags_values(lines[2].to_owned())) catch {
      _ => return None
    }
    return Some(SetObjectTags(lines[1].to_owned(), tags))
  }
  if lines.length() == 3 &&
    lines[0] == "remove-version" &&
    lines[2] == "" &&
    valid_upload_id(lines[1].to_owned()) {
    return Some(RemoveVersion(lines[1].to_owned()))
  }
  if lines.length() == 4 &&
    lines[0] == "version" &&
    lines[3] == "" &&
    valid_upload_id(lines[1].to_owned()) &&
    (lines[2] == "-" || valid_upload_id(lines[2].to_owned())) {
    return Some(
      PublishVersion(
        lines[1].to_owned(),
        if lines[2] == "-" {
          None
        } else {
          Some(lines[2].to_owned())
        },
      ),
    )
  }
  if lines.length() == 3 &&
    lines[0] == "put" &&
    lines[2] == "" &&
    valid_upload_id(lines[1].to_owned()) {
    Some(ReplaceObject(Some(lines[1].to_owned())))
  } else {
    None
  }
}

///|
async fn sync_directory(path : String) -> Unit {
  let directory = @fs.open(path, mode=ReadOnly)
  defer directory.close()
  directory.sync()
}

///|
async fn recover_object(config : Config, bucket : String, key : String) -> Unit {
  let content = object_file(config, bucket, key)
  let metadata = meta_file(config, bucket, key)
  let journal = content + ".txn"
  if !@fs.exists(journal) {
    return
  }
  let text = read_text(journal)
  let (event, text) = match parse_event_journal(text) {
    Some(pair) => pair
    None => raise Failure("Invalid event journal: \{journal}")
  }
  let transaction = match parse_transaction(text) {
    Some(transaction) => transaction
    None => raise Failure("Invalid storage transaction: \{journal}")
  }
  let inventory_valid = config.inventory_valid
  config.inventory_valid = false
  match transaction {
    SetObjectAcl(id, value) =>
      apply_acl_transaction(config, bucket, key, id, value)
    SetObjectTags(id, tags) =>
      apply_tags_transaction(config, bucket, key, id, tags)
    PublishVersion(storage, _) =>
      apply_version_transaction(config, bucket, key, storage, remove=false)
    RemoveVersion(storage) =>
      apply_version_transaction(config, bucket, key, storage, remove=true)
    ReplaceObject(_) => {
      for path in [content, metadata] {
        if !@fs.exists(path + ".pending") && !@fs.exists(path) {
          raise Failure("Missing transaction data: \{path}")
        }
      }
      for path in [content, metadata] {
        if @fs.exists(path + ".pending") {
          @fs.rename(path + ".pending", path, replace=true)
        }
      }
      let parts = object_parts_file(config, bucket, key)
      if @fs.exists(parts + ".pending") {
        @fs.rename(parts + ".pending", parts, replace=true)
      } else {
        @fs.remove(parts, allow_missing=true)
      }
    }
    RemoveObject => {
      @fs.remove(content, allow_missing=true)
      @fs.remove(metadata, allow_missing=true)
      @fs.remove(object_parts_file(config, bucket, key), allow_missing=true)
    }
  }
  sync_directory(objects_dir(config, bucket))
  if event is Some(id) {
    preserve_event(config, bucket, key, id)
  }
  let upload = match transaction {
    ReplaceObject(upload) | PublishVersion(_, upload) => upload
    _ => None
  }
  if upload is Some(id) {
    let uploads = bucket_dir(config, bucket) + "/.uploads"
    if @fs.exists(upload_dir(config, bucket, id)) {
      @fs.rmdir(upload_dir(config, bucket, id), recursive=true)
    }
    if @fs.exists(uploads) {
      sync_directory(uploads)
    }
  }
  inventory_update_key(config, bucket, key)
  if upload is Some(id) {
    inventory_update_upload(config, bucket, id)
  }
  @fs.remove(journal)
  sync_directory(objects_dir(config, bucket))
  if event is Some(id) {
    release_event(config, id)
  }
  config.inventory_valid = inventory_valid
}

///|
async fn prepare_object(config : Config, bucket : String, key : String) -> Unit {
  recover_object(config, bucket, key)
  ensure_key_mapping(config, bucket, key)
  for
    path in [
      object_file(config, bucket, key) + ".pending",
      meta_file(config, bucket, key) + ".pending",
      object_file(config, bucket, key) + ".txn.tmp",
      object_file(config, bucket, key) + ".event.pending",
      object_parts_file(config, bucket, key) + ".pending",
    ] {
    @fs.remove(path, allow_missing=true)
  }
}

///|
async fn publish_transaction(
  config : Config,
  bucket : String,
  key : String,
  text : String,
  event? : QueuedEvent,
) -> Unit {
  let journal = object_file(config, bucket, key) + ".txn"
  let text = match event {
    Some(event) => {
      stage_event(config, bucket, key, event)
      "event\n" + event.id + "\n" + text
    }
    None => text
  }
  sync_directory(objects_dir(config, bucket))
  @fs.write_file(journal + ".tmp", text, sync=Full)
  @fs.rename(journal + ".tmp", journal, replace=true)
  sync_directory(objects_dir(config, bucket))
  recover_object(config, bucket, key)
}

///|
async fn commit_object(
  config : Config,
  bucket : String,
  key : String,
  etag : String,
  content_type : String,
  user_metadata~ : String = "",
  tags~ : String = "",
  acl~ : String = "",
  http_metadata~ : ObjectHttpMetadata = empty_object_http_metadata(),
  object_checksum~ : ObjectChecksum = empty_object_checksum(),
  parts~ : Array[ObjectPart] = [],
  upload_id? : String,
  event_name~ : String = "ObjectCreated:Put",
) -> String? {
  if !valid_object_checksum(object_checksum) {
    raise Failure("Invalid object checksum")
  }
  if versioning_status(config, bucket) != "" {
    return Some(
      commit_version(
        config,
        bucket,
        key,
        etag,
        content_type,
        user_metadata~,
        tags~,
        acl~,
        http_metadata~,
        object_checksum~,
        parts~,
        upload_id?,
        event_name~,
      ),
    )
  }
  @fs.write_file(
    object_parts_file(config, bucket, key) + ".pending",
    object_parts_record(etag, parts),
    sync=Full,
  )
  @fs.write_file(
    meta_file(config, bucket, key) + ".pending",
    "etag=" +
    etag +
    "\ncontent-type=" +
    content_type +
    "\n" +
    user_metadata_record(user_metadata) +
    tags_record(tags) +
    acl_record(acl) +
    object_http_metadata_record(http_metadata) +
    checksum_record(
      content_sha256(object_file(config, bucket, key) + ".pending"),
    ) +
    object_checksum_record(object_checksum),
    sync=Full,
  )
  let journal = match upload_id {
    Some(id) => "put\n" + id + "\n"
    None => "put\n"
  }
  let event = if config.webhook_url is Some(_) {
    object_event(
      config,
      bucket,
      key,
      event_name,
      None,
      etag,
      @fs.file_size(object_file(config, bucket, key) + ".pending"),
    )
  } else {
    None
  }
  publish_transaction(config, bucket, key, journal, event?)
  None
}

///|
async fn recover_bucket(config : Config, bucket : String) -> Unit {
  let directory = objects_dir(config, bucket)
  if !@fs.exists(directory) {
    return
  }
  @fs.remove(bucket_dir(config, bucket) + "/.cors.tmp", allow_missing=true)
  @fs.remove(bucket_dir(config, bucket) + "/.policy.tmp", allow_missing=true)
  @fs.remove(bucket_dir(config, bucket) + "/.acl.tmp", allow_missing=true)
  @fs.remove(
    bucket_dir(config, bucket) + "/.bucket-tags.tmp",
    allow_missing=true,
  )
  ignore(load_bucket_policy(config, bucket))
  ignore(load_bucket_acl(config, bucket))
  ignore(load_bucket_tags(config, bucket))
  @fs.remove(
    bucket_dir(config, bucket) + "/.versioning.tmp",
    allow_missing=true,
  )
  let abandoned : Array[String] = []
  let mappings = bucket_dir(config, bucket) + "/.keys"
  if @fs.exists(mappings) {
    for entry in @fs.readdir(mappings, include_hidden=true) {
      if entry.has_suffix(".tmp") {
        @fs.remove(mappings + "/" + entry)
      } else {
        ignore(storage_key(config, bucket, entry))
      }
    }
  }
  for entry in @fs.readdir(directory, include_hidden=false) {
    if entry.has_suffix(".object.txn") {
      let encoded = entry[:entry.length() - 11].to_owned()
      let key = storage_key(config, bucket, encoded)
      recover_object(config, bucket, key)
    } else if entry.has_suffix(".object.pending") ||
      entry.has_suffix(".meta.pending") ||
      entry.has_suffix(".object.txn.tmp") ||
      entry.has_suffix(".object.tmp") ||
      entry.has_suffix(".meta.tmp") {
      abandoned.push(directory + "/" + entry)
    } else if entry.has_suffix(".object.event.pending") {
      abandoned.push(directory + "/" + entry)
    } else if entry.has_suffix(".meta.tags.tmp") {
      abandoned.push(directory + "/" + entry)
    } else if entry.has_suffix(".meta.acl.tmp") {
      abandoned.push(directory + "/" + entry)
    } else if entry.has_suffix(".parts.pending") {
      abandoned.push(directory + "/" + entry)
    } else if entry.has_suffix(".parts") {
      let encoded = entry[:entry.length() - 6].to_owned()
      if !@fs.exists(directory + "/" + encoded + ".meta") ||
        !@fs.exists(directory + "/" + encoded + ".object") {
        abandoned.push(directory + "/" + entry)
      }
    }
  }
  for path in abandoned {
    @fs.remove(path, allow_missing=true)
  }
  for entry in @fs.readdir(directory, include_hidden=false) {
    if entry.has_suffix(".meta") {
      ignore(stored_user_metadata(directory + "/" + entry))
      ignore(stored_tags(directory + "/" + entry))
      let text = read_text(directory + "/" + entry)
      ignore(stored_acl(text))
      ignore(stored_checksum(text))
      ignore(stored_object_http_metadata(text))
      let encoded = entry[:entry.length() - 5].to_owned()
      let parts = directory + "/" + encoded + ".parts"
      if @fs.exists(parts) {
        ignore(
          read_object_parts(
            parts,
            meta_value(text, "etag"),
            @fs.file_size(directory + "/" + encoded + ".object"),
          ),
        )
      }
    }
  }
  let uploads = bucket_dir(config, bucket) + "/.uploads"
  if @fs.exists(uploads) {
    for id in @fs.readdir(uploads, include_hidden=false) {
      if valid_upload_id(id) && @fs.exists(uploads + "/" + id + "/manifest") {
        let manifest = uploads + "/" + id + "/manifest"
        ignore(stored_user_metadata(manifest))
        ignore(stored_tags(manifest))
        ignore(stored_acl(read_text(manifest)))
        ignore(stored_object_http_metadata(read_text(manifest)))
      }
    }
  }
  if !abandoned.is_empty() {
    sync_directory(directory)
  }
  let history = bucket_dir(config, bucket) + "/.versions"
  if @fs.exists(history) {
    if versioning_status(config, bucket).is_empty() {
      raise Failure("Version history without bucket configuration")
    }
    for encoded in @fs.readdir(history, include_hidden=false) {
      let key = storage_key(config, bucket, encoded)
      let pending = version_dir(config, bucket, key) + "/.pending"
      if @fs.exists(pending) {
        @fs.rmdir(pending, recursive=true)
      }
      let versions = object_versions(config, bucket, key)
      for version in versions {
        if !version.marker {
          let parts = version_dir(config, bucket, key) +
            "/" +
            version.storage +
            "/parts"
          if @fs.exists(parts) {
            ignore(read_object_parts(parts, version.etag, version.size))
          }
        }
        @fs.remove(
          version_dir(config, bucket, key) +
          "/" +
          version.storage +
          "/record.tags.tmp",
          allow_missing=true,
        )
        @fs.remove(
          version_dir(config, bucket, key) +
          "/" +
          version.storage +
          "/record.acl.tmp",
          allow_missing=true,
        )
      }
      if versions.filter(version => version.id == "null").length() > 1 {
        raise Failure("Duplicate null version without a recovery journal")
      }
    }
  }
}

///|
async fn recover_storage(config : Config) -> Unit {
  for name in @fs.readdir(config.root, include_hidden=true) {
    if name.has_prefix(".request-") && name.has_suffix(".tmp") {
      let identifier = name[9:name.length() - 4]
      if range_number(identifier) is None ||
        @fs.kind(config.root + "/" + name, follow_symlink=false) != Regular {
        raise Failure("Invalid request staging file")
      }
      @fs.remove(config.root + "/" + name)
    }
  }
  for bucket in @fs.readdir(config.root, include_hidden=false) {
    if @core.valid_bucket_name(bucket) {
      recover_bucket(config, bucket)
    }
  }
}
