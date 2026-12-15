// The macOS adapter: NativeBit's `ClientGroup` behind this repository's
// `HttpTransport`.
//
// It is deliberately a handoff and nothing more. The verb mapping, the header
// block and the body limits are all decided in the portable `transport`
// package, so what this adapter puts on a socket is exactly what a `FakeTransport`
// run already proved -- and the only thing native about a bound form is which
// adapter it was handed.
//
// Concurrency is `ClientGroup`'s: a list refresh and a detail `PATCH` run at
// once, each under its own ticket, and dropping a ticket from the live snapshot
// cancels that one request and leaves its neighbours alone. Executables linking
// this package must link `-lcurl`.

///|
/// A bounded set of independently cancellable requests for one window.
pub struct ClientPool {
  priv group : @mac_http.ClientGroup
  priv base_url : String
  priv capacity : Int32
  /// Requests already rendered to the wire form, kept until their ticket
  /// completes or is cancelled, so a re-poll never re-validates or re-encodes.
  priv prepared : Map[Int32, @nb_http.Request]
  /// Tickets whose request could not be rendered at all. Reported one per poll,
  /// as a transport failure for that ticket alone.
  priv unsendable : Array[(Int32, String)]
}

///|
/// Open a pool admitting at most `capacity` concurrent requests. `base_url` is
/// prefixed to every projected path; the projection itself never invents an
/// origin, so one pool serves exactly one service origin.
pub fn ClientPool::new(
  capacity~ : Int32 = 4,
  base_url~ : String = "",
) -> ClientPool {
  // A pool that admits nothing would hold every request forever while still
  // reporting them as live.
  let capacity = if capacity < 1 { 1 } else { capacity }
  {
    group: @mac_http.ClientGroup::new(capacity),
    base_url,
    capacity,
    prepared: Map([]),
    unsendable: [],
  }
}

///|
/// True while any request is on the wire.
pub fn ClientPool::active(self : ClientPool) -> Bool {
  self.group.active()
}

///|
/// How many requests may run at once.
pub fn ClientPool::capacity(self : ClientPool) -> Int32 {
  self.capacity
}

///|
/// Release every handle. Call it when the window closes.
pub fn ClientPool::dispose(self : ClientPool) -> Unit {
  self.group.dispose()
  self.prepared.clear()
  self.unsendable.clear()
}

///|
pub impl @transport.HttpTransport for ClientPool with fn poll(self, pending) {
  // A ticket the caller dropped is cancelled: forget its rendered form, and
  // `ClientGroup` stops the transfer when the snapshot below omits it.
  let dropped : Array[Int32] = []
  for ticket, _ in self.prepared {
    if !pending.iter().any(entry => entry.0 == ticket) {
      dropped.push(ticket)
    }
  }
  for ticket in dropped {
    self.prepared.remove(ticket)
  }
  // A ticket dropped before its rendering failure was ever reported is dropped
  // here too, or the pool would keep answering for a request nobody is waiting
  // on -- and would re-report it on every later poll.
  let live_failures : Array[(Int32, String)] = []
  for failure in self.unsendable {
    if pending.iter().any(entry => entry.0 == failure.0) {
      live_failures.push(failure)
    }
  }
  self.unsendable.clear()
  for failure in live_failures {
    self.unsendable.push(failure)
  }
  for entry in pending {
    let (ticket, request) = entry
    if self.prepared.get(ticket) is Some(_) {
      continue
    }
    if self.unsendable.iter().any(failure => failure.0 == ticket) {
      continue
    }
    match request.to_native(base_url=self.base_url) {
      Ok(native) => self.prepared[ticket] = native
      Err(UnsupportedVerb(verb~)) =>
        self.unsendable.push((ticket, "\{verb} has no transport mapping."))
      Err(Rejected(reason~)) => self.unsendable.push((ticket, reason))
    }
  }
  // The full live snapshot, in increasing ticket order. Tickets past the
  // pool's capacity wait here rather than in libcurl; because tickets only ever
  // increase, a request already admitted stays inside the admitted prefix.
  let snapshot : Array[(Int32, @nb_http.Request)] = []
  for entry in pending {
    guard self.prepared.get(entry.0) is Some(native) else { continue }
    if snapshot.length() >= self.capacity {
      break
    }
    snapshot.push((entry.0, native))
  }
  // `ClientGroup` is polled on every round, even when a rendering failure is
  // waiting: omission is how a transfer is cancelled, so returning before this
  // would leave a request the caller already dropped running on the socket.
  guard self.group.poll(snapshot) is Some((ticket, result)) else {
    // A request that cannot be rendered fails on its own ticket rather than
    // stalling the window. It is reported only once nothing else completed this
    // round, since a poll may answer for one ticket only; it keeps its place in
    // the queue until then, and each live transfer completes at most once, so
    // the wait is bounded.
    //
    // Reported as `NotSent`: the request was never rendered, so the write did
    // not happen and the session may settle it as a plain refusal instead of
    // freezing its key behind a reconciliation it does not need.
    guard self.unsendable is [failure, ..] else { return None }
    let rest : Array[(Int32, String)] = []
    for i, item in self.unsendable {
      if i > 0 {
        rest.push(item)
      }
    }
    self.unsendable.clear()
    for item in rest {
      self.unsendable.push(item)
    }
    return Some((failure.0, Err(NotSent(reason=failure.1))))
  }
  self.prepared.remove(ticket)
  match result {
    Ok(response) =>
      Some(
        (
          ticket,
          Ok(
            @transport.HttpReply::new(
              status=response.status(),
              body=response.body(),
            ),
          ),
        ),
      )
    // `ClientGroup` reports a request it could never open with this exact
    // string. That one never reached the network, so it is `NotSent`; every
    // other failure -- a timeout, an oversized response, an aborted transfer --
    // may well have reached the server and leaves a write's outcome unknown.
    Err("Could not start request.") =>
      Some((ticket, Err(NotSent(reason="Could not start request."))))
    Err(reason) => Some((ticket, Err(Lost(reason~))))
  }
}
