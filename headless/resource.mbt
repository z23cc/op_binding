// ResourceCache: what the client last observed, per identity and query.
//
// `next_query_gen` is session-wide and never resets, and every ticket also
// carries the identity `epoch`. Clearing the cache on a `401` or an identity
// switch therefore cannot let a late reply from the old identity outrank a
// fresh request from the new one.

///|
/// Cache partition key. Two identities never share an entry.
#derive(Eq, Hash, Debug)
pub struct ResourceKey {
  service_origin : String
  tenant : String
  subject : String
  op_name : String
  canonical_query : String
}

///|
pub fn ResourceKey::new(
  service_origin~ : String,
  tenant~ : String,
  subject~ : String,
  op_name~ : String,
  canonical_query~ : String,
) -> ResourceKey {
  { service_origin, tenant, subject, op_name, canonical_query, }
}

///|
/// The cache key an `IntentScope` reads `op_name` under.
pub fn IntentScope::resource_key(
  self : IntentScope,
  op_name~ : String,
  canonical_query~ : String,
) -> ResourceKey {
  {
    service_origin: self.service_origin,
    tenant: self.tenant,
    subject: self.subject,
    op_name,
    canonical_query,
  }
}

///|
/// A read in flight. Both stamps are checked when the reply lands.
#derive(Eq, Debug)
pub struct QueryTicket {
  key : ResourceKey
  query_gen : UInt64
  epoch : UInt64
}

///|
/// One observation of a resource.
pub struct ResourceEntry {
  key : ResourceKey
  query_gen : UInt64
  epoch : UInt64
  revision : String?
  priv value : @json.Json
}

///|
pub fn ResourceEntry::value(self : ResourceEntry) -> @json.Json {
  deep_copy_json(self.value)
}

///|
/// What happened to a reply.
#derive(Eq, Debug)
pub(all) enum QueryAdmission {
  /// Stored; this is now the freshest observation of the key.
  Accepted
  /// Discarded: an equal or newer generation already landed.
  DiscardedLate
  /// Discarded: it belongs to a revoked or superseded identity.
  DiscardedStaleEpoch
}

///|
pub struct ResourceCache {
  epoch : UInt64
  next_query_gen : UInt64
  priv entries : Map[ResourceKey, ResourceEntry]
  priv in_flight : Map[UInt64, ResourceKey]
  // The freshness high-water mark per key, kept apart from `entries` on
  // purpose: a write-triggered `invalidate` drops the observation but must not
  // forget which generation already landed, or the reply it superseded would be
  // admitted afterwards and repopulate the cache with older data.
  priv admitted_gen : Map[ResourceKey, UInt64]
}

///|
pub fn ResourceCache::new() -> ResourceCache {
  {
    epoch: 1UL,
    next_query_gen: 1UL,
    entries: Map([]),
    in_flight: Map([]),
    admitted_gen: Map([]),
  }
}

///|
pub fn ResourceCache::get(
  self : ResourceCache,
  key : ResourceKey,
) -> ResourceEntry? {
  self.entries.get(key)
}

///|
pub fn ResourceCache::length(self : ResourceCache) -> Int32 {
  self.entries.length()
}

///|
pub fn ResourceCache::in_flight_count(self : ResourceCache) -> Int32 {
  self.in_flight.length()
}

///|
/// Start a read. The ticket carries the counters the reply will be judged by.
pub fn ResourceCache::begin_query(
  self : ResourceCache,
  key : ResourceKey,
) -> (ResourceCache, QueryTicket) {
  let ticket = { key, query_gen: self.next_query_gen, epoch: self.epoch, }
  let in_flight = copy_map(self.in_flight)
  in_flight[ticket.query_gen] = key
  ({ ..self, next_query_gen: self.next_query_gen + 1UL, in_flight, }, ticket)
}

///|
/// Land a reply, or prove it may not land.
pub fn ResourceCache::admit(
  self : ResourceCache,
  ticket : QueryTicket,
  value~ : @json.Json,
  revision? : String,
) -> (ResourceCache, QueryAdmission) {
  // Both stamps are checked before anything is retired. A ticket this cache did
  // not issue must leave it exactly as it was: a rebuilt session under the same
  // identity reuses generations from one, so retiring first would let a dead
  // session's reply evict the live query holding that generation now.
  guard ticket.epoch == self.epoch else { return (self, DiscardedStaleEpoch) }
  guard self.in_flight.get(ticket.query_gen) == Some(ticket.key) else {
    return (self, DiscardedStaleEpoch)
  }
  // From here the ticket is this cache's own, so its in-flight record is retired
  // whether or not the value is still fresh enough to land.
  let in_flight = copy_map(self.in_flight)
  in_flight.remove(ticket.query_gen)
  let cleared = { ..self, in_flight, }
  if self.admitted_gen.get(ticket.key) is Some(landed) &&
    landed >= ticket.query_gen {
    return (cleared, DiscardedLate)
  }
  let entries = copy_map(self.entries)
  entries[ticket.key] = {
    key: ticket.key,
    query_gen: ticket.query_gen,
    epoch: ticket.epoch,
    revision,
    value: deep_copy_json(value),
  }
  let admitted_gen = copy_map(self.admitted_gen)
  admitted_gen[ticket.key] = ticket.query_gen
  ({ ..cleared, entries, admitted_gen, }, Accepted)
}

///|
/// Drop a single key, so a successful write can force a re-read.
pub fn ResourceCache::invalidate(
  self : ResourceCache,
  keys : Array[ResourceKey],
) -> ResourceCache {
  let entries = copy_map(self.entries)
  let admitted_gen = copy_map(self.admitted_gen)
  let barrier = self.next_query_gen - 1UL
  for key in keys {
    entries.remove(key)
    // Raise the freshness barrier past every ticket issued before this write, so
    // each of those replies is `DiscardedLate` when it lands. Dropping only the
    // entry would leave an in-flight read free to repopulate the key with data
    // the write has already superseded.
    let landed = self.admitted_gen.get(key).unwrap_or(0UL)
    admitted_gen[key] = if barrier > landed { barrier } else { landed }
  }
  { ..self, entries, admitted_gen, }
}

///|
/// Empty the cache and start a new identity epoch. The generation counter is
/// deliberately *not* reset: a reply issued before the clear can never win.
pub fn ResourceCache::clear_for_new_epoch(
  self : ResourceCache,
) -> ResourceCache {
  {
    // The one session generation counter lives here; `BindingSession` reads it
    // rather than keeping a second copy that could drift out of step.
    epoch: self.epoch + 1UL,
    next_query_gen: self.next_query_gen,
    entries: Map([]),
    in_flight: Map([]),
    // Safe to forget here, unlike on `invalidate`: every ticket issued before
    // this point carries the old epoch and is refused on that ground alone.
    admitted_gen: Map([]),
  }
}
