// Routing a `Fault` onto controls.
//
// A field-addressed error drives `ax_invalid(true)` on its control and an
// `ax_error_for` node beside it. Anything that does not address a control the
// user can see stays in the form-level summary, so a refusal is never silent
// and never attaches to the wrong box.

///|
/// One settled fault, split into per-control text and a form-level summary.
pub struct FieldErrors {
  priv by_pointer : Map[String, String]
  priv summary : Array[String]
}

///|
pub fn FieldErrors::empty() -> FieldErrors {
  { by_pointer: Map([]), summary: [], }
}

///|
/// Route `errors` onto `known` pointers. `known` is what the view actually
/// draws; an error naming anything else cannot be shown on a control.
pub fn FieldErrors::of_field_errors(
  errors : Array[@schema.FieldError],
  known~ : Array[String],
) -> FieldErrors {
  let out = FieldErrors::empty()
  for error in errors {
    out.route(error.pointer, error.message, known)
  }
  out
}

///|
/// Route a whole fault: its `field_errors`, its single `pointer`, and -- when
/// nothing landed on a control -- its own message, so the user always sees why
/// the submit was refused.
pub fn FieldErrors::of_fault(
  fault : @spec.Fault,
  known~ : Array[String],
) -> FieldErrors {
  let out = FieldErrors::empty()
  for error in fault.field_errors {
    out.route(error.pointer, error.message, known)
  }
  match fault.pointer {
    Some(pointer) => out.route(pointer, fault.message, known)
    None => ()
  }
  // The bare message is the last resort, and only when nothing above said
  // anything: a fault whose pointer landed in the summary has already reported
  // this message, with the pointer attached.
  if out.by_pointer.length() == 0 &&
    out.summary.length() == 0 &&
    fault.message != "" {
    out.push_summary(fault.message)
  }
  out
}

///|
/// Report the view's own submit blocks in the summary. They address fields the
/// form cannot draw, so by construction they have no control to attach to.
pub fn FieldErrors::with_blocks(
  self : FieldErrors,
  blocks : Array[ViewBlock],
) -> FieldErrors {
  let out = { by_pointer: copy_text_map(self.by_pointer), summary: [], }
  for line in self.summary {
    out.summary.push(line)
  }
  for block in blocks {
    out.push_summary(block.explain())
  }
  out
}

///|
fn FieldErrors::route(
  self : FieldErrors,
  pointer : String,
  message : String,
  known : Array[String],
) -> Unit {
  let text = if message == "" { "invalid value" } else { message }
  if is_pointer(pointer) && known.contains(pointer) {
    match self.by_pointer.get(pointer) {
      // Several errors on one control: shown together rather than the last one
      // winning, because each is a separate reason the value was refused.
      // Compared reason by reason, not as a substring -- "too long" is not
      // already reported by "value is too long for this field".
      Some(previous) =>
        if !previous.split("; ").any(part => part == text) {
          self.by_pointer[pointer] = previous + "; " + text
        }
      None => self.by_pointer[pointer] = text
    }
    return
  }
  self.push_summary(
    if is_pointer(pointer) {
      "\{pointer}: \{text}"
    } else {
      text
    },
  )
}

///|
fn FieldErrors::push_summary(self : FieldErrors, line : String) -> Unit {
  if !self.summary.contains(line) {
    self.summary.push(line)
  }
}

///|
/// The error text for one control, if it has one.
pub fn FieldErrors::for_pointer(
  self : FieldErrors,
  pointer : String,
) -> String? {
  self.by_pointer.get(pointer)
}

///|
/// Whether one control's value was rejected: the `ax_invalid(true)` input.
pub fn FieldErrors::is_invalid(self : FieldErrors, pointer : String) -> Bool {
  self.by_pointer.get(pointer) is Some(_)
}

///|
/// Every pointer carrying an error, in pointer order.
pub fn FieldErrors::pointers(self : FieldErrors) -> Array[String] {
  let out : Array[String] = []
  for pointer, _ in self.by_pointer {
    out.push(pointer)
  }
  out.sort()
  out
}

///|
/// The form-level lines: every error that addresses no visible control.
pub fn FieldErrors::summary_lines(self : FieldErrors) -> Array[String] {
  let out : Array[String] = []
  for line in self.summary {
    out.push(line)
  }
  out
}

///|
pub fn FieldErrors::is_empty(self : FieldErrors) -> Bool {
  self.by_pointer.length() == 0 && self.summary.length() == 0
}

///|
fn copy_text_map(src : Map[String, String]) -> Map[String, String] {
  let out : Map[String, String] = Map([])
  for k, v in src {
    out[k] = v
  }
  out
}
