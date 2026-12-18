///|
struct PrivMeta {
  note : String?
}

///|
struct PrivTag {
  name : String
  code : String?
}

///|
struct PrivItem {
  id : String
  title : String
  revision : String?
  meta : PrivMeta?
  tags : Array[PrivTag]?
}

///|
struct PrivEdit {
  id : String
  title : String
  expected_revision : String
  meta : PrivMeta?
  tags : Array[PrivTag]?
}

///|
struct PrivQuery {
  id : String
  title : String?
}

///|
/// Which read-side declarations make a field private.
struct PrivReadShape {
  title : Bool
  note : Bool
  code : Bool
  tags : Bool
  input_title : Bool
}

///|
fn public_read_shape() -> PrivReadShape {
  { title: false, note: false, code: false, tags: false, input_title: false, }
}

///|
fn priv_meta_schema(secret : Bool) -> @schema.Schema[PrivMeta] {
  @schema.object(b => {
    let note = b.opt("note", @schema.string(), m => m.note, secret~)
    r => { note: r.get(note), }
  })
}

///|
fn priv_tag_schema(secret : Bool) -> @schema.Schema[PrivTag] {
  @schema.object(b => {
    let name = b.req("name", @schema.string(), t => t.name)
    let code = b.opt("code", @schema.string(), t => t.code, secret~)
    r => { name: r.get(name), code: r.get(code), }
  })
}

///|
fn priv_item_schema(shape : PrivReadShape) -> @schema.Schema[PrivItem] {
  let tag = priv_tag_schema(shape.code)
  let tags = if shape.tags {
    @schema.array(tag.secret())
  } else {
    @schema.array(tag)
  }
  @schema.object(b => {
    let id = b.req("id", @schema.string(), x => x.id)
    let title = b.req(
      "title",
      @schema.string(),
      x => x.title,
      secret=shape.title,
    )
    let revision = b.opt("revision", @schema.string(), x => x.revision)
    let meta = b.opt("meta", priv_meta_schema(shape.note), x => x.meta)
    let tags = b.opt("tags", tags, x => x.tags)
    r => {
      id: r.get(id),
      title: r.get(title),
      revision: r.get(revision),
      meta: r.get(meta),
      tags: r.get(tags),
    }
  })
}

///|
fn priv_edit_spec() -> @spec.OpSpec[PrivEdit, PrivItem, Error] {
  let input : @schema.Schema[PrivEdit] = @schema.object(b => {
    let id = b.req("id", @schema.string(), x => x.id)
    let title = b.req("title", @schema.string(), x => x.title)
    let revision = b.req("expected_revision", @schema.string(), x => {
      x.expected_revision
    })
    let meta = b.opt("meta", priv_meta_schema(false), x => x.meta)
    let tags = b.opt("tags", @schema.array(priv_tag_schema(false)), x => x.tags)
    r => {
      id: r.get(id),
      title: r.get(title),
      expected_revision: r.get(revision),
      meta: r.get(meta),
      tags: r.get(tags),
    }
  })
  @spec.OpSpec::new(
    name="item_edit",
    summary="Edit an item",
    effect=Mutating,
    replay=Required,
    input~,
    output=priv_item_schema(public_read_shape()),
    http=@spec.HttpBind::new(Patch, "/items/{id}"),
    reconcile_ops=["item_get"],
  )
}

///|
fn priv_read_spec(
  shape : PrivReadShape,
) -> @spec.OpSpec[PrivQuery, PrivItem, Error] {
  let input : @schema.Schema[PrivQuery] = @schema.object(b => {
    let id = b.req("id", @schema.string(), q => q.id)
    let title = b.opt("title", @schema.string(), q => q.title, secret=true)
    r => { id: r.get(id), title: r.get(title), }
  })
  let input : @schema.Schema[PrivQuery] = if shape.input_title {
    input
  } else {
    @schema.object(b => {
      let id = b.req("id", @schema.string(), q => q.id)
      r => { id: r.get(id), title: None, }
    })
  }
  @spec.OpSpec::new(
    name="item_get",
    summary="Read an item",
    effect=ReadOnly,
    input~,
    output=priv_item_schema(shape),
    http=if shape.input_title {
      @spec.HttpBind::new(Post, "/items/{id}/view")
    } else {
      @spec.HttpBind::new(Get, "/items/{id}")
    },
  )
}

///|
/// A host projection that flattens `meta` and keys `tags` rows by name, so
/// nested and row values can reach the draft.
fn priv_fields_of(value : Json) -> Map[String, @headless.FieldDraft] {
  let out = @transport.project_draft_fields(value, row_id_of=(key, item) => {
    if key == "tags" &&
      item is Object(fields) &&
      fields.get("name") is Some(String(name)) {
      Some(name)
    } else {
      None
    }
  })
  if value is Object(fields) && fields.get("meta") is Some(Object(meta)) {
    for key, child in meta {
      if child is String(text) {
        out["/meta/" + key] = RawText(text)
      }
    }
  }
  out
}

///|
fn priv_bridge(shape : PrivReadShape) -> RuntimeBridge raise {
  let bridge = receipt_fixture_bridge()
  let write = priv_edit_spec()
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
  let read = priv_read_spec(shape)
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
  bridge
}

///|
let priv_title = "PRIVATE-TITLE-FIXTURE"

///|
let priv_note = "PRIVATE-NOTE-FIXTURE"

///|
let priv_code = "PRIVATE-CODE-FIXTURE"

///|
fn priv_reply() -> @transport.FakeReply {
  @transport.FakeReply::ok({
    "id": "IT-1",
    "title": Json::string(priv_title),
    "revision": "r2",
    "meta": { "note": Json::string(priv_note) },
    "tags": [{ "name": "alpha", "code": Json::string(priv_code) }],
  })
}

///|
fn open_conflicting_item(
  bridge : RuntimeBridge,
  wire : @transport.FakeTransport,
) -> Int32 raise {
  let seed =
    #|{"id":"IT-1","title":"Original","meta":{"note":"local note"}}
  let form = bridge.open_form("item_edit", "r1", seed)
  assert_true(form > 0)
  assert_eq(bridge.apply_text_edit(form, "/title", "Local edit"), 0)
  assert_eq(bridge.submit_form(form, 0UL), 0)
  wire.otherwise(@transport.FakeReply::revision_conflict(revision="r2"))
  bridge.pump(wire, 0UL)
  assert_false(bridge.draft_metadata(form).unwrap().conflict_ready)
  assert_true(bridge.draft_at(form).unwrap().pending_conflict() is Some(_))
  form
}

///|
fn field_draft_text(value : @headless.FieldDraft) -> String {
  match value {
    RawText(text) => text
    Bool(flag) => flag.to_string()
    Rows(rows) => {
      let out = StringBuilder()
      for row in rows {
        out.write_string(row.row_id)
        for name in row.field_names() {
          out.write_string(" " + name + "=")
          out.write_string(field_draft_text(row.field(name).unwrap()))
        }
      }
      out.to_string()
    }
    Absent | ExplicitNull => ""
  }
}

///|
/// Everything a host could read about one form: the controls, the persistable
/// snapshot and the pending conflict snapshot.
fn visible_form_text(bridge : RuntimeBridge, form : Int32) -> String {
  let out = StringBuilder()
  for pointer in ["/id", "/title", "/meta/note"] {
    out.write_string(bridge.read_field(form, pointer).unwrap_or(""))
    out.write_string("\n")
  }
  out.write_string(bridge.persistable_snapshot(form).unwrap().stringify())
  let draft = bridge.draft_at(form).unwrap()
  for pointer in draft.field_pointers() {
    out.write_string(field_draft_text(draft.field(pointer).unwrap()))
    out.write_string("\n")
  }
  if draft.pending_conflict() is Some(conflict) {
    for pointer in conflict.server_snapshot.pointers() {
      out.write_string(
        field_draft_text(conflict.server_snapshot.field(pointer).unwrap()),
      )
      out.write_string("\n")
    }
  }
  out.to_string()
}

///|
fn assert_private_hidden(
  bridge : RuntimeBridge,
  form : Int32,
  markers : Array[String],
) -> Unit raise {
  let text = visible_form_text(bridge, form)
  for marker in markers {
    if text.contains(marker) {
      fail("private read value \{marker} reached the form")
    }
  }
}

///|
fn refresh_then_reload(
  bridge : RuntimeBridge,
  wire : @transport.FakeTransport,
  form : Int32,
) -> Unit raise {
  assert_eq(bridge.refresh_conflict(form, 2UL), 0)
  wire.otherwise(priv_reply())
  bridge.pump(wire, 2UL)
  assert_true(bridge.draft_metadata(form).unwrap().conflict_ready)
  assert_eq(bridge.read_field(form, "/title"), Some("Local edit"))
  assert_eq(bridge.resolve_conflict(form, 1, 3UL), 0)
  let draft = bridge.draft_at(form).unwrap()
  assert_true(draft.pending_conflict() is None)
  assert_eq(draft.base_revision, Some("r2"))
  assert_false(draft.dirty)
}

///|
test "reload clears a title the read output declares secret" {
  let bridge = priv_bridge({ ..public_read_shape(), title: true, })
  let wire = @transport.FakeTransport::new()
  let form = open_conflicting_item(bridge, wire)
  assert_eq(bridge.refresh_conflict(form, 2UL), 0)
  wire.otherwise(priv_reply())
  bridge.pump(wire, 2UL)
  assert_private_hidden(bridge, form, [priv_title])
  assert_eq(bridge.resolve_conflict(form, 1, 3UL), 0)
  assert_private_hidden(bridge, form, [priv_title])
  let draft = bridge.draft_at(form).unwrap()
  assert_true(draft.field("/title") == Some(Absent))
  assert_eq(bridge.read_field(form, "/title"), None)
  // Public read fields are still adopted.
  assert_eq(bridge.read_field(form, "/meta/note"), Some(priv_note))
  assert_eq(draft.base_revision, Some("r2"))
  assert_false(draft.dirty)
  // The cleared field is required, so the user has to enter it again.
  assert_eq(bridge.submit_form(form, 4UL), -2)
  assert_eq(bridge.form_status(form).unwrap().field_errors, [
    ("/title", "invalid_field"),
  ])
}

///|
test "mark after a reconcile read clears a secret title" {
  let bridge = priv_bridge({ ..public_read_shape(), title: true, })
  let wire = @transport.FakeTransport::new()
  let form = bridge.open_form(
    "item_edit",
    "r1",
    (
      #|{"id":"IT-1","title":"Original","meta":{"note":"local note"}}
    ),
  )
  assert_eq(bridge.apply_text_edit(form, "/title", "Submitted"), 0)
  assert_eq(bridge.submit_form(form, 0UL), 0)
  let frozen = bridge.forms[form].active.unwrap().handle
  wire.otherwise(@transport.FakeReply::timeout())
  bridge.pump(wire, 0UL)
  assert_eq(bridge.resolve_frozen(frozen, 2, 1UL), 0)
  wire.otherwise(priv_reply())
  bridge.pump(wire, 1UL)
  assert_eq(
    issue_status(bridge, form).get("reconcile_revision"),
    Some(Json::string("r2")),
  )
  assert_private_hidden(bridge, form, [priv_title])
  assert_eq(bridge.resolve_frozen(frozen, 3, 2UL), 0)
  let draft = bridge.draft_at(form).unwrap()
  assert_eq(draft.base_revision, Some("r2"))
  assert_true(draft.field("/title") == Some(Absent))
  assert_eq(bridge.read_field(form, "/meta/note"), Some(priv_note))
  assert_private_hidden(bridge, form, [priv_title])
}

///|
test "reload confirmed before the read returns clears a secret title" {
  let bridge = priv_bridge({ ..public_read_shape(), title: true, })
  let wire = @transport.FakeTransport::new()
  let form = open_conflicting_item(bridge, wire)
  // Action 1 without a snapshot reads first, then confirms automatically.
  assert_eq(bridge.resolve_conflict(form, 1, 2UL), 0)
  wire.otherwise(priv_reply())
  bridge.pump(wire, 2UL)
  let draft = bridge.draft_at(form).unwrap()
  assert_true(draft.pending_conflict() is None)
  assert_eq(draft.base_revision, Some("r2"))
  assert_true(draft.field("/title") == Some(Absent))
  assert_private_hidden(bridge, form, [priv_title])
}

///|
test "reload clears a nested field the read output declares secret" {
  let bridge = priv_bridge({ ..public_read_shape(), note: true, })
  let wire = @transport.FakeTransport::new()
  let form = open_conflicting_item(bridge, wire)
  refresh_then_reload(bridge, wire, form)
  assert_private_hidden(bridge, form, [priv_note])
  assert_eq(bridge.read_field(form, "/meta/note"), None)
  assert_eq(bridge.read_field(form, "/title"), Some(priv_title))
}

///|
test "reload drops a secret field inside array rows and keeps the rows" {
  let bridge = priv_bridge({ ..public_read_shape(), code: true, })
  let wire = @transport.FakeTransport::new()
  let form = open_conflicting_item(bridge, wire)
  refresh_then_reload(bridge, wire, form)
  assert_private_hidden(bridge, form, [priv_code])
  guard bridge.draft_at(form).unwrap().field("/tags") is Some(Rows([row])) else {
    fail("the public rows should be adopted")
  }
  assert_eq(row.row_id, "alpha")
  assert_true(row.field("code") is None)
}

///|
test "reload clears an array whose items the read output declares secret" {
  let bridge = priv_bridge({ ..public_read_shape(), tags: true, })
  let wire = @transport.FakeTransport::new()
  let form = open_conflicting_item(bridge, wire)
  refresh_then_reload(bridge, wire, form)
  assert_private_hidden(bridge, form, [priv_code, "alpha"])
  assert_true(bridge.draft_at(form).unwrap().field("/tags") == Some(Absent))
}

///|
test "reload clears an echo of a read input write-only field" {
  let bridge = priv_bridge({ ..public_read_shape(), input_title: true, })
  let wire = @transport.FakeTransport::new()
  let form = open_conflicting_item(bridge, wire)
  refresh_then_reload(bridge, wire, form)
  let request = wire.request(wire.started().last().unwrap()).unwrap()
  assert_eq(request.verb, Post)
  assert_false(request.body_text().contains("Local edit"))
  assert_private_hidden(bridge, form, [priv_title])
  assert_true(bridge.draft_at(form).unwrap().field("/title") == Some(Absent))
  assert_eq(bridge.read_field(form, "/meta/note"), Some(priv_note))
}

///|
test "keep and dismiss are unchanged when the read output is secret" {
  for action in [2, 3] {
    let bridge = priv_bridge({ ..public_read_shape(), title: true, })
    let wire = @transport.FakeTransport::new()
    let form = open_conflicting_item(bridge, wire)
    assert_eq(bridge.refresh_conflict(form, 2UL), 0)
    wire.otherwise(priv_reply())
    bridge.pump(wire, 2UL)
    assert_eq(bridge.resolve_conflict(form, action, 3UL), 0)
    let draft = bridge.draft_at(form).unwrap()
    assert_true(draft.pending_conflict() is None)
    assert_eq(bridge.read_field(form, "/title"), Some("Local edit"))
    assert_eq(bridge.read_field(form, "/meta/note"), Some("local note"))
    assert_true(draft.dirty)
    let revision = if action == 2 { "r2" } else { "r1" }
    assert_eq(draft.base_revision, Some(revision))
    assert_private_hidden(bridge, form, [priv_title])
  }
}
