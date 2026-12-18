// The effect loop, once.
//
// `BindingSession` decides; this turns its decisions into requests and its
// replies back into decisions. Both escape hatches run through here -- a form
// whose fields are replaced one by one, and a page drawn entirely by the host --
// so idempotency, concurrency and recovery are not reimplemented per page.
//
// Nothing here draws, and nothing here reads a clock: the host passes `now_ms`,
// so a bounded `in_flight` retry is as deterministic in a test as it is live.

///|
/// What the driver did, and what the host still owes.
pub(all) enum DriverEvent {
  /// Raised by the state machine. `Notice` is the view's; `RefetchResources`
  /// needs the host, which alone knows which forms a resource key is bound to.
  /// `FocusField` never arrives this way -- see `FocusRequested`.
  Raised(effect~ : @headless.Effect)
  /// A refused field should take focus, in the form that submitted it.
  ///
  /// The state machine's `FocusField` carries a pointer and no form: the same
  /// pointer names a different control in every open form, and names nothing at
  /// all once the form that submitted the intent is closed. The driver knows
  /// the submitting form at both settle sites, so it addresses the request here
  /// and drops it when that form is gone -- a replacement form is a different
  /// form, and the server's refusal said nothing about it.
  FocusRequested(form_instance_id~ : UInt64, pointer~ : String)
  /// One submitted intent settled. The fault is carried through because a
  /// server may address a single field with `Fault.pointer` alone and no
  /// `field_errors`: the session reports that as a plain refusal, so without
  /// the fault itself the host could never route it onto its control.
  Settled(
    intent_id~ : UInt64,
    decision~ : @headless.SettleDecision,
    fault~ : @spec.Fault?,
  )
  /// One resource read landed, or was discarded as late or cross-epoch.
  Queried(
    ticket~ : @headless.QueryTicket,
    admission~ : @headless.QueryAdmission,
  )
  /// An admitted read was not forwarded to this form.
  RefreshSkipped(form_instance_id~ : UInt64, reason~ : String)
  /// A read did not produce a usable payload. Reads carry no key, so there is
  /// nothing to reconcile: the host re-reads when it chooses.
  ReadFailed(op_name~ : String, reason~ : String)
  /// No route is registered for an operation the session tried to send.
  Unroutable(intent_id~ : UInt64, op_name~ : String)
}

///|
priv enum JobKind {
  Write(intent_id~ : UInt64, op_name~ : String)
  Read(
    query~ : @headless.QueryTicket,
    op_name~ : String,
    forms~ : Array[UInt64],
  )
}

///|
priv struct DriverJob {
  request : OpHttpRequest
  due_ms : UInt64
  kind : JobKind
  /// The transport ticket, allocated when the job is first handed to the
  /// transport -- never when it is scheduled.
  ///
  /// `ClientGroup` admits a ticket only if it is greater than the highest it has
  /// already started. A delayed replay whose ticket was reserved up front would
  /// therefore be refused for good as soon as any later request started, which
  /// is precisely the bounded `in_flight` retry the recovery matrix depends on.
  mut ticket : Int32?
}

///|
/// One session, its routes, and its live requests.
pub struct BindingDriver {
  priv mut session : @headless.BindingSession
  priv mut credentials : Credentials
  priv routes : Map[String, OpRoute]
  priv jobs : Map[Int32, DriverJob]
  priv mut order : Array[Int32]
  priv mut next_job : Int32
  priv mut next_ticket : Int32
}

///|
pub fn BindingDriver::new(
  session~ : @headless.BindingSession,
  credentials~ : Credentials = Credentials::none(),
) -> BindingDriver {
  {
    session,
    credentials,
    routes: Map([]),
    jobs: Map([]),
    order: [],
    next_job: 1,
    next_ticket: 1,
  }
}

///|
/// Register one operation's route. A later registration for the same operation
/// replaces the earlier one.
pub fn BindingDriver::register(self : BindingDriver, route : OpRoute) -> Unit {
  self.routes[route.op_name] = route
}

///|
pub fn BindingDriver::route(self : BindingDriver, op_name : String) -> OpRoute? {
  self.routes.get(op_name)
}

///|
pub fn BindingDriver::session(self : BindingDriver) -> @headless.BindingSession {
  self.session
}

///|
/// Replace the session wholesale. For a host driving a transition this driver
/// has no wrapper for; the wrapped ones below exist because their effects --
/// `CancelInFlight` above all -- must actually run.
pub fn BindingDriver::set_session(
  self : BindingDriver,
  session : @headless.BindingSession,
) -> Unit {
  self.session = session
}

///|
/// Open a form instance, locking its operation description and baseline.
pub fn BindingDriver::open_form(
  self : BindingDriver,
  contract~ : @headless.OpContract,
  base_revision? : String,
  values~ : Map[String, @headless.FieldDraft] = Map([]),
) -> UInt64 {
  let (session, form) = self.session.open_form(
    contract~,
    base_revision?,
    values~,
  )
  self.session = session
  form
}

///|
pub fn BindingDriver::close_form(
  self : BindingDriver,
  form_instance_id : UInt64,
  cancel_pending~ : Bool = false,
) -> Unit {
  if cancel_pending {
    for job in self.in_flight() {
      if self.jobs.get(job) is Some({ kind: Write(intent_id~, ..), .. }) &&
        self.session.intents.get(intent_id) is Some(intent) &&
        intent.form_instance_id == form_instance_id {
        ignore(self.cancel(job))
      }
    }
  }
  self.session = self.session.close_form(form_instance_id)
}

///|
pub fn BindingDriver::draft(
  self : BindingDriver,
  form_instance_id : UInt64,
) -> @headless.DraftState? {
  self.session.draft(form_instance_id)
}

///|
/// Swap the credentials every subsequent request carries. In-flight requests
/// keep the headers they were built with; an identity switch is what cancels
/// them, not a credential swap.
pub fn BindingDriver::set_credentials(
  self : BindingDriver,
  credentials : Credentials,
) -> Unit {
  self.credentials = credentials
}

///|
/// Switch identity or tenant, cancelling everything on the wire and clearing
/// every cached observation. Open drafts are kept, so no typing is lost.
pub fn BindingDriver::switch_identity(
  self : BindingDriver,
  identity : @headless.IntentScope,
  credentials~ : Credentials = Credentials::none(),
  now_ms~ : UInt64 = 0UL,
) -> Array[DriverEvent] {
  let (session, effects) = self.session.switch_identity(identity)
  self.session = session
  self.credentials = credentials
  self.dispatch(effects, now_ms, focus_form=None)
}

///|
/// A local revocation event: caches cleared, requests cancelled, identity kept.
pub fn BindingDriver::revoke_access(
  self : BindingDriver,
  now_ms~ : UInt64 = 0UL,
) -> (@headless.SettleDecision, Array[DriverEvent]) {
  let (session, decision, effects) = self.session.revoke_access()
  self.session = session
  (decision, self.dispatch(effects, now_ms, focus_form=None))
}

///|
/// Live job ids, in the order they were scheduled.
pub fn BindingDriver::in_flight(self : BindingDriver) -> Array[Int32] {
  let out : Array[Int32] = []
  for job in self.order {
    out.push(job)
  }
  out
}

///|
/// The transport ticket a job was started under, once it has been started.
pub fn BindingDriver::ticket_of(self : BindingDriver, job : Int32) -> Int32? {
  match self.jobs.get(job) {
    Some(entry) => entry.ticket
    None => None
  }
}

///|
/// Cancel one request. It leaves the live snapshot, so the transport stops it,
/// and a completion already produced for it is discarded rather than settled.
///
/// A cancelled *write* is also settled, because dropping the job alone would
/// leave its intent frozen and its form locked behind a pending item that can
/// never arrive. Which settlement is the truth depends on whether the request
/// reached the transport: a started ticket may already have landed on the
/// server, so it becomes `ResponseLost` and the host reconciles it; one that was
/// never handed over certainly did not land, so it settles as a plain local
/// refusal and the form is usable again at once.
pub fn BindingDriver::cancel(
  self : BindingDriver,
  job : Int32,
  now_ms~ : UInt64 = 0UL,
) -> (Bool, Array[DriverEvent]) {
  guard self.jobs.get(job) is Some(entry) else { return (false, []) }
  let started = entry.ticket is Some(_)
  let kind = entry.kind
  self.drop_job(job)
  guard kind is Write(intent_id~, ..) else { return (true, []) }
  guard self.session.intents.get(intent_id) is Some(intent) else {
    return (true, [])
  }
  // The question is whether the *intent* ever reached the transport, not
  // whether this job did. A replay scheduled after an `idempotency.in_flight`
  // reply carries no ticket yet, and the server is holding its key: unlocking
  // the form there would let the next submit mint a fresh key for a write
  // already being applied. `attempts` is the session's own count of answered
  // attempts, so it catches exactly the case this job's ticket cannot.
  let reached_transport = started || intent.attempts > 0
  let signal : @headless.ResponseSignal = if reached_transport {
    ResponseLost
  } else {
    Faulted(
      fault=@spec.Fault::transient(
        code="transport.cancelled",
        message="the request was cancelled before it reached the transport",
        retryable=true,
      ),
      server_snapshot=None,
    )
  }
  (true, self.settle_locally(intent_id, signal, now_ms))
}

///|
/// Settle an intent the driver itself decided about, and report it like any
/// other settlement so a host cannot miss the state change.
fn BindingDriver::settle_locally(
  self : BindingDriver,
  intent_id : UInt64,
  signal : @headless.ResponseSignal,
  now_ms : UInt64,
) -> Array[DriverEvent] {
  let fault = match signal {
    Faulted(fault~, ..) => Some(fault)
    _ => None
  }
  let focus_form = match self.session.intents.get(intent_id) {
    Some(intent) => Some(intent.form_instance_id)
    None => None
  }
  let (session, decision, effects) = self.session.settle(intent_id, signal)
  self.session = session
  let events = self.dispatch(effects, now_ms, focus_form~)
  events.push(Settled(intent_id~, decision~, fault~))
  events
}

///|
/// Route one draft event into the session.
pub fn BindingDriver::edit(
  self : BindingDriver,
  form_instance_id : UInt64,
  event : @headless.DraftEvent,
) -> Array[DriverEvent] {
  let (session, effects) = self.session.edit(form_instance_id, event)
  self.session = session
  raised(effects)
}

///|
/// Freeze and send one write. The session's own outcome is returned unchanged:
/// a blocked submit mints no key and starts no request.
pub fn BindingDriver::submit(
  self : BindingDriver,
  form_instance_id : UInt64,
  now_ms~ : UInt64 = 0UL,
  write_only~ : Map[String, String] = Map([]),
) -> (@headless.SubmitOutcome, Array[DriverEvent]) {
  let (session, outcome, effects) = self.session.submit(
    form_instance_id,
    write_only~,
  )
  self.session = session
  (outcome, self.dispatch(effects, now_ms, focus_form=None))
}

///|
/// Resolve a frozen or key-bound intent. `ReplaySameKey` re-sends the identical
/// frozen payload under the identical key; the driver never mints a new one.
pub fn BindingDriver::resolve(
  self : BindingDriver,
  intent_id : UInt64,
  action : @headless.ReconcileAction,
  now_ms~ : UInt64 = 0UL,
  reconciled_snapshot? : @headless.ServerSnapshot,
) -> Array[DriverEvent] {
  let (session, effects) = self.session.resolve(
    intent_id,
    action,
    reconciled_snapshot?,
  )
  self.session = session
  self.dispatch(effects, now_ms, focus_form=None)
}

///|
/// Start a resource read, binding its reply to `forms`.
///
/// `forms` is the host's declaration of which open drafts observe this resource.
/// A refresh reaches them only if the cache admits the reply.
pub fn BindingDriver::begin_refresh(
  self : BindingDriver,
  op_name~ : String,
  canonical_query~ : String = "",
  forms~ : Array[UInt64] = [],
  now_ms~ : UInt64 = 0UL,
) -> (Int32?, Array[DriverEvent]) {
  guard self.routes.get(op_name) is Some(route) else {
    return (None, [ReadFailed(op_name~, reason="no route registered")])
  }
  // Projected before the query is opened: a read that cannot be built must not
  // leave a generation behind that a later, real read would have to supersede.
  guard route.project(Json::object({})) is Ok(request) else {
    return (
      None,
      [ReadFailed(op_name~, reason="the read could not be projected")],
    )
  }
  self.begin_refresh_with(op_name~, request~, canonical_query~, forms~, now_ms~)
}

///|
/// Start an already-projected read, for a host whose read carries query
/// parameters its route cannot derive from an empty object.
pub fn BindingDriver::begin_refresh_with(
  self : BindingDriver,
  op_name~ : String,
  request~ : OpHttpRequest,
  canonical_query~ : String = "",
  forms~ : Array[UInt64] = [],
  now_ms~ : UInt64 = 0UL,
) -> (Int32?, Array[DriverEvent]) {
  // Checked before the query is opened: `begin_query` advances a generation,
  // and one opened for a read that is never sent has to be superseded by the
  // next real read before anything can land.
  guard self.routes.get(op_name) is Some(_) else {
    return (None, [ReadFailed(op_name~, reason="no route registered")])
  }
  let (session, query) = self.session.begin_query(op_name~, canonical_query~)
  self.session = session
  let job = self.schedule(
    // A read is never replayed under a key, so it carries none -- including one
    // a host-built request brought with it.
    request.with_credentials(self.credentials).without_header("Idempotency-Key"),
    now_ms,
    Read(query~, op_name~, forms=copy_ids(forms)),
  )
  (Some(job), [])
}

///|
/// Whether a resource key belongs to the identity this session is running under.
/// A reply addressed to a previous subject or tenant is nobody's business here.
fn BindingDriver::owns(
  self : BindingDriver,
  key : @headless.ResourceKey,
) -> Bool {
  let identity = self.session.identity
  key.service_origin == identity.service_origin &&
  key.tenant == identity.tenant &&
  key.subject == identity.subject
}

///|
/// Hand the transport the full live snapshot and settle at most one completion.
///
/// A job whose replay delay has not elapsed is left out, and is therefore not
/// started yet. Because the transport's contract reads an omitted ticket as a
/// cancellation, a started job stays in the snapshot until it completes.
pub fn BindingDriver::pump(
  self : BindingDriver,
  transport : &HttpTransport,
  now_ms~ : UInt64 = 0UL,
) -> Array[DriverEvent] {
  let snapshot : Array[(Int32, OpHttpRequest)] = []
  for job in self.order {
    guard self.jobs.get(job) is Some(entry) else { continue }
    // The delay gates *starting*, never staying. A job already on the wire
    // stays in the snapshot whatever `now_ms` says, because an omitted ticket
    // is a cancellation: re-testing the delay here would let an omitted or
    // rewound `now_ms` cancel a live request and hang its ticket for good.
    let ticket = match entry.ticket {
      Some(ticket) => ticket
      None => {
        guard entry.due_ms <= now_ms else { continue }
        let ticket = self.next_ticket
        self.next_ticket = ticket + 1
        entry.ticket = Some(ticket)
        ticket
      }
    }
    snapshot.push((ticket, entry.request))
  }
  // A job that waited out a delay is started after everything already running,
  // so its ticket is higher -- but it still sits earlier in scheduling order.
  // The snapshot is by ticket, as the transport requires.
  snapshot.sort_by((a, b) => a.0 - b.0)
  guard transport.poll(snapshot) is Some((ticket, result)) else { return [] }
  // A completion for a ticket this driver has already dropped belongs to a
  // cancelled request: it settles nothing and clears nothing.
  guard self.job_for(ticket) is Some(job) else { return [] }
  guard self.jobs.get(job) is Some(entry) else { return [] }
  self.drop_job(job)
  let outcome = match result {
    Ok(reply) => Completed(status=reply.status, body=reply.body)
    Err(error) => TransportOutcome::of_error(error)
  }
  match entry.kind {
    Write(intent_id~, op_name~) =>
      self.settle_write(intent_id, op_name, outcome, now_ms)
    Read(query~, op_name~, forms~) =>
      self.land_read(query, op_name, forms, outcome, now_ms)
  }
}

///|
fn BindingDriver::settle_write(
  self : BindingDriver,
  intent_id : UInt64,
  op_name : String,
  outcome : TransportOutcome,
  now_ms : UInt64,
) -> Array[DriverEvent] {
  guard self.routes.get(op_name) is Some(route) else {
    return [Unroutable(intent_id~, op_name~)]
  }
  self.settle_locally(intent_id, route.settle_signal(outcome), now_ms)
}

///|
/// Land a resource read.
///
/// The gate: `ResourceRefresh` is forwarded only when the cache answered
/// `Accepted`. A late or cross-epoch reply is discarded by `ResourceCache`, and
/// without this guard it would still be pushed into a clean draft -- rolling the
/// user's baseline back to a view the session has already superseded.
fn BindingDriver::land_read(
  self : BindingDriver,
  query : @headless.QueryTicket,
  op_name : String,
  forms : Array[UInt64],
  outcome : TransportOutcome,
  now_ms : UInt64,
) -> Array[DriverEvent] {
  guard self.routes.get(op_name) is Some(route) else {
    return [ReadFailed(op_name~, reason="no route registered")]
  }
  match outcome {
    NotSent(reason~) | Lost(reason~) => [ReadFailed(op_name~, reason~)]
    Completed(status~, body~) => {
      let parsed = parse_body(body)
      if status != route.success_status {
        let fault = @wb_http.parse_fault_json(
          status,
          parsed.payload(),
          effect=ReadOnly,
        )
        let events : Array[DriverEvent] = []
        // A 401 is only this session's business when it answers this session.
        // A reply from a superseded epoch or a previous identity is as stale as
        // any other, and revoking on it would clear the new session's cache and
        // cancel its live writes on the strength of an answer addressed to
        // somebody else.
        let current = fault.category is (Unauthorized | Forbidden) &&
          query.epoch == self.session.session_epoch() &&
          self.owns(query.key)
        if current {
          // Revocation clears the cache and cancels everything on the wire, for
          // a read exactly as for a write -- through `dispatch`, so
          // `CancelInFlight` actually drops the tickets rather than being
          // reported and ignored.
          let (session, _, effects) = self.session.revoke_access()
          self.session = session
          for event in self.dispatch(effects, now_ms, focus_form=None) {
            events.push(event)
          }
        }
        events.push(ReadFailed(op_name~, reason=fault.code))
        return events
      }
      // A success nobody can parse is a failed read, not an empty one. Handing
      // `Json::null()` to `apply_query_response` would overwrite a valid cache
      // entry with nothing and then push that nothing into every bound draft.
      if parsed is Malformed(reason~) {
        return [
          ReadFailed(op_name~, reason="unparseable reply body: \{reason}"),
        ]
      }
      let payload = parsed.payload().unwrap_or(Json::null())
      // The route's own output contract has the last word on whether this
      // payload belongs in the cache at all.
      guard route.decode_output(payload) is Ok(_) &&
        route.observed_fields(payload) is Some(observed) else {
        return [
          ReadFailed(op_name~, reason="the reply did not match the contract"),
        ]
      }
      let revision = route.revision_of(payload)
      let (session, admission, effects) = self.session.apply_query_response(
        query,
        value=payload,
        revision?,
      )
      self.session = session
      let events = raised(effects)
      events.push(Queried(ticket=query, admission~))
      guard admission is Accepted else { return events }
      for form in forms {
        guard self.session.draft(form) is Some(draft) else {
          events.push(
            RefreshSkipped(form_instance_id=form, reason="no such form"),
          )
          continue
        }
        let contract = draft.contract()
        // A refresh that cannot carry a baseline must not land: `absorb_remote`
        // adopts whatever revision it is handed, so forwarding `None` here would
        // blank a clean draft's baseline and block its next submit on
        // `RevisionBaselineMissing`.
        if revision is None &&
          contract.revision_pointer is Some(_) &&
          draft.base_revision is Some(_) {
          events.push(
            RefreshSkipped(
              form_instance_id=form,
              reason="the read reported no revision and this form is baselined",
            ),
          )
          continue
        }
        // Only this operation's own input fields. A response carries keys the
        // form does not submit -- a revision, a timestamp, a computed total --
        // and parking them in the draft would send them back on the next submit
        // or fail normalization outright. A `writeOnly` pointer is dropped too:
        // a secret never arrives from a read.
        let values : Map[String, @headless.FieldDraft] = Map([])
        for pointer, value in observed {
          if contract.schema_at(pointer) is Some(_) &&
            !contract.is_write_only(pointer) {
            values[pointer] = value
          }
        }
        let (session, form_effects) = self.session.edit(
          form,
          ResourceRefresh(revision~, values~),
        )
        self.session = session
        for event in raised(form_effects) {
          events.push(event)
        }
      }
      events
    }
  }
}

///|
/// Turn the session's effects into requests, and forward the rest.
///
/// `focus_form` is the form whose intent produced these effects. It has no
/// default on purpose: `FocusField` is raised only from `BindingSession::settle`
/// -- today the two sites below that call it -- and a defaulted parameter is how
/// a third one would come to drop every focus request in silence.
fn BindingDriver::dispatch(
  self : BindingDriver,
  effects : Array[@headless.Effect],
  now_ms : UInt64,
  focus_form~ : UInt64?,
) -> Array[DriverEvent] {
  let out : Array[DriverEvent] = []
  for effect in effects {
    match effect {
      FocusField(pointer~) =>
        // Addressed, or dropped. Forwarding it unaddressed is what let a
        // refusal for a submitted-then-closed form focus its replacement.
        if focus_form is Some(form) && self.session.draft(form) is Some(_) {
          out.push(FocusRequested(form_instance_id=form, pointer~))
        }
      SendIntent(intent_id~) =>
        for event in self.start_write(intent_id, now_ms, 0UL) {
          out.push(event)
        }
      ReplayIntent(intent_id~, after_ms~) => {
        let delay = match after_ms {
          Some(ms) if ms > 0 => ms.to_uint64()
          _ => 0UL
        }
        for event in self.start_write(intent_id, now_ms, delay) {
          out.push(event)
        }
      }
      CancelInFlight => {
        for job in self.in_flight() {
          self.drop_job(job)
        }
        out.push(Raised(effect~))
      }
      // `RefetchResources` names keys, not forms. Only the host knows which open
      // drafts observe a key, so it is forwarded rather than guessed at.
      ClearResources | RefetchResources(_) | Notice(_) =>
        out.push(Raised(effect~))
    }
  }
  out
}

///|
fn BindingDriver::start_write(
  self : BindingDriver,
  intent_id : UInt64,
  now_ms : UInt64,
  delay_ms : UInt64,
) -> Array[DriverEvent] {
  guard self.session.intents.get(intent_id) is Some(intent) else { return [] }
  guard self.routes.get(intent.op_name) is Some(route) else {
    // Nothing was sent and nothing can be, so the intent is settled for the
    // same reason a failed projection is: an unroutable operation left frozen
    // would lock its form behind a request that will never exist.
    let events = self.settle_locally(
      intent_id,
      Faulted(
        fault=@spec.Fault::internal(
          "no route is registered for '\{intent.op_name}'",
          code="transport.unroutable",
        ),
        server_snapshot=None,
      ),
      now_ms,
    )
    events.push(Unroutable(intent_id~, op_name=intent.op_name))
    return events
  }
  match route.project(intent.canonical_json()) {
    Err(fault) =>
      // The request was never built, so the write certainly did not happen. The
      // session settles it as the refusal it is and releases the key, rather
      // than leaving the form locked behind an intent that went nowhere.
      self.settle_locally(
        intent_id,
        Faulted(fault~, server_snapshot=None),
        now_ms,
      )
    Ok(request) => {
      let mut request = request.with_credentials(self.credentials)
      // A read carries no key; a write carries the one its intent is frozen
      // under, for as long as that intent exists -- a replay re-sends the same.
      if intent.is_read() {
        request = request.without_header("Idempotency-Key")
      } else if intent.replay_key() is Some(key) {
        request = request.with_idempotency_key(key.as_str())
      }
      ignore(
        self.schedule(
          request,
          now_ms + delay_ms,
          Write(intent_id~, op_name=intent.op_name),
        ),
      )
      []
    }
  }
}

///|
fn BindingDriver::schedule(
  self : BindingDriver,
  request : OpHttpRequest,
  due_ms : UInt64,
  kind : JobKind,
) -> Int32 {
  let job = self.next_job
  self.next_job = job + 1
  self.jobs[job] = { request, due_ms, kind, ticket: None, }
  self.order.push(job)
  job
}

///|
fn BindingDriver::job_for(self : BindingDriver, ticket : Int32) -> Int32? {
  for job in self.order {
    if self.jobs.get(job) is Some(entry) && entry.ticket == Some(ticket) {
      return Some(job)
    }
  }
  None
}

///|
fn BindingDriver::drop_job(self : BindingDriver, job : Int32) -> Unit {
  self.jobs.remove(job)
  let order : Array[Int32] = []
  for id in self.order {
    if id != job {
      order.push(id)
    }
  }
  self.order = order
}

///|
fn raised(effects : Array[@headless.Effect]) -> Array[DriverEvent] {
  let out : Array[DriverEvent] = []
  for effect in effects {
    out.push(Raised(effect~))
  }
  out
}

///|
fn copy_ids(src : Array[UInt64]) -> Array[UInt64] {
  let out : Array[UInt64] = []
  for id in src {
    out.push(id)
  }
  out
}
