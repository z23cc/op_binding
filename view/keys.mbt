// Stable control keys.
//
// Every key a bound form hands to NativeBit derives from
// `(form_instance_id, json_pointer)` -- and, inside an array field, from the
// caller's stable `row_id`. A row index never enters a key, so reordering or
// refreshing rows cannot slide a key onto a different control, which is what
// would drop focus or tear down an open IME composition.

///|
/// `Element::key` reads 0 as "no key", and NBAX v5 names an `ErrorMessage`
/// node's owner *by key*, so a zero key would silently detach both the focus
/// identity and the `ax_error_for` relation. Fold it onto a fixed non-zero
/// value instead of publishing it.
const KEY_ZERO_FALLBACK : UInt64 = 0x6F70625F6B657921UL

///|
/// `base/text_input.mbt` derives its clear button's key as `input_key ^ this`.
/// A field key whose error key collided with that would publish the error text
/// on top of the clear button.
const BASE_CLEAR_BUTTON_MASK : UInt64 = 0x434C4541525F4254UL

///|
fn non_zero(key : UInt64) -> UInt64 {
  if key == 0UL {
    KEY_ZERO_FALLBACK
  } else {
    key
  }
}

///|
/// One variable part of a key, length-prefixed.
///
/// Concatenating caller-supplied strings with a separator is ambiguous whenever
/// the strings may contain that separator -- and a JSON pointer, a row id and an
/// enum value all may contain `/`. `("a/b", "c")` and `("a", "b/c")` would hash
/// to one key, so two different controls would share a NBAX identity. Prefixing
/// each part with its own length makes the split unique.
fn segment(text : String) -> String {
  "\{text.length()}:\{text}"
}

///|
/// The input control's key for one field of one form instance.
pub fn field_key(form_instance_id~ : UInt64, pointer~ : String) -> UInt64 {
  non_zero(
    @element.hash_key_str("opb/field/\{form_instance_id}/\{segment(pointer)}"),
  )
}

///|
/// The key of the `ErrorMessage` node that names `field_key` as its owner.
/// A separate namespace, so an error node can never land on its own control.
pub fn error_key(form_instance_id~ : UInt64, pointer~ : String) -> UInt64 {
  non_zero(
    @element.hash_key_str("opb/error/\{form_instance_id}/\{segment(pointer)}"),
  )
}

///|
/// The key of the option list a `Choice` field opens in a host overlay.
pub fn list_key(form_instance_id~ : UInt64, pointer~ : String) -> UInt64 {
  non_zero(
    @element.hash_key_str("opb/list/\{form_instance_id}/\{segment(pointer)}"),
  )
}

///|
/// The key of one field inside one row of an array field. `row_id` is the
/// caller's stable id; this package has no way to invent one and will not use
/// the row's position.
pub fn row_field_key(
  form_instance_id~ : UInt64,
  pointer~ : String,
  row_id~ : String,
  field~ : String,
) -> UInt64 {
  non_zero(
    @element.hash_key_str(
      "opb/row/\{form_instance_id}/\{segment(pointer)}/\{segment(row_id)}/\{segment(field)}",
    ),
  )
}

///|
/// The key of one enum option inside a `Choice` field's list.
pub fn option_key(
  form_instance_id~ : UInt64,
  pointer~ : String,
  value~ : String,
) -> UInt64 {
  non_zero(
    @element.hash_key_str(
      "opb/option/\{form_instance_id}/\{segment(pointer)}/\{segment(value)}",
    ),
  )
}

///|
/// Every key one form instance publishes for `pointers`, labelled by what it
/// addresses. The uniqueness NBAX v5 needs is a property of the whole view, not
/// of one derivation, so it is checkable rather than merely asserted.
pub fn published_keys(
  form_instance_id~ : UInt64,
  pointers~ : Array[String],
) -> Array[(String, UInt64)] {
  let out : Array[(String, UInt64)] = []
  for pointer in pointers {
    let input = field_key(form_instance_id~, pointer~)
    out.push(("field\{pointer}", input))
    out.push(("error\{pointer}", error_key(form_instance_id~, pointer~)))
    out.push(("list\{pointer}", list_key(form_instance_id~, pointer~)))
    // `base`'s text input mints this one itself; it still occupies the view's
    // key space and still has to be distinct from everything else here.
    out.push(("clear\{pointer}", input ^ BASE_CLEAR_BUTTON_MASK))
  }
  out
}

///|
/// Pairs of published keys that are not distinct, or that are zero. Empty means
/// this form instance's key space is sound.
pub fn key_collisions(
  form_instance_id~ : UInt64,
  pointers~ : Array[String],
) -> Array[(String, String)] {
  let seen : Map[UInt64, String] = Map([])
  let out : Array[(String, String)] = []
  for entry in published_keys(form_instance_id~, pointers~) {
    let (name, key) = entry
    if key == 0UL {
      out.push((name, "zero"))
      continue
    }
    match seen.get(key) {
      Some(previous) => out.push((previous, name))
      None => seen[key] = name
    }
  }
  out
}
