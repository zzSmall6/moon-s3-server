///|
test "botocore ACL XML accepts group grants and owner field order" {
  let owner = "<Owner><DisplayName>moonbit</DisplayName><ID>moonbit</ID></Owner>"
  assert_eq(parse_acl_owner(owner), Some("moonbit"))
  let grant = "<Grant><Grantee xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\" xsi:type=\"Group\"><URI>http://acs.amazonaws.com/groups/global/AllUsers</URI></Grantee><Permission>READ</Permission></Grant>"
  assert_eq(
    acl_value({ grants: [parse_acl_grant(grant).unwrap()], }),
    "owner:FULL_CONTROL,all-users:READ",
  )
  let xml = "<AccessControlPolicy xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><Owner><DisplayName>moonbit</DisplayName><ID>moonbit</ID></Owner><AccessControlList><Grant><Grantee xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\" xsi:type=\"Group\"><URI>http://acs.amazonaws.com/groups/global/AllUsers</URI></Grantee><Permission>READ</Permission></Grant></AccessControlList></AccessControlPolicy>"
  let acl = parse_acl_xml(xml).unwrap()
  assert_eq(acl_value(acl), "owner:FULL_CONTROL,all-users:READ")
}

///|
test "stored ACL records must be canonical and non-empty" {
  assert_eq(
    stored_acl("acl=owner:FULL_CONTROL,all-users:READ\n"),
    "owner:FULL_CONTROL,all-users:READ",
  )
  for
    text in [
      "acl=\n", "acl=owner:READ\n", "acl=owner:FULL_CONTROL,owner:FULL_CONTROL\n",
      "acl=owner:FULL_CONTROL\nacl=owner:FULL_CONTROL\n",
    ] {
    assert_true(
      try {
        ignore(stored_acl(text))
        false
      } catch {
        _ => true
      },
    )
  }
}
