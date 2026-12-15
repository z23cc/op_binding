// Smoke coverage: proves the public API composes and that the two invariants
// the tech plan calls out first actually hold. The full regression suite lives
// alongside this file.

///|
#derive(Debug, Eq)
struct RenameInput {
  id : String
  title : String
  secret_note : String
  expected_revision : String
}

///|
#derive(Debug, Eq)
struct RenameOutput {
  revision : String
}

///|
fn rename_contract() -> @headless.OpContract {
  let input : @schema.Schema[RenameInput] = @schema.object(b => {
    let id = b.req("id", @schema.string(), s => s.id)
    let title = b.req("title", @schema.string(min_len=1), s => s.title)
    let note = b.req(
      "secret_note",
      @schema.string(),
      s => s.secret_note,
      secret=true,
    )
    let rev = b.req("expected_revision", @schema.string(), s => {
      s.expected_revision
    })
    r => RenameInput::{
      id: r.get(id),
      title: r.get(title),
      secret_note: r.get(note),
      expected_revision: r.get(rev),
    }
  })
  let output : @schema.Schema[RenameOutput] = @schema.object(b => {
    let revision = b.req("revision", @schema.string(), s => s.revision)
    r => RenameOutput::{ revision: r.get(revision), }
  })
  let spec : @spec.OpSpec[RenameInput, RenameOutput, Error] = @spec.OpSpec::new(
    name="issues_rename",
    summary="Rename an issue under an optimistic lock",
    effect=Mutating,
    replay=Required,
    input~,
    output~,
    reconcile_ops=["issues_get"],
  )
  @headless.OpContract::of_spec(
    spec,
    contract_rev="rev-1",
    revision_pointer="/expected_revision",
  )
}

///|
fn fresh_session() -> @headless.BindingSession {
  @headless.BindingSession::new(
    identity=@headless.IntentScope::new(
      service_origin="https://issues.example",
      tenant="acme",
      subject="user-1",
    ),
    keys=@headless.KeyMint::new(@headless.SequenceKeySource::new(prefix="k")),
  )
}

///|
fn draft_values() -> Map[String, @headless.FieldDraft] {
  {
    "/id": RawText("ISS-1"),
    "/title": RawText("old title"),
    "/secret_note": RawText("pa55word"),
  }
}

///|
test "a composing dirty draft keeps its text and its baseline" {
  let session = fresh_session()
  let (session, form) = session.open_form(
    contract=rename_contract(),
    base_revision="1",
    values=draft_values(),
  )
  let (session, _) = session.edit(form, CompositionStart(pointer="/title"))
  let (session, _) = session.edit(
    form,
    CompositionUpdate(pointer="/title", value=RawText("新标")),
  )
  let (session, effects) = session.edit(
    form,
    ResourceRefresh(revision=Some("2"), values={
      "/title": RawText("agent renamed"),
    }),
  )
  let draft = session.draft(form).unwrap()
  assert_eq(draft.base_revision, Some("1"))
  assert_true(draft.field("/title") == Some(RawText("新标")))
  assert_eq(effects, [Notice(RemoteUpdated(revision=Some("2")))])
  assert_true(draft.validate() is SuppressedWhileComposing(["/title"]))
}

///|
test "two independent edits of one resource mint two different keys" {
  let session = fresh_session()
  let (session, form) = session.open_form(
    contract=rename_contract(),
    base_revision="1",
    values=draft_values(),
  )
  let (session, _) = session.edit(
    form,
    EditField(pointer="/title", value=RawText("first")),
  )
  let (session, outcome, _) = session.submit(form)
  guard outcome is Submitted(intent_id=first) else {
    fail("first submit blocked")
  }
  let (session, decision, _) = session.settle(
    first,
    Succeeded(
      output=Json::object({ "revision": Json::string("2") }),
      revision=Some("2"),
      invalidates=[],
    ),
  )
  assert_eq(decision, Committed(received_at_seq=1UL))
  let (session, _) = session.edit(
    form,
    EditField(pointer="/title", value=RawText("second")),
  )
  let (session, outcome, _) = session.submit(form)
  guard outcome is Submitted(intent_id=second) else {
    fail("second submit blocked")
  }
  let key_a = session.intents.get(first).unwrap().replay_key().unwrap()
  let key_b = session.intents.get(second).unwrap().replay_key().unwrap()
  assert_true(key_a != key_b)
  assert_eq(session.intents.get(second).unwrap().base_revision, Some("2"))
}

///|
test "a writeOnly field never reaches a persistable snapshot" {
  let session = fresh_session()
  let (session, form) = session.open_form(
    contract=rename_contract(),
    base_revision="1",
    values=draft_values(),
  )
  let draft = session.draft(form).unwrap()
  let snapshot = draft.persistable_snapshot().stringify()
  assert_false(snapshot.contains("pa55word"))
  assert_false(draft.diagnostic().stringify().contains("pa55word"))
  let (session, outcome, _) = session.submit(form)
  guard outcome is Submitted(intent_id~) else { fail("submit blocked") }
  let intent = session.intents.get(intent_id).unwrap()
  assert_true(intent.canonical_json().stringify().contains("pa55word"))
  assert_false(intent.diagnostic().stringify().contains("pa55word"))
}

///|
test "a missing required baseline is blocked before any key is minted" {
  let session = fresh_session()
  let (session, form) = session.open_form(
    contract=rename_contract(),
    values=draft_values(),
  )
  let (session, outcome, _) = session.submit(form)
  assert_true(
    outcome is Blocked(RevisionBaselineMissing(pointer="/expected_revision")),
  )
  assert_eq(session.keys_issued_count(), 0)
}

///|
test "a keystroke voids a pending conflict confirmation" {
  let session = fresh_session()
  let (session, form) = session.open_form(
    contract=rename_contract(),
    base_revision="1",
    values=draft_values(),
  )
  let (session, _) = session.edit(
    form,
    EditField(pointer="/title", value=RawText("mine")),
  )
  let (session, outcome, _) = session.submit(form)
  guard outcome is Submitted(intent_id~) else { fail("submit blocked") }
  let conflict = @spec.Fault::conflict(
    code="revision_conflict",
    message="the issue moved on",
  )
  let (session, decision, _) = session.settle(
    intent_id,
    Faulted(
      fault=conflict,
      server_snapshot=Some(
        @headless.ServerSnapshot::new(revision="2", values={
          "/title": RawText("agent renamed"),
        }),
      ),
    ),
  )
  guard decision is RevisionConflict(intent_id=_, conflict_edit_gen~) else {
    fail("expected a revision conflict")
  }
  let (session, _) = session.edit(
    form,
    EditField(pointer="/title", value=RawText("mine again")),
  )
  let (session, effects) = session.edit(
    form,
    ConfirmConflict(
      action=ReloadFromServer,
      confirmed_edit_gen=conflict_edit_gen,
    ),
  )
  let draft = session.draft(form).unwrap()
  assert_true(draft.field("/title") == Some(RawText("mine again")))
  assert_eq(draft.base_revision, Some("1"))
  assert_true(
    effects
    is [Notice(StaleConfirmationIgnored(confirmed_edit_gen=_, edit_gen=_)), ..],
  )
}

///|
test "an unknown outcome locks its key but not an unrelated draft" {
  let session = fresh_session()
  let (session, form_a) = session.open_form(
    contract=rename_contract(),
    base_revision="1",
    values=draft_values(),
  )
  let (session, outcome, _) = session.submit(form_a)
  guard outcome is Submitted(intent_id=locked) else { fail("submit blocked") }
  let (session, decision, effects) = session.settle(locked, ResponseLost)
  assert_eq(
    decision,
    FrozenForReconcile(intent_id=locked, reconcile_ops=["issues_get"]),
  )
  assert_eq(effects, [
    Notice(
      ReconcilePending(op_name="issues_rename", reconcile_ops=["issues_get"]),
    ),
  ])
  let (session, blocked, _) = session.submit(form_a)
  assert_true(blocked is Blocked(ReconcileLockHeld(intent_id=_)))
  let (session, form_b) = session.open_form(
    contract=rename_contract(),
    base_revision="7",
    values={
      "/id": RawText("ISS-9"),
      "/title": RawText("unrelated"),
      "/secret_note": RawText("x"),
    },
  )
  let (session, unrelated, _) = session.submit(form_b)
  assert_true(unrelated is Submitted(intent_id=_))
  let (session, _) = session.resolve(locked, Abandon)
  let (_, after_abandon, _) = session.submit(form_a)
  assert_true(after_abandon is Submitted(intent_id=_))
}

///|
test "switching identity empties the cache without resetting its generation" {
  let session = fresh_session()
  let (session, ticket) = session.begin_query(op_name="issues_list")
  let (session, admission, _) = session.apply_query_response(
    ticket,
    value=Json::array([]),
    revision="1",
  )
  assert_eq(admission, Accepted)
  assert_eq(session.resources.length(), 1)
  let (session, effects) = session.switch_identity(
    @headless.IntentScope::new(
      service_origin="https://issues.example",
      tenant="acme",
      subject="user-2",
    ),
  )
  assert_eq(session.resources.length(), 0)
  assert_eq(effects, [CancelInFlight, ClearResources, Notice(AccessRevoked)])
  let (session, next_ticket) = session.begin_query(op_name="issues_list")
  assert_true(next_ticket.query_gen > ticket.query_gen)
  let (session, late, _) = session.apply_query_response(
    ticket,
    value=Json::array([]),
    revision="1",
  )
  assert_eq(late, DiscardedStaleEpoch)
  assert_eq(session.resources.length(), 0)
  let (session, fresh, _) = session.apply_query_response(
    next_ticket,
    value=Json::array([]),
    revision="3",
  )
  assert_eq(fresh, Accepted)
  assert_eq(session.resources.length(), 1)
}
