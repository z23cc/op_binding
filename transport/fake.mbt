// A deterministic transport for tests and local runs.
//
// It implements the same contract as `ClientGroup`: the full live snapshot in
// increasing ticket order, omission cancels, one completion per poll. Delivery
// order is the caller's to choose, so a late or out-of-order reply is a
// first-class scripted case rather than a timing accident.

///|
/// One scripted reply.
pub(all) enum FakeReply {
  /// A reply with this status and body, whatever the status means.
  Replied(status~ : Int32, body~ : String)
  /// The request went out and no reply came back: a dropped socket, a killed
  /// process, an expired deadline. A write's outcome is unknown from here.
  Dropped(reason~ : String)
  /// The request never left the client. The write certainly did not happen.
  Unsendable(reason~ : String)
}

///|
/// `200` with a JSON body.
pub fn FakeReply::ok(body : @json.Json, status~ : Int32 = 200) -> FakeReply {
  Replied(status~, body=body.stringify())
}

///|
/// A WebBit fault body, serialized exactly as the server would send it, so the
/// client reads it back through `Fault::from_json` and not through a shortcut.
pub fn FakeReply::fault(fault : @spec.Fault, status? : Int32) -> FakeReply {
  Replied(
    status=status.unwrap_or(fault.http_status()),
    body=fault.to_json().stringify(),
  )
}

///|
/// `idempotency.in_flight`: the same write is still being processed. Retryable
/// under the same key, bounded by `SessionConfig::max_in_flight_retries`.
pub fn FakeReply::in_flight(retry_after_ms? : Int32) -> FakeReply {
  FakeReply::fault(
    @spec.Fault::conflict(
      code="idempotency.in_flight",
      message="the same key is still being processed",
      retryable=true,
      retry_after_ms?,
    ),
  )
}

///|
/// `idempotency.settle_failed`: the write landed but the receipt did not. The
/// outcome is unknown, so the key freezes and nothing may auto-retry it.
pub fn FakeReply::settle_failed(
  suggested_ops~ : Array[String] = [],
) -> FakeReply {
  FakeReply::fault(
    @spec.Fault::outcome_unknown(
      code="idempotency.settle_failed",
      message="the write was applied but its receipt could not be stored",
      category=Internal,
      suggested_ops~,
    ),
  )
}

///|
/// A generic unknown outcome.
pub fn FakeReply::outcome_unknown(
  suggested_ops~ : Array[String] = [],
) -> FakeReply {
  FakeReply::fault(
    @spec.Fault::outcome_unknown(
      message="the outcome of this write is not knowable from here",
      suggested_ops~,
    ),
  )
}

///|
/// `idempotency.digest_mismatch`: the key is bound to other arguments.
pub fn FakeReply::digest_mismatch() -> FakeReply {
  FakeReply::fault(
    @spec.Fault::conflict(
      code="idempotency.digest_mismatch",
      message="this key is already bound to a different request",
    ),
  )
}

///|
/// An optimistic-lock conflict carrying the server's current revision.
pub fn FakeReply::revision_conflict(
  revision~ : String,
  code~ : String = "revision_conflict",
  pointer? : String,
) -> FakeReply {
  let fault = @spec.Fault::conflict(
    code~,
    message="the record changed since this form opened (now at \{revision})",
    pointer?,
  )
  Replied(status=fault.http_status(), body=fault.to_json().stringify())
}

///|
/// Field-level validation errors against RFC 6901 pointers.
pub fn FakeReply::field_errors(
  errors : Array[@schema.FieldError],
  code~ : String = "input.validation_failed",
) -> FakeReply {
  FakeReply::fault(@spec.Fault::validation(errors, code~))
}

///|
/// A deadline that expired with nothing to show for it.
pub fn FakeReply::timeout() -> FakeReply {
  Dropped(reason="Request timed out.")
}

///|
/// A scripted, inspectable transport.
pub struct FakeTransport {
  priv replies : Map[Int32, FakeReply]
  priv mut fallback : FakeReply
  priv started : Array[Int32]
  priv cancelled : Array[Int32]
  priv requests : Map[Int32, OpHttpRequest]
  priv ready : Array[Int32]
  priv mut held : Bool
  priv released : Array[Int32]
  priv base_url : String
  priv mut validate_wire : Bool
}

///|
pub fn FakeTransport::new(
  base_url~ : String = "http://localhost",
) -> FakeTransport {
  {
    replies: Map([]),
    fallback: Replied(status=200, body="{}"),
    started: [],
    cancelled: [],
    requests: Map([]),
    ready: [],
    held: false,
    released: [],
    base_url,
    validate_wire: true,
  }
}

///|
/// Stop rendering each request to its wire form before accepting it.
///
/// On by default, and worth leaving on: rendering is what makes this transport
/// reject the same requests the native one does -- a reserved header, a
/// duplicate name, a non-ASCII value, an oversized body. With it off, a run can
/// pass here and fail on a socket.
pub fn FakeTransport::skip_wire_validation(self : FakeTransport) -> Unit {
  self.validate_wire = false
}

///|
/// Script the reply for one ticket. Tickets are allocated by `BindingDriver`
/// when a job is first handed to the transport; `BindingDriver::ticket_of`
/// maps a scheduled job to the ticket it started under.
pub fn FakeTransport::on(
  self : FakeTransport,
  ticket~ : Int32,
  reply~ : FakeReply,
) -> Unit {
  self.replies[ticket] = reply
}

///|
/// The reply for any ticket with no script of its own.
pub fn FakeTransport::otherwise(
  self : FakeTransport,
  reply : FakeReply,
) -> Unit {
  self.fallback = reply
}

///|
/// Hold every completion until `release` names it. This is how a test lands an
/// older read after a newer one without depending on scheduling.
pub fn FakeTransport::hold(self : FakeTransport, held : Bool) -> Unit {
  self.held = held
}

///|
/// Allow one held ticket's completion through, next.
pub fn FakeTransport::release(self : FakeTransport, ticket : Int32) -> Unit {
  if !self.released.contains(ticket) {
    self.released.push(ticket)
  }
}

///|
/// Every ticket this transport was asked to start, in the order it saw them.
pub fn FakeTransport::started(self : FakeTransport) -> Array[Int32] {
  let out : Array[Int32] = []
  for ticket in self.started {
    out.push(ticket)
  }
  out
}

///|
/// Every ticket that was started and then dropped from the live snapshot.
pub fn FakeTransport::cancelled(self : FakeTransport) -> Array[Int32] {
  let out : Array[Int32] = []
  for ticket in self.cancelled {
    out.push(ticket)
  }
  out
}

///|
/// The request one ticket was started with, headers included.
pub fn FakeTransport::request(
  self : FakeTransport,
  ticket : Int32,
) -> OpHttpRequest? {
  self.requests.get(ticket)
}

///|
/// How many requests are started and not yet completed: the concurrency a run
/// actually reached.
pub fn FakeTransport::active(self : FakeTransport) -> Int32 {
  self.ready.length()
}

///|
pub impl HttpTransport for FakeTransport with fn poll(self, pending) {
  for ticket in self.ready {
    if !pending.iter().any(entry => entry.0 == ticket) {
      if !self.cancelled.contains(ticket) {
        self.cancelled.push(ticket)
      }
    }
  }
  let live : Array[Int32] = []
  for ticket in self.ready {
    if pending.iter().any(entry => entry.0 == ticket) {
      live.push(ticket)
    }
  }
  self.ready.clear()
  for ticket in live {
    self.ready.push(ticket)
  }
  for entry in pending {
    let (ticket, request) = entry
    if !self.started.contains(ticket) {
      self.started.push(ticket)
      self.requests[ticket] = request
      // Rendered through the same path the native adapter uses, so a request
      // the real transport would refuse is refused here too -- and refused as
      // `NotSent`, because it never reached a socket.
      if self.validate_wire {
        match request.to_native(base_url=self.base_url) {
          Err(UnsupportedVerb(verb~)) =>
            return Some(
              (ticket, Err(NotSent(reason="\{verb} has no transport mapping."))),
            )
          Err(Rejected(reason~)) => return Some((ticket, Err(NotSent(reason~))))
          Ok(_) => ()
        }
      }
      self.ready.push(ticket)
    }
  }
  // At most one completion per poll, oldest first -- unless the test is holding
  // replies, in which case only an explicitly released ticket completes.
  let mut chosen : Int32? = None
  for ticket in self.ready {
    if self.held && !self.released.contains(ticket) {
      continue
    }
    chosen = Some(ticket)
    break
  }
  guard chosen is Some(ticket) else { return None }
  let live : Array[Int32] = []
  for id in self.ready {
    if id != ticket {
      live.push(id)
    }
  }
  self.ready.clear()
  for id in live {
    self.ready.push(id)
  }
  let released : Array[Int32] = []
  for id in self.released {
    if id != ticket {
      released.push(id)
    }
  }
  self.released.clear()
  for id in released {
    self.released.push(id)
  }
  let reply = match self.replies.get(ticket) {
    Some(reply) => reply
    None => self.fallback
  }
  match reply {
    Replied(status~, body~) =>
      Some((ticket, Ok(HttpReply::new(status~, body~))))
    Dropped(reason~) => Some((ticket, Err(Lost(reason~))))
    Unsendable(reason~) => Some((ticket, Err(NotSent(reason~))))
  }
}
