///|
/// Managed form status for the native host and the JSON ABI.
pub struct BridgeFormStatus {
  dirty : Bool
  in_flight : Bool
  has_conflict : Bool
  has_frozen : Bool
  frozen_intent_h : Int32
  frozen_key_masked : String
  field_errors : Array[(String, String)]
  secret_has_value : Bool
  reconcile_revision : String?
  reconcile_error : String?
}

///|
fn safe_field_errors(
  contract : @headless.OpContract,
  pointers : Array[String],
) -> Array[(String, String)] {
  let out : Array[(String, String)] = []
  // Even valid ASCII in a server code could be an echoed field value.
  for pointer in pointers {
    let error = (pointer, "invalid_field")
    if object_pointer_schema(contract, pointer) is Some(_) &&
      !out.contains(error) {
      out.push(error)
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
    let mut category = None
    let mut committed = false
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
        form.errors = safe_field_errors(draft.contract(), pointers)
        category = fault.map(value => value.category)
        committed = decision is Committed(_)
      }
    }
    if !intent.is_pending() {
      form.last_refusal = submit_refusal(
        intent.status,
        category,
        form.errors,
        draft.contract(),
      )
      if intent.status is ConflictRefused {
        form.conflict_input = active.read_input
        form.conflict_read_failed = false
      }
      self.cancel_readback(form)
      self.retire_intent(form)
      if intent.status is (Succeeded | Abandoned) {
        self.clear_secrets(form)
      }
      if committed &&
        !draft.dirty &&
        draft.edit_gen == intent.submitted_edit_gen {
        // Secret cleanup is part of settling the submitted version.
        form.last_committed_draft = self.driver
          .draft(form.id)
          .map(current => current.edit_gen)
      }
    }
  }
}

///|
fn mask_key(key : @headless.ReplayKey) -> String {
  let text = key.as_str()
  let length = text.length()
  if length <= 4 {
    "****"
  } else {
    "****" + text[length - 4:].to_owned()
  }
}

///|
/// Status contains only metadata. A closed or unknown handle yields None.
pub fn RuntimeBridge::form_status(
  self : RuntimeBridge,
  form_h : Int32,
) -> BridgeFormStatus? {
  guard self.forms.get(form_h) is Some(form) &&
    self.driver.draft(form.id) is Some(draft) else {
    return None
  }
  let session = self.driver.session()
  let intent = form.active.bind(active => session.intents.get(active.id))
  let in_flight = form.readback is Some(_) ||
    intent is Some({ status: Prepared | InFlight, .. })
  let has_frozen = intent
    is Some({ status: PendingReconcile(_) | KeyCollided, .. })
  let frozen_intent_h = if has_frozen && form.active is Some(active) {
    active.handle
  } else {
    0
  }
  let frozen_key_masked = if has_frozen && intent is Some(intent) {
    intent.replay_key().map(mask_key).unwrap_or("")
  } else {
    ""
  }
  let (reconcile_revision, reconcile_error) = match
    form.active.bind(active => active.reconciliation) {
    Some(Observed(snapshot, epoch)) if epoch == session.session_epoch() =>
      (snapshot.revision, None)
    Some(Observed(_, _)) => (None, Some("read_stale"))
    Some(Failed(code)) => (None, Some(code))
    None => (None, None)
  }
  Some({
    dirty: draft.dirty,
    in_flight,
    has_conflict: draft.pending_conflict() is Some(_),
    has_frozen,
    frozen_intent_h,
    frozen_key_masked,
    field_errors: form.errors.copy(),
    secret_has_value: !form.secrets.is_empty(),
    reconcile_revision,
    reconcile_error,
  })
}

///|
/// Reports only ABI metadata. A stale handle yields the JSON error code -1.
pub fn RuntimeBridge::form_status_json(
  self : RuntimeBridge,
  form_h : Int32,
) -> String {
  guard self.form_status(form_h) is Some(status) else { return "-1" }
  let errors = status.field_errors.map(error => {
    let (pointer, code) = error
    Json::object({
      "pointer": Json::string(pointer),
      "code": Json::string(code),
    })
  })
  Json::object({
    "dirty": Json::boolean(status.dirty),
    "in_flight": Json::boolean(status.in_flight),
    "has_conflict": Json::boolean(status.has_conflict),
    "has_frozen": Json::boolean(status.has_frozen),
    "frozen_intent_h": Json::number(status.frozen_intent_h.to_double()),
    "frozen_key_masked": Json::string(status.frozen_key_masked),
    "field_errors": Json::array(errors),
    "secret_has_value": Json::boolean(status.secret_has_value),
    "reconcile_revision": status.reconcile_revision
    .map(Json::string)
    .unwrap_or(Json::null()),
    "reconcile_error": status.reconcile_error
    .map(Json::string)
    .unwrap_or(Json::null()),
  }).stringify()
}

///|
#derive(Eq, Debug)
pub(all) enum BridgeFrozenKind {
  OutcomeUnknown
  KeyCollision
}

///|
pub struct BridgeDraftMetadata {
  base_revision : String?
  edit_gen : UInt64
  frozen_kind : BridgeFrozenKind?
  conflict_ready : Bool
  conflict_read_failed : Bool
}

///|
pub fn RuntimeBridge::draft_metadata(
  self : RuntimeBridge,
  form_h : Int32,
) -> BridgeDraftMetadata? {
  guard self.forms.get(form_h) is Some(form) &&
    self.driver.draft(form.id) is Some(draft) else {
    return None
  }
  let session = self.driver.session()
  let frozen_kind = match
    form.active.bind(active => session.intents.get(active.id)) {
    Some({ scope, status: PendingReconcile(_), .. }) if scope ==
      session.identity => Some(OutcomeUnknown)
    Some({ scope, status: KeyCollided, .. }) if scope == session.identity =>
      Some(KeyCollision)
    _ => None
  }
  let conflict = draft.pending_conflict()
  Some({
    base_revision: draft.base_revision,
    edit_gen: draft.edit_gen,
    frozen_kind,
    conflict_ready: conflict
    is Some({ server_snapshot: { revision: Some(rev), }, .. }) &&
    rev != "",
    conflict_read_failed: conflict is Some(_) && form.conflict_read_failed,
  })
}

///|
/// Declared public field pointers in the current form's observed conflict.
/// Only the field names cross the bridge.
pub fn RuntimeBridge::conflict_snapshot_pointers(
  self : RuntimeBridge,
  form_h : Int32,
) -> Array[String]? {
  guard self.forms.get(form_h) is Some(form) &&
    self.driver.draft(form.id) is Some(draft) &&
    draft.pending_conflict() is Some(conflict) &&
    conflict.server_snapshot.revision is Some(revision) &&
    revision != "" else {
    return None
  }
  let contract = draft.contract()
  guard contract.has_conflict_output_schema() else { return None }
  // begin_readback uses only the first advertised reconciliation route.
  let read = match contract.reconcile_ops() {
    [op, ..] => {
      guard self.contracts.get(op) is Some(read) &&
        read.has_conflict_output_schema() else {
        return None
      }
      read
    }
    [] => contract
  }
  Some(
    conflict.server_snapshot
    .pointers()
    .filter(pointer => {
      contract.declares_readable_pointer(pointer) &&
      contract.declares_readable_pointer(pointer, output=true) &&
      !read.is_write_only(pointer) &&
      read.declares_readable_pointer(pointer, output=true)
    }),
  )
}
