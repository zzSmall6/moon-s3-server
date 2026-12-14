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
