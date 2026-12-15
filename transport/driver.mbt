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
  /// Raised by the state machine. `FocusField` and `Notice` are the view's;
  /// `RefetchResources` needs the host, which alone knows which forms a
  /// resource key is bound to.
  Raised(effect~ : @headless.Effect)
  /// One submitted intent settled.
  Settled(intent_id~ : UInt64, decision~ : @headless.SettleDecision)
  /// One resource read landed, or was discarded as late or cross-epoch.
  Queried(
    ticket~ : @headless.QueryTicket,
    admission~ : @headless.QueryAdmission,
  )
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
}

///|
/// One session, its routes, and its live requests.
pub struct BindingDriver {
  priv mut session : @headless.BindingSession
  priv mut credentials : Credentials
  priv routes : Map[String, OpRoute]
  priv jobs : Map[Int32, DriverJob]
  priv mut live : Array[Int32]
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
    live: [],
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
/// Replace the session. For the transitions the host drives itself -- opening
/// and closing forms, switching identity -- so the driver is never a second,
/// divergent copy of the session's API.
pub fn BindingDriver::set_session(
  self : BindingDriver,
  session : @headless.BindingSession,
) -> Unit {
  self.session = session
}

///|
/// Swap the credentials every subsequent request carries. In-flight requests
/// keep the headers they were built with; the session's own identity switch is
/// what cancels them.
pub fn BindingDriver::set_credentials(
  self : BindingDriver,
  credentials : Credentials,
) -> Unit {
  self.credentials = credentials
}

///|
/// Live tickets, in increasing order.
pub fn BindingDriver::in_flight(self : BindingDriver) -> Array[Int32] {
  let out : Array[Int32] = []
  for ticket in self.live {
    out.push(ticket)
  }
  out
}

///|
/// Cancel one request. It is dropped from the live snapshot, so the transport
/// stops it, and a completion that had already been produced for it is
/// discarded rather than settled.
pub fn BindingDriver::cancel(self : BindingDriver, ticket : Int32) -> Bool {
  guard self.jobs.get(ticket) is Some(_) else { return false }
  self.drop_ticket(ticket)
  true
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
/// Freeze and send one write. Returns the session's own outcome unchanged: a
/// blocked submit mints no key and starts no request.
pub fn BindingDriver::submit(
  self : BindingDriver,
  form_instance_id : UInt64,
  now_ms~ : UInt64 = 0UL,
) -> (@headless.SubmitOutcome, Array[DriverEvent]) {
  let (session, outcome, effects) = self.session.submit(form_instance_id)
  self.session = session
  (outcome, self.dispatch(effects, now_ms))
}

///|
/// Resolve a frozen or key-bound intent. `ReplaySameKey` re-sends the identical
/// frozen payload under the identical key; the driver never mints a new one.
pub fn BindingDriver::resolve(
  self : BindingDriver,
  intent_id : UInt64,
  action : @headless.ReconcileAction,
  now_ms~ : UInt64 = 0UL,
) -> Array[DriverEvent] {
  let (session, effects) = self.session.resolve(intent_id, action)
  self.session = session
  self.dispatch(effects, now_ms)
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
  let (session, query) = self.session.begin_query(op_name~, canonical_query~)
  self.session = session
  // A read projects from its canonical query fields; a host with a typed read
  // passes them through the route like any other operation.
  match route.project(Json::object({})) {
    Err(fault) =>
      // The read never left: nothing to reconcile, and the ticket stays unused
      // so a later generation still supersedes it.
      (None, [ReadFailed(op_name~, reason=fault.code)])
    Ok(request) => {
      let ticket = self.start(
        request.with_credentials(self.credentials),
        now_ms,
        Read(query~, op_name~, forms=copy_ids(forms)),
      )
      (Some(ticket), [])
    }
  }
}

///|
/// Start an already-projected read. For a host whose read carries query
/// parameters its route cannot derive from an empty object.
pub fn BindingDriver::begin_refresh_with(
  self : BindingDriver,
  op_name~ : String,
  request~ : OpHttpRequest,
  canonical_query~ : String = "",
  forms~ : Array[UInt64] = [],
  now_ms~ : UInt64 = 0UL,
) -> (Int32, Array[DriverEvent]) {
  let (session, query) = self.session.begin_query(op_name~, canonical_query~)
  self.session = session
  let ticket = self.start(
    request.with_credentials(self.credentials),
    now_ms,
    Read(query~, op_name~, forms=copy_ids(forms)),
  )
  (ticket, [])
}

///|
/// Hand the transport the full live snapshot and settle at most one completion.
///
/// Requests whose replay delay has not elapsed are left out of the snapshot, so
/// they are not started yet -- and, by the transport's contract, a ticket the
/// snapshot omits is cancelled, so a job must stay in `jobs` until it completes.
pub fn BindingDriver::pump(
  self : BindingDriver,
  transport : &HttpTransport,
  now_ms~ : UInt64 = 0UL,
) -> Array[DriverEvent] {
  let snapshot : Array[(Int32, OpHttpRequest)] = []
  for ticket in self.live {
    guard self.jobs.get(ticket) is Some(job) else { continue }
    if job.due_ms <= now_ms {
      snapshot.push((ticket, job.request))
    }
  }
  guard transport.poll(snapshot) is Some((ticket, result)) else { return [] }
  // A completion for a ticket this driver has already dropped belongs to a
  // cancelled request: it settles nothing and clears nothing.
  guard self.jobs.get(ticket) is Some(job) else { return [] }
  self.drop_ticket(ticket)
  let outcome = match result {
    Ok(reply) => Completed(status=reply.status, body=reply.body)
    Err(reason) => Lost(reason~)
  }
  match job.kind {
    Write(intent_id~, op_name~) =>
      self.settle_write(intent_id, op_name, outcome, now_ms)
    Read(query~, op_name~, forms~) =>
      self.land_read(query, op_name, forms, outcome)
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
  let (session, decision, effects) = self.session.settle(
    intent_id,
    route.settle_signal(outcome),
  )
  self.session = session
  let events = self.dispatch(effects, now_ms)
  events.push(Settled(intent_id~, decision~))
  events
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
) -> Array[DriverEvent] {
  guard self.routes.get(op_name) is Some(route) else {
    return [ReadFailed(op_name~, reason="no route registered")]
  }
  match outcome {
    Lost(reason~) => [ReadFailed(op_name~, reason~)]
    Completed(status~, body~) => {
      let parsed = parse_body(body)
      if status != route.success_status {
        let fault = @wb_http.parse_fault_json(status, parsed, effect=ReadOnly)
        let events : Array[DriverEvent] = []
        if fault.category is (Unauthorized | Forbidden) {
          // Revocation clears the cache and cancels everything on the wire, for
          // a read exactly as for a write.
          let (session, _, effects) = self.session.revoke_access()
          self.session = session
          for event in raised(effects) {
            events.push(event)
          }
        }
        events.push(ReadFailed(op_name~, reason=fault.code))
        return events
      }
      let payload = parsed.unwrap_or(Json::null())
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
      let values = route.fields_of(payload)
      for form in forms {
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
fn BindingDriver::dispatch(
  self : BindingDriver,
  effects : Array[@headless.Effect],
  now_ms : UInt64,
) -> Array[DriverEvent] {
  let out : Array[DriverEvent] = []
  for effect in effects {
    match effect {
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
        for ticket in self.in_flight() {
          self.drop_ticket(ticket)
        }
        out.push(Raised(effect~))
      }
      // `RefetchResources` names keys, not forms. Only the host knows which open
      // drafts observe a key, so it is forwarded rather than guessed at.
      ClearResources | RefetchResources(_) | FocusField(_) | Notice(_) =>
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
    return [Unroutable(intent_id~, op_name=intent.op_name)]
  }
  match route.project(intent.canonical_json()) {
    Err(fault) => {
      // The request was never built, so the write certainly did not happen. The
      // session settles it as the refusal it is and releases the key, rather
      // than leaving the form locked behind an intent that never went anywhere.
      let (session, decision, effects) = self.session.settle(
        intent_id,
        Faulted(fault~, server_snapshot=None),
      )
      self.session = session
      let events = self.dispatch(effects, now_ms)
      events.push(Settled(intent_id~, decision~))
      events
    }
    Ok(request) => {
      let mut request = request.with_credentials(self.credentials)
      // A read carries no key; a write carries the one its intent is frozen
      // under, for as long as that intent exists -- a replay re-sends the same.
      if !intent.is_read() && intent.replay_key() is Some(key) {
        request = request.with_idempotency_key(key.as_str())
      }
      ignore(
        self.start(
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
fn BindingDriver::start(
  self : BindingDriver,
  request : OpHttpRequest,
  due_ms : UInt64,
  kind : JobKind,
) -> Int32 {
  let ticket = self.next_ticket
  self.next_ticket = ticket + 1
  self.jobs[ticket] = { request, due_ms, kind, }
  self.live.push(ticket)
  ticket
}

///|
fn BindingDriver::drop_ticket(self : BindingDriver, ticket : Int32) -> Unit {
  self.jobs.remove(ticket)
  let live : Array[Int32] = []
  for id in self.live {
    if id != ticket {
      live.push(id)
    }
  }
  self.live = live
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
