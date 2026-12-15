///|
test "object parts records round trip canonical multipart metadata" {
  let etag = "0123456789abcdef0123456789abcdef-2"
  let parts : Array[ObjectPart] = [
    {
      number: 1,
      etag: "11111111111111111111111111111111",
      size: 5242880L,
      checksum_algorithm: "SHA256",
      checksum: "47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=",
    },
    {
      number: 2,
      etag: "22222222222222222222222222222222",
      size: 3L,
      checksum_algorithm: "SHA256",
      checksum: "47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=",
    },
  ]
  let text = object_parts_record(etag, parts)
  let (decoded_etag, decoded) = parse_object_parts_record(text).unwrap()
  assert_eq(decoded_etag, etag)
  assert_eq(decoded.length(), 2)
  assert_eq(decoded[0].number, 1)
  assert_eq(decoded[0].size, 5242880L)
  assert_eq(decoded[1].number, 2)
  assert_eq(decoded[1].etag, "22222222222222222222222222222222")
  assert_eq(decoded[1].checksum_algorithm, "SHA256")
  assert_eq(decoded[1].checksum, "47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=")
  assert_true(valid_object_parts(etag, 5242883L, decoded))

  let (selected, truncated, next) = paginate_object_parts(decoded, 0, 1)
  assert_eq(selected.length(), 1)
  assert_eq(selected[0].number, 1)
  assert_true(truncated)
  assert_eq(next, 1)
  let (selected, truncated, next) = paginate_object_parts(decoded, 1, 1)
  assert_eq(selected.length(), 1)
  assert_eq(selected[0].number, 2)
  assert_false(truncated)
  assert_eq(next, 2)
}

///|
test "object parts records reject non-canonical or inconsistent metadata" {
  let etag = "0123456789abcdef0123456789abcdef-2"
  for
    text in [
      "etag=" +
      etag +
      "\n1 11111111111111111111111111111111 1\n1 22222222222222222222222222222222 2\n",
      "etag=" +
      etag +
      "\n2 11111111111111111111111111111111 1\n1 22222222222222222222222222222222 2\n",
      "etag=" + etag + "\n01 11111111111111111111111111111111 1\n",
      "etag=" + etag + "\n1 11111111111111111111111111111111 01\n",
      "etag=" +
      etag +
      "\n1 11111111111111111111111111111111 1\n\n2 22222222222222222222222222222222 2\n",
      "etag=" +
      etag +
      "\n1 11111111111111111111111111111111-1 1\n2 22222222222222222222222222222222 2\n",
      "etag=invalid\n1 11111111111111111111111111111111 1\n",
      "etag=" + etag + "\n1 11111111111111111111111111111111 1 SHA256 bad\n",
      "etag=" +
      etag +
      "\n1 11111111111111111111111111111111 1 CRC32 47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=\n",
      "etag=" +
      etag +
      "\n1 11111111111111111111111111111111 1 SHA256 47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=\n2 22222222222222222222222222222222 2\n",
      "etag=" +
      etag +
      "\n1 11111111111111111111111111111111 1\n2 22222222222222222222222222222222 2 SHA256 47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=\n",
    ] {
    assert_true(parse_object_parts_record(text) is None)
  }
  let parts : Array[ObjectPart] = [
    {
      number: 1,
      etag: "11111111111111111111111111111111",
      size: 5242880L,
      checksum_algorithm: "",
      checksum: "",
    },
  ]
  assert_false(valid_object_parts(etag, 5242880L, parts))
  assert_false(
    valid_object_parts("0123456789abcdef0123456789abcdef", 5242880L, parts),
  )
  assert_true(
    valid_object_parts("0123456789abcdef0123456789abcdef", 5242880L, []),
  )
}

///|
test "object parts records keep legacy rows without checksums" {
  let etag = "0123456789abcdef0123456789abcdef-2"
  let text = "etag=" +
    etag +
    "\n1 11111111111111111111111111111111 5242880\n2 22222222222222222222222222222222 3\n"
  let (decoded_etag, decoded) = parse_object_parts_record(text).unwrap()
  assert_eq(decoded_etag, etag)
  assert_eq(decoded[0].checksum_algorithm, "")
  assert_eq(decoded[0].checksum, "")
  assert_true(valid_object_parts(etag, 5242883L, decoded))
}

///|
test "object parts records accept CRC32C checksums" {
  let etag = "0123456789abcdef0123456789abcdef-1"
  let checksum = "CuoiEA=="
  let parts : Array[ObjectPart] = [
    {
      number: 1,
      etag: "11111111111111111111111111111111",
      size: 3L,
      checksum_algorithm: "CRC32C",
      checksum,
    },
  ]
  let (decoded_etag, decoded) = parse_object_parts_record(
    object_parts_record(etag, parts),
  ).unwrap()
  assert_eq(decoded_etag, etag)
  assert_eq(decoded[0].checksum_algorithm, "CRC32C")
  assert_eq(decoded[0].checksum, checksum)
  assert_true(valid_object_parts(etag, 3L, decoded))
  assert_false(valid_part_checksum("CRC32C", "CuoiEA"))
}

///|
test "object parts records accept CRC64NVME checksums" {
  let etag = "0123456789abcdef0123456789abcdef-1"
  let checksum = "rosUhgp5mIg="
  let parts : Array[ObjectPart] = [
    {
      number: 1,
      etag: "11111111111111111111111111111111",
      size: 3L,
      checksum_algorithm: "CRC64NVME",
      checksum,
    },
  ]
  let (decoded_etag, decoded) = parse_object_parts_record(
    object_parts_record(etag, parts),
  ).unwrap()
  assert_eq(decoded_etag, etag)
  assert_eq(decoded[0].checksum_algorithm, "CRC64NVME")
  assert_eq(decoded[0].checksum, checksum)
  assert_true(valid_object_parts(etag, 3L, decoded))
  assert_false(valid_part_checksum("CRC64NVME", "CuoiEA=="))
}
