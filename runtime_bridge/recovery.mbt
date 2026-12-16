///|
priv struct Readback {
  job : Int32
  op_name : String
  query : String
  action : @headless.ConflictAction?
  edit_gen : UInt64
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
      Some(action),
      draft.edit_gen,
      now_ms,
    )
  }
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
    return self.begin_readback(
      form,
      intent.reconcile_ops(),
      active.read_input,
      None,
      0UL,
      now_ms,
    )
  }
  self.cancel_readback(form)
  let action : @headless.ReconcileAction = match action_code {
    1 => ReplaySameKey
    3 => MarkReconciled
    _ => Abandon
  }
  let events = self.driver.resolve(active.id, action, now_ms~)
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
  action : @headless.ConflictAction?,
  edit_gen : UInt64,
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
  form.readback = Some({ job, op_name, query, action, edit_gen, })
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
    guard readback.action is Some(action) &&
      self.driver.draft(form.id) is Some(draft) &&
      draft.pending_conflict() is Some(conflict) &&
      self.driver.route(readback.op_name) is Some(route) else {
      continue
    }
    for event in events {
      guard event is Queried(ticket~, admission=Accepted) &&
        ticket.key.op_name == readback.op_name &&
        ticket.key.canonical_query == readback.query &&
        self.driver.session().resources.get(ticket.key) is Some(entry) &&
        entry.revision is Some(revision) &&
        revision != "" else {
        continue
      }
      let contract = draft.contract()
      let values : Map[String, @headless.FieldDraft] = Map([])
      for pointer, value in route.fields_of(entry.value()) {
        if contract.schema_at(pointer) is Some(_) &&
          !contract.is_write_only(pointer) {
          values[pointer] = value
        }
      }
      let snapshot = @headless.ServerSnapshot::new(revision~, values~)
      ignore(
        self.driver.edit(
          form.id,
          ConflictDetected(
            intent_id=conflict.intent_id,
            server_snapshot=snapshot,
          ),
        ),
      )
      // A read started by an older confirmation may supply a snapshot, but it
      // cannot overwrite edits entered while the query was in flight.
      if draft.edit_gen == readback.edit_gen {
        ignore(
          self.confirm_conflict(
            form,
            action,
            self.driver.draft(form.id).unwrap().edit_gen,
          ),
        )
      }
    }
  }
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
    self.retire_intent(form)
  }
  form.errors = []
  form.conflict_input = Json::null()
  OK
}
