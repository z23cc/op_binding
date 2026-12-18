///|
fn committed_signal() -> @headless.ResponseSignal {
  Succeeded(
    output=Json::object({ "revision": Json::string("2") }),
    revision=Some("2"),
    invalidates=[],
  )
}

///|
/// Open a form, submit it, settle the reply with `signal` (if any) and, when
/// `close` is set, close the form again.
fn retention_cycle(
  session : @headless.BindingSession,
  signal : @headless.ResponseSignal?,
  close~ : Bool = true,
) -> (@headless.BindingSession, UInt64, UInt64) raise {
  let (session, form) = open_rename(session)
  let (session, intent) = submit_intent(session, form)
  let session = match signal {
    Some(signal) => session.settle(intent.intent_id, signal).0
    None => session
  }
  let session = if close { session.close_form(form) } else { session }
  (session, form, intent.intent_id)
}

///|
fn commit_cycles(
  session : @headless.BindingSession,
  count : Int32,
) -> (@headless.BindingSession, Array[UInt64]) raise {
  let mut session = session
  let ids : Array[UInt64] = []
  for _ in 0..<count {
    let (next, _, id) = retention_cycle(session, Some(committed_signal()))
    session = next
    ids.push(id)
  }
  (session, ids)
}

///|
fn receipt_ids(session : @headless.BindingSession) -> Array[UInt64] {
  session.receipts.records_for(session.identity).map(r => r.intent_id)
}

///|
test "the retention limit covers the bridge's receipt history" {
  assert_true(@headless.SETTLED_RETENTION_LIMIT >= 16)
}

///|
test "open, commit and close cycles keep both ledgers at the limit" {
  let limit = @headless.SETTLED_RETENTION_LIMIT
  let count = limit * 3 + 5
  let (session, ids) = commit_cycles(fresh_session(), count)
  let kept = ids[count - limit:].to_owned()
  assert_eq(session.intents.intent_ids(), kept)
  assert_eq(receipt_ids(session), kept)
  let records = session.receipts.records_for(session.identity)
  assert_eq(records[0].received_at_seq, (count - limit + 1).to_uint64())
  assert_eq(records[limit - 1].received_at_seq, count.to_uint64())
  let newest = session.receipts.for_intent(
    ids[count - 1],
    scope=session.identity,
  )
  assert_eq(newest.map(r => r.received_at_seq), Some(count.to_uint64()))
  // Evicted entries are gone from both ledgers, not misattributed.
  let evicted = ids[0]
  assert_true(session.intents.get(evicted) is None)
  assert_true(
    session.receipts.for_intent(evicted, scope=session.identity) is None,
  )
  // A duplicate reply for an evicted intent settles nothing.
  let (after, decision, effects) = session.settle(evicted, committed_signal())
  assert_eq(decision, UnknownIntent(intent_id=evicted))
  assert_eq(effects, [])
  assert_eq(receipt_ids(after), kept)
  assert_eq(
    after.receipts.next_received_at_seq,
    session.receipts.next_received_at_seq,
  )
}

///|
test "pending, frozen and key-collided intents are never evicted" {
  let limit = @headless.SETTLED_RETENTION_LIMIT
  let session = fresh_session()
  let (session, _, prepared) = retention_cycle(session, None)
  let (session, _, in_flight) = retention_cycle(
    session,
    Some(
      Faulted(
        fault=@spec.Fault::conflict(
          code="idempotency.in_flight",
          message="still running",
        ),
        server_snapshot=None,
      ),
    ),
  )
  let (session, _, lost) = retention_cycle(session, Some(ResponseLost))
  let (session, _, unknown) = retention_cycle(
    session,
    Some(Faulted(fault=@spec.Fault::outcome_unknown(), server_snapshot=None)),
  )
  let (session, _, collided) = retention_cycle(
    session,
    Some(
      Faulted(
        fault=@spec.Fault::conflict(
          code="idempotency.digest_mismatch",
          message="bound to other arguments",
        ),
        server_snapshot=None,
      ),
    ),
  )
  let pending = [prepared, in_flight, lost, unknown, collided]
  let statuses = pending.map(id => session.intents.get(id).unwrap().status)
  assert_eq(statuses, [
    Prepared,
    InFlight,
    PendingReconcile(reason=ResponseLost),
    PendingReconcile(reason=OutcomeUnknown(code="idempotency.outcome_unknown")),
    KeyCollided,
  ])
  let (session, _) = commit_cycles(session, limit * 3)
  assert_eq(
    pending.map(id => session.intents.get(id).unwrap().status),
    statuses,
  )
  assert_eq(session.intents.intent_ids().length(), limit + pending.length())
  // Still resolvable, and once settled it ages out in settlement order.
  let (session, _) = session.resolve(unknown, Abandon)
  assert_eq(session.intents.get(unknown).unwrap().status, Abandoned)
  let (session, _) = commit_cycles(session, limit - 1)
  assert_true(session.intents.get(unknown) is Some({ status: Abandoned, .. }))
  let (session, _) = commit_cycles(session, 1)
  assert_true(session.intents.get(unknown) is None)
  assert_true(session.intents.get(collided) is Some(_))
}

///|
test "an open form keeps its latest intent and receipt until it closes" {
  let limit = @headless.SETTLED_RETENTION_LIMIT
  let (session, open_form, committed) = retention_cycle(
    fresh_session(),
    Some(committed_signal()),
    close=false,
  )
  let (session, conflict_form, conflicted) = retention_cycle(
    session,
    Some(
      Faulted(
        fault=@spec.Fault::conflict(
          code="revision_conflict",
          message="revision advanced",
        ),
        server_snapshot=None,
      ),
    ),
    close=false,
  )
  assert_true(
    session.draft(conflict_form).unwrap().pending_conflict()
    is Some({ intent_id: Some(id), .. }) &&
    id == conflicted,
  )
  let receipt = session.receipts.for_intent(committed, scope=session.identity)
  let (session, _) = commit_cycles(session, limit * 3)
  assert_true(session.intents.get(committed) is Some({ status: Succeeded, .. }))
  assert_eq(
    session.receipts
    .for_intent(committed, scope=session.identity)
    .map(r => r.received_at_seq),
    receipt.map(r => r.received_at_seq),
  )
  assert_true(
    session.intents.get(conflicted) is Some({ status: ConflictRefused, .. }),
  )
  assert_eq(session.intents.intent_ids().length(), limit + 2)
  assert_eq(receipt_ids(session).length(), limit + 1)
  let session = session.close_form(open_form).close_form(conflict_form)
  assert_true(session.intents.get(committed) is None)
  assert_true(session.intents.get(conflicted) is None)
  assert_true(
    session.receipts.for_intent(committed, scope=session.identity) is None,
  )
  assert_eq(session.intents.intent_ids().length(), limit)
  assert_eq(receipt_ids(session).length(), limit)
}

///|
test "a surviving succeeded intent without a receipt was reconciled by hand" {
  let limit = @headless.SETTLED_RETENTION_LIMIT
  let mut session = fresh_session()
  let committed : Array[UInt64] = []
  let reconciled : Array[UInt64] = []
  for i in 0..<(limit * 4) {
    match i % 3 {
      0 => {
        let (next, _, id) = retention_cycle(session, Some(committed_signal()))
        session = next
        committed.push(id)
      }
      1 => {
        let (next, _, _) = retention_cycle(
          session,
          Some(
            Faulted(
              fault=@spec.Fault::not_found(code="gone", message="gone"),
              server_snapshot=None,
            ),
          ),
        )
        session = next
      }
      _ => {
        let (next, _, id) = retention_cycle(session, Some(ResponseLost))
        session = next.resolve(id, MarkReconciled).0
        reconciled.push(id)
      }
    }
  }
  assert_eq(session.intents.intent_ids().length(), limit)
  for id in session.intents.intent_ids() {
    if session.intents.get(id) is Some({ status: Succeeded, .. }) &&
      session.receipts.for_intent(id, scope=session.identity) is None {
      assert_true(reconciled.contains(id))
    }
  }
  for id in committed {
    if session.receipts.for_intent(id, scope=session.identity) is None {
      assert_true(session.intents.get(id) is None)
    }
  }
}

///|
test "a burst of refusals does not evict recent receipts" {
  let limit = @headless.SETTLED_RETENTION_LIMIT
  let (session, committed) = commit_cycles(fresh_session(), 16)
  let mut session = session
  for _ in 0..<(limit * 2) {
    let (next, _, _) = retention_cycle(
      session,
      Some(
        Faulted(
          fault=@spec.Fault::not_found(code="gone", message="gone"),
          server_snapshot=None,
        ),
      ),
    )
    session = next
  }
  assert_eq(receipt_ids(session), committed)
  assert_eq(session.intents.intent_ids().length(), limit)
  for id in committed {
    assert_true(session.intents.get(id) is None)
  }
}
