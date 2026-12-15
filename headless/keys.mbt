// Replay keys for logical writes.
//
// The only way to obtain a `ReplayKey` is `KeyMint::mint`, which draws from a
// host-injected entropy source. There is deliberately no `ReplayKey::from_string`
// and no constructor taking record fields, so a key derived from `(id, revision)`
// is unrepresentable rather than merely discouraged.

///|
/// An opaque idempotency key for exactly one logical write.
#derive(Eq)
pub struct ReplayKey {
  priv raw : String
}

///|
/// The wire form of this key, for transport only (`Idempotency-Key` header).
/// Never persist it into a draft snapshot or a diagnostic summary.
pub fn ReplayKey::as_str(self : ReplayKey) -> String {
  self.raw
}

///|
/// Host-provided entropy. Implementations must return a fresh, unguessable
/// value per call; `KeyMint` fails closed on anything it can prove unusable.
pub(open) trait ReplayKeySource {
  fn next_key(Self) -> String
}

///|
/// A deterministic source, for tests and for hosts that seed their own CSPRNG.
pub struct SequenceKeySource {
  priv prefix : String
  priv counter : Ref[UInt64]
}

///|
pub fn SequenceKeySource::new(prefix~ : String) -> SequenceKeySource {
  { prefix, counter: Ref(0UL), }
}

///|
pub impl ReplayKeySource for SequenceKeySource with fn next_key(self) {
  let n = self.counter.val + 1UL
  self.counter.val = n
  "\{self.prefix}-\{n}"
}

///|
/// Why a candidate key was refused. The mint never silently repairs a key.
/// The raw candidate is deliberately not carried: a key is transport material,
/// not diagnostic material.
#derive(Eq, Debug)
pub(all) enum KeyFault {
  /// Empty once trimmed; `webbit` rejects such keys server-side too.
  EmptyKey
  /// The source handed back a key this session already issued.
  DuplicateKey
  /// Whitespace, control characters, or non-ASCII would break the HTTP header.
  UnsafeKeyChars
}

///|
/// Issues replay keys and remembers every key it has issued, so a broken
/// entropy source cannot quietly collide two independent logical writes.
pub struct KeyMint {
  priv source : &ReplayKeySource
  priv issued : Set[String]
}

///|
pub fn KeyMint::new(source : &ReplayKeySource) -> KeyMint {
  { source, issued: Set([]), }
}

///|
/// How many keys this mint has issued.
pub fn KeyMint::issued_count(self : KeyMint) -> Int32 {
  self.issued.length()
}

///|
/// True when this mint already issued `key`.
pub fn KeyMint::has_issued(self : KeyMint, key : String) -> Bool {
  self.issued.contains(key)
}

///|
/// Draw one key. Returns the advanced mint so callers thread it through their
/// own state instead of sharing hidden mutable issuance history.
pub fn KeyMint::mint(self : KeyMint) -> Result[(KeyMint, ReplayKey), KeyFault] {
  let raw = self.source.next_key()
  guard raw != "" && raw.trim() != "" else { return Err(EmptyKey) }
  // Never trim or silently repair a candidate: leading/trailing whitespace is
  // rejected as unsafe wire characters so the caller sees what the source gave.
  guard is_wire_safe_key(raw) else { return Err(UnsafeKeyChars) }
  guard !self.issued.contains(raw) else { return Err(DuplicateKey) }
  let issued = copy_string_set(self.issued)
  issued.insert(raw)
  Ok(({ source: self.source, issued, }, { raw, }))
}

///|
/// Printable ASCII without spaces: safe as a single HTTP header value and as a
/// store key on every backend `webbit` ships.
fn is_wire_safe_key(key : String) -> Bool {
  for c in key {
    let code = c.to_int()
    if code <= 0x20 || code >= 0x7F {
      return false
    }
  }
  true
}
