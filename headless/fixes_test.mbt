///|
test "a success received while the user is still editing leaves the new draft dirty" {
  let (session, form) = open_rename(fresh_session())
  let (session, _) = session.edit(
    form,
    EditField(pointer="/title", value=RawText("first")),
  )
  let (session, intent) = submit_intent(session, form)
  let (session, _) = session.edit(
    form,
    EditField(pointer="/title", value=RawText("second")),
  )
  let (session, decision, _) = session.settle(
    intent.intent_id,
    Succeeded(
      output=Json::object({ "revision": Json::string("2") }),
      revision=Some("2"),
      invalidates=[],
    ),
  )
  assert_eq(decision, Committed(received_at_seq=1UL))
  let after = session.draft(form).unwrap()
  let (session, effects) = session.edit(
    form,
    ResourceRefresh(revision=Some("3"), values={ "/title": RawText("remote") }),
  )
  assert_eq(effects, [Notice(RemoteUpdated(revision=Some("3")))])
  let refreshed = session.draft(form).unwrap()
  assert_true(after.dirty)
  assert_eq(after.field("/title").unwrap().text(), Some("second"))
  assert_true(refreshed.dirty)
  assert_eq(refreshed.field("/title").unwrap().text(), Some("second"))
  assert_eq(refreshed.base_revision, after.base_revision)
}

///|
test "a late successful receipt cannot roll back the draft baseline" {
  let (session, form) = open_rename(fresh_session())
  let (session, intent) = submit_intent(session, form)
  let (session, _) = session.edit(
    form,
    ResourceRefresh(revision=Some("3"), values={ "/title": RawText("remote") }),
  )
  assert_eq(intent.base_revision, Some("1"))
  assert_eq(session.draft(form).unwrap().base_revision, Some("3"))
  let (session, decision, _) = session.settle(
    intent.intent_id,
    Succeeded(
      output=Json::object({ "revision": Json::string("2") }),
      revision=Some("2"),
      invalidates=[],
    ),
  )
  assert_eq(decision, Committed(received_at_seq=1UL))
  assert_eq(session.draft(form).unwrap().base_revision, Some("3"))
  assert_eq(
    session.draft(form).unwrap().field("/title").unwrap().text(),
    Some("remote"),
  )
}

///|
fn assert_write_revocation_unlocks(fault : @spec.Fault) -> Unit raise {
  let (session, form) = open_rename(fresh_session())
  let (session, original) = submit_intent(session, form)
  let (session, decision, _) = session.settle(
    original.intent_id,
    Faulted(fault~, server_snapshot=None),
  )
  assert_eq(decision, AccessRevoked)
  assert_false(session.intents.get(original.intent_id).unwrap().is_pending())
  let (session, retried) = submit_intent(session, form)
  assert_true(retried.replay_key().unwrap() != original.replay_key().unwrap())
  assert_eq(session.keys_issued_count(), 2)
}

///|
test "401 releases the rejected write's pending-item lock" {
  assert_write_revocation_unlocks(@spec.Fault::unauthorized("sign in"))
}

///|
test "403 releases the rejected write's pending-item lock" {
  assert_write_revocation_unlocks(@spec.Fault::forbidden("access revoked"))
}

///|
test "stale replay confirmation cannot revive an abandoned write" {
  let (session, form) = open_rename(fresh_session())
  let (session, first) = submit_intent(session, form)
  let (session, _, _) = session.settle(first.intent_id, ResponseLost)
  let (session, _) = session.resolve(first.intent_id, Abandon)
  let (session, second) = submit_intent(session, form)
  assert_true(second.replay_key().unwrap() != first.replay_key().unwrap())
  let (session, effects) = session.resolve(first.intent_id, ReplaySameKey)
  // The stale exit is reported so the host can say why nothing happened, but it
  // must never schedule the write again.
  assert_eq(effects, [Notice(StaleReconcileIgnored(intent_id=first.intent_id))])
  let abandoned = session.intents.get(first.intent_id).unwrap()
  assert_eq(abandoned.status, Abandoned)
  assert_eq(abandoned.attempts, first.attempts)
  assert_eq(
    session.intents.get(second.intent_id).unwrap().status,
    second.status,
  )
  assert_eq(session.keys_issued_count(), 2)
}

///|
test "a duplicate success cannot record a second receipt for the same intent" {
  let (session, form) = open_rename(fresh_session())
  let (session, intent) = submit_intent(session, form)
  let output = Json::object({ "revision": Json::string("2") })
  let signal : @headless.ResponseSignal = Succeeded(
    output~,
    revision=Some("2"),
    invalidates=[],
  )
  let (session, decision, _) = session.settle(intent.intent_id, signal)
  assert_eq(decision, Committed(received_at_seq=1UL))
  let (session, _, effects) = session.settle(intent.intent_id, signal)
  assert_eq(effects, [])
  assert_eq(session.receipts.records_for(session.identity).length(), 1)
  assert_eq(session.receipts.next_received_at_seq, 2UL)
  assert_eq(
    session.receipts
    .for_intent(intent.intent_id, scope=session.identity)
    .unwrap()
    .decoded_output(),
    output,
  )
}

///|
test "an in-flight fault from an earlier identity cannot schedule replay" {
  let (session, form) = open_rename(fresh_session())
  let (session, original) = submit_intent(session, form)
  let (session, _) = session.switch_identity(other_identity())
  let (next, decision, effects) = session.settle(
    original.intent_id,
    Faulted(
      fault=@spec.Fault::conflict(
        code="idempotency.in_flight",
        message="still processing",
        retry_after_ms=100,
      ),
      server_snapshot=None,
    ),
  )
  assert_false(decision is RetrySameKey(intent_id=_, after_ms=_))
  for effect in effects {
    assert_false(effect is ReplayIntent(intent_id=_, after_ms=_))
  }
  if next.intents.get(original.intent_id) is Some(intent) {
    assert_eq(intent.attempts, original.attempts)
  }
  assert_eq(next.keys_issued_count(), session.keys_issued_count())
}

///|
test "a late 401 from an earlier identity cannot revoke the current scope" {
  let (session, form) = open_rename(fresh_session())
  let (session, old) = submit_intent(session, form)
  let (session, _) = session.switch_identity(other_identity())
  let (session, ticket) = session.begin_query(op_name="issues_get")
  let fresh_value = Json::string("new-identity resource")
  let (session, admission, _) = session.apply_query_response(
    ticket,
    value=fresh_value,
  )
  assert_eq(admission, Accepted)
  let (session, pending) = session.begin_query(op_name="issues_list")
  let (next, _, effects) = session.settle(
    old.intent_id,
    Faulted(
      fault=@spec.Fault::unauthorized("old session expired"),
      server_snapshot=None,
    ),
  )
  assert_false(effects.contains(CancelInFlight))
  assert_false(effects.contains(ClearResources))
  assert_eq(next.resources.epoch, session.resources.epoch)
  assert_eq(next.resources.get(ticket.key).unwrap().value(), fresh_value)
  assert_eq(next.resources.in_flight_count(), 1)
  let (_, admission, _) = next.apply_query_response(
    pending,
    value=Json::array([]),
  )
  assert_eq(admission, Accepted)
}

///|
fn[T] write_contract(
  name : String,
  input : @schema.Schema[T],
) -> @headless.OpContract {
  let spec : @spec.OpSpec[T, Unit, Error] = @spec.OpSpec::new(
    name~,
    summary="Save changes",
    effect=Mutating,
    replay=Required,
    input~,
    output=@schema.empty_object(),
  )
  @headless.OpContract::of_spec(spec, contract_rev="1")
}

///|
fn named_row_schema() -> @schema.Schema[String] {
  @schema.object(b => {
    let name = b.req("name", @schema.string(min_len=1), value => value)
    r => r.get(name)
  })
}

///|
fn array_of_named_rows(title : String) -> (@headless.BindingSession, UInt64) {
  let input : @schema.Schema[Array[String]] = @schema.object(b => {
    let rows = b.req("rows", @schema.array(named_row_schema()), value => value)
    r => r.get(rows)
  })
  let row = @headless.DraftRow::new(row_id="row-1", fields={
    "name": RawText(title),
  }).unwrap()
  fresh_session().open_form(contract=write_contract("rows_save", input), values={
    "/rows": Rows([row]),
  })
}

///|
test "required fields inside a required array are checked per row" {
  let (session, form) = array_of_named_rows("first")
  let (_, outcome, _) = session.submit(form)
  guard outcome is Submitted(intent_id=_) else {
    guard outcome is Blocked(reason) else { fail("expected a blocked outcome") }
    assert_false(reason is MissingRequiredField(pointer=_))
    fail("a valid required row should submit")
  }
}

///|
test "an omitted optional object does not require its child fields" {
  let input : @schema.Schema[String?] = @schema.object(b => {
    let metadata = b.opt("metadata", named_row_schema(), value => value)
    r => r.get(metadata)
  })
  let (session, form) = fresh_session().open_form(
    contract=write_contract("optional_metadata_save", input),
  )
  let (session, outcome, _) = session.submit(form)
  guard outcome is Submitted(intent_id~) else {
    guard outcome is Blocked(reason) else { fail("expected a blocked outcome") }
    assert_false(reason is MissingRequiredField(pointer=_))
    fail("an omitted optional object should submit")
  }
  assert_eq(
    session.intents.get(intent_id).unwrap().canonical_json(),
    Json::object(Map([])),
  )
}

///|
test "normalization still rejects an invalid required array row" {
  let (session, form) = array_of_named_rows("")
  let (session, outcome, _) = session.submit(form)
  guard outcome is Blocked(reason) else { fail("expected a blocked outcome") }
  assert_false(reason is MissingRequiredField(pointer=_))
  guard reason is NormalizationFailed([error]) else {
    fail("expected a normalization error")
  }
  assert_eq(error.pointer, "/rows/0/name")
  assert_eq(session.keys_issued_count(), 0)
}

///|
test "writeOnly array-row fields stay out of drafts and intent diagnostics" {
  let row_schema : @schema.Schema[String?] = @schema.object(b => {
    let token = b.opt("token", @schema.string(), value => value, secret=true)
    r => r.get(token)
  })
  let input : @schema.Schema[Array[String?]] = @schema.object(b => {
    let rows = b.req("rows", @schema.array(row_schema), value => value)
    r => r.get(rows)
  })
  let token = "row-secret-token"
  let row = @headless.DraftRow::new(row_id="row-1", fields={
    "token": RawText(token),
  }).unwrap()
  let (session, form) = fresh_session().open_form(
    contract=write_contract("secret_rows_save", input),
    values={ "/rows": Rows([row]) },
  )
  let draft = session.draft(form).unwrap()
  let (_, intent) = submit_intent(session, form)
  assert_true(intent.canonical_json().stringify().contains(token))
  assert_false(draft.diagnostic().stringify().contains(token))
  assert_false(intent.diagnostic().stringify().contains(token))
  let snapshot = draft.persistable_snapshot().stringify()
  assert_true(snapshot.contains("row-1"))
  assert_false(snapshot.contains(token))
}

///|
fn assert_conflict_reconfirmed(
  action : @headless.ConflictAction,
  title : String,
  dirty : Bool,
) -> Unit raise {
  let (session, form, old_gen) = raise_revision_conflict()
  let (session, _) = session.edit(
    form,
    EditField(pointer="/title", value=RawText("mine again")),
  )
  let current = session.draft(form).unwrap()
  assert_true(current.edit_gen > old_gen)
  let (session, effects) = session.edit(
    form,
    ConfirmConflict(action~, confirmed_edit_gen=current.edit_gen),
  )
  assert_eq(effects, [])
  let draft = session.draft(form).unwrap()
  assert_true(draft.pending_conflict() is None)
  assert_eq(draft.base_revision, Some("2"))
  assert_eq(draft.field("/title").unwrap().text(), Some(title))
  assert_eq(draft.dirty, dirty)
}

///|
test "reload can be confirmed again using the generation after a keystroke" {
  assert_conflict_reconfirmed(ReloadFromServer, "theirs", false)
}

///|
test "keep-local can be confirmed again using the generation after a keystroke" {
  assert_conflict_reconfirmed(KeepLocalDraft, "mine again", true)
}

///|
test "a write-triggered invalidation does not forget which reply already landed" {
  let session = fresh_session()
  let (session, older) = session.begin_query(op_name="issues_get")
  let (session, newer) = session.begin_query(op_name="issues_get")
  let (session, admitted, _) = session.apply_query_response(
    newer,
    value=Json::number(2.0),
    revision="2",
  )
  assert_eq(admitted, Accepted)
  let key = session.identity.resource_key(
    op_name="issues_get",
    canonical_query="",
  )
  let (session, _) = session.invalidate_resources([key])
  assert_eq(session.resources.length(), 0)
  // The superseded reply must stay discardable after the write dropped the
  // entry, or it would repopulate the cache with the older value.
  let (session, late, effects) = session.apply_query_response(
    older,
    value=Json::number(1.0),
    revision="1",
  )
  assert_eq(late, DiscardedLate)
  assert_eq(effects, [Notice(StaleResponseDiscarded(op_name="issues_get"))])
  assert_eq(session.resources.length(), 0)
  assert_true(session.resources.get(key) is None)
}

///|
test "a second receipt halt reports the record the latch actually kept" {
  let (session, form) = open_rename(fresh_session())
  let (session, first) = submit_intent(session, form)
  let (session, effects) = session.halt_on_receipt_decode_failure(
    intent_id=first.intent_id,
    raw_payload=Json::string("first payload"),
    errors=[
      {
        pointer: "/revision",
        code: "string.expected",
        message: "not a string",
      },
    ],
  )
  assert_eq(effects, [Notice(ReceiptDecodeHalted(intent_id=first.intent_id))])
  let (session, second_effects) = session.halt_on_receipt_decode_failure(
    intent_id=first.intent_id + 99UL,
    raw_payload=Json::string("second payload"),
    errors=[
      {
        pointer: "/revision",
        code: "string.expected",
        message: "not a string",
      },
    ],
  )
  // The first halt wins, so the notice must keep naming the retained record
  // rather than an intent whose payload was dropped on the floor.
  assert_eq(second_effects, [
    Notice(ReceiptDecodeHalted(intent_id=first.intent_id)),
  ])
  let halted = session.receipts.halted_for(session.identity).unwrap()
  assert_eq(halted.intent_id, first.intent_id)
  assert_true(halted.raw_payload() == Json::string("first payload"))
}
