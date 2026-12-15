// Copy helpers. Every state transition in this package returns a new value, so
// the mutable `Map` / `Set` containers MoonBit provides are copied on write and
// never aliased across two visible states.

///|
fn copy_string_set(src : Set[String]) -> Set[String] {
  let out : Set[String] = Set([])
  for k in src {
    out.insert(k)
  }
  out
}

///|
fn[V] copy_string_map(src : Map[String, V]) -> Map[String, V] {
  let out : Map[String, V] = Map([])
  for k, v in src {
    out[k] = v
  }
  out
}

///|
/// Copy a list of immutable items, so a frozen snapshot of them cannot be
/// appended to or reordered by whoever receives it.
fn[T] copy_array(src : Array[T]) -> Array[T] {
  let out : Array[T] = []
  for item in src {
    out.push(item)
  }
  out
}

///|
fn[K : Eq + Hash, V] copy_map(src : Map[K, V]) -> Map[K, V] {
  let out : Map[K, V] = Map([])
  for k, v in src {
    out[k] = v
  }
  out
}

///|
/// `Json` is a tree of mutable `Map` / `Array`, so a value handed in by the host
/// -- or handed back to it -- stays aliased unless it is copied. Without this a
/// caller could mutate a frozen canonical payload, or change a draft field with
/// no `edit_gen` bump, straight through the invariants.
fn deep_copy_json(node : @json.Json) -> @json.Json {
  match node {
    Object(fields) => {
      let out : Map[String, @json.Json] = Map([])
      for key, value in fields {
        out[key] = deep_copy_json(value)
      }
      Json::object(out)
    }
    Array(items) => {
      let out : Array[@json.Json] = []
      for value in items {
        out.push(deep_copy_json(value))
      }
      Json::array(out)
    }
    scalar => scalar
  }
}

///|
/// Copy a field draft. Only `Rows` carries mutable structure.
fn deep_copy_field_draft(value : FieldDraft) -> FieldDraft {
  match value {
    Rows(rows) => {
      let out : Array[DraftRow] = []
      for row in rows {
        out.push({ row_id: row.row_id, fields: copy_row_fields(row), })
      }
      Rows(out)
    }
    scalar => scalar
  }
}

///|
fn copy_row_fields(row : DraftRow) -> Map[String, FieldDraft] {
  let out : Map[String, FieldDraft] = Map([])
  for name, value in row.fields {
    out[name] = deep_copy_field_draft(value)
  }
  out
}

///|
/// Copy a whole pointer -> draft map, including nested rows.
fn deep_copy_draft_map(
  src : Map[String, FieldDraft],
) -> Map[String, FieldDraft] {
  let out : Map[String, FieldDraft] = Map([])
  for pointer, value in src {
    out[pointer] = deep_copy_field_draft(value)
  }
  out
}

///|
/// RFC 6901 pointer prefix test on `/` boundaries: `/a` covers `/a/b` but not
/// `/ab`. Used for inherited `writeOnly` and for field-error routing.
fn pointer_covers(prefix : String, pointer : String) -> Bool {
  if prefix == "" {
    return true
  }
  pointer == prefix || pointer.has_prefix(prefix + "/")
}
