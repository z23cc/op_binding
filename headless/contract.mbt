// The operation description a form instance locks at init time.
//
// A server catalog refresh must never hot-swap the description a user is
// editing against, so `OpContract` is an immutable snapshot taken once. The
// normalizing decoder (including `Schema::refine`) is captured as a closure, so
// nothing in this package is generic over the operation's input type and the
// state machine stays free of `z23cc/webbit/core`.

///|
/// A frozen, non-generic view of one `@spec.OpSpec`.
pub struct OpContract {
  op_name : String
  contract_rev : String
  effect : @spec.Effect
  replay : @spec.ReplayPolicy
  priv reconcile_ops : Array[String]
  /// Pointer carrying the optimistic-concurrency baseline, e.g.
  /// `"/expected_revision"`. When set and required, a submit with no baseline
  /// is blocked locally instead of reaching the server.
  revision_pointer : String?
  priv conflict_codes : Array[String]
  priv input_schema : @json.Json
  priv conflict_output_schema : @json.Json?
  /// The output's JSON Schema; its `writeOnly` marks decide what a read-back
  /// may show.
  priv output_schema : @json.Json
  priv required_pointers : Set[String]
  priv write_only_pointers : Set[String]
  /// The canonical and the redacted encoding of one decoded output, or `None`
  /// when the payload does not decode.
  priv output_views : (@json.Json) -> (@json.Json, @json.Json)?
  priv normalize_and_redact : (@json.Json) -> Result[
    (@json.Json, @json.Json),
    Array[@schema.FieldError],
  ]
}

///|
/// Freeze `spec` into a contract. `contract_rev` is supplied by the host (the
/// catalog revision or a schema digest) because `OpSpec` does not carry one.
pub fn[I, O, E] OpContract::of_spec(
  spec : @spec.OpSpec[I, O, E],
  contract_rev~ : String,
  revision_pointer? : String,
  conflict_codes~ : Array[String] = ["revision_conflict"],
) -> OpContract {
  let input_schema = spec.input.json_schema()
  let required_pointers : Set[String] = Set([])
  collect_required_pointers(input_schema, "", required_pointers)
  let write_only_pointers : Set[String] = Set([])
  collect_write_only_pointers(input_schema, "", write_only_pointers)
  {
    op_name: spec.name,
    contract_rev,
    effect: spec.effect,
    replay: spec.replay,
    reconcile_ops: copy_array(spec.reconcile_ops),
    revision_pointer,
    conflict_codes: copy_array(conflict_codes),
    input_schema,
    conflict_output_schema: None,
    output_schema: spec.output.json_schema(),
    required_pointers,
    write_only_pointers,
    output_views: raw => {
      match spec.output.decode(raw) {
        Ok(value) =>
          Some((spec.output.encode(value), spec.output.redact(value)))
        Err(_) => None
      }
    },
    normalize_and_redact: raw => {
      match spec.input.decode(raw) {
        Ok(value) => Ok((spec.input.encode(value), spec.input.redact(value)))
        Err(errors) => Err(errors)
      }
    },
  }
}

///|
/// Freezes a contract with the output schema needed for conflict diagnostics.
pub fn[I, O, E] OpContract::of_spec_with_conflict_snapshot(
  spec : @spec.OpSpec[I, O, E],
  contract_rev~ : String,
  revision_pointer? : String,
  conflict_codes~ : Array[String] = ["revision_conflict"],
) -> OpContract {
  let contract = OpContract::of_spec(
    spec,
    contract_rev~,
    revision_pointer?,
    conflict_codes~,
  )
  { ..contract, conflict_output_schema: Some(contract.output_schema), }
}

///|
pub fn OpContract::has_conflict_output_schema(self : OpContract) -> Bool {
  self.conflict_output_schema is Some(_)
}

///|
/// Reads this operation's own recovery hints suggest when a write's outcome
/// stops being knowable.
pub fn OpContract::reconcile_ops(self : OpContract) -> Array[String] {
  copy_array(self.reconcile_ops)
}

///|
/// Fault codes this operation uses to report an optimistic-lock conflict.
pub fn OpContract::conflict_codes(self : OpContract) -> Array[String] {
  copy_array(self.conflict_codes)
}

///|
/// The locked JSON Schema of this operation's input.
pub fn OpContract::input_schema(self : OpContract) -> @json.Json {
  deep_copy_json(self.input_schema)
}

///|
/// Required pointers declared by the locked schema, in RFC 6901 form.
pub fn OpContract::required_pointers(self : OpContract) -> Array[String] {
  sorted_pointers(self.required_pointers)
}

///|
/// Pointers whose values are `writeOnly`; a `writeOnly` object makes every
/// descendant `writeOnly` too.
pub fn OpContract::write_only_pointers(self : OpContract) -> Array[String] {
  sorted_pointers(self.write_only_pointers)
}

///|
/// True when `pointer`, or any ancestor of it, is `writeOnly`.
pub fn OpContract::is_write_only(self : OpContract, pointer : String) -> Bool {
  // A schema records array items under `/-`, while a live draft pointer carries
  // a row index, so `/rows/0/secret` must still match `/rows/-/secret`.
  let schema_shaped = self.normalize_array_tokens(pointer)
  for prefix in self.write_only_pointers {
    if pointer_covers(prefix, pointer) || pointer_covers(prefix, schema_shaped) {
      return true
    }
  }
  false
}

///|
fn OpContract::normalize_array_tokens(
  self : OpContract,
  pointer : String,
) -> String {
  guard pointer.has_prefix("/") else { return pointer }
  let out = StringBuilder()
  let mut parent = ""
  for token in pointer[1:].split("/") {
    let text = token.to_owned()
    let item = is_all_digits(text) &&
      self.schema_at(parent) is Some(Object(fields)) &&
      fields.get("items") is Some(_)
    out.write_string("/")
    out.write_string(if item { "-" } else { text })
    parent += "/" + text
  }
  out.to_string()
}

///|
/// Privacy projections stop at the first writeOnly marker, including wrappers.
fn unwrap_nullable(
  node : @json.Json,
  stop_at_write_only~ : Bool = false,
) -> @json.Json {
  let mut current = node
  while current is Object(fields) && fields.get("anyOf") is Some(_) {
    if stop_at_write_only && fields.get("writeOnly") is Some(True) {
      break
    }
    let child = @schema.unwrap_nullable_schema(current)
    if physical_equal(child, current) {
      break
    }
    current = child
  }
  current
}

///|
/// Resolve the locked schema node addressed by an RFC 6901 `pointer`, so raw
/// text is coerced with the same property schema the server will decode with.
pub fn OpContract::schema_at(
  self : OpContract,
  pointer : String,
  allow_array_items~ : Bool = true,
) -> @json.Json? {
  let mut node = unwrap_nullable(self.input_schema)
  if pointer == "" {
    return Some(deep_copy_json(node))
  }
  guard pointer.has_prefix("/") else { return None }
  for token in pointer[1:].split("/") {
    let key = unescape_pointer_token(token.to_owned())
    guard node is Object(fields) else { return None }
    let next = match fields.get("properties") {
      Some(Object(props)) => props.get(key)
      _ if allow_array_items && (key == "-" || is_all_digits(key)) =>
        fields.get("items")
      _ => None
    }
    guard next is Some(child) else { return None }
    node = unwrap_nullable(child)
  }
  // Copied out: the locked schema is the contract this form is bound to, and a
  // caller editing the node in place would be editing that contract.
  Some(deep_copy_json(node))
}

///|
fn unescape_pointer_token(token : String) -> String {
  token.replace_all(old="~1", new="/").replace_all(old="~0", new="~")
}

///|
fn is_all_digits(token : String) -> Bool {
  if token == "" {
    return false
  }
  for c in token {
    if c < '0' || c > '9' {
      return false
    }
  }
  true
}

///|
/// True when the locked schema requires `pointer`.
pub fn OpContract::is_required(self : OpContract, pointer : String) -> Bool {
  self.required_pointers.contains(pointer)
}

///|
/// True when `code` is one of this operation's optimistic-lock conflict codes.
pub fn OpContract::is_conflict_code(self : OpContract, code : String) -> Bool {
  self.conflict_codes.contains(code)
}

///|
/// Single-pass decode + encode + redact used by `BindingSession::submit` so
/// `Schema::decode` and every `Schema::refine` run once per submission.
fn OpContract::normalize_and_redact(
  self : OpContract,
  raw : @json.Json,
) -> Result[(@json.Json, @json.Json), Array[@schema.FieldError]] {
  (self.normalize_and_redact)(raw)
}

///|
/// Decode `raw` through the locked schema (running every `refine`) and re-encode
/// it, yielding the canonical JSON a submit freezes.
pub fn OpContract::normalize(
  self : OpContract,
  raw : @json.Json,
) -> Result[@json.Json, Array[@schema.FieldError]] {
  match (self.normalize_and_redact)(raw) {
    Ok((canonical, _)) => Ok(canonical)
    Err(errors) => Err(errors)
  }
}

///|
/// A diagnostics-safe view of `raw`: the schema's own redaction when `raw`
/// decodes, else a pointer-driven redaction that still removes every
/// `writeOnly` value.
pub fn OpContract::redact(self : OpContract, raw : @json.Json) -> @json.Json {
  match (self.normalize_and_redact)(raw) {
    Ok((_, redacted)) => redacted
    Err(_) => self.redact_by_pointer(raw, "")
  }
}

///|
fn OpContract::redact_by_pointer(
  self : OpContract,
  node : @json.Json,
  pointer : String,
) -> @json.Json {
  if self.is_write_only(pointer) {
    return Json::string("[REDACTED]")
  }
  match node {
    Object(fields) => {
      let out : Map[String, @json.Json] = Map([])
      for key, value in fields {
        let child = pointer + "/" + @schema.escape_pointer_token(key)
        out[key] = self.redact_by_pointer(value, child)
      }
      Json::object(out)
    }
    Array(items) => {
      let out : Array[@json.Json] = []
      for index, value in items {
        out.push(
          self.redact_by_pointer(value, pointer + "/" + index.to_string()),
        )
      }
      Json::array(out)
    }
    other => other
  }
}

///|
/// Projects a receipt using the operation's output schema. A payload that
/// fails that schema has no displayable output.
pub fn OpContract::public_receipt_output(
  self : OpContract,
  output : @json.Json,
) -> @json.Json? {
  guard !self.is_write_only("") else { return None }
  (self.output_views)(output).map(views => {
    self.omit_echoed_write_only(views.1, "")
  })
}

///|
/// Projects a read reply onto draft fields under this read operation's
/// contract. `project` sees only the canonical re-encoding of the decoded
/// reply, so keys the output does not declare never reach it. Before that,
/// every node the output schema or the read input declares `writeOnly` is
/// withheld, dynamic map values included. Privacy is read from those
/// declarations alone, never from a value: a reply that holds the redaction
/// placeholder in a public field is still public text. The walk only adds to
/// `OpContract::is_write_only`, never overrides it. A node no schema can
/// classify -- undeclared, under a union other than `nullable`, or an object
/// where the input declares an array or the other way round -- is withheld.
/// A withheld field outside array rows comes back as `Absent`,
/// clearing the field instead of leaving a local value under the server's
/// revision; a private array item withholds its whole array. `None` when the
/// reply does not decode or its root is private.
pub fn OpContract::observed_fields(
  self : OpContract,
  output : @json.Json,
  project : (@json.Json) -> Map[String, FieldDraft],
) -> Map[String, FieldDraft]? {
  guard !self.is_write_only("") &&
    (self.output_views)(output) is Some((canonical, _)) else {
    return None
  }
  let withheld : Array[String] = []
  guard self.public_view(
      canonical,
      Some(self.output_schema),
      Some(self.input_schema),
      "",
      withheld,
    )
    is Some(visible) else {
    return None
  }
  let fields = project(visible)
  for pointer in withheld {
    if !pointer[1:].split("/").any(token => token == "-") {
      fields[pointer] = Absent
    }
  }
  Some(fields)
}

///|
/// `value` with every node removed that the output declares secret or the
/// read input declares `writeOnly`, or `None` when `pointer` itself is.
fn OpContract::public_view(
  self : OpContract,
  value : @json.Json,
  output : @json.Json?,
  input : @json.Json?,
  pointer : String,
  withheld : Array[String],
) -> @json.Json? {
  let in_node = match input {
    Some(node) =>
      match unwrap_nullable(node, stop_at_write_only=true) {
        Object(fields) if fields.get("writeOnly") is Some(True) ||
          fields.get("anyOf") is Some(_) => {
          withheld.push(pointer)
          return None
        }
        Object(fields) => Some(fields)
        _ => None
      }
    None => None
  }
  // The walk adds to the form's pointer rule, never replaces it: that rule
  // also reads a row index as an array item whatever the output's shape.
  if pointer != "" && self.is_write_only(pointer) {
    withheld.push(pointer)
    return None
  }
  guard output is Some(out) && public_schema_node(out) is Some(out_node) else {
    withheld.push(pointer)
    return None
  }
  // A container the input declares as the other kind of container cannot be
  // matched to the input's declarations node by node.
  if in_node is Some(node) &&
    (
      (value is Object(_) && declares_array(node)) ||
      (value is Array(_) && declares_object(node))
    ) {
    withheld.push(pointer)
    return None
  }
  match value {
    Object(fields) => {
      let out : Map[String, @json.Json] = Map([])
      for key, child in fields {
        let path = pointer + "/" + @schema.escape_pointer_token(key)
        match
          self.public_view(
            child,
            member_schema(out_node, key),
            in_node.bind(node => member_schema(node, key)),
            path,
            withheld,
          ) {
          Some(visible) => out[key] = visible
          None => ()
        }
      }
      Some(Json::object(out))
    }
    Array(items) => {
      let out : Array[@json.Json] = []
      for item in items {
        match
          self.public_view(
            item,
            out_node.get("items"),
            in_node.bind(node => node.get("items")),
            pointer + "/-",
            withheld,
          ) {
          Some(visible) => out.push(visible)
          // The rows themselves, their ids and their count are private.
          None => {
            withheld.push(pointer)
            return None
          }
        }
      }
      Some(Json::array(out))
    }
    _ => Some(value)
  }
}

///|
/// The schema of `key` under an object node: a declared property, else the
/// dynamic map value schema.
fn member_schema(node : Map[String, @json.Json], key : String) -> @json.Json? {
  if node.get("properties") is Some(Object(props)) &&
    props.get(key) is Some(child) {
    return Some(child)
  }
  match node.get("additionalProperties") {
    Some(Object(_) as child) => Some(child)
    _ => None
  }
}

///|
fn declares_object(node : Map[String, @json.Json]) -> Bool {
  node.get("type") is Some(String("object")) ||
  node.get("properties") is Some(_) ||
  node.get("additionalProperties") is Some(_)
}

///|
fn declares_array(node : Map[String, @json.Json]) -> Bool {
  node.get("type") is Some(String("array")) || node.get("items") is Some(_)
}

///|
fn OpContract::omit_echoed_write_only(
  self : OpContract,
  value : @json.Json,
  pointer : String,
) -> @json.Json {
  match value {
    Object(fields) => {
      let output = Map([])
      for key, child in fields {
        let path = pointer + "/" + @schema.escape_pointer_token(key)
        if !self.is_write_only(path) {
          output[key] = self.omit_echoed_write_only(child, path)
        }
      }
      Json::object(output)
    }
    Array(items) => {
      let path = pointer + "/-"
      if self.is_write_only(path) {
        Json::array([])
      } else {
        Json::array(items.map(item => self.omit_echoed_write_only(item, path)))
      }
    }
    _ => value
  }
}

///|
fn sorted_pointers(src : Set[String]) -> Array[String] {
  let out : Array[String] = []
  for pointer in src {
    out.push(pointer)
  }
  out.sort()
  out
}

///|
/// Walk a JSON Schema collecting pointers listed in each node's `required`.
fn collect_required_pointers(
  node : @json.Json,
  pointer : String,
  out : Set[String],
) -> Unit {
  guard unwrap_nullable(node) is Object(fields) else { return }
  if fields.get("required") is Some(Array(names)) {
    for name in names {
      if name is String(key) {
        out.insert(pointer + "/" + @schema.escape_pointer_token(key))
      }
    }
  }
  if fields.get("properties") is Some(Object(props)) {
    for key, child in props {
      collect_required_pointers(
        child,
        pointer + "/" + @schema.escape_pointer_token(key),
        out,
      )
    }
  }
  if fields.get("items") is Some(child) {
    collect_required_pointers(child, pointer + "/-", out)
  }
}

///|
/// Walk a JSON Schema collecting `writeOnly` pointers. A `writeOnly` node is
/// recorded and its subtree is not walked further: `OpContract::is_write_only`
/// already treats every descendant of a recorded pointer as secret.
fn collect_write_only_pointers(
  node : @json.Json,
  pointer : String,
  out : Set[String],
) -> Unit {
  guard unwrap_nullable(node, stop_at_write_only=true) is Object(fields) else {
    return
  }
  if fields.get("writeOnly") is Some(True) {
    out.insert(pointer)
    return
  }
  if fields.get("properties") is Some(Object(props)) {
    for key, child in props {
      collect_write_only_pointers(
        child,
        pointer + "/" + @schema.escape_pointer_token(key),
        out,
      )
    }
  }
  if fields.get("items") is Some(child) {
    collect_write_only_pointers(child, pointer + "/-", out)
  }
}

///|
/// Whether a snapshot pointer names a declared, readable field. Unknown keys
/// from dynamic maps are excluded: their names can themselves be user data.
pub fn OpContract::declares_readable_pointer(
  self : OpContract,
  pointer : String,
  output~ : Bool = false,
) -> Bool {
  guard pointer.has_prefix("/") else { return false }
  let root = if output {
    guard self.conflict_output_schema is Some(schema) else { return false }
    schema
  } else {
    self.input_schema
  }
  let mut node = root
  for token in pointer[1:].split("/") {
    let key = unescape_pointer_token(token.to_owned())
    guard public_schema_node(node) is Some(fields) else { return false }
    let next = match fields.get("properties") {
      Some(Object(props)) => props.get(key)
      _ if is_all_digits(key) => fields.get("items")
      _ => None
    }
    guard next is Some(child) else { return false }
    node = child
  }
  public_schema_node(node) is Some(_)
}

///|
fn public_schema_node(node : @json.Json) -> Map[String, @json.Json]? {
  guard unwrap_nullable(node, stop_at_write_only=true) is Object(fields) &&
    !(fields.get("writeOnly") is Some(True)) &&
    fields.get("anyOf") is None else {
    return None
  }
  Some(fields)
}
