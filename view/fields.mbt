// What control each bound pointer gets, and what refuses a submit before a
// replay key is ever minted.

///|
/// The control the locked schema asks for at one pointer.
#derive(Eq, Debug)
pub(all) enum WidgetKind {
  /// `string` -> text input, IME composition passed through verbatim.
  Text
  /// `integer` -> text input keeping the half-typed text, coerced at submit.
  Integer
  /// `number` -> text input keeping the half-typed text, coerced at submit.
  Decimal
  /// `boolean` -> checkbox.
  Toggle
  /// An `enum` of scalars -> select, with the list in a host overlay.
  Choice(Array[String])
  /// No safe default control exists: an object, an array, or an untyped node.
  Unsupported
}

///|
/// Read the control off a locked schema node. `enum` wins over `type`, because
/// a constrained string is a choice, not free text.
pub fn widget_kind_of(schema : @json.Json?) -> WidgetKind {
  guard schema is Some(Object(fields)) else { return Unsupported }
  if fields.get("enum") is Some(Array(values)) && values.length() > 0 {
    let out : Array[String] = []
    for value in values {
      match value {
        String(text) => out.push(text)
        Number(n, ..) => out.push(number_text(n))
        True => out.push("true")
        False => out.push("false")
        // A container inside an `enum` has no label and no control; the field
        // falls back to unsupported rather than showing a blank option.
        _ => return Unsupported
      }
    }
    return Choice(out)
  }
  match fields.get("type") {
    Some(String("string")) => Text
    Some(String("integer")) => Integer
    Some(String("number")) => Decimal
    Some(String("boolean")) => Toggle
    _ => Unsupported
  }
}

///|
/// One bound field, resolved against the locked contract and the config. This
/// is the single list the renderer and the submit gate both read, so what the
/// user can see and what the gate allows can never drift apart.
pub struct FieldPlan {
  pointer : String
  label : String
  kind : WidgetKind
  required : Bool
  write_only : Bool
  /// The host draws this field itself.
  custom : Bool
  /// Not the user's to edit: injected context, or the locked baseline.
  bound : Bool
  /// Whether the source claiming this field can actually supply it. A
  /// `ContextValue` holding an object or an array cannot: a draft field is a
  /// scalar, so `seed_values` has nothing to write. Kept apart from `bound`
  /// because the field is still not the user's to edit -- drawing a text box
  /// over a bound object would be a worse answer than refusing.
  source_usable : Bool
  /// A control is drawn for it.
  rendered : Bool
}

///|
/// Resolve every field of one form: the schema's own top-level properties plus
/// any required pointer the schema declares without a property to draw.
pub fn[Msg] field_plans(
  contract~ : @headless.OpContract,
  config~ : FieldBindingConfig[Msg],
) -> Array[FieldPlan] {
  let pointers = ordered_pointers(contract~, config~)
  let out : Array[FieldPlan] = []
  for pointer in pointers {
    let schema = contract.schema_at(pointer)
    let kind = widget_kind_of(schema)
    let custom = config.has_custom_widget(pointer)
    let write_only = contract.is_write_only(pointer)
    let source = config.source(pointer)
    let bound = !(source is UserInput)
    let source_usable = match source {
      ContextValue(value) => is_scalar_json(value)
      ResourceRevision(_) => contract.revision_pointer == Some(pointer)
      UserInput => true
    }
    // A `writeOnly` field has no safe default control: NativeBit has no secure
    // text entry, so the only honest default is to draw nothing and let the
    // gate below decide whether that blocks the submit.
    let rendered = custom ||
      (!bound && !write_only && !(kind is Unsupported) && schema is Some(_))
    out.push({
      pointer,
      label: config.label(pointer),
      kind,
      required: contract.is_required(pointer),
      write_only,
      custom,
      bound,
      source_usable,
      rendered,
    })
  }
  out
}

///|
/// Why a bound form refuses to submit. This is the view's own vocabulary: the
/// state machine's `BlockReason` describes the draft, and these describe the
/// binding, so neither has to grow a case that belongs to the other.
#derive(Eq, Debug)
pub(all) enum ViewBlock {
  /// A required pointer with no drawable control, no `custom_widget` and no
  /// `FieldSource` supplying it. Submitting would send an input the user was
  /// never shown and never consented to.
  UnknownRequiredField(pointer~ : String)
  /// A required `writeOnly` pointer with no `custom_widget`. Typing a secret
  /// into a plain, echoing text box is worse than refusing, so this refuses.
  UnsafeRequiredWriteOnly(pointer~ : String)
  /// A required pointer bound to a source that cannot supply it -- a
  /// `ContextValue` holding an object or an array. The config says the field is
  /// taken care of and nothing fills it, so the submit would go out missing a
  /// required input with no control to blame.
  UnusableFieldSource(pointer~ : String)
}

///|
/// Everything that blocks this form's submit. Run before `BindingSession::submit`
/// so a form that cannot legally be sent never mints a replay key.
pub fn submit_blocks(plans : Array[FieldPlan]) -> Array[ViewBlock] {
  let out : Array[ViewBlock] = []
  for plan in plans {
    guard plan.required else { continue }
    if plan.write_only && !plan.custom {
      out.push(UnsafeRequiredWriteOnly(pointer=plan.pointer))
      continue
    }
    // Checked ahead of `rendered`: a field whose source cannot supply it is not
    // drawn either, and naming the config is more useful than reporting a
    // missing control the host never meant to draw.
    if !plan.source_usable && !plan.custom {
      out.push(UnusableFieldSource(pointer=plan.pointer))
      continue
    }
    if !plan.rendered && !plan.bound {
      out.push(UnknownRequiredField(pointer=plan.pointer))
    }
  }
  out
}

///|
/// A human-readable reason, for the form-level summary.
pub fn ViewBlock::explain(self : ViewBlock) -> String {
  match self {
    UnknownRequiredField(pointer~) =>
      "'\{pointer}' is required but this form has no control for it; bind a source or a custom widget"
    UnsafeRequiredWriteOnly(pointer~) =>
      "'\{pointer}' is a required secret and there is no secure control for it; supply a custom widget"
    UnusableFieldSource(pointer~) =>
      "'\{pointer}' is required and its bound value is not a scalar; bind each leaf pointer, or supply a custom widget"
  }
}

///|
/// The pointers one form renders, in render order. The order is the config's
/// leading list (restricted to pointers the locked schema declares), then every
/// remaining pointer in pointer order -- a function of the config and the
/// contract, never of map iteration.
fn[Msg] ordered_pointers(
  contract~ : @headless.OpContract,
  config~ : FieldBindingConfig[Msg],
) -> Array[String] {
  let declared : Array[String] = []
  if contract.input_schema() is Object({ "properties": Object(properties), .. }) {
    for key, _ in properties {
      declared.push("/" + @schema.escape_pointer_token(key))
    }
  }
  // A required pointer with no property behind it is exactly the "unknown
  // required field" the gate must report, so it belongs in the plan.
  for pointer in contract.required_pointers() {
    if is_pointer(pointer) &&
      !pointer[1:].contains("/") &&
      !declared.contains(pointer) {
      declared.push(pointer)
    }
  }
  declared.sort()
  let out : Array[String] = []
  match config.order() {
    None => ()
    Some(order) =>
      for pointer in order {
        if declared.contains(pointer) && !out.contains(pointer) {
          out.push(pointer)
        }
      }
  }
  for pointer in declared {
    if !out.contains(pointer) {
      out.push(pointer)
    }
  }
  out
}
