///|
const OK : Int32 = 0

///|
const ERR_STALE_HANDLE : Int32 = -1

///|
const ERR_WRITE_GATE_CLOSED : Int32 = -2

///|
const ERR_INVALID_ARG : Int32 = -3

///|
const ERR_SECRET_BOUNDARY : Int32 = -4

///|
const ERR_CONTRACT_MISMATCH : Int32 = -5

///|
priv struct ActiveIntent {
  handle : Int32
  id : UInt64
  read_input : Json
  mut reconciliation : ReconcileObservation?
}

///|
priv struct Form {
  id : UInt64
  secrets : Map[String, Array[Char]]
  mut errors : Array[(String, String)]
  mut active : ActiveIntent?
  mut last_submit : UInt64?
  mut last_refusal : SubmitRefusal?
  mut last_committed_draft : UInt64?
  mut readback : Readback?
  mut conflict_input : Json
  mut conflict_read_failed : Bool
}

///|
/// Owns a portable driver and the handles exposed to the host.
pub struct RuntimeBridge {
  priv driver : @transport.BindingDriver
  priv contracts : Map[String, @headless.OpContract]
  priv forms : Map[Int32, Form]
  priv intent_forms : Map[Int32, Form]
  priv receipt_history : Array[UInt64]
  priv mut next_handle : Int64
}

///|
pub fn RuntimeBridge::new(
  identity~ : @headless.IntentScope,
  keys~ : @headless.KeyMint,
  credentials~ : @transport.Credentials = @transport.Credentials::none(),
) -> RuntimeBridge {
  {
    driver: @transport.BindingDriver::new(
      session=@headless.BindingSession::new(identity~, keys~),
      credentials~,
    ),
    contracts: Map([]),
    forms: Map([]),
    intent_forms: Map([]),
    receipt_history: [],
    next_handle: 1L,
  }
}

///|
/// Register both writes and the reads named in their reconciliation hints.
pub fn RuntimeBridge::register_op(
  self : RuntimeBridge,
  contract : @headless.OpContract,
  route : @transport.OpRoute,
) -> Int32 {
  guard contract.op_name == route.op_name &&
    contract.effect == route.effect &&
    !self.contracts.contains(contract.op_name) else {
    return ERR_CONTRACT_MISMATCH
  }
  self.contracts[contract.op_name] = contract
  // Replies are projected under the contract the host registered, whichever
  // way the route was built.
  self.driver.register(route.observed_through(contract))
  OK
}

///|
fn RuntimeBridge::allocate_handle(self : RuntimeBridge) -> Int32 {
  let handle = self.next_handle.to_int()
  self.next_handle += 1L
  handle
}

///|
/// Opens a form seeded from `seed_json`. A seed holding a `writeOnly` input
/// pointer is refused, and that is the only privacy check it gets: the host
/// assembles the seed, so it must not include a field the read-back contract
/// declares secret or `writeOnly`.
pub fn RuntimeBridge::open_form(
  self : RuntimeBridge,
  op_name : String,
  base_revision : String,
  seed_json : String,
) -> Int32 {
  guard self.contracts.get(op_name) is Some(contract) else {
    return ERR_CONTRACT_MISMATCH
  }
  guard @transport.parse_body(seed_json) is Parsed(seed) && seed is Object(_) else {
    return ERR_INVALID_ARG
  }
  guard !contains_secret(contract, seed, "") else { return ERR_SECRET_BOUNDARY }
  guard self.next_handle <= 2147483647L else { return ERR_WRITE_GATE_CLOSED }
  let values : Map[String, @headless.FieldDraft] = Map([])
  project_seed(contract, seed, "", values)
  let revision = if base_revision == "" { None } else { Some(base_revision) }
  let id = self.driver.open_form(contract~, base_revision?=revision, values~)
  let handle = self.allocate_handle()
  self.forms[handle] = {
    id,
    secrets: Map([]),
    errors: [],
    active: None,
    last_submit: None,
    last_refusal: None,
    last_committed_draft: None,
    readback: None,
    conflict_input: Json::null(),
    conflict_read_failed: false,
  }
  handle
}

///|
pub fn RuntimeBridge::close_form(self : RuntimeBridge, form_h : Int32) -> Int32 {
  guard self.forms.get(form_h) is Some(form) else { return ERR_STALE_HANDLE }
  self.cancel_readback(form)
  self.retire_intent(form)
  self.clear_secrets(form)
  self.driver.close_form(form.id, cancel_pending=true)
  self.forms.remove(form_h)
  OK
}

///|
fn RuntimeBridge::retire_intent(self : RuntimeBridge, form : Form) -> Unit {
  if form.active is Some(active) {
    self.intent_forms.remove(active.handle)
    form.active = None
  }
}

///|
fn RuntimeBridge::clear_secrets(self : RuntimeBridge, form : Form) -> Unit {
  for pointer, buffer in form.secrets {
    buffer.fill('\u0000')
    ignore(self.driver.edit(form.id, CompositionCancel(pointer~, value=Absent)))
  }
  form.secrets.clear()
}

///|
fn RuntimeBridge::draft_at(
  self : RuntimeBridge,
  form_h : Int32,
) -> @headless.DraftState? {
  guard self.forms.get(form_h) is Some(form) else { return None }
  self.driver.draft(form.id)
}

///|
/// A persistence-safe snapshot for the host. A closed handle yields None.
pub fn RuntimeBridge::persistable_snapshot(
  self : RuntimeBridge,
  form_h : Int32,
) -> Json? {
  self.draft_at(form_h).map(draft => draft.persistable_snapshot())
}

///|
pub fn RuntimeBridge::submit_form(
  self : RuntimeBridge,
  form_h : Int32,
  now_ms : UInt64,
) -> Int32 {
  guard self.forms.get(form_h) is Some(form) &&
    self.driver.draft(form.id) is Some(draft) else {
    return ERR_STALE_HANDLE
  }
  guard form.active is None && self.next_handle <= 2147483647L else {
    return ERR_WRITE_GATE_CLOSED
  }
  form.errors = []
  form.last_submit = None
  form.last_refusal = None
  form.last_committed_draft = None
  let write_only : Map[String, String] = Map([])
  for pointer, buffer in form.secrets {
    write_only[pointer] = String::from_array(buffer[:])
  }
  let (outcome, events) = self.driver.submit(form.id, now_ms~, write_only~)
  match outcome {
    Blocked(reason) => {
      match reason {
        MissingRequiredField(pointer~) | RevisionBaselineMissing(pointer~) =>
          form.errors = safe_field_errors(draft.contract(), [pointer])
        NormalizationFailed(errors) =>
          form.errors = safe_field_errors(
            draft.contract(),
            errors.map(e => e.pointer),
          )
        _ => ()
      }
      ERR_WRITE_GATE_CLOSED
    }
    Submitted(intent_id~) => {
      form.last_submit = Some(intent_id)
      let intent = self.driver.session().intents.get(intent_id).unwrap()
      let handle = self.allocate_handle()
      let read_input = readable_json(
        draft.contract(),
        intent.canonical_json(),
        "",
      )
      form.active = Some({
        handle,
        id: intent_id,
        read_input,
        reconciliation: None,
      })
      self.intent_forms[handle] = form
      self.collect_events(events)
      if intent.status is Refused(_) {
        ERR_WRITE_GATE_CLOSED
      } else {
        OK
      }
    }
  }
}

///|
/// Advances at most one transport completion.
pub fn RuntimeBridge::pump(
  self : RuntimeBridge,
  transport : &@transport.HttpTransport,
  now_ms : UInt64,
) -> Unit {
  let events = self.driver.pump(transport, now_ms~)
  self.collect_events(events)
  self.remember_receipts(events)
  self.finish_readbacks(events)
}
