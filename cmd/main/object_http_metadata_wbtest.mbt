///|
test "HTTP metadata record round trips and rejects invalid input" {
  let metadata : ObjectHttpMetadata = {
    cache_control: "max-age=60",
    content_disposition: "attachment; filename=\"a=b.txt\"",
    content_encoding: "gzip",
    content_language: "zh-CN",
    expires: "Wed, 21 Oct 2026 07:28:00 GMT",
  }
  let text = object_http_metadata_record(metadata)
  let decoded = stored_object_http_metadata("etag=abc\n" + text)
  assert_eq(decoded.cache_control, metadata.cache_control)
  assert_eq(decoded.content_disposition, metadata.content_disposition)
  assert_eq(decoded.content_encoding, metadata.content_encoding)
  assert_eq(decoded.content_language, metadata.content_language)
  assert_eq(decoded.expires, metadata.expires)
  assert_false(
    valid_object_http_metadata({ ..metadata, cache_control: "bad\nvalue", }),
  )
  let oversized = { ..metadata, cache_control: "x".repeat(8193), }
  assert_false(valid_object_http_metadata(oversized))
  let duplicate = text + "cache-control=other\n"
  let raised = try {
    ignore(stored_object_http_metadata(duplicate))
    false
  } catch {
    _ => true
  }
  assert_true(raised)
}

///|
test "response header overrides parse and validate query parameters" {
  let params = @core.query_pairs(
    "response-content-type=text%2Fplain&response-cache-control=no-store" +
    "&response-content-disposition=inline&response-content-language=en-US" +
    "&response-content-encoding=identity&response-expires=later",
  )
  let (content_type, metadata) = response_header_overrides(params).unwrap()
  assert_eq(content_type, "text/plain")
  assert_eq(metadata.cache_control, "no-store")
  assert_eq(metadata.content_disposition, "inline")
  assert_eq(metadata.content_language, "en-US")
  assert_eq(metadata.content_encoding, "identity")
  assert_eq(metadata.expires, "later")
  let invalid = @core.query_pairs("response-cache-control=bad%0Avalue")
  assert_true(response_header_overrides(invalid) is None)
}
