///|
/// The receipt metadata and readable output of one committed intent.
/// Identity, replay keys, input arguments and transport details stay in the bridge.
#derive(Eq, Debug)
pub struct BridgeReceipt {
  op_name : String
  received_at_seq : UInt64
  output : Json
}

///|
/// Stable reasons for a refused bridge submission. Server messages, error
/// codes and unknown field pointers may contain echoed input.
#derive(Eq, Debug)
pub(all) enum BridgeRefusalReason {
  /// At least one public field error is available.
  InvalidFields
  RevisionConflict
  AccessRevoked
  Rejected
  Abandoned
}

///|
#derive(Eq, Debug)
pub(all) enum BridgeSubmitOutcome {
  Committed(BridgeReceipt)
  /// Confirmed by the caller without a server receipt.
  Reconciled
  /// The write committed, but the receipt has no safe output projection.
  ReceiptUnavailable
  Refused(
    reason~ : BridgeRefusalReason,
    category~ : @spec.FaultCategory?,
    field_errors~ : Array[(String, String)],
  )
}

///|
#derive(Eq, Debug)
pub struct BridgeSubmitResult {
  intent_id : UInt64
  outcome : BridgeSubmitOutcome
}

///|
/// Reads the latest submission's settled result for this open form. A new
/// submit clears the previous result, and pending or frozen intents have
/// no settled result. Replaying an intent keeps its identity.
pub fn RuntimeBridge::submit_result(
  self : RuntimeBridge,
  form_h : Int32,
) -> BridgeSubmitResult? {
  guard self.forms.get(form_h) is Some(form) &&
    form.last_submit is Some(intent_id) else {
    return None
  }
  let session = self.driver.session()
  guard session.intents.get(intent_id) is Some(intent) &&
    intent.scope == session.identity else {
    return None
  }
  let outcome = match intent.status {
    Succeeded => {
      guard self.committed_outcome(session, intent) is Some(outcome) else {
        return None
      }
      outcome
    }
    ConflictRefused | Abandoned | Refused(_) => {
      guard form.last_refusal is Some(refusal) else { return None }
      Refused(
        reason=refusal.reason,
        category=refusal.category,
        field_errors=refusal.field_errors.copy(),
      )
    }
    _ => return None
  }
  Some({ intent_id, outcome, })
}

///|
/// `None` when the intent committed with a receipt that is no longer kept:
/// only an intent that never had one was reconciled by hand.
fn RuntimeBridge::committed_outcome(
  self : RuntimeBridge,
  session : @headless.BindingSession,
  intent : @headless.FrozenIntent,
) -> BridgeSubmitOutcome? {
  guard session.receipts.for_intent(intent.intent_id, scope=session.identity)
    is Some(receipt) else {
    return if intent.received_at_seq() is None {
      Some(Reconciled)
    } else {
      None
    }
  }
  match self.project_receipt(receipt) {
    Some(output) => Some(Committed(output))
    None => Some(ReceiptUnavailable)
  }
}

///|
fn RuntimeBridge::project_receipt(
  self : RuntimeBridge,
  receipt : @headless.ReceiptRecord,
) -> BridgeReceipt? {
  guard self.contracts.get(receipt.op_name) is Some(contract) &&
    contract.public_receipt_output(receipt.decoded_output()) is Some(output) else {
    return None
  }
  Some({
    op_name: receipt.op_name,
    received_at_seq: receipt.received_at_seq,
    output,
  })
}

///|
const RECEIPT_HISTORY_LIMIT = 16

///|
fn RuntimeBridge::remember_receipts(
  self : RuntimeBridge,
  events : Array[@transport.DriverEvent],
) -> Unit {
  for event in events {
    guard event is Settled(intent_id~, decision=Committed(_), ..) else {
      continue
    }
    self.receipt_history.push(intent_id)
    if self.receipt_history.length() > RECEIPT_HISTORY_LIMIT {
      self.receipt_history.remove(0) |> ignore
    }
  }
}

///|
/// The newest receipts in this bridge session under the current identity,
/// oldest first. The bounded index references the existing receipt ledger.
pub fn RuntimeBridge::recent_receipts(
  self : RuntimeBridge,
) -> Array[(UInt64, BridgeReceipt)] {
  let session = self.driver.session()
  let out : Array[(UInt64, BridgeReceipt)] = []
  for intent in self.receipt_history {
    if session.receipts.for_intent(intent, scope=session.identity)
      is Some(record) &&
      self.project_receipt(record) is Some(receipt) {
      out.push((intent, receipt))
    }
  }
  out
}

///|
/// Whether a committed submission still owns the clean draft of its form.
/// The generation check also rejects edits that returned to their old value.
pub fn RuntimeBridge::is_committed_draft(
  self : RuntimeBridge,
  form_h : Int32,
  intent_id : UInt64,
) -> Bool {
  self.forms.get(form_h)
  is Some(
    {
      id,
      last_submit: Some(latest),
      last_committed_draft: Some(generation),
      ..
    },
  ) &&
  latest == intent_id &&
  self.driver.draft(id) is Some(draft) &&
  draft.edit_gen == generation
}

///|
priv struct SubmitRefusal {
  reason : BridgeRefusalReason
  category : @spec.FaultCategory?
  field_errors : Array[(String, String)]
}

///|
fn submit_refusal(
  status : @headless.IntentStatus,
  category : @spec.FaultCategory?,
  errors : Array[(String, String)],
  contract : @headless.OpContract,
) -> SubmitRefusal? {
  let field_errors = errors.filter(error => !contract.is_write_only(error.0))
  let reason : BridgeRefusalReason = match status {
    ConflictRefused => RevisionConflict
    Abandoned => Abandoned
    Refused(_) if category is Some(Unauthorized | Forbidden) => AccessRevoked
    Refused(_) if !field_errors.is_empty() => InvalidFields
    Refused(_) => Rejected
    _ => return None
  }
  Some({ reason, category, field_errors, })
}
