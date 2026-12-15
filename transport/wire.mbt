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
/// case and of surrounding whitespace. Replacing rather than appending is
/// deliberate: the wire layer refuses duplicate header names, so a host extra
/// header called `Idempotency-Key` would otherwise make every write unsendable.
///
/// Trimming before comparing is what stops `"Idempotency-Key "` from sitting
/// beside the real one instead of replacing it.
pub fn OpHttpRequest::with_header(
  self : OpHttpRequest,
  name~ : String,
  value~ : String,
) -> OpHttpRequest {
  let key = header_key(name)
  let headers : Array[(String, String)] = []
  for entry in self.headers {
    if header_key(entry.0) != key {
      headers.push(entry)
    }
  }
  headers.push((name, value))
  { ..self, headers, }
}

///|
/// The identity of a header name: case-insensitive and whitespace-insensitive,
/// so no two spellings of one name can both survive.
fn header_key(name : String) -> String {
  name.trim().to_lower().to_owned()
}

///|
/// Why one header may not be put on the wire, or `None` when it may.
///
/// A name must be a single HTTP token: no colon (it would move part of the name
/// into the value), no whitespace, no control character. A value must be one
/// line of printable text. Both rules exist because the block below is joined
/// with newlines, and because a name that only differs by case or padding must
/// not be able to sit beside the name it duplicates.
fn header_fault(name : String, value : String) -> String? {
  let trimmed = name.trim()
  if trimmed == "" {
    return Some("A header needs a name.")
  }
  for c in trimmed {
    if c <= ' ' || c == ':' || c == '\u007f' {
      return Some("Header names carry no colon, space or control character.")
    }
  }
  for c in value {
    if c == '\r' || c == '\n' {
      return Some("Header values carry no line break.")
    }
  }
  None
}

///|
/// Join a base URL and a projected path without doubling the separator.
fn join_url(base_url : String, path : String) -> String {
  if base_url.has_suffix("/") && path.has_prefix("/") {
    base_url[:base_url.length() - 1].to_owned() + path
  } else {
    base_url + path
  }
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
  let key = header_key(name)
  for entry in self.headers {
    if header_key(entry.0) == key {
      return Some(entry.1)
    }
  }
  None
}

///|
/// Drop one header, whatever its spelling. A read carries no replay key, and a
/// host-supplied request must not smuggle one in.
pub fn OpHttpRequest::without_header(
  self : OpHttpRequest,
  name : String,
) -> OpHttpRequest {
  let key = header_key(name)
  let headers : Array[(String, String)] = []
  for entry in self.headers {
    if header_key(entry.0) != key {
      headers.push(entry)
    }
  }
  { ..self, headers, }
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
  let key = header_key(name)
  let headers : Array[(String, String)] = []
  for entry in self.headers {
    if header_key(entry.0) != key {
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
  // The header block is one newline-separated string, so a newline inside a
  // name or a value becomes a *new header line*. `Request::prepare` validates
  // each line it is handed and would accept the smuggled one as a legitimate
  // header of its own, so the only place this can be caught is here, before
  // the block is joined.
  let lines : Array[String] = []
  let seen : Array[String] = []
  for entry in self.headers {
    match header_fault(entry.0, entry.1) {
      Some(reason) => return Err(Rejected(reason~))
      None => ()
    }
    let key = header_key(entry.0)
    guard !seen.contains(key) else {
      return Err(Rejected(reason="Duplicate header name."))
    }
    seen.push(key)
    lines.push("\{entry.0.trim()}: \{entry.1}")
  }
  // `Request::prepare` owns the rest of header and body validation for every
  // NativeBit transport; duplicating its rules here would be a second,
  // divergent one.
  match
    @nb_http.Request::prepare(
      verb,
      join_url(base_url, self.path),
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
