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
