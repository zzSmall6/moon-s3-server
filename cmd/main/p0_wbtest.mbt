///|
test "copy ranges are closed bounded intervals" {
  assert_eq(copy_range("", 0L), Some((0L, 0L)))
  assert_eq(copy_range("bytes=2-4", 5L), Some((2L, 3L)))
  assert_eq(copy_range("bytes=0-5", 5L), None)
  assert_eq(copy_range("bytes=4-2", 5L), None)
  assert_eq(copy_range("bytes=-1", 5L), None)
  assert_eq(copy_range("bytes=0-", 5L), None)
  assert_eq(copy_range("bytes=0-1,3-4", 5L), None)
}

///|
test "listing cursor preserves UTF-8 order and rejects malformed keys" {
  assert_eq(listing_cursor("p-646f63732f"), Some(("docs/", true)))
  assert_eq(listing_cursor("o-7a"), Some(("z", false)))
  assert_eq(listing_cursor("o-ff"), None)
  assert_eq(listing_cursor("o-"), None)
  assert_eq(listing_cursor("p-7A"), None)
  assert_true(inventory_key("aa").lexical_compare(inventory_key("z")) < 0)
}
