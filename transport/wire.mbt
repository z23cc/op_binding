// The neutral request shape, and the one contract every transport implements.
//
// `HttpTransport` is `ClientGroup`'s contract, stated once: the caller supplies
// the full live snapshot in increasing ticket order, omitting a ticket cancels
// it, and at most one completion comes back per poll. The native adapter is
// then a pure handoff, and the fake is exactly as expressive as the real thing.

///|
/// One projected HTTP request.
pub struct OpHttpRequest {
  verb : @spec.HttpMethod
  path : String
  body : @json.Json?
  headers : Array[(String, String)]
}

///|
pub fn OpHttpRequest::new(
  verb~ : @spec.HttpMethod,
  path~ : String,
  body? : @json.Json,
  headers~ : Array[(String, String)] = [],
) -> OpHttpRequest {
  { verb, path, body, headers: copy_pairs(headers), }
}

///|
/// Set one header, replacing any existing one with the same name regardless of
/// case. Replacing rather than appending is deliberate: the wire layer refuses
/// duplicate header names, so a host extra header called `Idempotency-Key`
/// would otherwise make every write unsendable.
pub fn OpHttpRequest::with_header(
  self : OpHttpRequest,
  name~ : String,
  value~ : String,
) -> OpHttpRequest {
  let headers : Array[(String, String)] = []
  for entry in self.headers {
    if entry.0.to_lower() != name.to_lower() {
      headers.push(entry)
    }
  }
  headers.push((name, value))
  { ..self, headers, }
}

///|
pub fn OpHttpRequest::with_credentials(
  self : OpHttpRequest,
  credentials : Credentials,
) -> OpHttpRequest {
  let mut out = self
  for entry in credentials.headers() {
    out = out.with_header(name=entry.0, value=entry.1)
  }
  out
}

///|
/// Stamp the replay key this write is frozen under. A read never carries one.
pub fn OpHttpRequest::with_idempotency_key(
  self : OpHttpRequest,
  key : String,
) -> OpHttpRequest {
  self.with_header(name="Idempotency-Key", value=key)
}

///|
pub fn OpHttpRequest::header(self : OpHttpRequest, name : String) -> String? {
  for entry in self.headers {
    if entry.0.to_lower() == name.to_lower() {
      return Some(entry.1)
    }
  }
  None
}

///|
pub fn OpHttpRequest::headers(self : OpHttpRequest) -> Array[(String, String)] {
  copy_pairs(self.headers)
}

///|
/// The JSON body as the wire text, or `""` for no body.
pub fn OpHttpRequest::body_text(self : OpHttpRequest) -> String {
  match self.body {
    Some(json) => json.stringify()
    None => ""
  }
}

///|
/// Explicit credentials. Nothing is read from an ambient store: a request
/// carries exactly the headers a caller handed it, so a key minted under one
/// identity can never be sent under another.
pub struct Credentials {
  priv headers : Array[(String, String)]
}

///|
pub fn Credentials::none() -> Credentials {
  { headers: [], }
}

///|
pub fn Credentials::bearer(token : String) -> Credentials {
  { headers: [("Authorization", "Bearer " + token)], }
}

///|
pub fn Credentials::with_header(
  self : Credentials,
  name~ : String,
  value~ : String,
) -> Credentials {
  let headers : Array[(String, String)] = []
  for entry in self.headers {
    if entry.0.to_lower() != name.to_lower() {
      headers.push(entry)
    }
  }
  headers.push((name, value))
  { headers, }
}

///|
pub fn Credentials::headers(self : Credentials) -> Array[(String, String)] {
  copy_pairs(self.headers)
}

///|
/// Why a projected request cannot be put on the wire.
#derive(Eq, Debug)
pub(all) enum RequestFault {
  /// `Head` and `Options` have no operation shape behind them. They are refused
  /// rather than quietly downgraded to `Get`.
  UnsupportedVerb(verb~ : String)
  /// The header block or the body was refused by the transport's own rules:
  /// a reserved header name, a duplicate, a non-ASCII value, an oversized body.
  Rejected(reason~ : String)
}

///|
/// The five verbs this binding speaks, mapped onto the transport's own method.
pub fn native_method(verb : @spec.HttpMethod) -> @nb_http.Method? {
  match verb {
    Get => Some(@nb_http.Method::get())
    Post => Some(@nb_http.Method::post())
    Put => Some(@nb_http.Method::put())
    Patch => Some(@nb_http.Method::patch())
    Delete => Some(@nb_http.Method::delete())
    Head | Options => None
  }
}

///|
/// Render to the request both transports send. The verb, the header block and
/// the body are validated here, in target-independent code, so a native adapter
/// adds no rules of its own and a test can prove the wire form without a socket.
pub fn OpHttpRequest::to_native(
  self : OpHttpRequest,
  base_url~ : String = "",
) -> Result[@nb_http.Request, RequestFault] {
  guard native_method(self.verb) is Some(verb) else {
    return Err(UnsupportedVerb(verb=self.verb.as_str()))
  }
  let lines : Array[String] = []
  for entry in self.headers {
    lines.push("\{entry.0}: \{entry.1}")
  }
  // `Request::prepare` owns header and body validation for every NativeBit
  // transport; duplicating its rules here would be a second, divergent one.
  match
    @nb_http.Request::prepare(
      verb,
      base_url + self.path,
      headers=lines.join("\n"),
      body=self.body_text(),
    ) {
    Ok(request) => Ok(request)
    Err(InvalidInput(reason)) => Err(Rejected(reason~))
    Err(InvalidBody(issue)) => Err(Rejected(reason=issue.message))
  }
}

///|
/// One reply, whatever its status. An HTTP error is a reply; only a transport
/// failure is an `Err`.
pub struct HttpReply {
  status : Int32
  body : String
}

///|
pub fn HttpReply::new(status~ : Int32, body~ : String = "") -> HttpReply {
  { status, body, }
}

///|
/// A multiplexed HTTP transport.
///
/// `poll` receives the full live snapshot in increasing ticket order. Tickets
/// are strictly increasing and positive. Omitting a ticket cancels it, and at
/// most one completion is returned per call, so a caller never has to buffer
/// replies it did not ask for.
pub(open) trait HttpTransport {
  fn poll(Self, Array[(Int32, OpHttpRequest)]) -> (
    Int32,
    Result[HttpReply, TransportError],
  )?
}

///|
/// Why no reply came back.
///
/// The split is the whole point. A write that was never put on the wire did not
/// happen, and must settle as a plain refusal so the form unlocks. A write that
/// went out and lost its reply has an unknown outcome and must freeze its key.
/// Collapsing the two either strands every unsendable request behind a
/// reconciliation it does not need, or releases a key whose write may have landed.
#derive(Eq, Debug)
pub(all) enum TransportError {
  /// The request never left: it could not be rendered, or the client refused to
  /// start it at all.
  NotSent(reason~ : String)
  /// The request went out and no usable reply came back: a dropped socket, an
  /// expired deadline, an oversized response.
  Lost(reason~ : String)
}

///|
pub fn TransportError::reason(self : TransportError) -> String {
  match self {
    NotSent(reason~) | Lost(reason~) => reason
  }
}

///|
fn copy_pairs(src : Array[(String, String)]) -> Array[(String, String)] {
  let out : Array[(String, String)] = []
  for entry in src {
    out.push(entry)
  }
  out
}
