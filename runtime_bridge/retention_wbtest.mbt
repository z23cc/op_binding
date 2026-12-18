///|
fn committed_issue(
  bridge : RuntimeBridge,
  wire : @transport.FakeTransport,
  now : UInt64,
  close~ : Bool = true,
) -> (Int32, UInt64) raise {
  let form = open_issue(bridge)
  assert_eq(bridge.submit_form(form, now), 0)
  wire.otherwise(issue_reply("Committed \{now}", revision="r\{now}"))
  bridge.pump(wire, now)
  let intent_id = bridge.submit_result(form).unwrap().intent_id
  if close {
    assert_eq(bridge.close_form(form), 0)
  }
  (form, intent_id)
}

///|
test "the receipt history fits inside the ledger retention limit" {
  assert_true(RECEIPT_HISTORY_LIMIT <= @headless.SETTLED_RETENTION_LIMIT)
}

///|
test "long sessions keep both ledgers bounded and the history intact" {
  let limit = @headless.SETTLED_RETENTION_LIMIT
  let bridge = issue_bridge()
  let wire = @transport.FakeTransport::new()
  let ids : Array[UInt64] = []
  let count = limit * 3
  for i in 0..<count {
    ids.push(committed_issue(bridge, wire, i.to_uint64()).1)
  }
  let session = bridge.driver.session()
  assert_eq(session.intents.intent_ids().length(), limit)
  assert_eq(session.receipts.records_for(session.identity).length(), limit)
  let history = bridge.recent_receipts()
  assert_eq(history.length(), RECEIPT_HISTORY_LIMIT)
  assert_eq(
    history.map(entry => entry.0),
    ids[count - RECEIPT_HISTORY_LIMIT:].to_owned(),
  )
  for index, entry in history {
    let seq = (count - RECEIPT_HISTORY_LIMIT + index + 1).to_uint64()
    assert_eq(entry.1.received_at_seq, seq)
    assert_true(
      entry.1.output.stringify().contains("\"Committed \{seq - 1UL}\""),
    )
  }
}

///|
test "an open form keeps its submit result while other forms churn" {
  let limit = @headless.SETTLED_RETENTION_LIMIT
  let bridge = issue_bridge()
  let wire = @transport.FakeTransport::new()
  let (kept, kept_intent) = committed_issue(bridge, wire, 0UL, close=false)
  let before = bridge.submit_result(kept).unwrap()
  guard before.outcome is Committed(_) else { fail("expected a receipt") }
  for i in 1..<=(limit * 2) {
    ignore(committed_issue(bridge, wire, i.to_uint64()))
  }
  assert_eq(bridge.submit_result(kept), Some(before))
  assert_eq(before.intent_id, kept_intent)
  assert_eq(bridge.close_form(kept), 0)
  let session = bridge.driver.session()
  assert_true(session.intents.get(kept_intent) is None)
  assert_true(
    session.receipts.for_intent(kept_intent, scope=session.identity) is None,
  )
}

///|
test "evicted results read as absent rather than as another result" {
  let limit = @headless.SETTLED_RETENTION_LIMIT
  let bridge = issue_bridge()
  let wire = @transport.FakeTransport::new()
  let (_, evicted) = committed_issue(bridge, wire, 0UL)
  for i in 1..<=limit {
    ignore(committed_issue(bridge, wire, i.to_uint64()))
  }
  let session = bridge.driver.session()
  assert_true(session.intents.get(evicted) is None)
  // An open form never loses its result; point one at an evicted intent to
  // check the lookup itself.
  let live = open_issue(bridge)
  bridge.forms.get(live).unwrap().last_submit = Some(evicted)
  assert_eq(bridge.submit_result(live), None)
  let history = bridge.recent_receipts()
  bridge.receipt_history.insert(0, evicted)
  assert_eq(bridge.recent_receipts(), history)
}
