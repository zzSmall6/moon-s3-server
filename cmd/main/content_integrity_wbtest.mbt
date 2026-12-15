///|
test "object checksum records round trip and reject malformed fields" {
  let checksum : ObjectChecksum = {
    algorithm: "CRC32C",
    value: "4waSgw==",
    checksum_type: "FULL_OBJECT",
  }
  assert_true(valid_object_checksum(checksum))
  let text = object_checksum_record(checksum)
  assert_eq(
    stored_object_checksum("sha256=" + "0".repeat(64) + "\n" + text),
    checksum,
  )
  assert_eq(
    stored_object_checksum("sha256=" + "0".repeat(64) + "\n"),
    empty_object_checksum(),
  )
  for
    malformed in [
      "checksum-algorithm=CRC32C\n", "checksum-algorithm=CRC32C\nchecksum-value=4waSgw==\n",
      "checksum-algorithm=CRC32C\nchecksum-value=AAAAAAAAAAA=\nchecksum-type=FULL_OBJECT\n",
      "checksum-algorithm=SHA256\nchecksum-value=4waSgw==\nchecksum-type=FULL_OBJECT\n",
      "checksum-algorithm=CRC32C\nchecksum-value=4waSgw==\nchecksum-type=PART\n",
      "checksum-algorithm=CRC32C\nchecksum-value=4waSgw==\nchecksum-type=FULL_OBJECT\nchecksum-type=COMPOSITE\n",
    ] {
    let raised = try {
      ignore(stored_object_checksum(malformed))
      false
    } catch {
      _ => true
    }
    assert_true(raised)
  }
}

///|
test "CRC64NVME object checksums require FULL_OBJECT and canonical 8-byte values" {
  let checksum : ObjectChecksum = {
    algorithm: "CRC64NVME",
    value: "rosUhgp5mIg=",
    checksum_type: "FULL_OBJECT",
  }
  assert_true(valid_object_checksum(checksum))
  assert_true(valid_object_checksum_value("CRC64NVME", "rosUhgp5mIg="))
  assert_false(valid_object_checksum_value("CRC64NVME", "4waSgw=="))
  let composite : ObjectChecksum = {
    algorithm: "CRC64NVME",
    value: "rosUhgp5mIg=",
    checksum_type: "COMPOSITE",
  }
  assert_false(valid_object_checksum(composite))
  assert_eq(stored_object_checksum(object_checksum_record(checksum)), checksum)
  assert_eq(object_checksum_xml_name("CRC64NVME"), "ChecksumCRC64NVME")
  assert_eq(
    object_checksum_header_name("CRC64NVME"),
    "x-amz-checksum-crc64nvme",
  )
}

///|
test "multipart checksum types default and validate by algorithm" {
  assert_eq(default_multipart_checksum_type("CRC64NVME"), "FULL_OBJECT")
  for algorithm in ["CRC32", "CRC32C", "SHA256"] {
    assert_eq(default_multipart_checksum_type(algorithm), "COMPOSITE")
  }
  assert_true(valid_multipart_checksum_type("CRC64NVME", "FULL_OBJECT"))
  assert_false(valid_multipart_checksum_type("CRC64NVME", "COMPOSITE"))
  assert_true(valid_multipart_checksum_type("SHA256", "COMPOSITE"))
  assert_false(valid_multipart_checksum_type("SHA256", "FULL_OBJECT"))
  for algorithm in ["CRC32", "CRC32C"] {
    assert_true(valid_multipart_checksum_type(algorithm, "FULL_OBJECT"))
    assert_true(valid_multipart_checksum_type(algorithm, "COMPOSITE"))
  }
  assert_false(valid_multipart_checksum_type("SHA1", "COMPOSITE"))
  assert_false(valid_multipart_checksum_type("CRC32", "PART"))
}
