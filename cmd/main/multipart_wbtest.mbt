///|
test "multipart completion XML accepts SDK layouts and validates structure" {
  let etag = "d41d8cd98f00b204e9800998ecf8427e"
  assert_eq(
    parse_completed_parts(
      "<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>\"" +
      etag +
      "\"</ETag></Part></CompleteMultipartUpload>",
    ),
    Some([{ number: 1, etag, checksum_algorithm: "", checksum: "", }]),
  )
  assert_eq(
    parse_completed_parts(
      "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<CompleteMultipartUpload xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">\n<Part><ETag>&quot;" +
      etag +
      "&quot;</ETag><PartNumber>10000</PartNumber></Part>\n</CompleteMultipartUpload>",
    ),
    Some([{ number: 10000, etag, checksum_algorithm: "", checksum: "", }]),
  )
  let checksum = "47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU="
  assert_eq(
    parse_completed_parts(
      "<CompleteMultipartUpload><Part><ChecksumSHA256>" +
      checksum +
      "</ChecksumSHA256><PartNumber>1</PartNumber><ETag>\"" +
      etag +
      "\"</ETag></Part></CompleteMultipartUpload>",
    ),
    Some([{ number: 1, etag, checksum_algorithm: "SHA256", checksum, }]),
  )
  let crc32c = "CuoiEA=="
  assert_eq(
    parse_completed_parts(
      "<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>\"" +
      etag +
      "\"</ETag><ChecksumCRC32C>" +
      crc32c +
      "</ChecksumCRC32C></Part></CompleteMultipartUpload>",
    ),
    Some([{ number: 1, etag, checksum_algorithm: "CRC32C", checksum: crc32c, }]),
  )
  let crc64nvme = "rosUhgp5mIg="
  assert_eq(
    parse_completed_parts(
      "<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>\"" +
      etag +
      "\"</ETag><ChecksumCRC64NVME>" +
      crc64nvme +
      "</ChecksumCRC64NVME></Part></CompleteMultipartUpload>",
    ),
    Some([
      { number: 1, etag, checksum_algorithm: "CRC64NVME", checksum: crc64nvme, },
    ]),
  )
  for
    text in [
      "",
      "<CompleteMultipartUpload/>",
      "<CompleteMultipartUpload></CompleteMultipartUpload>",
      "<CompleteMultipartUpload><Part><PartNumber>1</PartNumber></Part></CompleteMultipartUpload>",
      "<CompleteMultipartUpload><Part><PartNumber>0</PartNumber><ETag>" +
      etag +
      "</ETag></Part></CompleteMultipartUpload>",
      "<CompleteMultipartUpload><Part><PartNumber>10001</PartNumber><ETag>" +
      etag +
      "</ETag></Part></CompleteMultipartUpload>",
      "<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><PartNumber>2</PartNumber></Part></CompleteMultipartUpload>",
      "<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>bad</ETag></Part></CompleteMultipartUpload>",
      "<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>" +
      etag +
      "</ETag><Extra/></Part></CompleteMultipartUpload>",
      "<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>" +
      etag +
      "</ETag><ChecksumSHA256>bad</ChecksumSHA256></Part></CompleteMultipartUpload>",
      "<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>" +
      etag +
      "</ETag><ChecksumSHA256></ChecksumSHA256></Part></CompleteMultipartUpload>",
      "<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>" +
      etag +
      "</ETag><ChecksumCRC32>" +
      checksum +
      "</ChecksumCRC32></Part></CompleteMultipartUpload>",
      "<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>" +
      etag +
      "</ETag><ChecksumCRC32C>" +
      checksum +
      "</ChecksumCRC32C></Part></CompleteMultipartUpload>",
      "<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>" +
      etag +
      "</ETag><ChecksumCRC64NVME>" +
      checksum +
      "</ChecksumCRC64NVME></Part></CompleteMultipartUpload>",
      "<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>" +
      etag +
      "</ETag><ChecksumSHA256>" +
      checksum +
      "</ChecksumSHA256><ChecksumCRC32>AAAAAA==</ChecksumCRC32></Part></CompleteMultipartUpload>",
      "<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>" +
      etag +
      "</ETag><ChecksumCRC32C>AAAAAA==</ChecksumCRC32C><ChecksumCRC32>AAAAAA==</ChecksumCRC32></Part></CompleteMultipartUpload>",
      "<!DOCTYPE x><CompleteMultipartUpload></CompleteMultipartUpload>",
    ] {
    assert_eq(parse_completed_parts(text), None)
  }
}

///|
test "multipart checksum types default legacy manifests and reject unsupported combinations" {
  assert_eq(stored_checksum_type("", "CRC32"), "COMPOSITE")
  assert_eq(stored_checksum_type("", "CRC64NVME"), "FULL_OBJECT")
  assert_eq(
    stored_checksum_type("checksum-type=FULL_OBJECT\n", "CRC32"),
    "FULL_OBJECT",
  )
  assert_eq(
    stored_checksum_type("checksum-type=FULL_OBJECT\n", "CRC64NVME"),
    "FULL_OBJECT",
  )
  assert_eq(
    stored_checksum_type("checksum-type=COMPOSITE\n", "SHA256"),
    "COMPOSITE",
  )
  for
    pair in [
      ("checksum-type=COMPOSITE\n", "CRC64NVME"),
      ("checksum-type=FULL_OBJECT\n", "SHA256"),
      ("checksum-type=FULL_OBJECT\n", ""),
      ("checksum-type=PART\n", "CRC32"),
    ] {
    let (text, algorithm) = pair
    let raised = try {
      ignore(stored_checksum_type(text, algorithm))
      false
    } catch {
      _ => true
    }
    assert_true(raised)
  }
}

///|
test "upload identifiers cannot escape the upload directory" {
  assert_true(
    valid_upload_id(
      "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
    ),
  )
  for
    value in [
      "", "../objects", "/tmp", "123", "G123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
    ] {
    assert_false(valid_upload_id(value))
  }
}
