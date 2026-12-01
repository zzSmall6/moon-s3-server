///|
#borrow(path)
extern "C" fn inventory_open(path : Bytes) -> Int32 = "moon_s3_inventory_open"

///|
#borrow(sql)
extern "C" fn inventory_query(sql : Bytes) -> Bytes = "moon_s3_inventory_query"

///|
extern "C" fn inventory_close() -> Unit = "moon_s3_inventory_close"

///|
fn inventory_sql(sql : String) -> String raise {
  let result = @utf8.decode(
    inventory_query(@utf8.encode(sql + "\u0000")).clamped_view(),
  )
  if result == "!" {
    raise Failure("Inventory database operation failed")
  }
  result
}

///|
fn inventory_key(key : String) -> String {
  @core.key_to_filename(key)
}

///|
async fn inventory_update_key(
  config : Config,
  bucket : String,
  key : String,
) -> Unit {
  if !config.inventory_ready {
    return
  }
  let versions = all_key_versions(config, bucket, key)
  if versions.is_empty() {
    ignore(
      inventory_sql(
        "DELETE FROM objects WHERE bucket='" +
        bucket +
        "' AND key='" +
        inventory_key(key) +
        "';",
      ),
    )
    return
  }
  let mut used = 0L
  for version in versions {
    if !version.marker {
      used += version.size
    }
  }
  let live = !versions.is_empty() && !versions[0].marker
  ignore(
    inventory_sql(
      "INSERT INTO objects(bucket,key,used,live) VALUES ('" +
      bucket +
      "','" +
      inventory_key(key) +
      "'," +
      used.to_string() +
      "," +
      (if live { "1" } else { "0" }) +
      ") ON CONFLICT(bucket,key) DO UPDATE SET used=excluded.used,live=excluded.live;",
    ),
  )
}

///|
async fn inventory_update_upload(
  config : Config,
  bucket : String,
  id : String,
) -> Unit {
  if !config.inventory_ready {
    return
  }
  let size = upload_payload_bytes(config, bucket, id)
  if size == 0L {
    ignore(
      inventory_sql(
        "DELETE FROM uploads WHERE bucket='" + bucket + "' AND id='" + id + "';",
      ),
    )
    return
  }
  ignore(
    inventory_sql(
      "INSERT INTO uploads(bucket,id,used) VALUES ('" +
      bucket +
      "','" +
      id +
      "'," +
      size.to_string() +
      ") ON CONFLICT(bucket,id) DO UPDATE SET used=excluded.used;",
    ),
  )
}

///|
async fn inventory_rebuild(config : Config) -> Unit {
  config.inventory_valid = false
  config.inventory_ready = false
  for bucket in @fs.readdir(config.root, include_hidden=false) {
    if @core.valid_bucket_name(bucket) {
      recover_bucket(config, bucket)
    }
  }
  config.inventory_ready = true
  ignore(inventory_sql("ROLLBACK;")) catch {
    _ => ()
  }
  ignore(
    inventory_sql(
      "BEGIN; DELETE FROM objects; DELETE FROM uploads; DELETE FROM totals;",
    ),
  )
  for bucket in @fs.readdir(config.root, include_hidden=false) {
    if !@core.valid_bucket_name(bucket) ||
      !@fs.exists(objects_dir(config, bucket)) {
      continue
    }
    for entry in @fs.readdir(objects_dir(config, bucket), include_hidden=false) {
      if entry.has_suffix(".object") {
        inventory_update_key(
          config,
          bucket,
          storage_key(config, bucket, entry[:entry.length() - 7].to_owned()),
        )
      }
    }
    let history = bucket_dir(config, bucket) + "/.versions"
    if @fs.exists(history) {
      for entry in @fs.readdir(history, include_hidden=false) {
        inventory_update_key(config, bucket, storage_key(config, bucket, entry))
      }
    }
    let uploads = bucket_dir(config, bucket) + "/.uploads"
    if @fs.exists(uploads) {
      for id in @fs.readdir(uploads, include_hidden=false) {
        if valid_upload_id(id) {
          inventory_update_upload(config, bucket, id)
        }
      }
    }
  }
  ignore(inventory_sql("COMMIT;"))
  config.inventory_valid = true
}

///|
async fn inventory_ensure(config : Config) -> Unit {
  if !config.inventory_valid {
    inventory_rebuild(config)
  }
}

///|
async fn inventory_start(config : Config) -> Unit {
  let directory = config.root + "/.inventory"
  if @fs.exists(directory) &&
    @fs.kind(directory, follow_symlink=false) != Directory {
    raise Failure("Inventory path must be a directory")
  }
  @fs.mkdir(directory, allow_exist=true)
  for entry in @fs.readdir(directory, include_hidden=true) {
    if ![
        "index.sqlite", "index.sqlite-journal", "index.sqlite-wal", "index.sqlite-shm",
      ].contains(entry) ||
      @fs.kind(directory + "/" + entry, follow_symlink=false) != Regular {
      raise Failure("Invalid derived inventory file")
    }
    @fs.remove(directory + "/" + entry)
  }
  if inventory_open(@utf8.encode(directory + "/index.sqlite\u0000")) != 0 {
    raise Failure("Cannot open inventory; libsqlite3.so.0 is required")
  }
  ignore(
    inventory_sql(
      "PRAGMA journal_mode=DELETE; PRAGMA synchronous=FULL; PRAGMA cache_size=-1024; PRAGMA temp_store=FILE; CREATE TABLE totals(bucket TEXT PRIMARY KEY,used INTEGER NOT NULL); CREATE TABLE objects(bucket TEXT,key TEXT,used INTEGER NOT NULL,live INTEGER NOT NULL,PRIMARY KEY(bucket,key)); CREATE INDEX live_keys ON objects(bucket,live,key); CREATE TABLE uploads(bucket TEXT,id TEXT,used INTEGER NOT NULL,PRIMARY KEY(bucket,id)); CREATE TRIGGER objects_insert AFTER INSERT ON objects BEGIN INSERT INTO totals VALUES(new.bucket,new.used) ON CONFLICT(bucket) DO UPDATE SET used=used+new.used; END; CREATE TRIGGER objects_update AFTER UPDATE ON objects BEGIN UPDATE totals SET used=used+new.used-old.used WHERE bucket=new.bucket; END; CREATE TRIGGER objects_delete AFTER DELETE ON objects BEGIN UPDATE totals SET used=used-old.used WHERE bucket=old.bucket; END; CREATE TRIGGER uploads_insert AFTER INSERT ON uploads BEGIN INSERT INTO totals VALUES(new.bucket,new.used) ON CONFLICT(bucket) DO UPDATE SET used=used+new.used; END; CREATE TRIGGER uploads_update AFTER UPDATE ON uploads BEGIN UPDATE totals SET used=used+new.used-old.used WHERE bucket=new.bucket; END; CREATE TRIGGER uploads_delete AFTER DELETE ON uploads BEGIN UPDATE totals SET used=used-old.used WHERE bucket=old.bucket; END;",
    ),
  )
  inventory_rebuild(config)
}

///|
async fn inventory_page(
  config : Config,
  bucket : String,
  prefix : String,
  after : String,
  skip_group : String?,
) -> Array[String] {
  inventory_ensure(config)
  let lower = inventory_key(prefix)
  let after = inventory_key(after)
  let exclusion = match skip_group {
    Some(group) => " AND key>='" + inventory_key(group) + "g'"
    None => ""
  }
  let text = inventory_sql(
    "SELECT key FROM objects WHERE bucket='" +
    bucket +
    "' AND live=1 AND key>='" +
    lower +
    "' AND key<'" +
    lower +
    "g' AND key>'" +
    after +
    "'" +
    exclusion +
    " ORDER BY key LIMIT 128;",
  )
  let keys : Array[String] = []
  for line in text.split("\n") {
    if !line.is_empty() {
      keys.push(@core.filename_to_key(line.to_owned()).unwrap())
    }
  }
  keys
}
