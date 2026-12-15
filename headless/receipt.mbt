// ReceiptRecord: what one submit came back with.
//
// This package does not import `z23cc/webbit/core`, so `StoredReplay`,
// `ReplayOutcome` and `BeginReplay` are not merely unmirrored -- they are not
// nameable here. A receipt records the client's own submit, nothing about the
// server's replay bookkeeping.

///|
/// One decoded submit result.
pub struct ReceiptRecord {
  intent_id : UInt64
  op_name : String
  contract_rev : String
  received_at_seq : UInt64
  priv decoded_output : @json.Json
}

///|
/// The decoded output of this submit, as it stood when it was received. It is
/// never written back into `ResourceCache`.
pub fn ReceiptRecord::decoded_output(self : ReceiptRecord) -> @json.Json {
  self.decoded_output
}

///|
/// A receipt whose payload would not decode against the output contract.
/// The raw payload is kept verbatim; no replacement write is ever issued.
pub struct HaltedReceipt {
  intent_id : UInt64
  op_name : String
  errors : Array[@schema.FieldError]
  priv raw_payload : @json.Json
}

///|
/// The payload exactly as received, for the reconciliation view.
pub fn HaltedReceipt::raw_payload(self : HaltedReceipt) -> @json.Json {
  self.raw_payload
}

///|
/// Append-only receipt log, plus a halt latch.
pub struct ReceiptLedger {
  next_received_at_seq : UInt64
  priv records : Array[ReceiptRecord]
  priv halted : HaltedReceipt?
}

///|
pub fn ReceiptLedger::new() -> ReceiptLedger {
  { next_received_at_seq: 1UL, records: [], halted: None, }
}

///|
pub fn ReceiptLedger::records(self : ReceiptLedger) -> Array[ReceiptRecord] {
  let out : Array[ReceiptRecord] = []
  for record in self.records {
    out.push(record)
  }
  out
}

///|
pub fn ReceiptLedger::for_intent(
  self : ReceiptLedger,
  intent_id : UInt64,
) -> ReceiptRecord? {
  for record in self.records {
    if record.intent_id == intent_id {
      return Some(record)
    }
  }
  None
}

///|
/// True once any receipt failed to decode. The halt is session-wide, not
/// per-form: while it stands no form may submit, because the undecodable record
/// must be reconciled before more state is put at risk.
pub fn ReceiptLedger::is_halted(self : ReceiptLedger) -> Bool {
  self.halted is Some(_)
}

///|
pub fn ReceiptLedger::halted(self : ReceiptLedger) -> HaltedReceipt? {
  self.halted
}

///|
/// Record a decoded receipt.
fn ReceiptLedger::record(
  self : ReceiptLedger,
  intent_id~ : UInt64,
  op_name~ : String,
  contract_rev~ : String,
  decoded_output~ : @json.Json,
) -> (ReceiptLedger, ReceiptRecord) {
  let record = {
    intent_id,
    op_name,
    contract_rev,
    received_at_seq: self.next_received_at_seq,
    decoded_output,
  }
  let records = self.records()
  records.push(record)
  (
    {
      next_received_at_seq: self.next_received_at_seq + 1UL,
      records,
      halted: self.halted,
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
  raw_payload~ : @json.Json,
  errors~ : Array[@schema.FieldError],
) -> ReceiptLedger {
  match self.halted {
    // The first halt wins: a later failure must not overwrite the record that
    // reconciliation is already pointed at.
    Some(_) => self
    None =>
      { ..self, halted: Some({ intent_id, op_name, errors, raw_payload, }), }
  }
}
