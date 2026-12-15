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
fn[K : Eq + Hash, V] copy_map(src : Map[K, V]) -> Map[K, V] {
  let out : Map[K, V] = Map([])
  for k, v in src {
    out[k] = v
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
