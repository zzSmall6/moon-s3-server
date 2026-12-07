///|
test "tagging XML requires a bounded unique tag set" {
  assert_eq(parse_tags_xml("<Tagging><TagSet/></Tagging>"), Some(""))
  assert_eq(
    parse_tags_xml(
      "<Tagging><TagSet><Tag><Key>a</Key><Value/></Tag></TagSet></Tagging>",
    ),
    Some("{\"a\":\"\"}"),
  )
  assert_eq(
    parse_tags_xml(
      "<Tagging><TagSet><Tag><Value>&amp;</Value><Key>key</Key></Tag></TagSet></Tagging>",
    ),
    Some("{\"key\":\"&\"}"),
  )
  assert_eq(
    parse_tags_xml(
      "<Tagging><TagSet><Tag><Key>a</Key><Value>x</Value></Tag><Tag><Key>a</Key><Value>y</Value></Tag></TagSet></Tagging>",
    ),
    None,
  )
  assert_eq(
    parse_tags_xml(
      "<Tagging><TagSet><Tag><Key>aws:reserved</Key><Value>x</Value></Tag></TagSet></Tagging>",
    ),
    None,
  )
  assert_eq(parse_tags_xml("<Tagging><TagSet/></Tagging>trailing"), None)
  assert_eq(
    parse_tags_xml("<!DOCTYPE Tagging><Tagging><TagSet/></Tagging>"),
    None,
  )
}

///|
test "tag transactions reject malformed JSON and version ids" {
  assert_eq(
    parse_transaction("tags\nnull\n{}\n"),
    Some(SetObjectTags("null", "")),
  )
  assert_eq(
    parse_transaction("tags\nnull\n{\"a\":\"b\"}\n"),
    Some(SetObjectTags("null", "{\"a\":\"b\"}")),
  )
  assert_eq(parse_transaction("tags\nnull\n{\"a\":true}\n"), None)
  assert_eq(parse_transaction("tags\ninvalid\n{}\n"), None)
  assert_eq(parse_transaction("tags\nnull\n{\"a\":\"b\",\"a\":\"c\"}\n"), None)
}

///|
test "tag limits count UTF-16 code units" {
  assert_eq(utf16_code_units("a🚀"), 3)
  let mut key = ""
  for _ in 0..<64 {
    key += "🚀"
  }
  assert_true(valid_tags(Map([(key, "")])))
  assert_false(valid_tags(Map([(key + "🚀", "")])))
  let mut value = ""
  for _ in 0..<128 {
    value += "🚀"
  }
  assert_true(valid_tags(Map([("key", value)])))
  assert_false(valid_tags(Map([("key", value + "🚀")])))
}
