// The Web (Wasm-GC) adapter: NativeBit's `connectHttpGroup` host ABI behind
// this repository's `HttpTransport`.
//
// Like `transport/macos`, this adapter is deliberately a handoff and nothing
// more: verb mapping, header validation and body limits live once in the
// portable `transport` package (`OpHttpRequest::to_native`). Unlike the macOS
// adapter, this package uses zero FFI and zero platform-only imports, so it
// compiles and tests on `native`, `js` and `wasm-gc`.
//
// Wire the seven host getters/callbacks below from a Wasm-GC entry module to
// NativeBit's `platform/web/http_client.mjs` (`connectHttpGroup(context, cap)`):
//   - `request_count() -> Int32`
//   - `request_ticket(index : Int32) -> Int32`
//   - `request_method(index : Int32) -> String`
//   - `request_url(index : Int32) -> String`
//   - `request_headers(index : Int32) -> String`
//   - `request_body(index : Int32) -> String`
//   - `receive(ticket : Int32, status : Int32, ms : Int32, body : String) -> Int32`

///|
/// A bounded set of independently cancellable browser `fetch` requests,
/// matching NativeBit's `connectHttpGroup` snapshot ABI.
pub struct WebPool {
  priv base_url : String
  priv capacity : Int32
  priv mut disposed : Bool
  /// Validated requests currently live in the browser snapshot.
  priv prepared : Map[Int32, @nb_http.Request]
  /// Ascending-ticket snapshot exposed through `request_count` / `request_*`.
  /// Waiting requests beyond `capacity` stay in the snapshot so
  /// `connectHttpGroup` admits them automatically as earlier slots complete.
  priv snapshot : Array[(Int32, @nb_http.Request)]
  /// Completions delivered by `receive(...)`, drained one per `poll`.
  priv completed : Array[
    (Int32, Result[@transport.HttpReply, @transport.TransportError]),
  ]
  /// Tickets whose request failed wire validation before leaving Wasm.
  priv unsendable : Array[(Int32, String)]
}

///|
/// Open a browser transport pool. `base_url` must be a full `http://` or
/// `https://` origin (for example `location.origin` passed from JS) because
/// `@nb_http.Request::prepare` requires an absolute HTTP(S) URL.
pub fn WebPool::new(
  capacity~ : Int32 = 4,
  base_url~ : String = "",
) -> WebPool {
  let capacity = if capacity < 1 { 1 } else { capacity }
  {
    base_url,
    capacity,
    disposed: false,
    prepared: Map([]),
    snapshot: [],
    completed: [],
    unsendable: [],
  }
}

///|
/// Configured concurrency limit to pass to `connectHttpGroup(context, cap)`.
pub fn WebPool::capacity(self : WebPool) -> Int32 {
  self.capacity
}

///|
/// True while any request is live in the browser snapshot or waiting to drain.
pub fn WebPool::active(self : WebPool) -> Bool {
  self.snapshot.length() > 0 ||
  self.completed.length() > 0 ||
  self.unsendable.length() > 0
}

///|
/// True when at least one reply or local validation failure is ready to be
/// drained by `BindingDriver::pump`.
pub fn WebPool::has_completed(self : WebPool) -> Bool {
  self.completed.length() > 0 || self.unsendable.length() > 0
}

///|
/// Clear every live request and reject any late `receive` calls. Call from
/// `nb_wb_dispose` alongside `http.dispose()` on the JS side.
pub fn WebPool::dispose(self : WebPool) -> Unit {
  self.disposed = true
  self.prepared.clear()
  self.snapshot.clear()
  self.completed.clear()
  self.unsendable.clear()
}

///|
/// Number of outstanding validated requests in the current snapshot.
pub fn WebPool::request_count(self : WebPool) -> Int32 {
  self.snapshot.length()
}

///|
/// Ticket at `index` in the ascending snapshot, or `0` when out of bounds.
pub fn WebPool::request_ticket(self : WebPool, index : Int32) -> Int32 {
  if index >= 0 && index < self.snapshot.length() {
    self.snapshot[index].0
  } else {
    0
  }
}

///|
/// HTTP method (`GET`, `POST`, `PUT`, `PATCH`, `DELETE`) at `index`, or `""`.
pub fn WebPool::request_method(self : WebPool, index : Int32) -> String {
  if index >= 0 && index < self.snapshot.length() {
    self.snapshot[index].1.verb.as_str()
  } else {
    ""
  }
}

///|
/// Absolute HTTP(S) URL at `index`, or `""` when out of bounds.
pub fn WebPool::request_url(self : WebPool, index : Int32) -> String {
  if index >= 0 && index < self.snapshot.length() {
    self.snapshot[index].1.url
  } else {
    ""
  }
}

///|
/// LF-separated validated header lines at `index`, or `""` when out of bounds.
pub fn WebPool::request_headers(self : WebPool, index : Int32) -> String {
  if index >= 0 && index < self.snapshot.length() {
    self.snapshot[index].1.headers
  } else {
    ""
  }
}

///|
/// Request body text at `index`, or `""` when absent or out of bounds.
pub fn WebPool::request_body(self : WebPool, index : Int32) -> String {
  if index >= 0 && index < self.snapshot.length() {
    self.snapshot[index].1.body
  } else {
    ""
  }
}

///|
/// Accept one completion from `connectHttpGroup`'s `receive(id, status, ms, text)`
/// callback. Returns `true` when the ticket matched a live request (so the host
/// should post a wake message and return `1`), and `false` for unknown,
/// cancelled, duplicate, or post-dispose completions.
///
/// Per NativeBit's `WEB_ABI.md`, `status == 0` signals a transport failure
/// after `fetch` started (timeout, 256 KiB limit, redirect/CORS/network error),
/// so it is classified as `Lost` rather than `NotSent`: a write whose outcome
/// is unknown must stay frozen on its original idempotency key.
pub fn WebPool::receive(
  self : WebPool,
  ticket : Int32,
  status : Int32,
  elapsed_ms~ : Int32 = 0,
  body~ : String = "",
) -> Bool {
  ignore(elapsed_ms)
  guard !self.disposed && ticket > 0 else { return false }
  guard self.prepared.contains(ticket) else { return false }
  self.prepared.remove(ticket)
  let remaining : Array[(Int32, @nb_http.Request)] = []
  for entry in self.snapshot {
    if entry.0 != ticket {
      remaining.push(entry)
    }
  }
  self.snapshot.clear()
  for entry in remaining {
    self.snapshot.push(entry)
  }
  let result : Result[@transport.HttpReply, @transport.TransportError] = if status <=
    0 {
    let reason = if body == "" {
      "Network, redirect or browser policy error."
    } else {
      body
    }
    Err(Lost(reason~))
  } else {
    Ok(@transport.HttpReply::new(status~, body~))
  }
  self.completed.push((ticket, result))
  true
}

///|
fn WebPool::has_queued_completion(self : WebPool, ticket : Int32) -> Bool {
  self.completed.iter().any(entry => entry.0 == ticket)
}

///|
fn WebPool::has_unsendable(self : WebPool, ticket : Int32) -> Bool {
  self.unsendable.iter().any(entry => entry.0 == ticket)
}

///|
pub impl @transport.HttpTransport for WebPool with fn poll(self, pending) {
  if self.disposed {
    self.prepared.clear()
    self.snapshot.clear()
    self.completed.clear()
    self.unsendable.clear()
    return None
  }
  // Drop any ticket omitted from `pending`: omitting a ticket cancels it both
  // locally (discarding any un-drained completion) and in the JS snapshot.
  let dropped : Array[Int32] = []
  for ticket, _ in self.prepared {
    if !pending.iter().any(entry => entry.0 == ticket) {
      dropped.push(ticket)
    }
  }
  for ticket in dropped {
    self.prepared.remove(ticket)
  }
  let live_completed : Array[
    (Int32, Result[@transport.HttpReply, @transport.TransportError]),
  ] = []
  for entry in self.completed {
    if pending.iter().any(p => p.0 == entry.0) {
      live_completed.push(entry)
    }
  }
  self.completed.clear()
  for entry in live_completed {
    self.completed.push(entry)
  }
  let live_unsendable : Array[(Int32, String)] = []
  for failure in self.unsendable {
    if pending.iter().any(p => p.0 == failure.0) {
      live_unsendable.push(failure)
    }
  }
  self.unsendable.clear()
  for failure in live_unsendable {
    self.unsendable.push(failure)
  }
  // Validate any newly-admitted tickets through the shared wire rules.
  for entry in pending {
    let (ticket, request) = entry
    if ticket <= 0 ||
      self.prepared.contains(ticket) ||
      self.has_queued_completion(ticket) ||
      self.has_unsendable(ticket) {
      continue
    }
    match request.to_native(base_url=self.base_url) {
      Ok(native) => self.prepared[ticket] = native
      Err(UnsupportedVerb(verb~)) =>
        self.unsendable.push((ticket, "\{verb} has no transport mapping."))
      Err(Rejected(reason~)) => self.unsendable.push((ticket, reason))
    }
  }
  // Rebuild the ascending snapshot for `connectHttpGroup`. Waiting tickets
  // beyond `capacity` intentionally remain in the snapshot.
  self.snapshot.clear()
  for entry in pending {
    guard self.prepared.get(entry.0) is Some(native) else { continue }
    self.snapshot.push((entry.0, native))
  }
  if self.completed is [first, ..] {
    let rest : Array[
      (Int32, Result[@transport.HttpReply, @transport.TransportError]),
    ] = []
    for i, item in self.completed {
      if i > 0 {
        rest.push(item)
      }
    }
    self.completed.clear()
    for item in rest {
      self.completed.push(item)
    }
    return Some(first)
  }
  if self.unsendable is [failure, ..] {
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
  None
}
