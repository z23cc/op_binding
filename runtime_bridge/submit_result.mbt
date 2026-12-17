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
  let category = form.last_fault_category
  let reason : BridgeRefusalReason = match intent.status {
    Succeeded => {
      guard session.receipts.for_intent(intent_id, scope=session.identity)
        is Some(receipt) &&
        self.contracts.get(receipt.op_name) is Some(contract) else {
        return None
      }
      return Some({
        intent_id,
        outcome: Committed({
          op_name: receipt.op_name,
          received_at_seq: receipt.received_at_seq,
          output: contract.public_receipt_output(receipt.decoded_output()),
        }),
      })
    }
    ConflictRefused => RevisionConflict
    Abandoned => Abandoned
    Refused(_) =>
      if category is Some(Unauthorized | Forbidden) {
        AccessRevoked
      } else if !form.errors.is_empty() {
        InvalidFields
      } else {
        Rejected
      }
    _ => return None
  }
  let contract = self.contracts.get(intent.op_name).unwrap()
  Some({
    intent_id,
    outcome: Refused(
      reason~,
      category~,
      field_errors=form.errors.filter(error => !contract.is_write_only(error.0)),
    ),
  })
}
