///|
test "submit results track the latest intent and publish only readable receipt output" {
  let token = "private-authorization-test-token"
  let audit = "private-audit-test-note"
  let bridge = issue_bridge(
    subject=token,
    credentials=@transport.Credentials::bearer(token),
  )
  let form = open_issue(bridge)
  let wire = @transport.FakeTransport::new()
  assert_true(bridge.submit_result(form) is None)
  assert_eq(bridge.apply_write_only_edit(form, "/audit_note", audit), 0)
  assert_eq(bridge.submit_form(form, 0UL), 0)
  assert_true(bridge.submit_result(form) is None)
  wire.otherwise(
    @transport.FakeReply::ok(
      Json::object({
        "id": Json::string("ISS-41"),
        "title": Json::string("First write"),
        "revision": Json::string("r2"),
        "audit_note": Json::string(audit),
        "token": Json::string(token),
      }),
    ),
  )
  bridge.pump(wire, 0UL)
  assert_eq(
    latest_issue_request(wire).header("Authorization"),
    Some("Bearer " + token),
  )
  let first = bridge.submit_result(form).unwrap()
  guard first.outcome is Committed(receipt) else {
    fail("expected a committed write")
  }
  assert_eq(receipt.op_name, "issue_edit")
  assert_eq(receipt.received_at_seq, 1UL)
  assert_eq(
    receipt.output,
    Json::object({
      "id": Json::string("ISS-41"),
      "title": Json::string("First write"),
      "revision": Json::string("r2"),
    }),
  )
  assert_false(@debug.to_string(first).contains(token))
  assert_false(@debug.to_string(first).contains(audit))
  assert_eq(bridge.submit_form(form, 1UL), 0)
  assert_true(bridge.submit_result(form) is None)
  wire.otherwise(issue_reply("Second write", revision="r3"))
  bridge.pump(wire, 1UL)
  let second = bridge.submit_result(form).unwrap()
  assert_true(second.intent_id > first.intent_id)
  guard second.outcome is Committed(receipt) else {
    fail("expected a second write")
  }
  assert_eq(receipt.received_at_seq, 2UL)
  assert_true(
    receipt.output is Object(fields) &&
    fields.get("title") == Some(Json::string("Second write")),
  )
  assert_eq(bridge.close_form(form), 0)
  assert_true(bridge.submit_result(form) is None)
}

///|
test "submit results distinguish field refusals from other definitive rejections" {
  let bridge = issue_bridge()
  let form = open_issue(bridge)
  let wire = @transport.FakeTransport::new()
  let echo = "private-echo-in-fault"
  assert_eq(bridge.apply_write_only_edit(form, "/audit_note", echo), 0)
  assert_eq(bridge.submit_form(form, 0UL), 0)
  wire.otherwise(
    @transport.FakeReply::field_errors(
      [
        { pointer: "/title", code: echo, message: echo, },
        { pointer: "/audit_note", code: echo, message: echo, },
      ],
      code=echo,
    ),
  )
  bridge.pump(wire, 0UL)
  let first = bridge.submit_result(form).unwrap()
  assert_eq(
    first.outcome,
    Refused(reason=InvalidFields, category=Some(Validation), field_errors=[
      ("/title", "invalid_field"),
    ]),
  )
  assert_false(@debug.to_string(first).contains(echo))
  assert_eq(bridge.submit_form(form, 1UL), 0)
  assert_true(bridge.submit_result(form) is None)
  wire.otherwise(
    @transport.FakeReply::fault(@spec.Fault::not_found(code=echo, message=echo)),
  )
  bridge.pump(wire, 1UL)
  let second = bridge.submit_result(form).unwrap()
  assert_true(second.intent_id > first.intent_id)
  assert_eq(
    second.outcome,
    Refused(reason=Rejected, category=Some(NotFound), field_errors=[]),
  )
  assert_false(@debug.to_string(second).contains(echo))
}
