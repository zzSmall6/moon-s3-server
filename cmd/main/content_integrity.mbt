///|
async fn content_sha256(path : String) -> String {
  let source = @fs.open(path, mode=ReadOnly)
  defer source.close()
  let digest = @crypto.SHA256::new()
  while source.read_some(max_len=65536) is Some(chunk) {
    digest.update(chunk)
  }
  @crypto.bytes_to_hex_string(digest.finalize())
}

///|
#derive(Eq, Debug)
struct ObjectChecksum {
  algorithm : String
  value : String
  checksum_type : String
}

///|
fn empty_object_checksum() -> ObjectChecksum {
  { algorithm: "", value: "", checksum_type: "", }
}

///|
fn valid_object_checksum_algorithm(algorithm : String) -> Bool {
  algorithm == "SHA256" ||
  algorithm == "CRC32" ||
  algorithm == "CRC32C" ||
  algorithm == "CRC64NVME"
}

///|
fn valid_object_checksum_type(checksum_type : String) -> Bool {
  checksum_type == "FULL_OBJECT" || checksum_type == "COMPOSITE"
}

///|
fn valid_multipart_checksum_type(
  algorithm : String,
  checksum_type : String,
) -> Bool {
  if !valid_object_checksum_algorithm(algorithm) ||
    !valid_object_checksum_type(checksum_type) {
    false
  } else if algorithm == "CRC64NVME" {
    checksum_type == "FULL_OBJECT"
  } else if algorithm == "SHA256" {
    checksum_type == "COMPOSITE"
  } else {
    true
  }
}

///|
fn default_multipart_checksum_type(algorithm : String) -> String {
  if algorithm == "CRC64NVME" {
    "FULL_OBJECT"
  } else {
    "COMPOSITE"
  }
}

///|
fn valid_object_checksum_value(algorithm : String, value : String) -> Bool {
  let expected = if algorithm == "SHA256" {
    32
  } else if algorithm == "CRC32" || algorithm == "CRC32C" {
    4
  } else if algorithm == "CRC64NVME" {
    8
  } else {
    return false
  }
  let bytes = @base64.decode(value) catch { _ => return false }
  bytes.length() == expected && @base64.encode(bytes.clamped_view()) == value
}

///|
fn valid_object_checksum(checksum : ObjectChecksum) -> Bool {
  if checksum.algorithm.is_empty() {
    return checksum.value.is_empty() && checksum.checksum_type.is_empty()
  }
  valid_object_checksum_algorithm(checksum.algorithm) &&
  valid_object_checksum_value(checksum.algorithm, checksum.value) &&
  valid_object_checksum_type(checksum.checksum_type) &&
  (checksum.algorithm != "CRC64NVME" || checksum.checksum_type == "FULL_OBJECT")
}

///|
fn object_checksum_record(checksum : ObjectChecksum) -> String {
  if checksum.algorithm.is_empty() {
    ""
  } else {
    "checksum-algorithm=" +
    checksum.algorithm +
    "\nchecksum-value=" +
    checksum.value +
    "\nchecksum-type=" +
    checksum.checksum_type +
    "\n"
  }
}

///|
fn stored_object_checksum(text : String) -> ObjectChecksum raise {
  let mut algorithm = ""
  let mut value = ""
  let mut checksum_type = ""
  let mut saw_algorithm = false
  let mut saw_value = false
  let mut saw_type = false
  for line in text.split("\n") {
    let (name, field_value) = match line.split_once("=") {
      Some(pair) => pair
      None => continue
    }
    if name == "checksum-algorithm" {
      if saw_algorithm {
        raise Failure("Duplicate object checksum algorithm")
      }
      saw_algorithm = true
      algorithm = field_value.to_owned()
    } else if name == "checksum-value" {
      if saw_value {
        raise Failure("Duplicate object checksum value")
      }
      saw_value = true
      value = field_value.to_owned()
    } else if name == "checksum-type" {
      if saw_type {
        raise Failure("Duplicate object checksum type")
      }
      saw_type = true
      checksum_type = field_value.to_owned()
    }
  }
  let checksum : ObjectChecksum = { algorithm, value, checksum_type, }
  if (saw_algorithm || saw_value || saw_type) &&
    (
      !saw_algorithm ||
      !saw_value ||
      !saw_type ||
      !valid_object_checksum(checksum)
    ) {
    raise Failure("Invalid object checksum record")
  }
  checksum
}

///|
fn object_checksum_xml_name(algorithm : String) -> String {
  if algorithm == "SHA256" {
    "ChecksumSHA256"
  } else if algorithm == "CRC32C" {
    "ChecksumCRC32C"
  } else if algorithm == "CRC64NVME" {
    "ChecksumCRC64NVME"
  } else {
    "ChecksumCRC32"
  }
}

///|
fn object_checksum_header_name(algorithm : String) -> String {
  "x-amz-checksum-" + algorithm.to_lower()
}

///|
fn bytes_object_checksum(algorithm : String, body : Bytes) -> String {
  if algorithm == "SHA256" {
    bytes_sha256_base64(body)
  } else if algorithm == "CRC32" {
    bytes_crc32_base64(body)
  } else if algorithm == "CRC32C" {
    bytes_crc32c_base64(body)
  } else if algorithm == "CRC64NVME" {
    bytes_crc64nvme_base64(body)
  } else {
    ""
  }
}

///|
fn checksum_record(value : String) -> String {
  if value.is_empty() {
    ""
  } else {
    "sha256=" + value + "\n"
  }
}

///|
fn stored_checksum(text : String) -> String raise {
  let mut result = ""
  let mut found = false
  for line in text.split("\n") {
    if line.strip_prefix("sha256=") is Some(value) {
      if found ||
        value.length() != 64 ||
        !value
        .to_owned()
        .to_array()
        .all(character => {
          (character >= '0' && character <= '9') ||
          (character >= 'a' && character <= 'f')
        }) {
        raise Failure("Invalid content SHA-256 record")
      }
      found = true
      result = value.to_owned()
    }
  }
  result
}
