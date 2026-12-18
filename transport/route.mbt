// One operation's wire route: how a frozen intent becomes a request, and how a
// reply becomes a `ResponseSignal`.
//
// The projection is WebBit's own kernel -- `build_op_http_request` for a typed
// `OpSpec`, `project_http_request` for the dynamic end -- so what this client
// sends and what the server's `merge_http_input` expects stay strictly the same
// source. Nothing here re-derives a path or a query string.

///|
/// Everything the driver needs to put one operation on the wire and read it
/// back. Non-generic, like `OpContract`, so one driver carries routes for
/// operations with unrelated input types.
pub struct OpRoute {
  op_name : String
  effect : @spec.Effect
  success_status : Int32
  priv project : (@json.Json) -> Result[OpHttpRequest, @spec.Fault]
  priv decode_output : (@json.Json) -> Result[
    @json.Json,
    Array[@schema.FieldError],
  ]
  priv revision_of : (@json.Json) -> String?
  priv snapshot_of : (@json.Json) -> @headless.ServerSnapshot?
  priv fields_of : (@json.Json) -> Map[String, @headless.FieldDraft]
  /// The read contract every projected reply passes through first.
  priv observer : @headless.OpContract?
  priv invalidates : Array[@headless.ResourceKey]
}

///|
/// Build a route from a typed `OpSpec`. `None` when the operation has no HTTP
/// binding: there is nothing to project onto.
///
/// The canonical JSON a submit froze is decoded back through the same schema
/// before projection, so the request is built from a typed input -- the query
/// omission proof included -- rather than from a loose field map.
///
/// Replies reach `fields_of` only through this spec's own contract; see
/// `OpRoute::observed_fields`. `snapshot_of` is not filtered that way: it maps
/// a fault body, which no read contract decodes, so the host must not put a
/// field the read-back contract declares secret or `writeOnly` into it. Only
/// the form's own `writeOnly` input pointers are dropped from that snapshot.
pub fn[I, O, E] OpRoute::of_spec(
  spec : @spec.OpSpec[I, O, E],
  base_path~ : String = "",
  revision_of? : (@json.Json) -> String?,
  snapshot_of? : (@json.Json) -> @headless.ServerSnapshot?,
  fields_of? : (@json.Json) -> Map[String, @headless.FieldDraft],
  invalidates~ : Array[@headless.ResourceKey] = [],
) -> OpRoute? {
  guard spec.http is Some(bind) else { return None }
  Some({
    op_name: spec.name,
    effect: spec.effect,
    success_status: bind.success_status,
    project: canonical => {
      match spec.input.decode(canonical) {
        // The canonical payload came out of this same schema at submit time, so a
        // decode failure here is a contract break, not user input: report it as a
        // validation fault and let the session release the key.
        Err(errors) => Err(@spec.Fault::validation(errors))
        Ok(input) =>
          match @wb_http.build_op_http_request(spec, input, base_path~) {
            Err(fault) => Err(fault)
            Ok((verb, path, body)) =>
              Ok(OpHttpRequest::new(verb~, path~, body?))
          }
      }
    },
    decode_output: raw => {
      match spec.output.decode(raw) {
        Ok(value) => Ok(spec.output.encode(value))
        Err(errors) => Err(errors)
      }
    },
    revision_of: revision_of.unwrap_or(_ => None),
    snapshot_of: snapshot_of.unwrap_or(_ => None),
    fields_of: fields_of.unwrap_or(value => project_draft_fields(value)),
    observer: Some(@headless.OpContract::of_spec(spec, contract_rev="")),
    invalidates: copy_keys(invalidates),
  })
}

///|
/// Build a route for a host that holds an `HttpBind` and a field map but no
/// typed `OpSpec` -- the dynamic end of the same projection kernel.
///
/// The default omission policy rejects explicit `null` and `[]`: without a
/// schema there is no proof that omitting them is what the server expects.
///
/// Without a contract its replies are projected as they arrive; attach one with
/// `OpRoute::observed_through`. `snapshot_of` carries the same host duty as in
/// `OpRoute::of_spec`.
pub fn OpRoute::of_bind(
  op_name~ : String,
  effect~ : @spec.Effect,
  bind~ : @spec.HttpBind,
  base_path~ : String = "",
  query_policy~ : @wb_http.QueryOmissionPolicy = StrictRejectNullAndEmptyArray,
  revision_of? : (@json.Json) -> String?,
  snapshot_of? : (@json.Json) -> @headless.ServerSnapshot?,
  fields_of? : (@json.Json) -> Map[String, @headless.FieldDraft],
  invalidates~ : Array[@headless.ResourceKey] = [],
) -> OpRoute {
  {
    op_name,
    effect,
    success_status: bind.success_status,
    project: canonical => {
      guard canonical is Object(fields) else {
        return Err(
          @spec.Fault::validation([
            {
              pointer: "",
              code: "input.not_an_object",
              message: "a projected request needs a JSON object input",
            },
          ]),
        )
      }
      let values : Map[String, @json.Json] = Map([])
      for key, value in fields {
        values[key] = value
      }
      match
        @wb_http.project_http_request(bind, values, query_policy, base_path~) {
        Err(fault) => Err(fault)
        Ok((verb, path, body)) => Ok(OpHttpRequest::new(verb~, path~, body?))
      }
    },
    // No output contract to check against: the payload is passed through, and a
    // host that needs it decoded does so against its own reader.
    decode_output: raw => Ok(raw),
    revision_of: revision_of.unwrap_or(_ => None),
    snapshot_of: snapshot_of.unwrap_or(_ => None),
    fields_of: fields_of.unwrap_or(value => project_draft_fields(value)),
    observer: None,
    invalidates: copy_keys(invalidates),
  }
}

///|
/// This route with its replies projected under `contract`, replacing any
/// contract it already had.
pub fn OpRoute::observed_through(
  self : OpRoute,
  contract : @headless.OpContract,
) -> OpRoute {
  { ..self, observer: Some(contract), }
}

///|
/// Project `canonical` onto a request.
pub fn OpRoute::project(
  self : OpRoute,
  canonical : @json.Json,
) -> Result[OpHttpRequest, @spec.Fault] {
  (self.project)(canonical)
}

///|
/// The resource keys a successful write invalidates.
pub fn OpRoute::invalidates(self : OpRoute) -> Array[@headless.ResourceKey] {
  copy_keys(self.invalidates)
}

///|
/// The revision this payload reports, if the host taught the route to find one.
pub fn OpRoute::revision_of(self : OpRoute, value : @json.Json) -> String? {
  (self.revision_of)(value)
}

///|
/// Check a payload against this operation's output contract. A read uses it to
/// refuse a reply that does not belong in the cache; `of_bind` has no output
/// contract and accepts whatever arrives.
pub fn OpRoute::decode_output(
  self : OpRoute,
  value : @json.Json,
) -> Result[@json.Json, Array[@schema.FieldError]] {
  (self.decode_output)(value)
}

///|
/// This reply as draft fields. With a contract, only its public canonical form
/// is projected and private fields come back `Absent`
/// (`OpContract::observed_fields`); `None` means the reply cannot be observed
/// and must not reach a draft.
pub fn OpRoute::observed_fields(
  self : OpRoute,
  value : @json.Json,
) -> Map[String, @headless.FieldDraft]? {
  match self.observer {
    Some(contract) => contract.observed_fields(value, self.fields_of)
    None => Some((self.fields_of)(value))
  }
}

///|
/// This reply as draft fields, empty when it cannot be observed. See
/// `OpRoute::observed_fields`.
pub fn OpRoute::fields_of(
  self : OpRoute,
  value : @json.Json,
) -> Map[String, @headless.FieldDraft] {
  self.observed_fields(value).unwrap_or(Map([]))
}

///|
/// What the transport observed for one request.
pub(all) enum TransportOutcome {
  /// A reply arrived, whatever its status.
  Completed(status~ : Int32, body~ : String)
  /// The request was never put on the wire.
  NotSent(reason~ : String)
  /// The request went out and no reply came back.
  Lost(reason~ : String)
}

///|
pub fn TransportOutcome::of_error(error : TransportError) -> TransportOutcome {
  match error {
    TransportError::NotSent(reason~) => NotSent(reason~)
    TransportError::Lost(reason~) => Lost(reason~)
  }
}

///|
/// Classify one reply into the signal `BindingSession::settle` consumes.
///
/// `parse_fault_json` is always given this operation's `effect`: without it a
/// `408` or a `5xx` with an unreadable body on a *write* would be classified as
/// a known refusal, and the session would release a key whose write may well
/// have landed.
pub fn OpRoute::settle_signal(
  self : OpRoute,
  outcome : TransportOutcome,
) -> @headless.ResponseSignal {
  match outcome {
    Lost(_) => ResponseLost
    // A request that was never built or never started did not reach the server,
    // so its outcome is known: settling it as a refusal releases the key and
    // the form works again once the cause is fixed. Treating it as a lost reply
    // would freeze a key over a request that never existed.
    NotSent(reason~) =>
      Faulted(
        fault=@spec.Fault::transient(
          code="transport.not_sent",
          message="the request was not put on the wire: \{reason}",
          retryable=true,
        ),
        server_snapshot=None,
      )
    Completed(status~, body~) => {
      let parsed = parse_body(body)
      if status == self.success_status {
        // A success this client cannot read is not a success. Reporting it as
        // `OutputDecodeFailed` freezes the intent in
        // `PendingReconcile(OutputUndecodable)`, which is the truth: the write
        // may well have landed, and only a reconcile can say. Forging
        // `Json::null()` here would instead hand the host a committed receipt
        // for a reply nobody could parse.
        guard parsed is Malformed(reason~) else {
          let payload = parsed.payload().unwrap_or(Json::null())
          return match (self.decode_output)(payload) {
            Ok(output) =>
              Succeeded(
                output~,
                revision=(self.revision_of)(output),
                invalidates=copy_keys(self.invalidates),
              )
            Err(errors) => OutputDecodeFailed(errors~)
          }
        }
        OutputDecodeFailed(errors=[
          {
            pointer: "",
            code: "output.unparseable",
            message: "the reply body is not JSON: \{reason}",
          },
        ])
      } else {
        let payload = parsed.payload()
        let fault = @wb_http.parse_fault_json(
          status,
          payload,
          effect=self.effect,
        )
        let snapshot = match payload {
          Some(value) => (self.snapshot_of)(value)
          None => None
        }
        Faulted(fault~, server_snapshot=snapshot)
      }
    }
  }
}

///|
/// What a reply carried. `Empty` and `Malformed` are kept apart on purpose: a
/// 204 with no body is a complete answer, while a 200 whose body does not parse
/// is a reply this client cannot read -- and collapsing the two is how a
/// corrupt success comes to be reported as an empty success.
pub(all) enum ReplyBody {
  Empty
  Parsed(@json.Json)
  Malformed(reason~ : String)
}

///|
/// The payload, for the paths that treat an absent body as JSON `null`.
pub fn ReplyBody::payload(self : ReplyBody) -> @json.Json? {
  match self {
    Parsed(json) => Some(json)
    Empty | Malformed(_) => None
  }
}

///|
/// Parse a reply body under the same size, duplicate-key and numeric rules the
/// sender applies, so a payload this client would refuse to send is also one it
/// refuses to read.
pub fn parse_body(body : String) -> ReplyBody {
  guard body.trim() != "" else { return Empty }
  match @nb_http.parse_json_body(body) {
    Ok(json) => Parsed(json)
    Err(issue) => Malformed(reason=issue.message)
  }
}

///|
/// Project a response payload onto draft fields, one pointer per top-level key.
///
/// Arrays need `row_id_of`: a row's identity is the host's to supply, and an
/// index is not one. Without it, or when any row's id is missing or empty, the
/// whole array field is omitted rather than keyed by position -- reordering a
/// positionally-keyed array is exactly what drops focus and breaks a composition.
pub fn project_draft_fields(
  value : @json.Json,
  row_id_of? : (String, @json.Json) -> String?,
) -> Map[String, @headless.FieldDraft] {
  let out : Map[String, @headless.FieldDraft] = Map([])
  guard value is Object(fields) else { return out }
  for key, child in fields {
    let pointer = "/" + @schema.escape_pointer_token(key)
    match child {
      Null => out[pointer] = ExplicitNull
      True => out[pointer] = Bool(true)
      False => out[pointer] = Bool(false)
      String(text) => out[pointer] = RawText(text)
      Number(n, ..) => out[pointer] = RawText(number_text(n))
      Array(items) =>
        match row_id_of {
          None => ()
          Some(identify) =>
            match project_rows(key, items, identify) {
              Some(rows) => out[pointer] = rows
              None => ()
            }
        }
      Object(_) => ()
    }
  }
  out
}

///|
fn project_rows(
  key : String,
  items : Array[@json.Json],
  identify : (String, @json.Json) -> String?,
) -> @headless.FieldDraft? {
  let rows : Array[@headless.DraftRow] = []
  let seen : Array[String] = []
  for item in items {
    guard identify(key, item) is Some(row_id) else { return None }
    // Two rows under one id address one control. The whole field is omitted,
    // exactly as for a missing id: a duplicate id would otherwise walk past the
    // de-duplication `absorb_remote` relies on.
    guard !seen.contains(row_id) else { return None }
    seen.push(row_id)
    let values : Map[String, @headless.FieldDraft] = Map([])
    if item is Object(cells) {
      for name, cell in cells {
        match cell {
          Null => values[name] = ExplicitNull
          True => values[name] = Bool(true)
          False => values[name] = Bool(false)
          String(text) => values[name] = RawText(text)
          Number(n, ..) => values[name] = RawText(number_text(n))
          _ => ()
        }
      }
    }
    guard @headless.DraftRow::new(row_id~, fields=values) is Some(row) else {
      return None
    }
    rows.push(row)
  }
  Some(Rows(rows))
}

///|
/// Render a JSON number the way a control should show it: an integral value
/// keeps its integer spelling, so an `Int` field does not come back as `7.0`.
fn number_text(n : Double) -> String {
  if n == n.trunc() && n.abs() < 9.0e15 {
    n.to_int64().to_string()
  } else {
    n.to_string()
  }
}

///|
fn copy_keys(
  src : Array[@headless.ResourceKey],
) -> Array[@headless.ResourceKey] {
  let out : Array[@headless.ResourceKey] = []
  for key in src {
    out.push(key)
  }
  out
}
