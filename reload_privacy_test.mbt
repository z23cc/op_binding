///|
struct SecretTitleRead {
  title : String
  revision : String
}

///|
fn secret_title_read_spec() -> @spec.OpSpec[Unit, SecretTitleRead, Error] {
  let output : @schema.Schema[SecretTitleRead] = @schema.object(b => {
    let title = b.req("title", @schema.string(), r => r.title, secret=true)
    let revision = b.req("revision", @schema.string(), r => r.revision)
    r => { title: r.get(title), revision: r.get(revision), }
  })
  @spec.OpSpec::new(
    name="issues_get_private",
    summary="Read an issue whose title is private",
    effect=ReadOnly,
    input=@schema.empty_object(),
    output~,
    http=@spec.HttpBind::new(Get, "/issues/ISS-1"),
  )
}

///|
test "a background refresh clears a field the read output declares secret" {
  let private_title = "PRIVATE-REFRESH-TITLE"
  let driver = @transport.BindingDriver::new(session=fresh_session())
  driver.register(
    @transport.OpRoute::of_spec(secret_title_read_spec(), revision_of=value => {
      if value is Object(fields) && fields.get("revision") is Some(String(rev)) {
        Some(rev)
      } else {
        None
      }
    }).unwrap(),
  )
  let form = driver.open_form(
    contract=rename_contract(),
    base_revision="1",
    values=draft_values(),
  )
  let fake = @transport.FakeTransport::new()
  fake.otherwise(
    @transport.FakeReply::ok({
      "title": Json::string(private_title),
      "revision": "2",
    }),
  )
  ignore(driver.begin_refresh(op_name="issues_get_private", forms=[form]))
  ignore(driver.pump(fake))
  let draft = driver.draft(form).unwrap()
  assert_eq(draft.base_revision, Some("2"))
  assert_true(draft.field("/title") == Some(Absent))
  assert_false(draft.persistable_snapshot().stringify().contains(private_title))
  // The edit contract's own write-only field keeps its local value.
  assert_true(draft.field("/secret_note") == Some(RawText("pa55word")))
}
