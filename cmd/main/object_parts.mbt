///|
#derive(Eq, Debug)
struct ObjectPart {
  number : Int32
  etag : String
  size : Int64
  checksum_algorithm : String
  checksum : String
}

///|
fn valid_part_checksum(algorithm : String, value : String) -> Bool {
  let expected = if algorithm == "SHA256" {
    32
  } else if algorithm == "CRC32" || algorithm == "CRC32C" {
    4
  } else {
    return false
  }
  let bytes = @base64.decode(value) catch { _ => return false }
  bytes.length() == expected && @base64.encode(bytes.clamped_view()) == value
}

///|
fn object_parts_file(config : Config, bucket : String, key : String) -> String {
  objects_dir(config, bucket) + "/" + storage_filename(key) + ".parts"
}

///|
fn version_parts_file(
  config : Config,
  bucket : String,
  key : String,
  storage : String,
) -> String {
  version_dir(config, bucket, key) + "/" + storage + "/parts"
}

///|
fn object_parts_record(etag : String, parts : Array[ObjectPart]) -> String {
  let mut text = "etag=" + etag + "\n"
  for part in parts {
    text += part.number.to_string() +
      " " +
      part.etag +
      " " +
      part.size.to_string()
    if !part.checksum_algorithm.is_empty() {
      text += " " + part.checksum_algorithm + " " + part.checksum
    }
    text += "\n"
  }
  text
}

///|
fn parse_object_parts_record(text : String) -> (String, Array[ObjectPart])? {
  let lines = text.split("\n").to_array()
  if lines.is_empty() || !lines[0].has_prefix("etag=") {
    return None
  }
  let etag = lines[0][5:].to_owned()
  if !valid_version_etag(etag) {
    return None
  }
  let parts : Array[ObjectPart] = []
  let mut previous = 0
  let mut algorithm = ""
  for index in 1..<lines.length() {
    let line = lines[index]
    if line.is_empty() {
      if index + 1 == lines.length() {
        continue
      }
      return None
    }
    let columns = line.split(" ").to_array()
    if columns.length() != 3 && columns.length() != 5 {
      return None
    }
    let number = match parse_list_number(Some(columns[0].to_owned()), 0) {
      Some(number) if number >= 1 &&
        number <= 10000 &&
        number > previous &&
        number.to_string() == columns[0].to_owned() => number
      _ => return None
    }
    let part_etag = columns[1].to_owned()
    if !valid_md5_etag(part_etag) {
      return None
    }
    let size = match version_number(columns[2].to_owned()) {
      Some(size) if size >= 0L => size
      _ => return None
    }
    let (checksum_algorithm, checksum) = if columns.length() == 5 {
      let checksum_algorithm = columns[3].to_owned()
      let checksum = columns[4].to_owned()
      if !valid_part_checksum(checksum_algorithm, checksum) ||
        (!algorithm.is_empty() && algorithm != checksum_algorithm) {
        return None
      }
      algorithm = checksum_algorithm
      (checksum_algorithm, checksum)
    } else {
      if !algorithm.is_empty() {
        return None
      }
      ("", "")
    }
    parts.push({ number, etag: part_etag, size, checksum_algorithm, checksum, })
    previous = number
  }
  if !parts.is_empty() {
    let first = parts[0].checksum_algorithm
    if parts.any(part => part.checksum_algorithm != first) {
      return None
    }
  }
  Some((etag, parts))
}

///|
fn etag_parts_count(etag : String) -> Int32? {
  match etag.split_once("-") {
    Some((_, count)) =>
      match parse_list_number(Some(count.to_owned()), 0) {
        Some(value) if value >= 1 && value <= 10000 => Some(value)
        _ => None
      }
    None => Some(1)
  }
}

///|
fn valid_object_parts(
  etag : String,
  object_size : Int64,
  parts : Array[ObjectPart],
) -> Bool {
  let count = match etag_parts_count(etag) {
    Some(count) => count
    None => return false
  }
  if (etag.contains("-") && parts.length() != count) ||
    (!etag.contains("-") && !parts.is_empty()) {
    return false
  }
  let mut total = 0L
  for part in parts {
    if part.size > 9223372036854775807L - total {
      return false
    }
    total += part.size
  }
  if etag.contains("-") {
    total == object_size
  } else {
    true
  }
}

///|
async fn read_object_parts(
  path : String,
  etag : String,
  object_size : Int64,
) -> Array[ObjectPart]? {
  if !@fs.exists(path) {
    return None
  }
  if @fs.file_size(path) > 2097152L {
    raise Failure("Object parts record exceeds 2 MiB")
  }
  let text = @utf8.decode(@fs.read_file(path).binary().clamped_view())
  let (stored_etag, parts) = match parse_object_parts_record(text) {
    Some(value) => value
    None => raise Failure("Invalid object parts record")
  }
  if stored_etag != etag || !valid_object_parts(etag, object_size, parts) {
    raise Failure("Object parts record does not match its content")
  }
  Some(parts)
}

///|
async fn stored_version_parts(
  config : Config,
  bucket : String,
  key : String,
  version : ObjectVersion,
) -> Array[ObjectPart] {
  let path = if version.storage.is_empty() {
    object_parts_file(config, bucket, key)
  } else {
    version_parts_file(config, bucket, key, version.storage)
  }
  match read_object_parts(path, version.etag, version.size) {
    Some(parts) => parts
    None => []
  }
}

///|
fn paginate_object_parts(
  parts : Array[ObjectPart],
  marker : Int32,
  maximum : Int32,
) -> (Array[ObjectPart], Bool, Int32) {
  let matching = parts.filter(part => part.number > marker)
  let count = if maximum < matching.length() {
    maximum
  } else {
    matching.length()
  }
  let selected : Array[ObjectPart] = []
  for index in 0..<count {
    selected.push(matching[index])
  }
  let truncated = maximum > 0 && count < matching.length()
  let next = if count == 0 { marker } else { matching[count - 1].number }
  (selected, truncated, next)
}
