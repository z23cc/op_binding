// Read-back privacy is decided by what the read contract declares, never by
// comparing a value with its redaction. These cases come from review fixtures:
// defaults filled into private paths, private dynamic map values, and a server
// that sends the redaction placeholder itself.

///|
/// A bridge whose `issue_get` read declares `title` with `slot` and fills
/// `default_val` when the server omits it. The edit form's `title` is public.
fn[A] title_read_bridge(
  slot : @schema.Schema[A],
  default_val : A,
  dynamic~ : Bool = false,
) -> RuntimeBridge raise {
  let output : @schema.Schema[(String, A, String)] = @schema.object(b => {
    let id = b.req("id", @schema.string(), x => x.0)
    let title = b.req_default("title", slot, default_val, x => x.1)
    let revision = b.req("revision", @schema.string(), x => x.2)
    r => (r.get(id), r.get(title), r.get(revision))
  })
  let read : @spec.OpSpec[String, (String, A, String), Error] = @spec.OpSpec::new(
    name="issue_get",
    summary="read",
    effect=ReadOnly,
    input=issue_get_spec().input,
    output~,
    http=@spec.HttpBind::new(Get, "/issues/{id}"),
  )
  let bridge = receipt_fixture_bridge()
  let write = issue_edit_spec()
  assert_eq(
    bridge.register_op(
      @headless.OpContract::of_spec(
        write,
        contract_rev="v1",
        revision_pointer="/expected_revision",
      ),
      @transport.OpRoute::of_spec(write, revision_of=issue_revision).unwrap(),
    ),
    0,
  )
  let route = if dynamic {
    @transport.OpRoute::of_bind(
      op_name="issue_get",
      effect=ReadOnly,
      bind=@spec.HttpBind::new(Get, "/issues/{id}"),
      revision_of=issue_revision,
    )
  } else {
    @transport.OpRoute::of_spec(read, revision_of=issue_revision).unwrap()
  }
  assert_eq(
    bridge.register_op(
      @headless.OpContract::of_spec(read, contract_rev="v1"),
      route,
    ),
    0,
  )
  bridge
}

///|
/// What a reload that takes the server's side left in the form, and what the
/// next submit sent.
priv struct ReloadedTitle {
  text : String?
  field : @headless.FieldDraft?
  placeholder_saved : Bool
  dirty : Bool
  conflict : Bool
  submit : Int32
  placeholder_sent : Bool
}

///|
fn reload_title(
  bridge : RuntimeBridge,
  reply : @transport.FakeReply,
) -> ReloadedTitle raise {
  let wire = @transport.FakeTransport::new()
  let form = open_conflicting_issue(bridge, wire)
  assert_eq(bridge.resolve_conflict(form, 1, 2UL), 0)
  wire.otherwise(reply)
  bridge.pump(wire, 2UL)
  let draft = bridge.draft_at(form).unwrap()
  let placeholder_saved = bridge
    .persistable_snapshot(form)
    .unwrap()
    .stringify()
    .contains("[REDACTED]")
  let text = bridge.read_field(form, "/title")
  let submit = bridge.submit_form(form, 3UL)
  let mut placeholder_sent = false
  if submit == 0 {
    wire.otherwise(issue_reply("Public", revision="r3"))
    bridge.pump(wire, 3UL)
    placeholder_sent = wire
      .request(wire.started().last().unwrap())
      .unwrap()
      .body_text()
      .contains("[REDACTED]")
  }
  {
    text,
    field: draft.field("/title"),
    placeholder_saved,
    dirty: draft.dirty,
    conflict: draft.pending_conflict() is Some(_),
    submit,
    placeholder_sent,
  }
}

///|
/// The private title was cleared: nothing to show, save or send, and the
/// required field now blocks the submit.
fn assert_title_withheld(view : ReloadedTitle) -> Unit raise {
  assert_eq(view.text, None)
  assert_true(view.field is Some(Absent))
  assert_false(view.placeholder_saved)
  assert_false(view.dirty)
  assert_false(view.conflict)
  assert_eq(view.submit, ERR_WRITE_GATE_CLOSED)
  assert_false(view.placeholder_sent)
}

///|
fn private_title() -> @schema.Schema[String] {
  @schema.string(trim=true).secret()
}

///|
fn missing_title() -> @transport.FakeReply {
  @transport.FakeReply::ok({ "id": "ISS-1", "revision": "r2" })
}

///|
test "a declared private read value is withheld" {
  assert_title_withheld(
    reload_title(
      title_read_bridge(private_title(), "PRIVATE"),
      issue_reply("PRIVATE", revision="r2"),
    ),
  )
  let wrapped = @schema.nullable(@schema.nullable(private_title()))
  assert_title_withheld(
    reload_title(
      title_read_bridge(wrapped, None),
      issue_reply("PRIVATE", revision="r2"),
    ),
  )
}

///|
test "a private default never stands in for a missing value" {
  assert_title_withheld(
    reload_title(title_read_bridge(private_title(), "PRIVATE"), missing_title()),
  )
  // The default equals the redaction placeholder, so comparing values would
  // take it for public text.
  assert_title_withheld(
    reload_title(
      title_read_bridge(private_title(), "[REDACTED]"),
      missing_title(),
    ),
  )
}

///|
test "a server sending the redaction placeholder for a private field is withheld" {
  assert_title_withheld(
    reload_title(
      title_read_bridge(private_title(), "PRIVATE"),
      issue_reply("[REDACTED]", revision="r2"),
    ),
  )
  assert_title_withheld(
    reload_title(
      title_read_bridge(private_title(), "PRIVATE"),
      issue_reply("  [REDACTED]  ", revision="r2"),
    ),
  )
}

///|
test "an explicit null in a private nullable field is withheld too" {
  let wrapped = @schema.nullable(@schema.nullable(private_title()))
  assert_title_withheld(
    reload_title(
      title_read_bridge(wrapped, None),
      @transport.FakeReply::ok({
        "id": "ISS-1",
        "title": Json::null(),
        "revision": "r2",
      }),
    ),
  )
}

///|
test "public read values land canonical, the placeholder text included" {
  let defaulted = reload_title(
    title_read_bridge(@schema.string(trim=true), " DEFAULT "),
    missing_title(),
  )
  assert_eq(defaulted.text, Some("DEFAULT"))
  assert_eq(defaulted.submit, 0)
  let trimmed = reload_title(
    title_read_bridge(@schema.string(trim=true), "DEFAULT"),
    issue_reply(" New ", revision="r2"),
  )
  assert_eq(trimmed.text, Some("New"))
  assert_eq(trimmed.submit, 0)
  // Public text that happens to match the placeholder is still public.
  let literal = reload_title(
    title_read_bridge(@schema.string(), "DEFAULT"),
    issue_reply("[REDACTED]", revision="r2"),
  )
  assert_eq(literal.text, Some("[REDACTED]"))
  assert_eq(literal.submit, 0)
}

///|
test "a dynamic route reads through the contract registered for it" {
  assert_title_withheld(
    reload_title(
      title_read_bridge(private_title(), "PRIVATE", dynamic=true),
      issue_reply("PRIVATE", revision="r2"),
    ),
  )
  let bad = reload_title(
    title_read_bridge(private_title(), "PRIVATE", dynamic=true),
    @transport.FakeReply::ok({ "id": "ISS-1", "title": false, "revision": "r2" }),
  )
  assert_eq(bad.text, Some("Local edit"))
  assert_true(bad.dirty)
  assert_true(bad.conflict)
  assert_eq(bad.submit, ERR_WRITE_GATE_CLOSED)
}

///|
test "values under a map the read input declares private are withheld" {
  let input : @schema.Schema[String] = @schema.object(b => {
    let id = b.req("id", @schema.string(), x => x)
    b.opt("meta", @schema.map(@schema.string().secret()), _ => None) |> ignore
    r => r.get(id)
  })
  let output : @schema.Schema[(String, String, Map[String, String])] = @schema.object(b => {
      let id = b.req("id", @schema.string(), x => x.0)
      let revision = b.req("revision", @schema.string(), x => x.1)
      let meta = b.req_default(
        "meta",
        @schema.map(@schema.string()),
        { "note": "PRIVATE-NOTE-DEFAULT" },
        x => x.2,
      )
      r => (r.get(id), r.get(revision), r.get(meta))
    },
  )
  let read : @spec.OpSpec[_, _, Error] = @spec.OpSpec::new(
    name="item_get",
    summary="read",
    effect=ReadOnly,
    input~,
    output~,
    http=@spec.HttpBind::new(Post, "/items/{id}/view"),
  )
  let write = priv_edit_spec()
  let bridge = receipt_fixture_bridge()
  assert_eq(
    bridge.register_op(
      @headless.OpContract::of_spec(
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
      @headless.OpContract::of_spec(read, contract_rev="v1"),
      @transport.OpRoute::of_spec(
        read,
        revision_of=issue_revision,
        fields_of=priv_fields_of,
      ).unwrap(),
    ),
    0,
  )
  let wire = @transport.FakeTransport::new()
  let replies : Array[Json] = [
    { "id": "IT-1", "revision": "r2" },
    { "id": "IT-1", "revision": "r2", "meta": { "note": "PRIVATE-NOTE" } },
  ]
  for reply in replies {
    let form = open_conflicting_item(bridge, wire)
    assert_eq(bridge.refresh_conflict(form, 2UL), 0)
    wire.otherwise(@transport.FakeReply::ok(reply))
    bridge.pump(wire, 2UL)
    assert_true(bridge.draft_metadata(form).unwrap().conflict_ready)
    assert_eq(bridge.resolve_conflict(form, 1, 3UL), 0)
    let note = bridge.read_field(form, "/meta/note")
    assert_false(note is Some(text) && text.contains("PRIVATE"))
    assert_false(
      bridge.persistable_snapshot(form).unwrap().stringify().contains("PRIVATE"),
    )
    assert_eq(bridge.close_form(form), 0)
  }
}

///|
test "an edit made during a read survives the canonical default and Keep" {
  let wire = @transport.FakeTransport::new()
  let bridge = title_read_bridge(@schema.string(trim=true), " DEFAULT ")
  let form = open_conflicting_issue(bridge, wire)
  assert_eq(bridge.resolve_conflict(form, 1, 2UL), 0)
  assert_eq(bridge.apply_text_edit(form, "/title", "Keep my spaces  "), 0)
  wire.otherwise(missing_title())
  bridge.pump(wire, 2UL)
  let draft = bridge.draft_at(form).unwrap()
  assert_true(draft.dirty)
  assert_eq(draft.base_revision, Some("r1"))
  assert_eq(bridge.read_field(form, "/title"), Some("Keep my spaces  "))
  let pending = draft.pending_conflict().unwrap()
  assert_true(
    pending.server_snapshot.field("/title") == Some(RawText("DEFAULT")),
  )
  assert_eq(bridge.resolve_conflict(form, 2, 3UL), 0)
  assert_eq(bridge.read_field(form, "/title"), Some("Keep my spaces  "))
  assert_true(bridge.draft_at(form).unwrap().dirty)
  assert_eq(bridge.draft_at(form).unwrap().base_revision, Some("r2"))
}

///|
fn secret_title_read_spec() -> @spec.OpSpec[
  String,
  (String, String, String),
  Error,
] {
  let output : @schema.Schema[(String, String, String)] = @schema.object(b => {
    let id = b.req("id", @schema.string(), x => x.0)
    let title = b.req("title", @schema.string(), x => x.1, secret=true)
    let revision = b.req("revision", @schema.string(), x => x.2)
    r => (r.get(id), r.get(title), r.get(revision))
  })
  @spec.OpSpec::new(
    name="issue_get",
    summary="read",
    effect=ReadOnly,
    input=issue_get_spec().input,
    output~,
    http=@spec.HttpBind::new(Get, "/issues/{id}"),
  )
}

///|
/// Both contracts opt into conflict snapshots, as DT3's diagnostics need.
fn secret_title_snapshot_bridge() -> RuntimeBridge raise {
  let bridge = receipt_fixture_bridge()
  let write = issue_edit_spec()
  let read = secret_title_read_spec()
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
  bridge
}

///|
test "a read output secret stays out of a publicly editable field" {
  let bridge = secret_title_snapshot_bridge()
  let wire = @transport.FakeTransport::new()
  let form = open_conflicting_issue(bridge, wire)
  assert_eq(bridge.refresh_conflict(form, 2UL), 0)
  let private_text = "PRIVATE-READ-FIXTURE"
  wire.otherwise(issue_reply(private_text, revision="r2"))
  bridge.pump(wire, 2UL)
  assert_true(bridge.draft_metadata(form).unwrap().conflict_ready)
  let draft = bridge.draft_at(form).unwrap()
  // Withheld before DT3 projects the pointers, without a new generation.
  assert_true(
    draft.pending_conflict().unwrap().server_snapshot.field("/title") ==
    Some(Absent),
  )
  assert_eq(bridge.conflict_snapshot_pointers(form), Some(["/id"]))
  assert_eq(bridge.draft_at(form).unwrap().edit_gen, draft.edit_gen)
  assert_eq(bridge.read_field(form, "/title"), Some("Local edit"))
  assert_eq(bridge.resolve_conflict(form, 1, 3UL), 0)
  assert_false(bridge.read_field(form, "/title") == Some(private_text))
  assert_false(
    bridge
    .persistable_snapshot(form)
    .unwrap()
    .stringify()
    .contains(private_text),
  )
}

///|
/// A read whose input declares `title` with `slot`; the reply carries a title.
fn[A] assert_read_input_title_private(slot : @schema.Schema[A]) -> Unit raise {
  let input : @schema.Schema[String] = @schema.object(b => {
    let id = b.req("id", @schema.string(), value => value)
    b.opt("title", slot, _ => None) |> ignore
    r => r.get(id)
  })
  let read : @spec.OpSpec[String, IssueReply, Error] = @spec.OpSpec::new(
    name="issue_get",
    summary="read",
    effect=ReadOnly,
    input~,
    output=issue_reply_schema(),
    http=@spec.HttpBind::new(Post, "/issues/{id}/lookup"),
  )
  let write = issue_edit_spec()
  let bridge = receipt_fixture_bridge()
  let read_contract = @headless.OpContract::of_spec_with_conflict_snapshot(
    read,
    contract_rev="v1",
  )
  assert_true(slot.contains_secret())
  assert_false(read_contract.declares_readable_pointer("/title"))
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
      read_contract,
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
test "a read input secret is private through any nullable wrapping" {
  assert_read_input_title_private(@schema.nullable(@schema.string()).secret())
  assert_read_input_title_private(@schema.nullable(@schema.string().secret()))
  assert_read_input_title_private(
    @schema.nullable(@schema.nullable(@schema.string().secret())),
  )
}

///|
/// A form whose rows carry a secret column, declared with `rows`.
fn[A] assert_secret_row_column(rows : @schema.Schema[A]) -> Unit raise {
  let input = @schema.object(b => {
    let rows = b.req("rows", rows, v => v)
    r => r.get(rows)
  })
  let output_row : @schema.Schema[(String, String)] = @schema.object(b => {
    let label = b.req("label", @schema.string(), x => x.0)
    let secret = b.req("secret", @schema.string(), x => x.1)
    r => (r.get(label), r.get(secret))
  })
  let output = @schema.object(b => {
    let rows = b.req("rows", @schema.array(output_row), v => v)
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
  let contract = @headless.OpContract::of_spec(spec, contract_rev="v1")
  let bridge = receipt_fixture_bridge()
  assert_eq(
    bridge.register_op(contract, @transport.OpRoute::of_spec(spec).unwrap()),
    0,
  )
  let payload : Json = {
    "rows": [{ "label": "Public", "secret": "TEST-ONLY" }],
  }
  assert_true(contract.is_write_only("/rows/-/secret"))
  assert_true(contract.is_write_only("/rows/0/secret"))
  assert_eq(
    bridge.open_form("array_check", "", payload.stringify()),
    ERR_SECRET_BOUNDARY,
  )
  let snapshot = @headless.ServerSnapshot::new(values={
    "/rows/0/label": RawText("Public"),
    "/rows/0/secret": RawText("TEST-ONLY"),
  })
  assert_eq(snapshot.readable_for(contract).pointers(), ["/rows/0/label"])
  assert_eq(
    contract.public_receipt_output(payload),
    Some({ "rows": [{ "label": "Public" }] }),
  )
}

///|
test "a secret row column stays private through any nullable wrapping" {
  let row : @schema.Schema[(String, String?)] = @schema.object(b => {
    let label = b.req("label", @schema.string(), x => x.0)
    let secret = b.opt("secret", @schema.string(), x => x.1, secret=true)
    r => (r.get(label), r.get(secret))
  })
  assert_secret_row_column(@schema.array(row))
  assert_secret_row_column(@schema.nullable(@schema.array(row)))
  assert_secret_row_column(
    @schema.nullable(@schema.nullable(@schema.array(row))),
  )
  assert_secret_row_column(
    @schema.array(@schema.nullable(@schema.nullable(row))),
  )
}

///|
/// Hands a keyed `tags` object to the projection as rows, the way a host that
/// keys rows by index would.
fn tags_as_rows(value : Json) -> Map[String, @headless.FieldDraft] {
  if value is Object(root) && root.get("tags") is Some(Object(tags)) {
    return priv_fields_of({ "tags": Json::array(tags.values().collect()) })
  }
  priv_fields_of(value)
}

///|
/// A read whose input declares `tags` with `input_tags` and whose output
/// declares it with `output_tags`, replying `data`. No row `code` may surface.
fn[I, O] assert_row_code_withheld(
  input_tags : @schema.Schema[I],
  output_tags : @schema.Schema[O],
  data : Json,
) -> Unit raise {
  let input : @schema.Schema[String] = @schema.object(b => {
    let id = b.req("id", @schema.string(), x => x)
    b.opt("tags", input_tags, _ => None) |> ignore
    r => r.get(id)
  })
  let output : @schema.Schema[(String, String, O)] = @schema.object(b => {
    let id = b.req("id", @schema.string(), x => x.0)
    let revision = b.req("revision", @schema.string(), x => x.1)
    let tags = b.req("tags", output_tags, x => x.2)
    r => (r.get(id), r.get(revision), r.get(tags))
  })
  let read : @spec.OpSpec[_, _, Error] = @spec.OpSpec::new(
    name="item_get",
    summary="read",
    effect=ReadOnly,
    input~,
    output~,
    http=@spec.HttpBind::new(Post, "/items/{id}/view"),
  )
  let write = priv_edit_spec()
  let bridge = receipt_fixture_bridge()
  assert_eq(
    bridge.register_op(
      @headless.OpContract::of_spec(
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
      @headless.OpContract::of_spec(read, contract_rev="v1"),
      @transport.OpRoute::of_spec(
        read,
        revision_of=issue_revision,
        fields_of=tags_as_rows,
      ).unwrap(),
    ),
    0,
  )
  let wire = @transport.FakeTransport::new()
  let form = open_conflicting_item(bridge, wire)
  assert_eq(bridge.refresh_conflict(form, 2UL), 0)
  wire.otherwise(
    @transport.FakeReply::ok({ "id": "IT-1", "revision": "r2", "tags": data }),
  )
  bridge.pump(wire, 2UL)
  let leaked = fn(field : @headless.FieldDraft?) {
    field is Some(Rows(rows)) &&
    rows.iter().any(row => row.field("code") is Some(RawText("PRIVATE-TEST")))
  }
  let pending = bridge.draft_at(form).unwrap().pending_conflict().unwrap()
  assert_false(leaked(pending.server_snapshot.field("/tags")))
  assert_eq(bridge.resolve_conflict(form, 1, 3UL), 0)
  assert_false(leaked(bridge.draft_at(form).unwrap().field("/tags")))
  assert_false(
    bridge
    .persistable_snapshot(form)
    .unwrap()
    .stringify()
    .contains("PRIVATE-TEST"),
  )
  assert_eq(bridge.close_form(form), 0)
}

///|
test "a private row column holds whether rows arrive as an array or a keyed map" {
  let rows : Json = [{ "name": "public", "code": "PRIVATE-TEST" }]
  let keyed : Json = { "0": { "name": "public", "code": "PRIVATE-TEST" } }
  let private_array = @schema.array(priv_tag_schema(true))
  let public_array = @schema.array(priv_tag_schema(false))
  let private_map = @schema.map(priv_tag_schema(true))
  let public_map = @schema.map(priv_tag_schema(false))
  assert_row_code_withheld(private_array, public_array, rows)
  assert_row_code_withheld(private_array, public_map, keyed)
  assert_row_code_withheld(private_map, public_map, keyed)
  assert_row_code_withheld(private_map, public_array, rows)
  assert_row_code_withheld(public_array, private_array, rows)
  assert_row_code_withheld(public_map, private_map, keyed)
}
