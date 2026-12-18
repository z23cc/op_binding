// ReceiptRecord: what one submit came back with.
//
// This package does not import `z23cc/webbit/core`, so `StoredReplay`,
// `ReplayOutcome` and `BeginReplay` are not merely unmirrored -- they are not
// nameable here. A receipt records the client's own submit, nothing about the
// server's replay bookkeeping.
//
// Everything here is partitioned by `IntentScope`. A receipt, and the halt an
// undecodable one latches, belong to the identity that observed them: signing in
// as somebody else must neither expose the previous user's payloads nor inherit
// their halt, and signing back in must find the unreconciled halt still there.

///|
/// One decoded submit result.
pub struct ReceiptRecord {
  intent_id : UInt64
  op_name : String
  contract_rev : String
  received_at_seq : UInt64
  /// The identity this receipt was observed under.
  scope : IntentScope
  priv decoded_output : @json.Json
}

///|
/// The decoded output of this submit, as it stood when it was received. It is
/// never written back into `ResourceCache`.
pub fn ReceiptRecord::decoded_output(self : ReceiptRecord) -> @json.Json {
  deep_copy_json(self.decoded_output)
}

///|
/// A receipt whose payload would not decode against the output contract.
/// The raw payload is kept verbatim; no replacement write is ever issued.
pub struct HaltedReceipt {
  intent_id : UInt64
  op_name : String
  scope : IntentScope
  priv errors : Array[@schema.FieldError]
  priv raw_payload : @json.Json
}

///|
/// Why the payload would not decode, copied out.
pub fn HaltedReceipt::errors(self : HaltedReceipt) -> Array[@schema.FieldError] {
  copy_array(self.errors)
}

///|
/// The payload exactly as received, for the reconciliation view.
pub fn HaltedReceipt::raw_payload(self : HaltedReceipt) -> @json.Json {
  deep_copy_json(self.raw_payload)
}

///|
/// Receipt log in received order, bounded by `SETTLED_RETENTION_LIMIT`, plus
/// one halt latch per identity.
pub struct ReceiptLedger {
  /// Monotonic across the whole session and never reset, not even on an
  /// identity switch, so receipts stay orderable against the drafts they came
  /// from.
  next_received_at_seq : UInt64
  priv records : Array[ReceiptRecord]
  /// The same records by intent. An intent settles at most once, so it has at
  /// most one receipt.
  priv by_intent : Map[UInt64, ReceiptRecord]
  priv halts : Array[HaltedReceipt]
  priv archived : Array[HaltedReceipt]
}

///|
pub fn ReceiptLedger::new() -> ReceiptLedger {
  {
    next_received_at_seq: 1UL,
    records: [],
    by_intent: Map([]),
    halts: [],
    archived: [],
  }
}

///|
/// Every receipt observed under `scope`.
pub fn ReceiptLedger::records_for(
  self : ReceiptLedger,
  scope : IntentScope,
) -> Array[ReceiptRecord] {
  let out : Array[ReceiptRecord] = []
  for record in self.records {
    if record.scope == scope {
      out.push(record)
    }
  }
  out
}

///|
pub fn ReceiptLedger::for_intent(
  self : ReceiptLedger,
  intent_id : UInt64,
  scope~ : IntentScope,
) -> ReceiptRecord? {
  self.by_intent.get(intent_id).filter(record => record.scope == scope)
}

///|
/// True once a receipt under `scope` failed to decode. While it stands, that
/// identity issues no further *writes* -- the undecodable record must be
/// reconciled before more state is put at risk -- but reads still go through, so
/// the user can run the reconciliation queries, and another identity is
/// unaffected.
pub fn ReceiptLedger::is_halted_for(
  self : ReceiptLedger,
  scope : IntentScope,
) -> Bool {
  self.halted_for(scope) is Some(_)
}

///|
pub fn ReceiptLedger::halted_for(
  self : ReceiptLedger,
  scope : IntentScope,
) -> HaltedReceipt? {
  for halt in self.halts {
    if halt.scope == scope {
      return Some(halt)
    }
  }
  None
}

///|
/// Halts `scope` has acknowledged. An acknowledged halt stops blocking writes
/// but its payload is kept for audit, never discarded -- and never shown to an
/// identity other than the one that observed it.
pub fn ReceiptLedger::archived_halts_for(
  self : ReceiptLedger,
  scope : IntentScope,
) -> Array[HaltedReceipt] {
  let out : Array[HaltedReceipt] = []
  for halt in self.archived {
    if halt.scope == scope {
      out.push(halt)
    }
  }
  out
}

///|
/// Record a decoded receipt.
fn ReceiptLedger::record(
  self : ReceiptLedger,
  intent_id~ : UInt64,
  op_name~ : String,
  contract_rev~ : String,
  scope~ : IntentScope,
  decoded_output~ : @json.Json,
) -> (ReceiptLedger, ReceiptRecord) {
  let record = {
    intent_id,
    op_name,
    contract_rev,
    received_at_seq: self.next_received_at_seq,
    scope,
    decoded_output: deep_copy_json(decoded_output),
  }
  let records : Array[ReceiptRecord] = []
  for existing in self.records {
    records.push(existing)
  }
  records.push(record)
  let by_intent = copy_map(self.by_intent)
  by_intent[intent_id] = record
  (
    {
      ..self,
      next_received_at_seq: self.next_received_at_seq + 1UL,
      records,
      by_intent,
    },
    record,
  )
}

///|
/// Halt on an undecodable historical receipt: keep the original payload, route
/// the user to reconciliation, and never re-key the write.
fn ReceiptLedger::halt_on_decode_failure(
  self : ReceiptLedger,
  intent_id~ : UInt64,
  op_name~ : String,
  scope~ : IntentScope,
  raw_payload~ : @json.Json,
  errors~ : Array[@schema.FieldError],
) -> ReceiptLedger {
  // The first halt of an identity wins: a later failure must not overwrite the
  // record reconciliation is already pointed at.
  if self.halted_for(scope) is Some(_) {
    return self
  }
  let halts : Array[HaltedReceipt] = []
  for halt in self.halts {
    halts.push(halt)
  }
  halts.push({
    intent_id,
    op_name,
    scope,
    errors: copy_array(errors),
    raw_payload: deep_copy_json(raw_payload),
  })
  { ..self, halts, }
}

///|
/// Release the halt latch for `scope` once the user has reconciled it, archiving
/// the bad receipt so the session can move again without losing the evidence.
fn ReceiptLedger::acknowledge_halt(
  self : ReceiptLedger,
  scope : IntentScope,
) -> (ReceiptLedger, HaltedReceipt?) {
  guard self.halted_for(scope) is Some(halt) else { return (self, None) }
  let halts : Array[HaltedReceipt] = []
  for existing in self.halts {
    if existing.scope != scope {
      halts.push(existing)
    }
  }
  let archived : Array[HaltedReceipt] = []
  for existing in self.archived {
    archived.push(existing)
  }
  archived.push(halt)
  ({ ..self, halts, archived, }, Some(halt))
}
