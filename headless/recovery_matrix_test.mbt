///|
test "unknown write fault codes freeze arguments and the original key" {
  let codes = [
    "idempotency.outcome_unknown", "idempotency.settle_failed", "internal.output_contract",
  ]
  for code in codes {
    let (session, form) = open_rename(fresh_session())
    let (session, intent) = submit_intent(session, form)
    let suggested : Array[String] = if code == "idempotency.settle_failed" {
      ["issues_audit"]
    } else {
      []
    }
    let fault = @spec.Fault::outcome_unknown(
      code~,
      category=Internal,
      suggested_ops=suggested,
    )
    assert_true(fault.write_outcome is Unknown)
    let expected_ops = if suggested.is_empty() {
      ["issues_get"]
    } else {
      suggested
    }
    let session = assert_frozen(
      session,
      intent,
      Faulted(fault~, server_snapshot=None),
      OutcomeUnknown(code~),
      expected_ops,
    )
    let (session, unrelated) = open_rename(session)
    let (_, independent) = submit_intent(session, unrelated)
    assert_eq(independent.op_name, intent.op_name)
    assert_true(
      independent.replay_key().unwrap() != intent.replay_key().unwrap(),
    )
  }
}

///|
fn assert_frozen(
  session : @headless.BindingSession,
  intent : @headless.FrozenIntent,
  signal : @headless.ResponseSignal,
  reason : @headless.ReconcileReason,
  reconcile_ops : Array[String],
) -> @headless.BindingSession raise {
  let intent_id = intent.intent_id
  let (next, decision, effects) = session.settle(intent_id, signal)
  assert_eq(decision, FrozenForReconcile(intent_id~, reconcile_ops~))
  assert_eq(effects, [
    Notice(ReconcilePending(op_name=intent.op_name, reconcile_ops~)),
  ])
  let frozen = next.intents.get(intent_id).unwrap()
  assert_eq(frozen.status, PendingReconcile(reason~))
  assert_eq(frozen.attempts, intent.attempts)
  assert_true(frozen.replay_key() == intent.replay_key())
  assert_eq(frozen.canonical_json(), intent.canonical_json())
  assert_eq(next.keys_issued_count(), session.keys_issued_count())
  assert_true(next.receipts.for_intent(intent_id, scope=next.identity) is None)
  assert_blocked(next, intent.form_instance_id, ReconcileLockHeld(intent_id~))
}

///|
test "write response loss and undecodable write output freeze the original intent" {
  let errors : Array[@schema.FieldError] = [
    { pointer: "/revision", code: "required", message: "revision missing", },
  ]
  let cases : Array[(@headless.ResponseSignal, @headless.ReconcileReason)] = [
    (ResponseLost, ResponseLost),
    (OutputDecodeFailed(errors~), OutputUndecodable),
  ]
  for (signal, reason) in cases {
    let (session, form) = open_rename(fresh_session())
    let (session, intent) = submit_intent(session, form)
    let session = assert_frozen(session, intent, signal, reason, ["issues_get"])
    let (session, unrelated) = open_rename(session)
    let (_, independent) = submit_intent(session, unrelated)
    assert_true(
      independent.replay_key().unwrap() != intent.replay_key().unwrap(),
    )
  }
}

///|
test "in-flight retries preserve the frozen key and arguments and honor the budget" {
  let session = @headless.BindingSession::new(
    identity=other_identity(),
    keys=@headless.KeyMint::new(
      @headless.SequenceKeySource::new(prefix="retry"),
    ),
    config=@headless.SessionConfig::new(max_in_flight_retries=2),
  )
  let (session, form) = open_rename(session)
  let (session, original) = submit_intent(session, form)
  let intent_id = original.intent_id
  let (session, _) = session.edit(
    form,
    EditField(pointer="/title", value=RawText("typed while waiting")),
  )
  let mut next = session
  for attempt, delay in [125, 300] {
    let fault = @spec.Fault::conflict(
      code="idempotency.in_flight",
      message="still processing",
      retryable=true,
      retry_after_ms=delay,
    )
    let (retried, decision, effects) = next.settle(
      intent_id,
      Faulted(fault~, server_snapshot=None),
    )
    assert_eq(decision, RetrySameKey(intent_id~, after_ms=Some(delay)))
    assert_eq(effects, [ReplayIntent(intent_id~, after_ms=Some(delay))])
    let intent = retried.intents.get(intent_id).unwrap()
    assert_eq(intent.status, InFlight)
    assert_eq(intent.attempts, attempt + 1)
    assert_eq(intent.request_seq, original.request_seq)
    assert_true(intent.replay_key() == original.replay_key())
    assert_eq(intent.canonical_json(), original.canonical_json())
    next = retried
  }
  let fault = @spec.Fault::conflict(
    code="idempotency.in_flight",
    message="still processing",
    retry_after_ms=600,
    suggested_ops=["issues_get"],
  )
  let (session, decision, effects) = next.settle(
    intent_id,
    Faulted(fault~, server_snapshot=None),
  )
  assert_eq(decision, RetryBudgetExhausted(intent_id~))
  assert_eq(effects, [
    Notice(
      ReconcilePending(op_name=original.op_name, reconcile_ops=["issues_get"]),
    ),
  ])
  let exhausted = session.intents.get(intent_id).unwrap()
  assert_eq(
    exhausted.status,
    PendingReconcile(reason=OutcomeUnknown(code="idempotency.in_flight")),
  )
  assert_eq(exhausted.attempts, 2)
  assert_true(exhausted.replay_key() == original.replay_key())
  assert_eq(session.keys_issued_count(), 1)
  ignore(assert_blocked(session, form, ReconcileLockHeld(intent_id~)))
}

///|
test "a digest mismatch locks the intent for explicit resolution" {
  let (session, form) = open_rename(fresh_session())
  let (session, original) = submit_intent(session, form)
  let intent_id = original.intent_id
  let (session, decision, effects) = session.settle(
    intent_id,
    Faulted(
      fault=@spec.Fault::conflict(
        code="idempotency.digest_mismatch",
        message="key already bound",
      ),
      server_snapshot=None,
    ),
  )
  assert_eq(decision, KeyBoundToOtherArguments(intent_id~))
  assert_eq(effects, [
    Notice(KeyBoundToOtherArguments(op_name=original.op_name)),
  ])
  let collided = session.intents.get(intent_id).unwrap()
  assert_eq(collided.status, KeyCollided)
  assert_true(collided.replay_key() == original.replay_key())
  assert_eq(session.keys_issued_count(), 1)
  ignore(assert_blocked(session, form, ReconcileLockHeld(intent_id~)))
}

///|
test "field errors preserve RFC 6901 paths when requesting focus" {
  let (session, form) = open_rename(fresh_session())
  let (session, intent) = submit_intent(session, form)
  let errors : Array[@schema.FieldError] = [
    {
      pointer: "/title",
      code: "title_taken",
      message: "title is already used",
    },
    { pointer: "/meta/a~1b~0c", code: "invalid", message: "invalid metadata", },
  ]
  let fault = @spec.Fault::validation(errors, code="invalid_fields")
  let (session, decision, effects) = session.settle(
    intent.intent_id,
    Faulted(fault~, server_snapshot=None),
  )
  assert_eq(decision, FieldErrors(errors))
  assert_eq(effects, [
    Notice(ValidationFailed(errors)),
    FocusField(pointer="/title"),
    FocusField(pointer="/meta/a~1b~0c"),
  ])
  assert_eq(
    session.intents.get(intent.intent_id).unwrap().status,
    Refused(code="invalid_fields"),
  )
  assert_false(session.receipts.is_halted_for(session.identity))
}

///|
test "known rejections and unknown intent IDs never produce a receipt" {
  let (session, form) = open_rename(fresh_session())
  let (session, intent) = submit_intent(session, form)
  let fault = @spec.Fault::not_found(
    code="issues.not_found",
    message="issue removed",
  )
  let (session, decision, effects) = session.settle(
    intent.intent_id,
    Faulted(fault~, server_snapshot=None),
  )
  assert_eq(decision, Rejected(code="issues.not_found"))
  assert_eq(effects, [])
  assert_eq(
    session.intents.get(intent.intent_id).unwrap().status,
    Refused(code="issues.not_found"),
  )
  let missing = session.intents.next_intent_id
  let (next, decision, effects) = session.settle(
    missing,
    Succeeded(output=Json::number(1.0), revision=None, invalidates=[]),
  )
  assert_eq(decision, UnknownIntent(intent_id=missing))
  assert_eq(effects, [])
  assert_eq(next.intents.intent_ids(), [intent.intent_id])
  assert_eq(next.receipts.records_for(next.identity).length(), 0)
}

///|
test "undecodable and lost read responses never freeze a replay key" {
  let (session, form) = fresh_session().open_form(contract=read_contract())
  let (session, intent) = submit_intent(session, form)
  let errors : Array[@schema.FieldError] = [
    { pointer: "/result", code: "required", message: "missing result", },
  ]
  let (session, decision, effects) = session.settle(
    intent.intent_id,
    OutputDecodeFailed(errors~),
  )
  assert_eq(decision, FieldErrors(errors))
  assert_eq(effects, [])
  assert_eq(
    session.intents.get(intent.intent_id).unwrap().status,
    Refused(code="internal.output_contract"),
  )
  let (session, intent) = submit_intent(session, form)
  let (session, decision, effects) = session.settle(
    intent.intent_id,
    ResponseLost,
  )
  assert_eq(decision, Rejected(code="transport.response_lost"))
  assert_eq(effects, [])
  assert_eq(
    session.intents.get(intent.intent_id).unwrap().status,
    Refused(code="transport.response_lost"),
  )
  assert_eq(session.keys_issued_count(), 0)
}

///|
test "explicit replay uses the same frozen key and refuses across identities" {
  let (session, form) = open_rename(fresh_session())
  let (session, original) = submit_intent(session, form)
  let intent_id = original.intent_id
  let (session, _, _) = session.settle(intent_id, ResponseLost)
  let (replaying, effects) = session.resolve(intent_id, ReplaySameKey)
  assert_eq(effects, [ReplayIntent(intent_id~, after_ms=None)])
  let replay = replaying.intents.get(intent_id).unwrap()
  assert_eq(replay.attempts, original.attempts + 1)
  assert_eq(replay.status, InFlight)
  assert_true(replay.replay_key() == original.replay_key())
  assert_eq(replay.canonical_json(), original.canonical_json())
  assert_eq(replaying.keys_issued_count(), 1)
  let (switched, _) = session.switch_identity(other_identity())
  let (refused, effects) = switched.resolve(intent_id, ReplaySameKey)
  // Refusing another identity's reconciliation exit is a stale-exit report, not
  // a revocation of the identity now signed in.
  assert_eq(effects, [Notice(StaleReconcileIgnored(intent_id~))])
  let frozen = refused.intents.get(intent_id).unwrap()
  assert_eq(frozen.status, PendingReconcile(reason=ResponseLost))
  assert_eq(frozen.attempts, original.attempts)
  assert_eq(refused.keys_issued_count(), 1)
}

///|
test "marking reconciled or abandoning releases the pending-item lock" {
  let (session, form) = open_rename(fresh_session())
  let (session, original) = submit_intent(session, form)
  let (session, _, _) = session.settle(original.intent_id, ResponseLost)
  let choices : Array[(@headless.ReconcileAction, @headless.IntentStatus)] = [
    (MarkReconciled, Succeeded),
    (Abandon, Abandoned),
  ]
  for (action, status) in choices {
    let (next, effects) = session.resolve(original.intent_id, action)
    assert_eq(effects, [])
    assert_eq(next.intents.get(original.intent_id).unwrap().status, status)
    assert_eq(next.keys_issued_count(), 1)
    let (next, independent) = submit_intent(next, form)
    assert_true(
      independent.replay_key().unwrap() != original.replay_key().unwrap(),
    )
    assert_eq(next.keys_issued_count(), 2)
  }
}
