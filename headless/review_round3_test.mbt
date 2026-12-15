// Regressions for the second review round: three small P1 leaks, plus the two
// P2 tidy-ups. Shared helpers come from `smoke_test.mbt` and `intent_test.mbt`.

///|
test "a dead session's ticket cannot evict the live query holding its slot" {
  let (session, _) = open_rename(fresh_session())
  // Two session values, same identity, both at generation zero: a host that
  // rebuilt the session still holds the first one's ticket.
  let (_, dead) = session.begin_query(op_name="issues_get")
  let (session, live) = session.begin_query(op_name="issues_list")
  let (session, admission, effects) = session.apply_query_response(
    dead,
    value=Json::number(1.0),
    revision="1",
  )
  assert_eq(admission, DiscardedStaleEpoch)
  assert_eq(effects, [Notice(StaleResponseDiscarded(op_name="issues_get"))])
  // The refusal retired nothing, so the query that really is in flight under
  // that generation still lands.
  let (session, admitted, _) = session.apply_query_response(
    live,
    value=Json::number(2.0),
    revision="2",
  )
  assert_eq(admitted, Accepted)
  assert_true(session.resources.get(live.key) is Some(_))
}

///|
test "a halt cannot be latched for another identity's receipt" {
  let (session, form) = open_rename(fresh_session())
  let (session, intent) = submit_intent(session, form)
  let (session, _, _) = session.settle(intent.intent_id, ResponseLost)
  let (session, _) = session.switch_identity(other_identity())
  // The payload belongs to `user-1`. Latching it here would lock `user-2` out
  // over a receipt that is not theirs.
  let (session, effects) = session.halt_on_receipt_decode_failure(
    intent_id=intent.intent_id,
    raw_payload=Json::string("unreadable"),
    errors=[{ pointer: "/revision", code: "string.expected", message: "bad", }],
  )
  assert_eq(effects, [Notice(StaleResponseDiscarded(op_name="issues_rename"))])
  assert_false(session.receipts.is_halted_for(session.identity))
  let (session, read_form) = session.open_form(contract=read_contract())
  let (_, outcome, _) = session.submit(read_form)
  assert_true(outcome is Submitted(intent_id=_))
}

///|
test "an archived halt is never shown to another identity" {
  let (session, form) = open_rename(fresh_session())
  let home = session.identity
  let (session, intent) = submit_intent(session, form)
  let (session, _, _) = session.settle(intent.intent_id, ResponseLost)
  let (session, _) = session.halt_on_receipt_decode_failure(
    intent_id=intent.intent_id,
    raw_payload=Json::string("unreadable"),
    errors=[{ pointer: "/revision", code: "string.expected", message: "bad", }],
  )
  let (session, _) = session.acknowledge_receipt_halt()
  assert_eq(session.receipts.archived_halts_for(home).length(), 1)
  let (session, _) = session.switch_identity(other_identity())
  // The evidence is kept, but it is `user-1`'s payload and `user-2` may not
  // read it.
  assert_eq(session.receipts.archived_halts_for(session.identity).length(), 0)
  let (session, _) = session.switch_identity(home)
  let kept = session.receipts.archived_halts_for(home)
  assert_eq(kept.length(), 1)
  assert_true(kept[0].raw_payload() == Json::string("unreadable"))
}

///|
test "recovery hints and conflict codes cannot be edited through their getters" {
  let contract = rename_contract()
  let ops = contract.reconcile_ops()
  ops.push("issues_delete")
  assert_eq(contract.reconcile_ops(), ["issues_get"])
  let codes = contract.conflict_codes()
  codes.push("anything_goes")
  assert_eq(contract.conflict_codes(), ["revision_conflict"])
  let (session, form) = open_rename(fresh_session())
  let (session, intent) = submit_intent(session, form)
  // Same for the snapshots frozen onto the intent: what a reconciliation banner
  // is told to offer is fixed at freeze time.
  let frozen_ops = intent.reconcile_ops()
  frozen_ops.push("issues_delete")
  let frozen_codes = intent.conflict_codes()
  frozen_codes.push("anything_goes")
  let reread = session.intents.get(intent.intent_id).unwrap()
  assert_eq(reread.reconcile_ops(), ["issues_get"])
  assert_eq(reread.conflict_codes(), ["revision_conflict"])
  assert_false(reread.is_conflict_code("anything_goes"))
}

///|
test "a halted receipt's errors cannot be edited after the fact" {
  let (session, form) = open_rename(fresh_session())
  let (session, intent) = submit_intent(session, form)
  let (session, _, _) = session.settle(intent.intent_id, ResponseLost)
  let errors : Array[@schema.FieldError] = [
    { pointer: "/revision", code: "string.expected", message: "bad", },
  ]
  let (session, _) = session.halt_on_receipt_decode_failure(
    intent_id=intent.intent_id,
    raw_payload=Json::string("unreadable"),
    errors~,
  )
  // Neither the array the host kept nor the one it is handed back may change
  // the reconciliation view's evidence.
  errors.push({ pointer: "/title", code: "invented", message: "nope", })
  let halted = session.receipts.halted_for(session.identity).unwrap()
  assert_eq(halted.errors().length(), 1)
  let handed_back = halted.errors()
  handed_back.push({ pointer: "/title", code: "invented", message: "nope", })
  assert_eq(
    session.receipts.halted_for(session.identity).unwrap().errors().length(),
    1,
  )
}

///|
test "the locked schema cannot be edited through schema_at" {
  let contract = rename_contract()
  guard contract.schema_at("/title") is Some(Object(node)) else {
    fail("no schema at /title")
  }
  node["type"] = Json::string("tampered")
  guard contract.schema_at("/title") is Some(Object(reread)) else {
    fail("no schema at /title")
  }
  assert_true(reread.get("type") != Some(Json::string("tampered")))
  // The whole-document form is copied too.
  guard contract.schema_at("") is Some(Object(root)) else { fail("no root") }
  root["type"] = Json::string("tampered")
  guard contract.schema_at("") is Some(Object(root_again)) else {
    fail("no root")
  }
  assert_true(root_again.get("type") != Some(Json::string("tampered")))
}

///|
test "a row's field cannot be edited through the row it came from" {
  let inner = [
    @headless.DraftRow::new(row_id="inner", fields={
      "name": RawText("original"),
    }).unwrap(),
  ]
  let row = @headless.DraftRow::new(row_id="outer", fields={
    "children": Rows(inner),
  }).unwrap()
  guard row.field("children") is Some(Rows(handed_back)) else {
    fail("no children")
  }
  handed_back.push(
    @headless.DraftRow::new(row_id="sneaked", fields={ "name": RawText("nope") }).unwrap(),
  )
  guard row.field("children") is Some(Rows(reread)) else { fail("no children") }
  assert_eq(reread.length(), 1)
}

///|
test "a conflict reload is held while an IME composition is open" {
  let (session, form) = open_rename(fresh_session())
  let (session, _) = session.edit(form, CompositionStart(pointer="/title"))
  let (session, _) = session.edit(
    form,
    CompositionUpdate(pointer="/title", value=RawText("新标")),
  )
  let (session, _) = session.edit(
    form,
    ConflictDetected(
      intent_id=None,
      server_snapshot=@headless.ServerSnapshot::new(revision="2", values={
        "/title": RawText("theirs"),
      }),
    ),
  )
  let draft = session.draft(form).unwrap()
  let (held, effects) = session.edit(
    form,
    ConfirmConflict(action=ReloadFromServer, confirmed_edit_gen=draft.edit_gen),
  )
  // Adopting the server's text would replace what the IME still owns and leave
  // `composing` pointing at characters the host no longer has.
  assert_eq(effects, [Notice(ConflictHeldWhileComposing(pointers=["/title"]))])
  let still = held.draft(form).unwrap()
  assert_true(still.pending_conflict() is Some(_))
  assert_true(still.field("/title") == Some(RawText("新标")))
  assert_eq(still.composing_pointers(), ["/title"])
  // Once the composition closes, the same decision goes through.
  let (session, _) = session.edit(
    form,
    CompositionCommit(pointer="/title", value=RawText("新标题")),
  )
  let draft = session.draft(form).unwrap()
  let (session, _) = session.edit(
    form,
    ConfirmConflict(action=ReloadFromServer, confirmed_edit_gen=draft.edit_gen),
  )
  let reloaded = session.draft(form).unwrap()
  assert_true(reloaded.pending_conflict() is None)
  assert_true(reloaded.field("/title") == Some(RawText("theirs")))
  assert_true(reloaded.composing_pointers().is_empty())
}
