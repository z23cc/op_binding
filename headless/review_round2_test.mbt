// Regressions for the cross-family review round: 5 P0 and 7 P1, grouped by the
// four root-cause invariants, plus the two permanent-lock traces the epoch guard
// would otherwise have introduced.

///|
fn open_read(
  session : @headless.BindingSession,
) -> (@headless.BindingSession, UInt64) {
  session.open_form(contract=read_contract())
}

// ---------------------------------------------------------------- group A ---

///|
test "a replay after re-login is settleable rather than stale forever" {
  let (session, form) = open_rename(fresh_session())
  let (session, intent) = submit_intent(session, form)
  // The reply never arrives, so the write freezes on its own key, and then the
  // token expires: the session is torn down under a live reconciliation item.
  let (session, _, _) = session.settle(intent.intent_id, ResponseLost)
  let (session, _, _) = session.revoke_access()
  let (session, effects) = session.resolve(intent.intent_id, ReplaySameKey)
  assert_eq(effects, [ReplayIntent(intent_id=intent.intent_id, after_ms=None)])
  // The replay is a fresh attempt sent now, so it must carry the current
  // generation -- otherwise its reply is refused and the form locks for good.
  let replayed = session.intents.get(intent.intent_id).unwrap()
  assert_eq(replayed.epoch, session.session_epoch())
  assert_true(replayed.replay_key() == intent.replay_key())
  let (session, decision, _) = session.settle(
    intent.intent_id,
    Succeeded(
      output=Json::object({ "revision": Json::string("2") }),
      revision=Some("2"),
      invalidates=[],
    ),
  )
  assert_true(decision is Committed(received_at_seq=_))
  assert_eq(session.intents.get(intent.intent_id).unwrap().status, Succeeded)
}

///|
test "an A to B to A round trip leaves the form usable" {
  let (session, form) = open_rename(fresh_session())
  let home = session.identity
  // Left live, never settled: the classic way to strand an intent.
  let (session, stranded) = submit_intent(session, form)
  let (session, _) = session.switch_identity(other_identity())
  // Swept on the way out, so it holds no lock and still has an exit.
  let swept = session.intents.get(stranded.intent_id).unwrap()
  assert_eq(swept.status, PendingReconcile(reason=ScopeClosed))
  assert_true(swept.outcome_uncertain)
  let (session, _) = session.switch_identity(home)
  let (session, _) = session.resolve(stranded.intent_id, Abandon)
  let (_, outcome, _) = session.submit(form)
  assert_true(outcome is Submitted(intent_id=_))
}

///|
test "a signed-out identity's intent cannot lock the next identity's form" {
  let (session, form) = open_rename(fresh_session())
  let (session, first) = submit_intent(session, form)
  let (session, _, _) = session.settle(first.intent_id, ResponseLost)
  let (session, _) = session.switch_identity(other_identity())
  // user-1's frozen write is still on the books, but it belongs to user-1.
  assert_eq(
    session.intents.get(first.intent_id).unwrap().status,
    PendingReconcile(reason=ResponseLost),
  )
  let (_, outcome, _) = session.submit(form)
  assert_true(outcome is Submitted(intent_id=_))
}

///|
test "receipts and halts never cross identities and survive a round trip" {
  let (session, form) = open_rename(fresh_session())
  let home = session.identity
  let (session, intent) = submit_intent(session, form)
  let (session, _, _) = session.settle(
    intent.intent_id,
    Succeeded(
      output=Json::object({ "secret_echo": Json::string("user-1-only") }),
      revision=Some("2"),
      invalidates=[],
    ),
  )
  let (session, _) = session.halt_on_receipt_decode_failure(
    intent_id=intent.intent_id,
    raw_payload=Json::string("user-1 payload"),
    errors=[{ pointer: "/revision", code: "string.expected", message: "bad", }],
  )
  assert_true(session.receipts.is_halted_for(home))
  let (switched, _) = session.switch_identity(other_identity())
  // user-2 inherits neither the halt nor a single one of user-1's payloads.
  assert_false(switched.receipts.is_halted_for(switched.identity))
  assert_eq(switched.receipts.records_for(switched.identity).length(), 0)
  assert_true(
    switched.receipts.for_intent(intent.intent_id, scope=switched.identity)
    is None,
  )
  let (back, _) = switched.switch_identity(home)
  // Coming back, the unreconciled halt is still there: "keep the record" means
  // keep it across the round trip, not clear it on the way out.
  assert_true(back.receipts.is_halted_for(home))
  assert_true(
    back.receipts.halted_for(home).unwrap().raw_payload() ==
    Json::string("user-1 payload"),
  )
  assert_eq(back.receipts.records_for(home).length(), 1)
}

///|
test "revocation closes out every live intent of the identity" {
  let (session, write_form) = open_rename(fresh_session())
  let (session, read_form) = open_read(session)
  let (session, write_intent) = submit_intent(session, write_form)
  let (session, read_intent) = submit_intent(session, read_form)
  let (session, decision, _) = session.revoke_access()
  assert_eq(decision, AccessRevoked)
  // The write may have landed: it keeps its key and gains an exit.
  let write_after = session.intents.get(write_intent.intent_id).unwrap()
  assert_eq(write_after.status, PendingReconcile(reason=ScopeClosed))
  assert_true(write_after.outcome_uncertain)
  // The read has nothing at stake and is simply closed.
  assert_eq(
    session.intents.get(read_intent.intent_id).unwrap().status,
    Refused(code="binding.scope_closed"),
  )
  // Neither is left in `Prepared`, which no exit reaches.
  let (session, _) = session.resolve(write_intent.intent_id, Abandon)
  let (_, outcome, _) = session.submit(write_form)
  assert_true(outcome is Submitted(intent_id=_))
}

///|
test "a reply from a torn-down session generation settles nothing" {
  let (session, form) = open_rename(fresh_session())
  let home = session.identity
  let (session, intent) = submit_intent(session, form)
  let (session, ticket) = session.begin_query(op_name="issues_get")
  let (session, _, _) = session.apply_query_response(
    ticket,
    value=Json::number(1.0),
    revision="1",
  )
  let (session, _) = session.switch_identity(other_identity())
  let (session, _) = session.switch_identity(home)
  // Same identity again, but a different session generation.
  let (settled, decision, effects) = session.settle(
    intent.intent_id,
    Succeeded(
      output=Json::object({ "revision": Json::string("9") }),
      revision=Some("9"),
      invalidates=[],
    ),
  )
  assert_eq(decision, StaleIntent(intent_id=intent.intent_id))
  assert_eq(effects, [Notice(StaleResponseDiscarded(op_name="issues_rename"))])
  assert_eq(settled.receipts.records_for(home).length(), 0)
}

///|
test "another identity cannot close out or abandon a frozen item" {
  let (session, form) = open_rename(fresh_session())
  let (session, intent) = submit_intent(session, form)
  let (session, _, _) = session.settle(intent.intent_id, ResponseLost)
  let (switched, _) = session.switch_identity(other_identity())
  let actions : Array[@headless.ReconcileAction] = [
    MarkReconciled,
    Abandon,
    ReplaySameKey,
  ]
  for action in actions {
    let (after, effects) = switched.resolve(intent.intent_id, action)
    assert_eq(effects, [
      Notice(StaleReconcileIgnored(intent_id=intent.intent_id)),
    ])
    assert_eq(
      after.intents.get(intent.intent_id).unwrap().status,
      PendingReconcile(reason=ResponseLost),
    )
  }
}

///|
test "a halted ledger refuses a replay but still allows reads and reconciles" {
  let (session, form) = open_rename(fresh_session())
  let (session, read_form) = open_read(session)
  let (session, intent) = submit_intent(session, form)
  let (session, _, _) = session.settle(intent.intent_id, ResponseLost)
  let (session, _) = session.halt_on_receipt_decode_failure(
    intent_id=intent.intent_id,
    raw_payload=Json::string("unreadable"),
    errors=[{ pointer: "/revision", code: "string.expected", message: "bad", }],
  )
  // Resending on top of a receipt the client cannot read is the double write
  // the halt exists to prevent.
  let (after, effects) = session.resolve(intent.intent_id, ReplaySameKey)
  assert_eq(effects, [Notice(StaleReconcileIgnored(intent_id=intent.intent_id))])
  assert_true(
    after.intents.get(intent.intent_id).unwrap().status is PendingReconcile(_),
  )
  // A write is blocked, but the reconciliation read the user needs is not.
  let (_, blocked, _) = session.submit(form)
  assert_true(blocked is Blocked(ReceiptLedgerHalted(intent_id=_)))
  let (_, allowed, _) = session.submit(read_form)
  assert_true(allowed is Submitted(intent_id=_))
}

///|
test "acknowledging a receipt halt unlocks writes and archives the record" {
  let (session, form) = open_rename(fresh_session())
  let (session, intent) = submit_intent(session, form)
  let (session, _, _) = session.settle(intent.intent_id, ResponseLost)
  let (session, _) = session.halt_on_receipt_decode_failure(
    intent_id=intent.intent_id,
    raw_payload=Json::string("unreadable"),
    errors=[{ pointer: "/revision", code: "string.expected", message: "bad", }],
  )
  let (session, effects) = session.acknowledge_receipt_halt()
  assert_eq(effects, [
    Notice(ReceiptHaltAcknowledged(intent_id=intent.intent_id)),
  ])
  assert_false(session.receipts.is_halted_for(session.identity))
  // Archived, not discarded: the evidence outlives the latch.
  let archived = session.receipts.archived_halts_for(session.identity)
  assert_eq(archived.length(), 1)
  assert_true(archived[0].raw_payload() == Json::string("unreadable"))
  let (session, _) = session.resolve(intent.intent_id, Abandon)
  let (_, outcome, _) = session.submit(form)
  assert_true(outcome is Submitted(intent_id=_))
}

///|
test "recovery hints survive the form being closed mid-flight" {
  let (session, form) = open_rename(fresh_session())
  let (session, intent) = submit_intent(session, form)
  // The user closes the dialog while the write is still out.
  let session = session.close_form(form)
  let (_, decision, effects) = session.settle(intent.intent_id, ResponseLost)
  assert_eq(
    decision,
    FrozenForReconcile(intent_id=intent.intent_id, reconcile_ops=["issues_get"]),
  )
  assert_eq(effects, [
    Notice(
      ReconcilePending(op_name="issues_rename", reconcile_ops=["issues_get"]),
    ),
  ])
}

///|
test "an exhausted in-flight budget falls back to the frozen recovery hints" {
  let session = @headless.BindingSession::new(
    identity=fresh_session().identity,
    keys=@headless.KeyMint::new(@headless.SequenceKeySource::new(prefix="k")),
    config=@headless.SessionConfig::new(max_in_flight_retries=1),
  )
  let (session, form) = open_rename(session)
  let (session, intent) = submit_intent(session, form)
  let in_flight = @spec.Fault::conflict(
    code="idempotency.in_flight",
    message="still processing",
    retry_after_ms=250,
  )
  let (session, first, _) = session.settle(
    intent.intent_id,
    Faulted(fault=in_flight, server_snapshot=None),
  )
  assert_eq(first, RetrySameKey(intent_id=intent.intent_id, after_ms=Some(250)))
  let (_, second, effects) = session.settle(
    intent.intent_id,
    Faulted(fault=in_flight, server_snapshot=None),
  )
  assert_eq(second, RetryBudgetExhausted(intent_id=intent.intent_id))
  // `in_flight` carries no `suggested_ops`, so the hints must come off the
  // frozen intent rather than being reported as an empty list.
  assert_eq(effects, [
    Notice(
      ReconcilePending(op_name="issues_rename", reconcile_ops=["issues_get"]),
    ),
  ])
}

///|
test "a ticket cut for another identity never lands" {
  let (session, _) = open_rename(fresh_session())
  let (session, ticket) = session.begin_query(op_name="issues_get")
  let (switched, _) = session.switch_identity(other_identity())
  let (after, admission, effects) = switched.apply_query_response(
    ticket,
    value=Json::number(1.0),
    revision="1",
  )
  assert_eq(admission, DiscardedStaleEpoch)
  assert_eq(effects, [Notice(StaleResponseDiscarded(op_name="issues_get"))])
  assert_eq(after.resources.length(), 0)
}

// ---------------------------------------------------------------- group B ---

///|
test "an unknown outcome outranks in-flight and never schedules a replay" {
  let (session, form) = open_rename(fresh_session())
  let (session, intent) = submit_intent(session, form)
  // `in_flight` normally retries, but this one admits the outcome is unknown.
  let fault = @spec.Fault::outcome_unknown(
    code="idempotency.in_flight",
    message="still processing, outcome unknown",
    category=Conflict,
  )
  let (session, decision, effects) = session.settle(
    intent.intent_id,
    Faulted(fault~, server_snapshot=None),
  )
  assert_true(decision is FrozenForReconcile(intent_id=_, reconcile_ops=_))
  for effect in effects {
    assert_false(effect is ReplayIntent(intent_id=_, after_ms=_))
  }
  let frozen = session.intents.get(intent.intent_id).unwrap()
  assert_true(frozen.status is PendingReconcile(_))
  assert_true(frozen.outcome_uncertain)
  assert_eq(frozen.attempts, 0)
}

///|
test "a revocation on an uncertain write clears caches but keeps the key frozen" {
  let (session, form) = open_rename(fresh_session())
  let (session, ticket) = session.begin_query(op_name="issues_get")
  let (session, _, _) = session.apply_query_response(
    ticket,
    value=Json::number(1.0),
    revision="1",
  )
  assert_eq(session.resources.length(), 1)
  let (session, intent) = submit_intent(session, form)
  let (session, _, _) = session.settle(intent.intent_id, ResponseLost)
  // Now a 403 arrives for the same, already-uncertain write.
  let (session, decision, effects) = session.settle(
    intent.intent_id,
    Faulted(
      fault=@spec.Fault::forbidden("no longer permitted"),
      server_snapshot=None,
    ),
  )
  // It is already frozen, so the late fault settles nothing at all.
  assert_eq(decision, StaleIntent(intent_id=intent.intent_id))
  assert_eq(effects, [])
  let still = session.intents.get(intent.intent_id).unwrap()
  assert_true(still.status is PendingReconcile(_))
  assert_true(still.outcome_uncertain)
}

///|
test "a 403 carrying an unknown outcome revokes without unlocking the key" {
  let (session, form) = open_rename(fresh_session())
  let (session, ticket) = session.begin_query(op_name="issues_get")
  let (session, _, _) = session.apply_query_response(
    ticket,
    value=Json::number(1.0),
    revision="1",
  )
  let (session, intent) = submit_intent(session, form)
  let fault = @spec.Fault::outcome_unknown(
    code="idempotency.settle_failed",
    message="forbidden mid-settle",
    category=Forbidden,
  )
  let (session, decision, effects) = session.settle(
    intent.intent_id,
    Faulted(fault~, server_snapshot=None),
  )
  assert_true(decision is FrozenForReconcile(intent_id=_, reconcile_ops=_))
  // The caches still go -- but the write stays frozen on its own key, never
  // `Refused`, so no fresh-key resubmit can double it.
  assert_eq(session.resources.length(), 0)
  assert_true(effects.contains(CancelInFlight))
  assert_true(effects.contains(ClearResources))
  let frozen = session.intents.get(intent.intent_id).unwrap()
  assert_true(frozen.status is PendingReconcile(_))
  assert_true(frozen.outcome_uncertain)
}

///|
test "an uncertain write stays frozen when a later refusal arrives on replay" {
  let (session, form) = open_rename(fresh_session())
  let (session, intent) = submit_intent(session, form)
  let (session, _, _) = session.settle(intent.intent_id, ResponseLost)
  let (session, _) = session.resolve(intent.intent_id, ReplaySameKey)
  // The replay comes back as a flat refusal. The outcome of the *original*
  // attempt is still unknown, so this must not unlock it.
  let (session, _, _) = session.settle(
    intent.intent_id,
    Faulted(
      fault=@spec.Fault::not_found(code="issue_missing", message="gone"),
      server_snapshot=None,
    ),
  )
  let after = session.intents.get(intent.intent_id).unwrap()
  assert_true(after.status is PendingReconcile(_))
  assert_true(after.outcome_uncertain)
  assert_true(after.is_pending())
}

// ---------------------------------------------------------------- group C ---

///|
test "a write-invalidation discards every read issued before it" {
  let session = fresh_session()
  let key = session.identity.resource_key(
    op_name="issues_get",
    canonical_query="",
  )
  let (session, in_flight_before) = session.begin_query(op_name="issues_get")
  let (session, _) = session.invalidate_resources([key])
  // The read was issued before the write, so its reply is already superseded.
  let (session, admission, _) = session.apply_query_response(
    in_flight_before,
    value=Json::number(1.0),
    revision="1",
  )
  assert_eq(admission, DiscardedLate)
  assert_eq(session.resources.length(), 0)
  // The re-read issued after the write lands normally.
  let (session, after_write) = session.begin_query(op_name="issues_get")
  let (session, admission, _) = session.apply_query_response(
    after_write,
    value=Json::number(3.0),
    revision="3",
  )
  assert_eq(admission, Accepted)
  assert_true(session.resources.get(key).unwrap().value() == Json::number(3.0))
}

///|
test "validate baselines the draft exactly as submit does" {
  let (session, form) = open_rename(fresh_session())
  let draft = session.draft(form).unwrap()
  // `/expected_revision` is required and is never typed by the user: if
  // `validate` did not inject the locked baseline it would report a phantom
  // error for a draft that submits cleanly.
  assert_eq(draft.validate(), Checked([]))
  assert_true(
    json_has(draft.staged_input_json(), "/expected_revision", Json::string("1")),
  )
  let (_, outcome, _) = session.submit(form)
  assert_true(outcome is Submitted(intent_id=_))
}

///|
fn json_has(
  staged : Result[@json.Json, Array[@schema.FieldError]],
  key : String,
  expected : @json.Json,
) -> Bool {
  match staged {
    Err(_) => false
    Ok(Object(fields)) => fields.get(key[1:].to_owned()) == Some(expected)
    Ok(_) => false
  }
}

///|
test "a settled submit blocks an older receipt from rolling the draft back" {
  let (session, form) = open_rename(fresh_session())
  let (session, intent) = submit_intent(session, form)
  let (session, decision, _) = session.settle(
    intent.intent_id,
    Succeeded(
      output=Json::object({ "revision": Json::string("5") }),
      revision=Some("5"),
      invalidates=[],
    ),
  )
  guard decision is Committed(received_at_seq~) else { fail("not committed") }
  let settled = session.draft(form).unwrap()
  assert_eq(settled.base_revision, Some("5"))
  // A receipt observed before this one must not be applied afterwards.
  let (session, _) = session.edit(
    form,
    ReceiptApply(received_at_seq=received_at_seq - 1UL, revision=Some("2"), values={
      "/title": RawText("stale"),
    }),
  )
  let after = session.draft(form).unwrap()
  assert_eq(after.base_revision, Some("5"))
  assert_true(after.field("/title") == settled.field("/title"))
}

///|
test "a reload adopts fields the server added since the form opened" {
  let (session, form) = open_rename(fresh_session())
  let (session, _) = session.edit(
    form,
    EditField(pointer="/title", value=RawText("mine")),
  )
  let (session, intent) = submit_intent(session, form)
  let (session, _, _) = session.settle(
    intent.intent_id,
    Faulted(
      fault=@spec.Fault::conflict(code="revision_conflict", message="moved on"),
      server_snapshot=Some(
        @headless.ServerSnapshot::new(revision="2", values={
          "/title": RawText("theirs"),
          "/assignee": RawText("someone-new"),
        }),
      ),
    ),
  )
  let draft = session.draft(form).unwrap()
  let (session, _) = session.edit(
    form,
    ConfirmConflict(action=ReloadFromServer, confirmed_edit_gen=draft.edit_gen),
  )
  let reloaded = session.draft(form).unwrap()
  assert_true(reloaded.field("/title") == Some(RawText("theirs")))
  // A field the draft never held is still adopted rather than dropped.
  assert_true(reloaded.field("/assignee") == Some(RawText("someone-new")))
  assert_eq(reloaded.base_revision, Some("2"))
  assert_false(reloaded.dirty)
}

///|
test "a conflict with no server revision is not resolvable yet" {
  let (session, form) = open_rename(fresh_session())
  let (session, _) = session.edit(
    form,
    EditField(pointer="/title", value=RawText("mine")),
  )
  let (session, intent) = submit_intent(session, form)
  // A 409 that carried no usable snapshot at all.
  let (session, _, _) = session.settle(
    intent.intent_id,
    Faulted(
      fault=@spec.Fault::conflict(code="revision_conflict", message="moved on"),
      server_snapshot=None,
    ),
  )
  let draft = session.draft(form).unwrap()
  let (session, effects) = session.edit(
    form,
    ConfirmConflict(action=ReloadFromServer, confirmed_edit_gen=draft.edit_gen),
  )
  let after = session.draft(form).unwrap()
  // Nothing is adopted on the strength of nothing: the baseline and the dirty
  // flag survive and the host is told to re-read first.
  assert_eq(after.base_revision, Some("1"))
  assert_true(after.dirty)
  assert_true(after.pending_conflict() is Some(_))
  assert_true(after.field("/title") == Some(RawText("mine")))
  assert_eq(effects, [
    Notice(
      ConflictNeedsRefresh(
        op_name="issues_rename",
        conflict_edit_gen=draft.edit_gen,
      ),
    ),
  ])
}

///|
test "a confirmation for the first conflict cannot resolve the second" {
  let (session, form) = open_rename(fresh_session())
  let (session, _) = session.edit(
    form,
    EditField(pointer="/title", value=RawText("mine")),
  )
  let conflict = @spec.Fault::conflict(
    code="revision_conflict",
    message="moved on",
  )
  let (session, first) = submit_intent(session, form)
  let (session, _, _) = session.settle(
    first.intent_id,
    Faulted(
      fault=conflict,
      server_snapshot=Some(
        @headless.ServerSnapshot::new(revision="2", values={
          "/title": RawText("second-rev"),
        }),
      ),
    ),
  )
  let stale_gen = session.draft(form).unwrap().edit_gen
  let (session, _) = session.edit(form, DismissConflict)
  let (session, _) = session.resolve(first.intent_id, Abandon)
  let (session, second) = submit_intent(session, form)
  let (session, _, _) = session.settle(
    second.intent_id,
    Faulted(
      fault=conflict,
      server_snapshot=Some(
        @headless.ServerSnapshot::new(revision="3", values={
          "/title": RawText("third-rev"),
        }),
      ),
    ),
  )
  // The confirmation the user was holding for conflict 1 must not silently
  // resolve conflict 2 against a different server revision.
  let (session, effects) = session.edit(
    form,
    ConfirmConflict(action=ReloadFromServer, confirmed_edit_gen=stale_gen),
  )
  let after = session.draft(form).unwrap()
  assert_true(after.pending_conflict() is Some(_))
  assert_true(after.field("/title") == Some(RawText("mine")))
  assert_true(
    effects
    is [Notice(StaleConfirmationIgnored(confirmed_edit_gen=_, edit_gen=_)), ..],
  )
}

///|
test "a background refresh cannot slip under an unresolved conflict" {
  let (session, form) = open_rename(fresh_session())
  let (session, intent) = submit_intent(session, form)
  let (session, _, _) = session.settle(
    intent.intent_id,
    Faulted(
      fault=@spec.Fault::conflict(code="revision_conflict", message="moved on"),
      server_snapshot=Some(
        @headless.ServerSnapshot::new(revision="2", values={
          "/title": RawText("theirs"),
        }),
      ),
    ),
  )
  let before = session.draft(form).unwrap()
  assert_false(before.dirty)
  // Clean draft, but a conflict is pending: refreshing would detach it from the
  // snapshot the user is being asked to judge.
  let (session, effects) = session.edit(
    form,
    ResourceRefresh(revision=Some("4"), values={ "/title": RawText("newer") }),
  )
  let after = session.draft(form).unwrap()
  assert_eq(after.base_revision, before.base_revision)
  assert_true(after.field("/title") == before.field("/title"))
  assert_eq(effects, [Notice(RemoteUpdated(revision=Some("4")))])
}

///|
test "field errors do not steal focus mid-composition" {
  let (session, form) = open_rename(fresh_session())
  let (session, intent) = submit_intent(session, form)
  let (session, _) = session.edit(form, CompositionStart(pointer="/title"))
  let fault = @spec.Fault::validation([
    { pointer: "/title", code: "title_taken", message: "already used", },
  ])
  let (_, decision, effects) = session.settle(
    intent.intent_id,
    Faulted(fault~, server_snapshot=None),
  )
  assert_true(decision is FieldErrors(_))
  // The error is still reported; only the focus move is withheld, because
  // moving focus tears down the candidate window.
  assert_eq(effects, [Notice(ValidationFailed(fault.field_errors))])
}

///|
test "field errors with unusable pointers report without a focus move" {
  let (session, form) = open_rename(fresh_session())
  let (session, intent) = submit_intent(session, form)
  let fault = @spec.Fault::validation([
    { pointer: "", code: "global", message: "nothing to point at", },
    { pointer: "/title", code: "title_taken", message: "already used", },
  ])
  let (_, _, effects) = session.settle(
    intent.intent_id,
    Faulted(fault~, server_snapshot=None),
  )
  assert_eq(effects, [
    Notice(ValidationFailed(fault.field_errors)),
    FocusField(pointer="/title"),
  ])
}

// ---------------------------------------------------------------- group D ---

///|
#derive(Debug, Eq)
struct NullableSecretInput {
  id : String
  token : String?
}

///|
fn nullable_secret_contract() -> @headless.OpContract {
  let input : @schema.Schema[NullableSecretInput] = @schema.object(b => {
    let id = b.req("id", @schema.string(), s => s.id)
    // Secret applied to the *nullable* schema, so the marker lands on the
    // `anyOf` wrapper -- exactly the node `unwrap_nullable_schema` strips away.
    let token = b.req("token", @schema.nullable(@schema.string()).secret(), s => {
      s.token
    })
    r => NullableSecretInput::{ id: r.get(id), token: r.get(token), }
  })
  let output : @schema.Schema[String] = @schema.object(b => {
    let revision = b.req("revision", @schema.string(), s => s)
    r => r.get(revision)
  })
  let spec : @spec.OpSpec[NullableSecretInput, String, Error] = @spec.OpSpec::new(
    name="issues_token",
    summary="Attach an optional secret token",
    effect=Mutating,
    replay=Required,
    input~,
    output~,
  )
  @headless.OpContract::of_spec(spec, contract_rev="rev-1")
}

///|
test "a nullable writeOnly field is still treated as secret" {
  let contract = nullable_secret_contract()
  assert_true(contract.is_write_only("/token"))
  let (session, form) = fresh_session().open_form(contract~, values={
    "/id": RawText("ISS-1"),
    "/token": RawText("hunter2"),
  })
  let draft = session.draft(form).unwrap()
  assert_false(draft.persistable_snapshot().stringify().contains("hunter2"))
  assert_false(draft.diagnostic().stringify().contains("hunter2"))
  let (session, outcome, _) = session.submit(form)
  guard outcome is Submitted(intent_id~) else { fail("submit blocked") }
  let intent = session.intents.get(intent_id).unwrap()
  assert_true(intent.canonical_json().stringify().contains("hunter2"))
  assert_false(intent.diagnostic().stringify().contains("hunter2"))
}

///|
test "values handed in cannot be edited behind the state machine's back" {
  let rows = [
    @headless.DraftRow::new(row_id="r1", fields={ "name": RawText("first") }).unwrap(),
  ]
  let (session, form) = open_rename(fresh_session())
  let (session, _) = session.edit(
    form,
    EditField(pointer="/items", value=Rows(rows)),
  )
  let before = session.draft(form).unwrap()
  let gen_before = before.edit_gen
  // The host still holds `rows`. Mutating it must not reach the draft, or a
  // field would change with no generation bump and no event.
  rows.push(
    @headless.DraftRow::new(row_id="r2", fields={ "name": RawText("sneaked") }).unwrap(),
  )
  let after = session.draft(form).unwrap()
  guard after.field("/items") is Some(Rows(stored)) else { fail("no rows") }
  assert_eq(stored.length(), 1)
  assert_eq(after.edit_gen, gen_before)
  // The copy handed back is equally detached.
  stored.push(
    @headless.DraftRow::new(row_id="r3", fields={ "name": RawText("nope") }).unwrap(),
  )
  guard session.draft(form).unwrap().field("/items") is Some(Rows(again)) else {
    fail("no rows")
  }
  assert_eq(again.length(), 1)
}

///|
test "a frozen canonical payload cannot be edited after the fact" {
  let (session, form) = open_rename(fresh_session())
  let (session, intent) = submit_intent(session, form)
  let payload = intent.canonical_json()
  guard payload is Object(fields) else { fail("not an object") }
  fields["title"] = Json::string("tampered")
  // The key is bound to the frozen arguments; a caller must not be able to
  // change what was signed for after the fact.
  let reread = session.intents.get(intent.intent_id).unwrap().canonical_json()
  guard reread is Object(original) else { fail("not an object") }
  assert_true(original.get("title") != Some(Json::string("tampered")))
}

///|
test "a 401 on a replayed uncertain write keeps it frozen on its own key" {
  let (session, form) = open_rename(fresh_session())
  let (session, intent) = submit_intent(session, form)
  // The reply is lost, so from here on this write may or may not have landed.
  let (session, _, _) = session.settle(intent.intent_id, ResponseLost)
  let (session, _) = session.resolve(intent.intent_id, ReplaySameKey)
  assert_true(session.intents.get(intent.intent_id).unwrap().outcome_uncertain)
  // The replay comes back 401. Uncertainty outranks the revocation: settling
  // this as `Refused` would release the lock and let a fresh key write twice.
  let (session, decision, _) = session.settle(
    intent.intent_id,
    Faulted(
      fault=@spec.Fault::unauthorized("token expired"),
      server_snapshot=None,
    ),
  )
  assert_true(decision is FrozenForReconcile(intent_id=_, reconcile_ops=_))
  let frozen = session.intents.get(intent.intent_id).unwrap()
  assert_true(frozen.status is PendingReconcile(_))
  assert_true(frozen.outcome_uncertain)
  let _ = assert_blocked(
    session,
    form,
    ReconcileLockHeld(intent_id=intent.intent_id),
  )
}

///|
test "a receipt replayed after the submit landed cannot roll the draft back" {
  let (session, form) = open_rename(fresh_session())
  let (session, intent) = submit_intent(session, form)
  let (session, decision, _) = session.settle(
    intent.intent_id,
    Succeeded(
      output=Json::object({ "revision": Json::string("2") }),
      revision=Some("2"),
      invalidates=[],
    ),
  )
  guard decision is Committed(received_at_seq~) else {
    fail("submit did not commit")
  }
  assert_eq(session.draft(form).unwrap().base_revision, Some("2"))
  // The host re-delivers the receipt it already applied, as it would after a
  // reconnect. The submit advanced the watermark, so this lands as news only.
  let (session, effects) = session.edit(
    form,
    ReceiptApply(received_at_seq~, revision=Some("1"), values={
      "/title": RawText("old title"),
    }),
  )
  assert_eq(effects, [Notice(RemoteUpdated(revision=Some("1")))])
  assert_eq(session.draft(form).unwrap().base_revision, Some("2"))
}

///|
test "a ticket from another identity's session cannot poison this cache" {
  let (mine, _) = open_rename(fresh_session())
  let theirs = @headless.BindingSession::new(
    identity=other_identity(),
    keys=@headless.KeyMint::new(@headless.SequenceKeySource::new(prefix="k")),
  )
  // Both sessions sit at generation zero, so neither the epoch nor the query
  // generation tells these tickets apart. Only the identity on the key does.
  let (_, ticket) = theirs.begin_query(op_name="issues_get")
  let (after, admission, effects) = mine.apply_query_response(
    ticket,
    value=Json::number(1.0),
    revision="1",
  )
  assert_eq(admission, DiscardedStaleEpoch)
  assert_eq(effects, [Notice(StaleResponseDiscarded(op_name="issues_get"))])
  assert_true(after.resources.get(ticket.key) is None)
}

///|
test "a ticket this session never issued is refused" {
  let (session, _) = open_rename(fresh_session())
  // A host still holding an older session value hands back a ticket that this
  // value has no record of issuing: same identity, same epoch, unissued.
  let (_, ticket) = session.begin_query(op_name="issues_get")
  let (after, admission, _) = session.apply_query_response(
    ticket,
    value=Json::number(1.0),
    revision="1",
  )
  assert_eq(admission, DiscardedStaleEpoch)
  assert_true(after.resources.get(ticket.key) is None)
}

///|
test "a confirmation held for the first conflict cannot resolve the second" {
  let (session, form) = open_rename(fresh_session())
  let (session, _) = session.edit(
    form,
    EditField(pointer="/title", value=RawText("mine")),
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
  // The user has the first conflict's dialog open and its generation in hand.
  let stale_gen = session.draft(form).unwrap().edit_gen
  let (session, _) = session.edit(
    form,
    ConflictDetected(
      intent_id=None,
      server_snapshot=@headless.ServerSnapshot::new(revision="3", values={
        "/title": RawText("someone else"),
      }),
    ),
  )
  // Confirming the first dialog must not adopt the second conflict's snapshot:
  // the user never saw revision 3.
  let (session, effects) = session.edit(
    form,
    ConfirmConflict(action=ReloadFromServer, confirmed_edit_gen=stale_gen),
  )
  assert_eq(effects, [
    Notice(
      StaleConfirmationIgnored(
        confirmed_edit_gen=stale_gen,
        edit_gen=session.draft(form).unwrap().edit_gen,
      ),
    ),
  ])
  let draft = session.draft(form).unwrap()
  assert_true(draft.pending_conflict() is Some(_))
  assert_eq(draft.base_revision, Some("1"))
  assert_true(draft.field("/title") == Some(RawText("mine")))
}

///|
test "a conflict reply is classified off the frozen intent, not a live draft" {
  let (session, form) = open_rename(fresh_session())
  let (session, intent) = submit_intent(session, form)
  // With the draft gone there is nothing left to read the conflict codes off
  // except the intent's own frozen copy.
  let session = session.close_form(form)
  let (session, decision, effects) = session.settle(
    intent.intent_id,
    Faulted(
      fault=@spec.Fault::conflict(code="revision_conflict", message="moved on"),
      server_snapshot=Some(
        @headless.ServerSnapshot::new(revision="2", values={
          "/title": RawText("theirs"),
        }),
      ),
    ),
  )
  assert_eq(
    decision,
    RevisionConflict(intent_id=intent.intent_id, conflict_edit_gen=0UL),
  )
  assert_eq(effects, [])
  assert_eq(
    session.intents.get(intent.intent_id).unwrap().status,
    ConflictRefused,
  )
}
