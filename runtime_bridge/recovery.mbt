///|
priv struct Readback {
  job : Int32
  op_name : String
  query : String
  purpose : ReadbackPurpose
}

///|
priv enum ReadbackPurpose {
  ConflictRead(@headless.ConflictAction?, UInt64)
  ReconcileRead(UInt64)
}

///|
priv enum ReconcileObservation {
  Observed(@headless.ServerSnapshot, UInt64)
  Failed(String)
}

///|
pub fn RuntimeBridge::resolve_conflict(
  self : RuntimeBridge,
  form_h : Int32,
  action_code : Int32,
  now_ms : UInt64,
) -> Int32 {
  guard self.forms.get(form_h) is Some(form) &&
    self.driver.draft(form.id) is Some(draft) else {
    return ERR_STALE_HANDLE
  }
  guard action_code >= 1 && action_code <= 3 else { return ERR_INVALID_ARG }
  guard draft.pending_conflict() is Some(conflict) else {
    return ERR_WRITE_GATE_CLOSED
  }
  if action_code == 3 {
    self.cancel_readback(form)
    ignore(self.driver.edit(form.id, DismissConflict))
    form.conflict_input = Json::null()
    form.conflict_read_failed = false
    return OK
  }
  guard form.readback is None else { return ERR_WRITE_GATE_CLOSED }
  let action : @headless.ConflictAction = if action_code == 1 {
    ReloadFromServer
  } else {
    KeepLocalDraft
  }
  if conflict.server_snapshot.revision is Some(revision) && revision != "" {
    self.confirm_conflict(form, action, draft.edit_gen)
  } else {
    self.begin_readback(
      form,
      draft.contract().reconcile_ops(),
      form.conflict_input,
      ConflictRead(Some(action), draft.edit_gen),
      now_ms,
    )
  }
}

///|
pub fn RuntimeBridge::refresh_conflict(
  self : RuntimeBridge,
  form_h : Int32,
  now_ms : UInt64,
) -> Int32 {
  guard self.forms.get(form_h) is Some(form) &&
    self.driver.draft(form.id) is Some(draft) else {
    return ERR_STALE_HANDLE
  }
  guard form.readback is None && draft.pending_conflict() is Some(_) else {
    return ERR_WRITE_GATE_CLOSED
  }
  let rc = self.begin_readback(
    form,
    draft.contract().reconcile_ops(),
    form.conflict_input,
    ConflictRead(None, draft.edit_gen),
    now_ms,
  )
  if rc == OK {
    form.conflict_read_failed = false
  }
  rc
}

///|
pub fn RuntimeBridge::resolve_frozen(
  self : RuntimeBridge,
  intent_h : Int32,
  action_code : Int32,
  now_ms : UInt64,
) -> Int32 {
  guard self.intent_forms.get(intent_h) is Some(form) &&
    form.active is Some(active) &&
    self.driver.session().intents.get(active.id) is Some(intent) else {
    return ERR_STALE_HANDLE
  }
  guard action_code >= 1 && action_code <= 4 else { return ERR_INVALID_ARG }
  guard intent.status is (PendingReconcile(_) | KeyCollided) else {
    return ERR_WRITE_GATE_CLOSED
  }
  if action_code == 2 {
    let status = self.begin_readback(
      form,
      intent.reconcile_ops(),
      active.read_input,
      ReconcileRead(active.id),
      now_ms,
    )
    if status == OK {
      active.reconciliation = None
    }
    return status
  }
  let mut reconciled_snapshot = None
  if action_code == 3 {
    guard form.readback is None else { return ERR_WRITE_GATE_CLOSED }
    match active.reconciliation {
      Some(Observed(snapshot, epoch)) if epoch ==
        self.driver.session().session_epoch() =>
        reconciled_snapshot = Some(snapshot)
      Some(_) => return ERR_WRITE_GATE_CLOSED
      None => ()
    }
  }
  self.cancel_readback(form)
  if action_code == 1 {
    active.reconciliation = None
  }
  let action : @headless.ReconcileAction = match action_code {
    1 => ReplaySameKey
    3 => MarkReconciled
    _ => Abandon
  }
  let events = self.driver.resolve(
    active.id,
    action,
    now_ms~,
    reconciled_snapshot?,
  )
  self.collect_events(events)
  if events.any(event => {
      event is Raised(effect=Notice(StaleReconcileIgnored(_)))
    }) {
    ERR_WRITE_GATE_CLOSED
  } else {
    OK
  }
}

///|
fn RuntimeBridge::begin_readback(
  self : RuntimeBridge,
  form : Form,
  ops : Array[String],
  input : Json,
  purpose : ReadbackPurpose,
  now_ms : UInt64,
) -> Int32 {
  guard form.readback is None else { return ERR_WRITE_GATE_CLOSED }
  guard ops is [op_name, ..] &&
    self.contracts.get(op_name) is Some(contract) &&
    contract.effect is ReadOnly &&
    self.driver.route(op_name) is Some(route) else {
    return ERR_CONTRACT_MISMATCH
  }
  guard route.project(readable_json(contract, input, "")) is Ok(request) else {
    return ERR_INVALID_ARG
  }
  let query = request.path + "\n" + request.body_text()
  let (job, _) = self.driver.begin_refresh_with(
    op_name~,
    request~,
    canonical_query=query,
    now_ms~,
  )
  guard job is Some(job) else { return ERR_WRITE_GATE_CLOSED }
  form.readback = Some({ job, op_name, query, purpose, })
  OK
}

///|
fn RuntimeBridge::cancel_readback(self : RuntimeBridge, form : Form) -> Unit {
  if form.readback is Some(readback) {
    ignore(self.driver.cancel(readback.job))
    form.readback = None
  }
}

///|
fn RuntimeBridge::finish_readbacks(
  self : RuntimeBridge,
  events : Array[@transport.DriverEvent],
) -> Unit {
  let jobs = self.driver.in_flight()
  for _, form in self.forms {
    guard form.readback is Some(readback) && !jobs.contains(readback.job) else {
      continue
    }
    form.readback = None
    guard self.driver.draft(form.id) is Some(draft) else { continue }
    let observation = self.readback_observation(
      readback,
      draft.contract(),
      events,
    )
    match readback.purpose {
      ReconcileRead(intent_id) =>
        if form.active is Some(active) && active.id == intent_id {
          active.reconciliation = Some(observation)
        }
      ConflictRead(action, edit_gen) => {
        guard draft.pending_conflict() is Some(conflict) else { continue }
        if observation is Observed(snapshot, _) {
          form.conflict_read_failed = false
          ignore(
            self.driver.edit(
              form.id,
              ConflictDetected(
                intent_id=conflict.intent_id,
                server_snapshot=snapshot,
              ),
            ),
          )
          // An older confirmation may supply a snapshot but cannot overwrite
          // edits entered while the query was in flight.
          if action is Some(action) && draft.edit_gen == edit_gen {
            let confirmed_gen = self.driver.draft(form.id).unwrap().edit_gen
            ignore(self.confirm_conflict(form, action, confirmed_gen))
          }
        } else {
          form.conflict_read_failed = true
        }
      }
    }
  }
}

///|
fn RuntimeBridge::readback_observation(
  self : RuntimeBridge,
  readback : Readback,
  contract : @headless.OpContract,
  events : Array[@transport.DriverEvent],
) -> ReconcileObservation {
  for event in events {
    guard event is Queried(ticket~, admission=Accepted) &&
      ticket.key.op_name == readback.op_name &&
      ticket.key.canonical_query == readback.query &&
      self.driver.session().resources.get(ticket.key) is Some(entry) &&
      self.driver.route(readback.op_name) is Some(route) else {
      continue
    }
    let revision = entry.revision.filter(value => value != "")
    if revision is None &&
      (
        readback.purpose is ConflictRead(_, _) ||
        contract.revision_pointer is Some(_)
      ) {
      return Failed("revision_missing")
    }
    guard route.observed_fields(entry.value()) is Some(observed) else {
      return Failed("read_failed")
    }
    let values : Map[String, @headless.FieldDraft] = Map([])
    for pointer, value in observed {
      if contract.schema_at(pointer) is Some(_) {
        values[pointer] = value
      }
    }
    let snapshot = @headless.ServerSnapshot::new(revision?, values~).readable_for(
      contract,
    )
    return Observed(snapshot, ticket.epoch)
  }
  Failed("read_failed")
}

///|
fn RuntimeBridge::confirm_conflict(
  self : RuntimeBridge,
  form : Form,
  action : @headless.ConflictAction,
  edit_gen : UInt64,
) -> Int32 {
  ignore(
    self.driver.edit(
      form.id,
      ConfirmConflict(action~, confirmed_edit_gen=edit_gen),
    ),
  )
  if self.driver.draft(form.id).unwrap().pending_conflict() is Some(_) {
    return ERR_WRITE_GATE_CLOSED
  }
  if action is ReloadFromServer {
    self.clear_secrets(form)
  }
  form.errors = []
  form.conflict_input = Json::null()
  OK
}
