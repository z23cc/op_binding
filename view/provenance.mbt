// FieldProvenance: where each bound field's value comes from, and which fields
// the host draws itself.
//
// The binding config is data, validated once against the operation description
// the form instance locked. It is never consulted to decide whether a *draft*
// may be refreshed -- that is the state machine's call -- only to decide what is
// rendered, what is seeded, and what blocks a submit.

///|
/// Where one bound field's value comes from.
pub(all) enum FieldSource {
  /// The user edits it. The value lives in `DraftState` and nowhere else.
  UserInput
  /// The view injects it: a master-detail selection, a path id, a tenant. It is
  /// seeded at `open_form` and is not rendered as a control.
  ContextValue(@json.Json)
  /// The optimistic-concurrency baseline. The value is read from the draft's own
  /// locked `base_revision`, never from the cache's latest; the payload here is
  /// only what the host believed at config time, and is not submitted.
  ResourceRevision(String?)
}

///|
/// How one field is bound: its source, its label, its position, and the host
/// widget that replaces the default control.
pub struct FieldBindingConfig[Msg] {
  priv sources : Map[String, FieldSource]
  priv labels : Map[String, String]
  priv order : Array[String]?
  priv custom_widget : Map[
    String,
    (NativeFieldCtx[Msg]) -> @element.Element[Msg],
  ]
}

///|
pub fn[Msg] FieldBindingConfig::new() -> FieldBindingConfig[Msg] {
  { sources: Map([]), labels: Map([]), order: None, custom_widget: Map([]), }
}

///|
/// Bind `pointer` to `source`. Copied in, so the caller's map cannot change a
/// form's provenance after it opened.
pub fn[Msg] FieldBindingConfig::with_source(
  self : FieldBindingConfig[Msg],
  pointer~ : String,
  source~ : FieldSource,
) -> FieldBindingConfig[Msg] {
  let sources = copy_sources(self.sources)
  sources[pointer] = source
  { ..self, sources, }
}

///|
pub fn[Msg] FieldBindingConfig::with_label(
  self : FieldBindingConfig[Msg],
  pointer~ : String,
  label~ : String,
) -> FieldBindingConfig[Msg] {
  let labels = copy_labels(self.labels)
  labels[pointer] = label
  { ..self, labels, }
}

///|
/// Pin the leading field order. Pointers the locked schema does not declare are
/// dropped when the plan is built; everything unlisted follows in pointer order,
/// so the rendered order is a function of the config and the contract alone.
pub fn[Msg] FieldBindingConfig::with_order(
  self : FieldBindingConfig[Msg],
  order : Array[String],
) -> FieldBindingConfig[Msg] {
  let out : Array[String] = []
  for pointer in order {
    out.push(pointer)
  }
  { ..self, order: Some(out), }
}

///|
/// Replace one field's control with the host's own, keeping this layer's
/// validation, focus, accessibility and four-state handling. The callback
/// receives everything the default control would have used.
pub fn[Msg] FieldBindingConfig::with_custom_widget(
  self : FieldBindingConfig[Msg],
  pointer~ : String,
  render~ : (NativeFieldCtx[Msg]) -> @element.Element[Msg],
) -> FieldBindingConfig[Msg] {
  let custom_widget = copy_widgets(self.custom_widget)
  custom_widget[pointer] = render
  { ..self, custom_widget, }
}

///|
/// The bound source of `pointer`; unbound fields are the user's to edit.
pub fn[Msg] FieldBindingConfig::source(
  self : FieldBindingConfig[Msg],
  pointer : String,
) -> FieldSource {
  match self.sources.get(pointer) {
    Some(source) => source
    None => UserInput
  }
}

///|
/// The bound label of `pointer`, defaulting to its last pointer token.
pub fn[Msg] FieldBindingConfig::label(
  self : FieldBindingConfig[Msg],
  pointer : String,
) -> String {
  match self.labels.get(pointer) {
    Some(label) => label
    None => last_pointer_token(pointer)
  }
}

///|
pub fn[Msg] FieldBindingConfig::has_custom_widget(
  self : FieldBindingConfig[Msg],
  pointer : String,
) -> Bool {
  self.custom_widget.get(pointer) is Some(_)
}

///|
pub fn[Msg] FieldBindingConfig::custom_widget(
  self : FieldBindingConfig[Msg],
  pointer : String,
) -> ((NativeFieldCtx[Msg]) -> @element.Element[Msg])? {
  self.custom_widget.get(pointer)
}

///|
/// The field order this config pins, if any.
pub fn[Msg] FieldBindingConfig::order(
  self : FieldBindingConfig[Msg],
) -> Array[String]? {
  match self.order {
    None => None
    Some(order) => {
      let out : Array[String] = []
      for pointer in order {
        out.push(pointer)
      }
      Some(out)
    }
  }
}

///|
/// Why a binding config does not fit the operation description a form locked.
#derive(Eq, Debug)
pub(all) enum ConfigFault {
  /// A bound pointer is not RFC 6901.
  MalformedPointer(pointer~ : String)
  /// A bound pointer the locked schema does not declare. A catalog refresh does
  /// not reach an open form, so a config written against a newer description is
  /// reported here rather than silently binding nothing.
  UnknownPointer(pointer~ : String)
  /// `ResourceRevision` bound anywhere but the contract's own revision pointer.
  /// The baseline is injected from `DraftState::base_revision` at submit; a
  /// second, unrelated pointer claiming to be it would submit a stale value.
  RevisionSourceMisplaced(pointer~ : String, expected~ : String?)
  /// A `writeOnly` pointer seeded as a `ContextValue`. A secret the user never
  /// typed must not be parked in a draft field.
  WriteOnlyContextValue(pointer~ : String)
  /// A `ContextValue` holding an object or an array. A draft field is a scalar,
  /// so there is nothing to seed it with and nothing to draw; binding the leaf
  /// pointers individually says what was meant. Refused rather than dropped:
  /// passing validation and then vanishing is how a required field comes to be
  /// `bound` in the plan and empty on the wire.
  NonScalarContextValue(pointer~ : String)
}

///|
/// Check this config against the locked contract. An empty result means every
/// bound pointer exists, is addressable, and claims a source it may claim.
pub fn[Msg] FieldBindingConfig::validate(
  self : FieldBindingConfig[Msg],
  contract~ : @headless.OpContract,
) -> Array[ConfigFault] {
  let faults : Array[ConfigFault] = []
  let bound : Array[String] = []
  for pointer, _ in self.sources {
    bound.push(pointer)
  }
  for pointer, _ in self.custom_widget {
    if !bound.contains(pointer) {
      bound.push(pointer)
    }
  }
  for pointer, _ in self.labels {
    if !bound.contains(pointer) {
      bound.push(pointer)
    }
  }
  bound.sort()
  for pointer in bound {
    if !is_pointer(pointer) {
      faults.push(MalformedPointer(pointer~))
      continue
    }
    if contract.schema_at(pointer) is None {
      faults.push(UnknownPointer(pointer~))
      continue
    }
    match self.source(pointer) {
      ResourceRevision(_) =>
        if contract.revision_pointer != Some(pointer) {
          faults.push(
            RevisionSourceMisplaced(
              pointer~,
              expected=contract.revision_pointer,
            ),
          )
        }
      ContextValue(value) =>
        if contract.is_write_only(pointer) {
          faults.push(WriteOnlyContextValue(pointer~))
        } else if !is_scalar_json(value) {
          faults.push(NonScalarContextValue(pointer~))
        }
      UserInput => ()
    }
  }
  faults
}

///|
/// The values to hand `BindingSession::open_form(values~)`: every
/// `ContextValue`, as a draft field.
///
/// Seeding through `open_form` rather than through `EditField` is the point:
/// `EditField` marks the draft dirty, which would lock it against every
/// background refresh from the moment it opened.
pub fn[Msg] FieldBindingConfig::seed_values(
  self : FieldBindingConfig[Msg],
  contract~ : @headless.OpContract,
) -> Map[String, @headless.FieldDraft] {
  let out : Map[String, @headless.FieldDraft] = Map([])
  for pointer, source in self.sources {
    guard source is ContextValue(value) else { continue }
    guard is_pointer(pointer) && !contract.is_write_only(pointer) else {
      continue
    }
    // In step with `validate`, which refuses a non-scalar outright: nothing is
    // written rather than an `Absent` that reads like a value the host supplied.
    guard is_scalar_json(value) else { continue }
    out[pointer] = json_to_field_draft(value)
  }
  out
}

///|
/// Whether a JSON value has a draft field to live in. An object or an array has
/// no scalar control and no `FieldDraft` spelling.
pub fn is_scalar_json(value : @json.Json) -> Bool {
  match value {
    Object(_) | Array(_) => false
    _ => true
  }
}

///|
/// Project a JSON scalar onto a draft field. Containers have no scalar control
/// and are left absent rather than stringified.
pub fn json_to_field_draft(value : @json.Json) -> @headless.FieldDraft {
  match value {
    Null => ExplicitNull
    True => Bool(true)
    False => Bool(false)
    String(text) => RawText(text)
    Number(n, ..) => RawText(number_text(n))
    _ => Absent
  }
}

///|
/// Render a JSON number the way the control should show it: an integral value
/// keeps its integer spelling, so an `Int` field does not display as `7.0`.
pub fn number_text(n : Double) -> String {
  if n == n.trunc() && n.abs() < 9.0e15 {
    n.to_int64().to_string()
  } else {
    n.to_string()
  }
}

///|
fn last_pointer_token(pointer : String) -> String {
  guard pointer.has_prefix("/") else { return pointer }
  let mut last = ""
  for token in pointer[1:].split("/") {
    last = token.to_owned()
  }
  last.replace_all(old="~1", new="/").replace_all(old="~0", new="~")
}

///|
fn is_pointer(pointer : String) -> Bool {
  pointer.has_prefix("/") && pointer != "/"
}

///|
fn copy_sources(src : Map[String, FieldSource]) -> Map[String, FieldSource] {
  let out : Map[String, FieldSource] = Map([])
  for k, v in src {
    out[k] = v
  }
  out
}

///|
fn copy_labels(src : Map[String, String]) -> Map[String, String] {
  let out : Map[String, String] = Map([])
  for k, v in src {
    out[k] = v
  }
  out
}

///|
fn[Msg] copy_widgets(
  src : Map[String, (NativeFieldCtx[Msg]) -> @element.Element[Msg]],
) -> Map[String, (NativeFieldCtx[Msg]) -> @element.Element[Msg]] {
  let out : Map[String, (NativeFieldCtx[Msg]) -> @element.Element[Msg]] = Map([])
  for k, v in src {
    out[k] = v
  }
  out
}
