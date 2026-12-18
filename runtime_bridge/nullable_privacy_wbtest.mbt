///|
test "conflict projection excludes a read input secret under two nullable wrappers" {
  let input : @schema.Schema[String] = @schema.object(b => {
    let id = b.req("id", @schema.string(), value => value)
    let title = @schema.nullable(@schema.nullable(@schema.string().secret()))
    b.opt("title", title, _ => None) |> ignore
    r => r.get(id)
  })
  let read : @spec.OpSpec[String, IssueReply, Error] = @spec.OpSpec::new(
    name="issue_get",
    summary="Read a single issue",
    effect=ReadOnly,
    input~,
    output=issue_reply_schema(),
    http=@spec.HttpBind::new(Post, "/issues/{id}/lookup"),
  )
  let write = issue_edit_spec()
  let bridge = receipt_fixture_bridge()
  assert_eq(
    bridge.register_op(
      @headless.OpContract::of_spec_with_conflict_snapshot(
        write,
        contract_rev="v1",
        revision_pointer="/expected_revision",
      ),
      @transport.OpRoute::of_spec(write, revision_of=issue_revision).unwrap(),
    ),
    0,
  )
  assert_eq(
    bridge.register_op(
      @headless.OpContract::of_spec_with_conflict_snapshot(
        read,
        contract_rev="v1",
      ),
      @transport.OpRoute::of_spec(read, revision_of=issue_revision).unwrap(),
    ),
    0,
  )
  let wire = @transport.FakeTransport::new()
  let form = open_conflicting_issue(bridge, wire)
  assert_eq(bridge.refresh_conflict(form, 2UL), 0)
  wire.otherwise(issue_reply("Server title", revision="r2"))
  bridge.pump(wire, 2UL)
  assert_true(bridge.draft_metadata(form).unwrap().conflict_ready)
  assert_eq(bridge.conflict_snapshot_pointers(form), Some(["/id"]))
}

///|
test "nested nullable object secrets are rejected on seed and omitted from snapshots and receipts" {
  let input_fields : @schema.Schema[(String, String?)] = @schema.object(b => {
    let label = b.req("label", @schema.string(), pair => pair.0)
    let secret = b.opt("secret", @schema.string(), pair => pair.1, secret=true)
    r => (r.get(label), r.get(secret))
  })
  let input = @schema.object(b => {
    let item = b.req("item", @schema.nullable(@schema.nullable(input_fields)), v =>
      v)
    r => r.get(item)
  })
  let output_fields : @schema.Schema[(String, String)] = @schema.object(b => {
    let label = b.req("label", @schema.string(), pair => pair.0)
    let secret = b.req("secret", @schema.string(), pair => pair.1)
    r => (r.get(label), r.get(secret))
  })
  let output = @schema.object(b => {
    let item = b.req("item", output_fields, v => v)
    r => r.get(item)
  })
  let spec : @spec.OpSpec[_, _, Error] = @spec.OpSpec::new(
    name="nested_write",
    summary="Write a nested item",
    effect=Mutating,
    replay=Required,
    input~,
    output~,
    http=@spec.HttpBind::new(Post, "/items"),
  )
  let contract = @headless.OpContract::of_spec(spec, contract_rev="v1")
  let bridge = receipt_fixture_bridge()
  assert_eq(
    bridge.register_op(contract, @transport.OpRoute::of_spec(spec).unwrap()),
    0,
  )
  let payload : Json = {
    "item": { "label": "Public name", "secret": "TEST-ONLY" },
  }
  assert_eq(
    bridge.open_form("nested_write", "", payload.stringify()),
    ERR_SECRET_BOUNDARY,
  )
  assert_true(
    bridge.open_form(
      "nested_write", "", "{\"item\":{\"label\":\"Public name\"}}",
    ) >
    0,
  )
  let snapshot = @headless.ServerSnapshot::new(values={
    "/item/label": RawText("Public name"),
    "/item/secret": RawText("TEST-ONLY"),
  })
  assert_eq(snapshot.readable_for(contract).pointers(), ["/item/label"])
  assert_eq(
    contract.public_receipt_output(payload),
    Some({ "item": { "label": "Public name" } }),
  )
}

///|
test "doubly nullable arrays still protect write-only fields addressed by numeric index" {
  let row : @schema.Schema[(String, String?)] = @schema.object(b => {
    let label = b.req("label", @schema.string(), pair => pair.0)
    let secret = b.opt("secret", @schema.string(), pair => pair.1, secret=true)
    r => (r.get(label), r.get(secret))
  })
  let values = @schema.nullable(@schema.nullable(@schema.array(row)))
  let input = @schema.object(b => {
    let rows = b.req("rows", values, v => v)
    r => r.get(rows)
  })
  let output_fields : @schema.Schema[(String, String)] = @schema.object(b => {
    let label = b.req("label", @schema.string(), x => x.0)
    let secret = b.req("secret", @schema.string(), x => x.1)
    r => (r.get(label), r.get(secret))
  })
  let output = @schema.object(b => {
    let rows = b.req("rows", @schema.array(output_fields), v => v)
    r => r.get(rows)
  })
  let spec : @spec.OpSpec[_, _, Error] = @spec.OpSpec::new(
    name="array_check",
    summary="fixture",
    effect=Mutating,
    replay=Required,
    input~,
    output~,
    http=@spec.HttpBind::new(Post, "/items"),
  )
  let c = @headless.OpContract::of_spec(spec, contract_rev="v1")
  let b = receipt_fixture_bridge()
  assert_eq(b.register_op(c, @transport.OpRoute::of_spec(spec).unwrap()), 0)
  let payload : Json = {
    "rows": [{ "label": "Public", "secret": "TEST-ONLY" }],
  }
  let seed = b.open_form("array_check", "", payload.stringify())
  let raw = @headless.ServerSnapshot::new(values={
    "/rows/0/label": RawText("Public"),
    "/rows/0/secret": RawText("TEST-ONLY"),
  })
  let visible = raw.readable_for(c).pointers()
  assert_eq(
    c.public_receipt_output(payload),
    Some({ "rows": [{ "label": "Public" }] }),
  )
  assert_eq(seed, ERR_SECRET_BOUNDARY)
  assert_eq(visible, ["/rows/0/label"])
}
