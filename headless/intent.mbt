// IntentState: one logical write, frozen at submit.
//
// `FrozenIntent` holds the canonical JSON, the locked baseline revision and the
// minted key. `request_seq` and `intent_id` are session-wide monotonic counters
// that never reset -- not on an identity switch, not on a cache clear -- so a
// late reply can always be ordered against the state that issued it.

///|
/// The identity a write is issued under. A key is never reused across scopes.
#derive(Eq, Debug)
pub struct IntentScope {
  service_origin : String
  tenant : String
  subject : String
}

///|
pub fn IntentScope::new(
  service_origin~ : String,
  tenant~ : String,
  subject~ : String,
) -> IntentScope {
  { service_origin, tenant, subject, }
}

///|
/// Why an intent is frozen awaiting reconciliation.
#derive(Eq, Debug)
pub(all) enum ReconcileReason {
  /// The server said `write_outcome == "unknown"`.
  OutcomeUnknown(code~ : String)
  /// The response never arrived.
  ResponseLost
  /// The response arrived but did not decode against the output contract, so
  /// whether the write landed is unknown.
  OutputUndecodable
}

///|
/// Where one logical write stands.
#derive(Eq, Debug)
pub(all) enum IntentStatus {
  /// Frozen and ready to send.
  Prepared
  /// Handed to the transport.
  InFlight
  /// A receipt was recorded.
  Succeeded
  /// The server rejected it and said so definitively.
  Refused(code~ : String)
  /// Refused on an optimistic-lock conflict; awaiting the user's decision.
  ConflictRefused
  /// Outcome unknown. The key is frozen; no automatic retry, no new key.
  PendingReconcile(reason~ : ReconcileReason)
  /// The key is bound to different arguments server-side.
  KeyCollided
  /// The user explicitly gave up on it, releasing the pending-item lock.
  Abandoned
}

///|
/// A submitted write, frozen. `canonical_json` and the key are reachable only
/// through accessors documented as transport-only.
pub struct FrozenIntent {
  intent_id : UInt64
  form_instance_id : UInt64
  scope : IntentScope
  op_name : String
  contract_rev : String
  effect : @spec.Effect
  base_revision : String?
  /// The draft generation this submit froze. A later receipt may only
  /// re-baseline the draft while it still stands at this generation.
  submitted_edit_gen : UInt64
  request_seq : UInt64
  status : IntentStatus
  attempts : Int32
  priv canonical_json : @json.Json
  priv redacted_json : @json.Json
  priv replay_key : ReplayKey?
}

///|
/// The exact bytes to send. Transport only -- never a snapshot, never a log.
pub fn FrozenIntent::canonical_json(self : FrozenIntent) -> @json.Json {
  self.canonical_json
}

///|
/// The `Idempotency-Key` for this write. `None` for a `ReadOnly` operation.
pub fn FrozenIntent::replay_key(self : FrozenIntent) -> ReplayKey? {
  self.replay_key
}

///|
/// A redacted view of the frozen input, safe to log.
pub fn FrozenIntent::diagnostic(self : FrozenIntent) -> @json.Json {
  Json::object({
    "intent_id": Json::string(self.intent_id.to_string()),
    "op_name": Json::string(self.op_name),
    "contract_rev": Json::string(self.contract_rev),
    "request_seq": Json::string(self.request_seq.to_string()),
    "base_revision": match self.base_revision {
      Some(rev) => Json::string(rev)
      None => Json::null()
    },
    "keyed": Json::boolean(self.replay_key is Some(_)),
    "attempts": Json::number(self.attempts.to_double()),
    "input": self.redacted_json,
  })
}

///|
/// True when this intent is a read: no key, and a lost reply is just a retry.
pub fn FrozenIntent::is_read(self : FrozenIntent) -> Bool {
  self.effect is ReadOnly
}

///|
/// True when this intent still owns its key and must not be re-minted.
pub fn FrozenIntent::is_pending(self : FrozenIntent) -> Bool {
  match self.status {
    Prepared | InFlight | PendingReconcile(_) | KeyCollided => true
    Succeeded | Refused(_) | ConflictRefused | Abandoned => false
  }
}

///|
/// Ledger of every intent this session froze.
pub struct IntentLedger {
  next_intent_id : UInt64
  next_request_seq : UInt64
  priv intents : Map[UInt64, FrozenIntent]
}

///|
pub fn IntentLedger::new() -> IntentLedger {
  { next_intent_id: 1UL, next_request_seq: 1UL, intents: Map([]), }
}

///|
pub fn IntentLedger::get(
  self : IntentLedger,
  intent_id : UInt64,
) -> FrozenIntent? {
  self.intents.get(intent_id)
}

///|
pub fn IntentLedger::intent_ids(self : IntentLedger) -> Array[UInt64] {
  let out : Array[UInt64] = []
  for id, _ in self.intents {
    out.push(id)
  }
  out.sort()
  out
}

///|
/// The frozen intent blocking further submits of the same pending item, if any.
///
/// "The same pending item" is read as the originating form instance together
/// with the operation: an unrelated draft stays free to submit.
pub fn IntentLedger::blocking_intent(
  self : IntentLedger,
  form_instance_id~ : UInt64,
  op_name~ : String,
) -> FrozenIntent? {
  for id in self.intent_ids() {
    let intent = self.intents.get(id).unwrap()
    if intent.form_instance_id == form_instance_id &&
      intent.op_name == op_name &&
      intent.is_pending() {
      return Some(intent)
    }
  }
  None
}

///|
/// Freeze a new intent. The key is minted here and nowhere else, after
/// normalization has already succeeded.
fn IntentLedger::freeze(
  self : IntentLedger,
  form_instance_id~ : UInt64,
  scope~ : IntentScope,
  contract~ : OpContract,
  canonical_json~ : @json.Json,
  base_revision~ : String?,
  submitted_edit_gen~ : UInt64,
  replay_key~ : ReplayKey?,
) -> (IntentLedger, FrozenIntent) {
  let intent = {
    intent_id: self.next_intent_id,
    form_instance_id,
    scope,
    op_name: contract.op_name,
    contract_rev: contract.contract_rev,
    effect: contract.effect,
    base_revision,
    submitted_edit_gen,
    request_seq: self.next_request_seq,
    status: Prepared,
    attempts: 0,
    canonical_json,
    redacted_json: contract.redact(canonical_json),
    replay_key,
  }
  let intents = copy_map(self.intents)
  intents[intent.intent_id] = intent
  (
    {
      next_intent_id: self.next_intent_id + 1UL,
      next_request_seq: self.next_request_seq + 1UL,
      intents,
    },
    intent,
  )
}

///|
fn IntentLedger::replace(
  self : IntentLedger,
  intent : FrozenIntent,
) -> IntentLedger {
  let intents = copy_map(self.intents)
  intents[intent.intent_id] = intent
  { ..self, intents, }
}

///|
/// Record a status change. Returns the ledger unchanged for an unknown id.
fn IntentLedger::set_status(
  self : IntentLedger,
  intent_id : UInt64,
  status : IntentStatus,
) -> IntentLedger {
  match self.intents.get(intent_id) {
    None => self
    Some(intent) => self.replace({ ..intent, status, })
  }
}

///|
/// Count one more attempt under the *same* key.
fn IntentLedger::count_attempt(
  self : IntentLedger,
  intent_id : UInt64,
) -> IntentLedger {
  match self.intents.get(intent_id) {
    None => self
    Some(intent) =>
      self.replace({
        ..intent,
        attempts: intent.attempts + 1,
        status: InFlight,
      })
  }
}
