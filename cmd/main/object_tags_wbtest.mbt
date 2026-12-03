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
