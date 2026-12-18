// How long a long-lived session keeps its settled history.
//
// An intent that is still pending, and the latest intent of every open form
// together with its receipt, are pinned: they are never evicted and do not
// count against the limit. Every other settled entry is kept until each ledger
// holds more than `SETTLED_RETENTION_LIMIT` of them, and then the oldest goes
// first -- intents in the order they settled, receipts in the order they were
// received. A commit settles its intent and records its receipt in one step,
// so whenever a receipt has been evicted its intent has been evicted too: a
// surviving `Succeeded` intent without a receipt was reconciled by hand, never
// truncated.

///|
/// Settled, unpinned entries each ledger keeps. At least the bridge's
/// 16-receipt history.
pub const SETTLED_RETENTION_LIMIT : Int32 = 64

///|
/// Intents an open form still refers to: its latest submit, and the one its
/// unresolved conflict was raised against.
fn BindingSession::pinned_intents(self : BindingSession) -> Array[UInt64] {
  // Few forms are open at once; arrays keep this off new generic map types,
  // which the Web build pays for in size.
  let pinned : Array[UInt64] = []
  for form, draft in self.drafts {
    let mut latest : UInt64? = None
    for id, intent in self.intents.intents {
      if intent.form_instance_id == form &&
        !(latest is Some(current) && current > id) {
        latest = Some(id)
      }
    }
    if latest is Some(id) {
      pinned.push(id)
    }
    if draft.pending_conflict() is Some({ intent_id: Some(id), .. }) {
      pinned.push(id)
    }
  }
  pinned
}

///|
/// Evict whatever the retention rule above no longer keeps.
fn BindingSession::enforce_retention(self : BindingSession) -> BindingSession {
  if self.intents.settled_order.length() <= SETTLED_RETENTION_LIMIT &&
    self.receipts.records.length() <= SETTLED_RETENTION_LIMIT {
    return self
  }
  let pinned = self.pinned_intents()
  {
    ..self,
    intents: self.intents.retain_settled(pinned),
    receipts: self.receipts.retain_settled(pinned),
  }
}

///|
/// How many of `ids` exceed the limit once `pinned` ones are set aside.
fn retention_excess(ids : Array[UInt64], pinned : Array[UInt64]) -> Int32 {
  let mut unpinned = 0
  for id in ids {
    if !pinned.contains(id) {
      unpinned += 1
    }
  }
  unpinned - SETTLED_RETENTION_LIMIT
}

///|
fn IntentLedger::retain_settled(
  self : IntentLedger,
  pinned : Array[UInt64],
) -> IntentLedger {
  let mut excess = retention_excess(self.settled_order, pinned)
  guard excess > 0 else { return self }
  let intents = copy_map(self.intents)
  let settled_order : Array[UInt64] = []
  for id in self.settled_order {
    if excess > 0 && !pinned.contains(id) {
      intents.remove(id)
      excess -= 1
    } else {
      settled_order.push(id)
    }
  }
  { ..self, intents, settled_order, }
}

///|
fn ReceiptLedger::retain_settled(
  self : ReceiptLedger,
  pinned : Array[UInt64],
) -> ReceiptLedger {
  let mut excess = retention_excess(
    self.records.map(record => record.intent_id),
    pinned,
  )
  guard excess > 0 else { return self }
  let records : Array[ReceiptRecord] = []
  let by_intent : Map[UInt64, ReceiptRecord] = Map([])
  for record in self.records {
    if excess > 0 && !pinned.contains(record.intent_id) {
      excess -= 1
    } else {
      records.push(record)
      by_intent[record.intent_id] = record
    }
  }
  { ..self, records, by_intent, }
}
