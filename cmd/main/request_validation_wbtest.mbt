///|
test "strict target decoding preserves valid unicode and rejects invalid escapes" {
  assert_eq(
    strict_decode("头像/%E6%96%87%E4%BB%B6.txt"),
    Some("头像/文件.txt"),
  )
  assert_eq(strict_decode("a+b%2Bc"), Some("a+b+c"))
  for value in ["%FF", "%FE", "%C0%AF", "%ED%A0%80", "%", "%2", "%ZZ"] {
    assert_eq(strict_decode(value), None)
  }
  assert_true(valid_target("/bucket/头像?prefix=%E6%96%87"))
  assert_true(!valid_target("/bucket/key?prefix=%FF"))
}

///|
test "long keys have deterministic short storage names without changing legacy names" {
  assert_eq(storage_filename("hello"), "68656c6c6f")
  let short = "a".repeat(117)
  let long = short + "b"
  assert_eq(storage_filename(short), @core.key_to_filename(short))
  assert_eq(
    storage_filename(long),
    "k-" + @core.sha256_hex(@utf8.encode(long).clamped_view()),
  )
  assert_true(valid_object_key("界".repeat(341) + "a"))
  assert_true(!valid_object_key("界".repeat(342)))
}

///|
test "CRC32 uses the S3 big endian Base64 representation" {
  assert_eq(crc32_encoded(crc32_update(0xffffffffU, b"123456789")), "y/Q5Jg==")
  assert_eq(crc32_encoded(crc32_update(0xffffffffU, b"")), "AAAAAA==")
  assert_eq(
    crc32_encoded(crc32_update(crc32_update(0xffffffffU, b"1234"), b"56789")),
    "y/Q5Jg==",
  )
}

///|
test "CRC32C uses the S3 big endian Base64 representation" {
  assert_eq(
    crc32c_encoded(crc32c_update(0xffffffffU, b"123456789")),
    "4waSgw==",
  )
  assert_eq(crc32c_encoded(crc32c_update(0xffffffffU, b"")), "AAAAAA==")
  assert_eq(
    crc32c_encoded(crc32c_update(crc32c_update(0xffffffffU, b"1234"), b"56789")),
    "4waSgw==",
  )
}

///|
test "CRC64NVME uses the S3 big endian Base64 representation" {
  assert_eq(
    crc64nvme_encoded(crc64nvme_update(0xffffffffffffffffUL, b"123456789")),
    "rosUhgp5mIg=",
  )
  assert_eq(
    crc64nvme_encoded(crc64nvme_update(0xffffffffffffffffUL, b"")),
    "AAAAAAAAAAA=",
  )
  assert_eq(
    crc64nvme_encoded(
      crc64nvme_update(
        crc64nvme_update(0xffffffffffffffffUL, b"1234"),
        b"56789",
      ),
    ),
    "rosUhgp5mIg=",
  )
}

///|
test "aws-chunked sizes are bounded hexadecimal frame lengths" {
  assert_eq(parse_aws_chunk_size("0"), Some(0L))
  assert_eq(parse_aws_chunk_size("1a"), Some(26L))
  assert_eq(parse_aws_chunk_size("1A"), Some(26L))
  assert_eq(parse_aws_chunk_size("7fffffff"), Some(2147483647L))
  for value in ["", "-1", "0x10", "g", "10000000000000000"] {
    assert_eq(parse_aws_chunk_size(value), None)
  }
}

///|
test "signed aws-chunked frames require one valid chunk signature" {
  let signature = "a".repeat(64)
  assert_eq(
    parse_signed_aws_chunk_line("1a;chunk-signature=" + signature),
    Some(("1a", signature)),
  )
  for
    value in [
      "1a",
      "1a;",
      "1a;chunk-signature=",
      "1a;chunk-signature=abc",
      "1a;chunk-signature=" + "a".repeat(64) + ";extra=1",
      "1a;chunk-signature=" + "g".repeat(64),
    ] {
    assert_eq(parse_signed_aws_chunk_line(value), None)
  }
  assert_true(chunk_signature_equal(signature, signature))
  assert_false(chunk_signature_equal(signature, "b".repeat(64)))
  assert_false(chunk_signature_equal(signature, "a".repeat(63)))
  assert_eq(
    parse_aws_trailer_signature_line("X-Amz-Trailer-Signature:" + signature),
    Some(signature),
  )
  assert_eq(parse_aws_trailer_signature_line("x-amz-trailer-signature:"), None)
  assert_eq(
    parse_aws_trailer_signature_line("x-amz-trailer-signature:abc"),
    None,
  )
}

///|
test "signed aws-chunked trailers use the AWS trailer string to sign" {
  let key = @core.signing_key(
    "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY", "20130524", "us-east-1", "s3",
  )
  let digest = @core.sha256_hex(
    @utf8.encode("x-amz-checksum-crc32c:wdBDMA==\n").clamped_view(),
  )
  assert_eq(
    streaming_trailer_signature(
      key, "20130524T000000Z", "20130524/us-east-1/s3/aws4_request", "e05ab64fe1dfdbf0b5870abbaabdb063c371d4e96f2767e6934d90529c5ae850",
      digest,
    ),
    "41e14ac611e27a8bb3d66c3bad6856f209297767d5dd4fc87d8fa9e422e03faf",
  )
}

///|
test "aws-chunked encoding is removed from stored metadata" {
  assert_eq(content_encoding_without_aws_chunked("gzip"), "gzip")
  assert_eq(content_encoding_without_aws_chunked("aws-chunked"), "")
  assert_eq(content_encoding_without_aws_chunked("aws-chunked,gzip"), "gzip")
  assert_eq(content_encoding_without_aws_chunked("gzip, aws-chunked"), "gzip")
  assert_true(content_encoding_has_aws_chunked("gzip, AWS-CHUNKED"))
  assert_false(content_encoding_has_aws_chunked("gzip"))
}
