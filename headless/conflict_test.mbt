///|
fn raise_revision_conflict() -> (@headless.BindingSession, UInt64, UInt64) raise {
  let (session, form) = open_rename(fresh_session())
  let (session, _) = session.edit(form, CompositionStart(pointer="/title"))
  let (session, _) = session.edit(
    form,
    CompositionUpdate(pointer="/title", value=RawText("mi")),
  )
  let (session, query) = session.begin_query(
    op_name="issues_get",
    canonical_query="ISS-1",
  )
  let (session, admission, _) = session.apply_query_response(
    query,
    value=Json::object({ "title": Json::string("theirs") }),
    revision="2",
  )
  assert_eq(admission, Accepted)
  let remote = session.resources.get(query.key).unwrap()
  let (session, effects) = session.edit(
    form,
    ResourceRefresh(revision=remote.revision, values={
      "/title": RawText("theirs"),
    }),
  )
  assert_eq(effects, [Notice(RemoteUpdated(revision=Some("2")))])
  assert_eq(
    session.draft(form).unwrap().field("/title").unwrap().text(),
    Some("mi"),
  )
  let (session, _) = session.edit(
    form,
    CompositionCommit(pointer="/title", value=RawText("mine")),
  )
  let (session, intent) = submit_intent(session, form)
  guard intent.canonical_json() is Object(input) else {
    fail("expected object input")
  }
  assert_eq(input.get("expected_revision"), Some(Json::string("1")))
  let (session, decision, effects) = session.settle(
    intent.intent_id,
    Faulted(
      fault=@spec.Fault::conflict(
        code="revision_conflict",
        message="revision advanced",
      ),
      server_snapshot=Some(
        @headless.ServerSnapshot::new(revision="2", values={
          "/title": RawText("theirs"),
        }),
      ),
    ),
  )
  let draft = session.draft(form).unwrap()
  let generation = draft.edit_gen
  assert_eq(
    decision,
    RevisionConflict(intent_id=intent.intent_id, conflict_edit_gen=generation),
  )
  assert_eq(effects, [Notice(ConflictPending(conflict_edit_gen=generation))])
  assert_eq(
    session.intents.get(intent.intent_id).unwrap().status,
    ConflictRefused,
  )
  let pending = draft.pending_conflict().unwrap()
  assert_eq(pending.intent_id, Some(intent.intent_id))
  assert_eq(pending.conflict_edit_gen, generation)
  assert_eq(pending.server_snapshot.revision, Some("2"))
  assert_eq(
    pending.server_snapshot.field("/title").unwrap().text(),
    Some("theirs"),
  )
  assert_eq(draft.base_revision, Some("1"))
  let session = assert_blocked(session, form, PendingConflictUnresolved)
  (session, form, generation)
}

///|
test "the current conflict confirmation can reload or rebaseline local edits" {
  let (session, form, generation) = raise_revision_conflict()
  let choices : Array[(@headless.ConflictAction, String, Bool)] = [
    (ReloadFromServer, "theirs", false),
    (KeepLocalDraft, "mine", true),
  ]
  for (action, expected_title, expected_dirty) in choices {
    let (confirmed, effects) = session.edit(
      form,
      ConfirmConflict(action~, confirmed_edit_gen=generation),
    )
    let draft = confirmed.draft(form).unwrap()
    assert_eq(effects, [])
    assert_true(draft.pending_conflict() is None)
    assert_eq(draft.base_revision, Some("2"))
    assert_eq(draft.field("/title").unwrap().text(), Some(expected_title))
    assert_eq(draft.dirty, expected_dirty)
    assert_true(draft.edit_gen > generation)
    let (_, intent) = submit_intent(confirmed, form)
    guard intent.canonical_json() is Object(input) else {
      fail("expected object input")
    }
    assert_eq(input.get("expected_revision"), Some(Json::string("2")))
    assert_eq(input.get("title"), Some(Json::string(expected_title)))
  }
}

///|
test "a new keystroke voids either confirmation from the old edit generation" {
  let (session, form, generation) = raise_revision_conflict()
  let (session, _) = session.edit(
    form,
    EditField(pointer="/title", value=RawText("mine again")),
  )
  let before = session.draft(form).unwrap()
  let actions : Array[@headless.ConflictAction] = [
    ReloadFromServer,
    KeepLocalDraft,
  ]
  for action in actions {
    let (next, effects) = session.edit(
      form,
      ConfirmConflict(action~, confirmed_edit_gen=generation),
    )
    let after = next.draft(form).unwrap()
    assert_eq(effects, [
      Notice(
        StaleConfirmationIgnored(
          confirmed_edit_gen=generation,
          edit_gen=before.edit_gen,
        ),
      ),
    ])
    assert_eq(after.persistable_snapshot(), before.persistable_snapshot())
    assert_eq(after.field("/title").unwrap().text(), Some("mine again"))
    assert_eq(after.base_revision, Some("1"))
    let pending = after.pending_conflict().unwrap()
    assert_eq(
      pending.conflict_edit_gen,
      before.pending_conflict().unwrap().conflict_edit_gen,
    )
    assert_eq(pending.intent_id, before.pending_conflict().unwrap().intent_id)
    assert_eq(pending.server_snapshot.revision, Some("2"))
    assert_eq(
      pending.server_snapshot.field("/title").unwrap().text(),
      Some("theirs"),
    )
    ignore(assert_blocked(next, form, PendingConflictUnresolved))
  }
}
