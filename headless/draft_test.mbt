///|
test "refreshes and receipts preserve every kind of locked draft" {
  let original = @headless.DraftState::new(
    form_instance_id=1UL,
    contract=rename_contract(),
    base_revision="1",
    values=draft_values(),
  )
  let (dirty, _) = original.apply(
    EditField(pointer="/title", value=RawText("edited")),
  )
  let (composing, _) = original.apply(CompositionStart(pointer="/title"))
  let (both, _) = composing.apply(
    CompositionUpdate(pointer="/title", value=RawText("新标")),
  )
  let states = [
    (dirty, true, false, "edited"),
    (composing, false, true, "old title"),
    (both, true, true, "新标"),
    (original, false, false, "old title"),
  ]
  let remote : Map[String, @headless.FieldDraft] = {
    "/title": RawText("remote"),
  }
  let events : Array[@headless.DraftEvent] = [
    ResourceRefresh(revision=Some("2"), values=remote),
    ReceiptApply(received_at_seq=1UL, revision=Some("2"), values=remote),
  ]
  for event in events {
    for (draft, dirty, composing, local_title) in states {
      assert_eq(draft.dirty, dirty)
      assert_eq(draft.is_composing(), composing)
      let (next, effects) = draft.apply(event)
      assert_eq(effects, [Notice(RemoteUpdated(revision=Some("2")))])
      assert_eq(next.dirty, dirty)
      assert_eq(next.composing_pointers(), draft.composing_pointers())
      assert_eq(next.edit_gen, draft.edit_gen)
      assert_true(next.field("/id") == draft.field("/id"))
      if dirty || composing {
        assert_eq(next.base_revision, Some("1"))
        assert_eq(next.field("/title").unwrap().text(), Some(local_title))
      } else {
        assert_eq(next.base_revision, Some("2"))
        assert_eq(next.field("/title").unwrap().text(), Some("remote"))
      }
    }
  }
}

///|
test "composition defers validation and submission until commit" {
  let values = draft_values()
  values["/expected_revision"] = RawText("1")
  let (session, form) = fresh_session().open_form(
    contract=rename_contract(),
    base_revision="1",
    values~,
  )
  let (session, _) = session.edit(form, CompositionStart(pointer="/title"))
  let (session, _) = session.edit(
    form,
    CompositionUpdate(pointer="/title", value=RawText("")),
  )
  assert_eq(
    session.draft(form).unwrap().validate(),
    SuppressedWhileComposing(["/title"]),
  )
  let session = assert_blocked(
    session,
    form,
    ComposingInProgress(pointer="/title"),
  )
  let (session, effects) = session.edit(
    form,
    CompositionCommit(pointer="/title", value=RawText("新标题")),
  )
  assert_eq(effects, [])
  assert_eq(session.draft(form).unwrap().validate(), Checked([]))
  let (_, intent) = submit_intent(session, form)
  guard intent.canonical_json() is Object(input) else {
    fail("expected object input")
  }
  assert_eq(input.get("title"), Some(Json::string("新标题")))
}

///|
test "draft fields preserve omission, explicit null, empty text, booleans and row identity" {
  let draft = @headless.DraftState::new(
    form_instance_id=1UL,
    contract=rename_contract(),
    values={
      "/id": Absent,
      "/secret_note": ExplicitNull,
      "/title": RawText(""),
      "/enabled": Bool(true),
      "/amount": RawText("-"),
    },
  )
  let first = @headless.DraftRow::new(row_id="row-a", fields={
    "name": RawText("first"),
  }).unwrap()
  let second = @headless.DraftRow::new(row_id="row-b", fields={
    "name": RawText("second"),
  }).unwrap()
  let (draft, effects) = draft.apply(
    EditField(pointer="/items", value=Rows([first, second])),
  )
  assert_eq(effects, [])
  let (draft, effects) = draft.apply(
    EditField(pointer="/items", value=Rows([second, first])),
  )
  assert_eq(effects, [])
  guard draft.field("/items") is Some(Rows([row_b, row_a])) else {
    fail("expected two rows")
  }
  assert_eq(row_b.row_id, "row-b")
  assert_eq(row_a.row_id, "row-a")
  assert_true(row_b.field("name") == Some(RawText("second")))
  guard draft.to_input_json() is Ok(Object(input)) else {
    fail("expected object input")
  }
  assert_eq(input.get("id"), None)
  assert_eq(input.get("secret_note"), Some(Json::null()))
  assert_eq(input.get("title"), Some(Json::string("")))
  assert_eq(input.get("enabled"), Some(Json::boolean(true)))
  assert_eq(input.get("amount"), Some(Json::string("-")))
  assert_eq(
    input.get("items"),
    Some(
      Json::array([
        Json::object({ "name": Json::string("second") }),
        Json::object({ "name": Json::string("first") }),
      ]),
    ),
  )
}

///|
test "incomplete numeric input remains editable as raw text" {
  let input : @schema.Schema[Int32] = @schema.object(b => {
    let count = b.req("count", @schema.int(), n => n)
    r => r.get(count)
  })
  let spec : @spec.OpSpec[Int32, Unit, Error] = @spec.OpSpec::new(
    name="count_set",
    summary="Set count",
    effect=Mutating,
    replay=Required,
    input~,
    output=@schema.empty_object(),
  )
  let draft = @headless.DraftState::new(
    form_instance_id=1UL,
    contract=@headless.OpContract::of_spec(spec, contract_rev="1"),
  )
  let (draft, _) = draft.apply(EditField(pointer="/count", value=RawText("-")))
  assert_eq(draft.field("/count").unwrap().text(), Some("-"))
  guard draft.to_input_json() is Err([error]) else {
    fail("expected an incomplete number error")
  }
  assert_eq(error.pointer, "/count")
  let (draft, _) = draft.apply(EditField(pointer="/count", value=RawText("-2")))
  assert_eq(
    draft.to_input_json(),
    Ok(Json::object({ "count": Json::number(-2.0) })),
  )
}

///|
test "row edits reject duplicate IDs and the row constructor rejects blank IDs" {
  for row_id in ["", "  "] {
    assert_true(@headless.DraftRow::new(row_id~, fields=Map([])) is None)
  }
  let first = @headless.DraftRow::new(row_id="same", fields={
    "name": RawText("first"),
  }).unwrap()
  let duplicate = @headless.DraftRow::new(row_id="same", fields={
    "name": RawText("second"),
  }).unwrap()
  let draft = @headless.DraftState::new(
    form_instance_id=1UL,
    contract=rename_contract(),
    values={ "/items": Rows([first]) },
  )
  let (next, effects) = draft.apply(
    EditField(pointer="/items", value=Rows([first, duplicate])),
  )
  assert_true(effects is [Notice(MalformedEdit(pointer="/items", reason=_))])
  assert_true(next.field("/items") == Some(Rows([first])))
  assert_eq(next.edit_gen, draft.edit_gen)
  assert_false(next.dirty)
}

///|
test "integer revision_pointer coerces base_revision via schema and rejects non-integers" {
  let input : @schema.Schema[(String, Int32)] = @schema.object(b => {
    let title = b.req("title", @schema.string(min_len=1), p => p.0)
    let expected_revision = b.req("expected_revision", @schema.int(min=1), p => {
      p.1
    })
    r => (r.get(title), r.get(expected_revision))
  })
  let spec : @spec.OpSpec[(String, Int32), Unit, Error] = @spec.OpSpec::new(
    name="issue_rename_int_rev",
    summary="Rename with integer revision",
    effect=Mutating,
    replay=Required,
    input~,
    output=@schema.empty_object(),
  )
  let contract = @headless.OpContract::of_spec(
    spec,
    contract_rev="1",
    revision_pointer="/expected_revision",
  )
  let draft = @headless.DraftState::new(
    form_instance_id=1UL,
    contract~,
    base_revision="3",
    values={ "/title": RawText("Renamed") },
  )
  assert_eq(
    draft.staged_input_json(),
    Ok(
      Json::object({
        "title": Json::string("Renamed"),
        "expected_revision": Json::number(3.0),
      }),
    ),
  )
  assert_eq(draft.validate(), Checked([]))
  let bad = @headless.DraftState::new(
    form_instance_id=2UL,
    contract~,
    base_revision="not-a-number",
    values={ "/title": RawText("Renamed") },
  )
  guard bad.staged_input_json() is Err([error]) else {
    fail("expected integer coercion failure for non-numeric base_revision")
  }
  assert_eq(error.pointer, "/expected_revision")
}

///|
test "DraftState::new and remote updates reject malformed pointers and duplicate row_ids" {
  let row_a1 = @headless.DraftRow::new(row_id="row-1", fields={
    "label": RawText("first"),
  }).unwrap()
  let row_a2 = @headless.DraftRow::new(row_id="row-1", fields={
    "label": RawText("duplicate"),
  }).unwrap()
  let row_b = @headless.DraftRow::new(row_id="row-2", fields={
    "label": RawText("second"),
  }).unwrap()
  let draft = @headless.DraftState::new(
    form_instance_id=1UL,
    contract=rename_contract(),
    base_revision="1",
    values={
      "no_slash": RawText("bad"),
      "/": RawText("bad-root"),
      "/title": RawText("valid"),
      "/bad_rows": Rows([row_a1, row_a2]),
      "/good_rows": Rows([row_a1, row_b]),
    },
  )
  assert_eq(draft.field_pointers(), ["/title", "/good_rows"])
  let (refreshed, _) = draft.apply(
    ResourceRefresh(revision=Some("2"), values={
      "relative": RawText("bad"),
      "/bad_refresh_rows": Rows([row_a1, row_a2]),
      "/title": RawText("updated"),
    }),
  )
  assert_eq(refreshed.field_pointers(), ["/title", "/good_rows"])
  assert_true(refreshed.field("/title") == Some(RawText("updated")))
  assert_eq(refreshed.base_revision, Some("2"))
}
