///|
fn safe_error_pointers(
  contract : @headless.OpContract,
  pointers : Array[String],
) -> Array[String] {
  let out : Array[String] = []
  for pointer in pointers {
    if known_pointer(contract, pointer) && !out.contains(pointer) {
      out.push(pointer)
    }
  }
  out
}

///|
fn RuntimeBridge::collect_events(
  self : RuntimeBridge,
  events : Array[@transport.DriverEvent],
) -> Unit {
  let ledger = self.driver.session().intents
  for _, form in self.forms {
    guard form.active is Some(active) &&
      ledger.get(active.id) is Some(intent) &&
      self.driver.draft(form.id) is Some(draft) else {
      continue
    }
    for event in events {
      if event is Settled(intent_id~, decision~, fault~) &&
        intent_id == active.id {
        let pointers = match decision {
          FieldErrors(errors) => errors.map(e => e.pointer)
          _ => []
        }
        if fault is Some(fault) && fault.pointer is Some(pointer) {
          pointers.push(pointer)
        }
        form.errors = safe_error_pointers(draft.contract(), pointers)
      }
    }
    if !intent.is_pending() {
      if intent.status is ConflictRefused {
        form.conflict_input = active.read_input
      }
      self.cancel_readback(form)
      self.retire_intent(form)
    }
  }
}

///|
/// Reports only ABI metadata. A stale handle yields the JSON error code -1.
pub fn RuntimeBridge::form_status_json(
  self : RuntimeBridge,
  form_h : Int32,
) -> String {
  guard self.forms.get(form_h) is Some(form) &&
    self.driver.draft(form.id) is Some(draft) else {
    return "-1"
  }
  let intent = form.active.bind(active => {
    self.driver.session().intents.get(active.id)
  })
  let in_flight = intent is Some({ status: Prepared | InFlight, .. })
  let frozen = intent is Some({ status: PendingReconcile(_) | KeyCollided, .. })
  let frozen_handle = if frozen && form.active is Some(active) {
    active.handle
  } else {
    0
  }
  let masked_key = if frozen &&
    intent is Some(intent) &&
    intent.replay_key() is Some(_) {
    "••••"
  } else {
    ""
  }
  // Server messages and codes may quote the rejected input. Only schema
  // addresses cross the host ABI.
  let errors = form.errors.map(pointer => {
    Json::object({ "pointer": Json::string(pointer) })
  })
  let secret_has_value = !form.secrets.is_empty()
  Json::object({
    "dirty": Json::boolean(draft.dirty || secret_has_value),
    "in_flight": Json::boolean(in_flight),
    "has_conflict": Json::boolean(draft.pending_conflict() is Some(_)),
    "has_frozen": Json::boolean(frozen),
    "frozen_intent_h": Json::number(frozen_handle.to_double()),
    "frozen_key_masked": Json::string(masked_key),
    "field_errors": Json::array(errors),
    "secret_has_value": Json::boolean(secret_has_value),
  }).stringify()
}
