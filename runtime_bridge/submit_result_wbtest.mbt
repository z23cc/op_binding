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
  assert_true(bridge.is_committed_draft(form, first.intent_id))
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
      "token": Json::string("[REDACTED]"),
    }),
  )
  assert_false(@debug.to_string(first).contains(token))
  assert_false(@debug.to_string(first).contains(audit))
  assert_eq(bridge.apply_text_edit(form, "/title", "Second write"), 0)
  assert_false(bridge.is_committed_draft(form, first.intent_id))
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
  assert_eq(bridge.apply_text_edit(form, "/title", "Corrected title"), 0)
  assert_eq(bridge.form_status(form).unwrap().field_errors, [])
  assert_eq(bridge.submit_result(form), Some(first))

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

///|
fn[T] receipt_fixture_spec(
  output : @schema.Schema[T],
) -> @spec.OpSpec[IssueEdit, T, Error] {
  @spec.OpSpec::new(
    name="issue_edit",
    summary="Edit an issue",
    effect=Mutating,
    replay=Required,
    input=issue_edit_spec().input,
    output~,
    http=@spec.HttpBind::new(Patch, "/issues/{id}"),
  )
}

///|
fn receipt_fixture_bridge() -> RuntimeBridge {
  RuntimeBridge::new(
    identity=@headless.IntentScope::new(
      service_origin="https://issues.example",
      tenant="test-tenant",
      subject="actor",
    ),
    keys=@headless.KeyMint::new(
      @headless.SequenceKeySource::new(prefix="test-key"),
    ),
  )
}

///|
fn[T] redacted_receipt(schema : @schema.Schema[T], raw : Json) -> Json raise {
  let spec = receipt_fixture_spec(schema)
  let bridge = receipt_fixture_bridge()
  assert_eq(
    bridge.register_op(
      @headless.OpContract::of_spec(
        spec,
        contract_rev="v1",
        revision_pointer="/expected_revision",
      ),
      @transport.OpRoute::of_spec(spec).unwrap(),
    ),
    0,
  )
  let form = open_issue(bridge)
  let wire = @transport.FakeTransport::new()
  assert_eq(bridge.submit_form(form, 0UL), 0)
  wire.otherwise(@transport.FakeReply::ok(raw))
  bridge.pump(wire, 0UL)
  guard bridge.submit_result(form).unwrap().outcome is Committed(receipt) else {
    fail("expected a receipt")
  }
  receipt.output
}

///|
test "output schemas redact root secrets, dynamic maps and nested nullable objects" {
  let marker = Json::string("TEST-ONLY")
  let masked = Json::string("[REDACTED]")
  let item : @schema.Schema[String] = @schema.object(b => {
    let key = b.req("private", @schema.string(), v => v, secret=true)
    r => r.get(key)
  })
  let raw = Json::object({ "private": marker })
  let redacted_item = Json::object({ "private": masked })
  assert_eq(redacted_receipt(@schema.string().secret(), marker), masked)
  assert_eq(redacted_receipt(item.secret(), raw), masked)
  assert_eq(
    redacted_receipt(
      @schema.map(@schema.string().secret()),
      Json::object({ "one": marker }),
    ),
    Json::object({ "one": masked }),
  )
  assert_eq(
    redacted_receipt(@schema.map(item), Json::object({ "one": raw })),
    Json::object({ "one": redacted_item }),
  )
  assert_eq(
    redacted_receipt(@schema.nullable(@schema.nullable(item)), raw),
    redacted_item,
  )
  assert_eq(
    redacted_receipt(@schema.array(item), Json::array([raw])),
    Json::array([redacted_item]),
  )
}

///|
test "an incompatible receipt yields a terminal result without disclosing its payload" {
  let bridge = receipt_fixture_bridge()
  let contract = @headless.OpContract::of_spec(
    receipt_fixture_spec(issue_reply_schema()),
    contract_rev="v1",
    revision_pointer="/expected_revision",
  )
  let route = @transport.OpRoute::of_spec(
    receipt_fixture_spec(@schema.string()),
  ).unwrap()
  assert_eq(bridge.register_op(contract, route), 0)
  let form = open_issue(bridge)
  let wire = @transport.FakeTransport::new()
  assert_eq(bridge.submit_form(form, 0UL), 0)
  wire.otherwise(@transport.FakeReply::ok(Json::string("TEST-ONLY")))
  bridge.pump(wire, 0UL)
  assert_eq(bridge.submit_result(form).unwrap().outcome, ReceiptUnavailable)
  assert_eq(bridge.receipt_history.length(), 1)
  assert_eq(bridge.recent_receipts(), [])
}

///|
test "manual reconciliation settles the original intent without a receipt" {
  let bridge = issue_bridge()
  let form = open_issue(bridge)
  let wire = @transport.FakeTransport::new()
  assert_eq(bridge.submit_form(form, 0UL), 0)
  let submitted = bridge.forms[form].last_submit.unwrap()
  wire.otherwise(@transport.FakeReply::timeout())
  bridge.pump(wire, 0UL)
  assert_true(bridge.submit_result(form) is None)
  let frozen = bridge.form_status(form).unwrap().frozen_intent_h
  assert_eq(bridge.resolve_frozen(frozen, 3, 1UL), 0)
  let settled = bridge.submit_result(form).unwrap()
  assert_eq(settled.intent_id, submitted)
  assert_eq(settled.outcome, Reconciled)
  let session = bridge.driver.session()
  assert_true(
    session.receipts.for_intent(submitted, scope=session.identity) is None,
  )
}

///|
test "private-only validation has a stable refusal without public field errors" {
  let bridge = issue_bridge()
  let form = open_issue(bridge)
  let wire = @transport.FakeTransport::new()
  let marker = "TEST-ONLY"
  assert_eq(bridge.apply_write_only_edit(form, "/audit_note", marker), 0)
  assert_eq(bridge.submit_form(form, 0UL), 0)
  wire.otherwise(
    @transport.FakeReply::field_errors(
      [{ pointer: "/audit_note", code: marker, message: marker, }],
      code=marker,
    ),
  )
  bridge.pump(wire, 0UL)
  let result = bridge.submit_result(form).unwrap()
  assert_eq(
    result.outcome,
    Refused(reason=Rejected, category=Some(Validation), field_errors=[]),
  )
  assert_false(@debug.to_string(result).contains(marker))
  assert_eq(bridge.apply_write_only_edit(form, "/audit_note", "Revised"), 0)
  assert_eq(bridge.submit_result(form), Some(result))
}

///|
test "plain output at an input write-only path is omitted from the receipt" {
  let bridge = issue_bridge()
  let form = open_issue(bridge)
  let wire = @transport.FakeTransport::new()
  let marker = "TEST-ONLY"
  assert_eq(bridge.apply_write_only_edit(form, "/audit_note", marker), 0)
  assert_eq(bridge.submit_form(form, 0UL), 0)
  wire.otherwise(
    @transport.FakeReply::ok(
      Json::object({
        "id": Json::string("ISS-41"),
        "title": Json::string("Public"),
        "audit_note": Json::string(marker),
      }),
    ),
  )
  bridge.pump(wire, 0UL)
  guard bridge.submit_result(form).unwrap().outcome is Committed(receipt) else {
    fail("expected a receipt")
  }
  assert_eq(
    receipt.output,
    Json::object({
      "id": Json::string("ISS-41"),
      "title": Json::string("Public"),
    }),
  )
}

///|
test "receipt history is bounded, session scoped and doubly redacted" {
  let marker = "private-history-marker"
  let bridge = issue_bridge(
    subject=marker,
    credentials=@transport.Credentials::bearer(marker),
  )
  let scope = bridge.driver.session().identity
  let wire = @transport.FakeTransport::new()
  for i in 0..<(RECEIPT_HISTORY_LIMIT + 2) {
    let form = open_issue(bridge)
    assert_eq(bridge.apply_write_only_edit(form, "/audit_note", marker), 0)
    assert_eq(bridge.submit_form(form, i.to_uint64()), 0)
    wire.otherwise(
      @transport.FakeReply::ok({
        "id": "ISS-41",
        "title": "Committed",
        "audit_note": Json::string(marker),
        "token": Json::string(marker),
      }),
    )
    bridge.pump(wire, i.to_uint64())
    assert_eq(bridge.close_form(form), 0)
  }
  let history = bridge.recent_receipts()
  assert_eq(history.length(), RECEIPT_HISTORY_LIMIT)
  assert_eq(history[0].1.received_at_seq, 3UL)
  assert_false(@debug.to_string(history).contains(marker))
  assert_false(@debug.to_string(history).contains("audit_note"))
  assert_true(@debug.to_string(history).contains("[REDACTED]"))
  bridge.driver.switch_identity(
    @headless.IntentScope::new(
      service_origin=scope.service_origin,
      tenant="another-tenant",
      subject=scope.subject,
    ),
  )
  |> ignore
  assert_eq(bridge.recent_receipts(), [])
  bridge.driver.switch_identity(
    @headless.IntentScope::new(
      service_origin=scope.service_origin,
      tenant=scope.tenant,
      subject="another-subject",
    ),
  )
  |> ignore
  assert_eq(bridge.recent_receipts(), [])
  bridge.driver.switch_identity(scope) |> ignore
  assert_eq(bridge.recent_receipts(), history)
  assert_eq(issue_bridge(subject=marker).recent_receipts(), [])
}

///|
test "an undecodable receipt is absent from the history" {
  let bridge = issue_bridge()
  let form = open_issue(bridge)
  let wire = @transport.FakeTransport::new()
  assert_eq(bridge.submit_form(form, 0UL), 0)
  wire.otherwise(
    @transport.FakeReply::ok({ "title": "SYNTHETIC-PRIVATE-BODY" }),
  )
  bridge.pump(wire, 0UL)
  assert_eq(bridge.recent_receipts(), [])
}
