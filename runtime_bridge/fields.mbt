///|
fn contains_secret(
  contract : @headless.OpContract,
  node : Json,
  pointer : String,
) -> Bool {
  if contract.is_write_only(pointer) {
    return true
  }
  match node {
    Object(fields) =>
      for key, child in fields {
        let path = pointer + "/" + @schema.escape_pointer_token(key)
        if contains_secret(contract, child, path) {
          break true
        }
      } nobreak {
        false
      }
    Array(items) =>
      for index, child in items {
        if contains_secret(contract, child, pointer + "/" + index.to_string()) {
          break true
        }
      } nobreak {
        false
      }
    _ => false
  }
}

///|
fn project_seed(
  contract : @headless.OpContract,
  node : Json,
  pointer : String,
  out : Map[String, @headless.FieldDraft],
) -> Unit {
  for child, value in @transport.project_draft_fields(node) {
    let path = pointer + child
    if contract.schema_at(path) is Some(_) {
      out[path] = value
    }
  }
  if node is Object(fields) {
    for key, child in fields {
      if child is Object(_) {
        project_seed(
          contract,
          child,
          pointer + "/" + @schema.escape_pointer_token(key),
          out,
        )
      }
    }
  }
}

///|
fn readable_json(
  contract : @headless.OpContract,
  node : Json,
  pointer : String,
) -> Json {
  match node {
    Object(fields) => {
      let readable : Map[String, Json] = Map([])
      for key, child in fields {
        let path = pointer + "/" + @schema.escape_pointer_token(key)
        if !contract.is_write_only(path) && contract.schema_at(path) is Some(_) {
          readable[key] = readable_json(contract, child, path)
        }
      }
      Json::object(readable)
    }
    Array(items) =>
      if contract.is_write_only(pointer + "/-") {
        Json::array([])
      } else {
        Json::array(
          items.map(item => readable_json(contract, item, pointer + "/-")),
        )
      }
    _ => node
  }
}

///|
fn object_pointer_schema(
  contract : @headless.OpContract,
  pointer : String,
) -> Json? {
  for token in pointer.split("/") {
    let encoded = token.to_owned()
    let key = encoded
      .replace_all(old="~1", new="/")
      .replace_all(old="~0", new="~")
    guard @schema.escape_pointer_token(key) == encoded else { return None }
  }
  contract.schema_at(pointer, allow_array_items=false)
}

///|
/// 1 for readable, 2 for write-only, or an ABI error for an invalid address.
pub fn RuntimeBridge::pointer_kind(
  self : RuntimeBridge,
  form_h : Int32,
  pointer : String,
) -> Int32 {
  guard self.draft_at(form_h) is Some(draft) else { return ERR_STALE_HANDLE }
  scalar_pointer_kind(draft.contract(), pointer)
}

///|
/// Classifies a widget pointer before opening a form.
pub fn RuntimeBridge::op_pointer_kind(
  self : RuntimeBridge,
  op_name : String,
  pointer : String,
) -> Int32 {
  guard self.contracts.get(op_name) is Some(contract) else {
    return ERR_CONTRACT_MISMATCH
  }
  scalar_pointer_kind(contract, pointer)
}

///|
fn scalar_pointer_kind(
  contract : @headless.OpContract,
  pointer : String,
) -> Int32 {
  guard pointer != "" &&
    object_pointer_schema(contract, pointer) is Some(Object(leaf)) &&
    leaf.get("type")
    is Some(String("string" | "integer" | "number" | "boolean")) else {
    return ERR_INVALID_ARG
  }
  if contract.is_write_only(pointer) {
    2
  } else {
    1
  }
}

///|
/// Returns the text rendered by a readable scalar widget.
pub fn RuntimeBridge::read_field(
  self : RuntimeBridge,
  form_h : Int32,
  pointer : String,
) -> String? {
  guard self.draft_at(form_h) is Some(draft) &&
    scalar_pointer_kind(draft.contract(), pointer) == 1 else {
    return None
  }
  if draft.contract().revision_pointer == Some(pointer) &&
    draft.base_revision is Some(revision) {
    return Some(revision)
  }
  match draft.field(pointer) {
    Some(RawText(text)) => Some(text)
    Some(Bool(value)) => Some(value.to_string())
    _ => None
  }
}

///|
pub fn RuntimeBridge::validate_field_bind(
  self : RuntimeBridge,
  form_h : Int32,
  pointer : String,
  is_secret : Bool,
) -> Int32 {
  let kind = self.pointer_kind(form_h, pointer)
  if kind < 0 {
    kind
  } else if (kind == 2) != is_secret {
    ERR_SECRET_BOUNDARY
  } else {
    OK
  }
}

///|
fn RuntimeBridge::apply_readable_edit(
  self : RuntimeBridge,
  form_h : Int32,
  pointer : String,
  value : @headless.FieldDraft,
) -> Int32 {
  let status = self.validate_field_bind(form_h, pointer, false)
  guard status == OK else { return status }
  let form = self.forms.get(form_h).unwrap()
  let draft = self.driver.draft(form.id).unwrap()
  if draft.field(pointer) != Some(value) {
    ignore(self.driver.edit(form.id, EditField(pointer~, value~)))
    form.errors = []
  }
  OK
}

///|
pub fn RuntimeBridge::apply_text_edit(
  self : RuntimeBridge,
  form_h : Int32,
  pointer : String,
  text : String,
) -> Int32 {
  self.apply_readable_edit(form_h, pointer, RawText(text))
}

///|
pub fn RuntimeBridge::apply_enum_edit(
  self : RuntimeBridge,
  form_h : Int32,
  pointer : String,
  value : String,
) -> Int32 {
  self.apply_readable_edit(form_h, pointer, RawText(value))
}

///|
pub fn RuntimeBridge::apply_int_edit(
  self : RuntimeBridge,
  form_h : Int32,
  pointer : String,
  value : Int32,
) -> Int32 {
  self.apply_readable_edit(form_h, pointer, RawText(value.to_string()))
}

///|
pub fn RuntimeBridge::apply_bool_edit(
  self : RuntimeBridge,
  form_h : Int32,
  pointer : String,
  value : Bool,
) -> Int32 {
  self.apply_readable_edit(form_h, pointer, Bool(value))
}

///|
/// An empty secret widget clears its optional input.
pub fn RuntimeBridge::apply_write_only_edit(
  self : RuntimeBridge,
  form_h : Int32,
  pointer : String,
  text : String,
) -> Int32 {
  let status = self.validate_field_bind(form_h, pointer, true)
  guard status == OK else { return status }
  let form = self.forms.get(form_h).unwrap()
  guard form.active is None else { return ERR_WRITE_GATE_CLOSED }
  let next = text.to_array()
  if form.secrets.get(pointer) is Some(current) {
    if current == next {
      next.fill('\u0000')
      return OK
    }
    current.fill('\u0000')
  } else if next.is_empty() {
    return OK
  }
  if next.is_empty() {
    form.secrets.remove(pointer)
  } else {
    form.secrets[pointer] = next
  }
  // An opaque edit locks the revision exactly like a readable field edit.
  ignore(self.driver.edit(form.id, EditField(pointer~, value=Absent)))
  form.errors = []
  OK
}
