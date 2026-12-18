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
  /// The session this write was sent in was torn down -- identity switch or
  /// revocation -- before its reply could be accounted for.
  ScopeClosed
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
  /// The session generation this attempt was dispatched under. A reply stamped
  /// with an older generation belongs to a session that has since been torn
  /// down and must not settle anything.
  epoch : UInt64
  /// Latched the moment this write's outcome stops being knowable. Once true it
  /// is never cleared by a refusal -- only a decoded receipt clears it -- so no
  /// path can unlock the key for a fresh-key resubmit.
  outcome_uncertain : Bool
  /// Snapshots taken at freeze time, so a closed form or a swapped catalog
  /// cannot strip the recovery hints off an in-flight write.
  priv reconcile_ops : Array[String]
  priv conflict_codes : Array[String]
  request_seq : UInt64
  status : IntentStatus
  attempts : Int32
  priv canonical_json : @json.Json
  priv redacted_json : @json.Json
  priv transient_input : Bool
  priv replay_key : ReplayKey?
  /// Set when a receipt settled this intent.
  priv received_at_seq : UInt64?
}

///|
/// The exact bytes to send. Transport only -- never a snapshot, never a log.
pub fn FrozenIntent::canonical_json(self : FrozenIntent) -> @json.Json {
  // Copied out: the frozen arguments are what the key is bound to, so a caller
  // must not be able to edit them in place after the fact.
  deep_copy_json(self.canonical_json)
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
    "outcome_uncertain": Json::boolean(self.outcome_uncertain),
    "epoch": Json::string(self.epoch.to_string()),
    "input": deep_copy_json(self.redacted_json),
  })
}

///|
/// True when `code` is one of the conflict codes frozen with this intent.
pub fn FrozenIntent::is_conflict_code(
  self : FrozenIntent,
  code : String,
) -> Bool {
  self.conflict_codes.contains(code)
}

///|
/// The recovery hints frozen with this intent, copied out: the host must not be
/// able to edit what a reconciliation banner will be told to offer.
pub fn FrozenIntent::reconcile_ops(self : FrozenIntent) -> Array[String] {
  copy_array(self.reconcile_ops)
}

///|
/// The conflict codes frozen with this intent.
pub fn FrozenIntent::conflict_codes(self : FrozenIntent) -> Array[String] {
  copy_array(self.conflict_codes)
}

///|
/// The sequence of the receipt this intent committed with. `None` when it
/// settled without one -- refused, abandoned or reconciled by hand -- or has
/// not settled yet. Tells a receipt retention dropped apart from one that
/// never existed.
pub fn FrozenIntent::received_at_seq(self : FrozenIntent) -> UInt64? {
  self.received_at_seq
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
/// Ledger of the intents this session froze: every pending one, and settled
/// ones up to `SETTLED_RETENTION_LIMIT`.
pub struct IntentLedger {
  next_intent_id : UInt64
  next_request_seq : UInt64
  priv intents : Map[UInt64, FrozenIntent]
  /// Settled intents, oldest settlement first.
  priv settled_order : Array[UInt64]
}

///|
pub fn IntentLedger::new() -> IntentLedger {
  {
    next_intent_id: 1UL,
    next_request_seq: 1UL,
    intents: Map([]),
    settled_order: [],
  }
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
  scope~ : IntentScope,
) -> FrozenIntent? {
  for id in self.intent_ids() {
    guard self.intents.get(id) is Some(intent) else { continue }
    // Scoped: an intent frozen under a signed-out identity must never lock the
    // form for whoever signs in next.
    if intent.scope == scope &&
      intent.form_instance_id == form_instance_id &&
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
  redacted_json~ : @json.Json,
  base_revision~ : String?,
  submitted_edit_gen~ : UInt64,
  epoch~ : UInt64,
  replay_key~ : ReplayKey?,
  transient_input~ : Bool,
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
    epoch,
    outcome_uncertain: false,
    reconcile_ops: copy_array(contract.reconcile_ops),
    conflict_codes: copy_array(contract.conflict_codes),
    request_seq: self.next_request_seq,
    status: Prepared,
    attempts: 0,
    canonical_json: deep_copy_json(canonical_json),
    redacted_json: deep_copy_json(redacted_json),
    transient_input,
    replay_key,
    received_at_seq: None,
  }
  let intents = copy_map(self.intents)
  intents[intent.intent_id] = intent
  (
    {
      ..self,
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
/// Everything that can move an intent. Every legal `(status, event)` pair is
/// spelled out in `FrozenIntent::step`; anything missing from that table is
/// refused rather than silently applied, which is what keeps `settle`,
/// `resolve`, `switch_identity` and `revoke_access` from each inventing their
/// own rules about where an intent may go.
priv enum IntentEvent {
  /// Handed to the wire under `epoch`: the first dispatch, the bounded
  /// `idempotency.in_flight` retry, and the user's explicit replay all use this,
  /// because all three resend the identical frozen payload under the same key.
  Replay(epoch~ : UInt64)
  /// A receipt decoded. The only event that clears `outcome_uncertain`.
  Committed(received_at_seq~ : UInt64)
  /// The outcome stopped being knowable.
  OutcomeUncertain(reason~ : ReconcileReason)
  /// Refused on an optimistic-lock conflict.
  ConflictRefusal
  /// The key is bound to other arguments server-side.
  KeyCollision
  /// A definitive refusal that says the write did not happen.
  Refusal(code~ : String)
  /// An identity switch or a revocation tore down the session this was sent in.
  Quiesce(reason~ : ReconcileReason)
  /// A read proved the state; the user closed the item out.
  UserMarkReconciled
  /// The user gave up, releasing the pending-item lock.
  UserAbandon
}

///|
/// Apply one event. `None` means the pair is illegal and nothing moves.
///
/// The `outcome_uncertain` latch lives here rather than at the call sites: a
/// refusal or a conflict arriving on a write whose outcome is already unknown
/// keeps it in `PendingReconcile` instead of unlocking it, so there is no route
/// from "might have landed" to "safe to resubmit under a new key".
fn FrozenIntent::step(
  self : FrozenIntent,
  event : IntentEvent,
) -> FrozenIntent? {
  match (self.status, event) {
    (Prepared | InFlight | PendingReconcile(_) | KeyCollided, Replay(epoch~)) =>
      Some({ ..self, status: InFlight, epoch, attempts: self.attempts + 1, })
    (Prepared | InFlight, Committed(received_at_seq~)) =>
      Some({
        ..self,
        status: Succeeded,
        outcome_uncertain: false,
        received_at_seq: Some(received_at_seq),
      })
    (Prepared | InFlight, OutcomeUncertain(reason~)) =>
      Some({
        ..self,
        status: PendingReconcile(reason~),
        outcome_uncertain: !self.is_read(),
      })
    (Prepared | InFlight, Quiesce(reason~)) =>
      // A read has nothing at stake: close it out. A write that was already on
      // the wire may well have landed, so it keeps its key and gains a
      // reconciliation exit instead of being stranded in `Prepared`.
      if self.is_read() {
        Some({ ..self, status: Refused(code="binding.scope_closed"), })
      } else {
        Some({
          ..self,
          status: PendingReconcile(reason~),
          outcome_uncertain: true,
        })
      }
    (Prepared | InFlight, ConflictRefusal) =>
      Some({
        ..self,
        status: if self.outcome_uncertain {
          self.uncertain_status()
        } else {
          ConflictRefused
        },
      })
    (Prepared | InFlight, KeyCollision) =>
      Some({
        ..self,
        status: if self.outcome_uncertain {
          self.uncertain_status()
        } else {
          KeyCollided
        },
      })
    (Prepared | InFlight, Refusal(code~)) =>
      Some({
        ..self,
        status: if self.outcome_uncertain {
          self.uncertain_status()
        } else {
          Refused(code~)
        },
      })
    (PendingReconcile(_) | KeyCollided, UserMarkReconciled) =>
      Some({ ..self, status: Succeeded, outcome_uncertain: false, })
    (PendingReconcile(_) | KeyCollided, UserAbandon) =>
      Some({ ..self, status: Abandoned, })
    _ => None
  }
}

///|
/// Where an outcome-uncertain write stays no matter what else arrives.
fn FrozenIntent::uncertain_status(self : FrozenIntent) -> IntentStatus {
  match self.status {
    PendingReconcile(reason~) => PendingReconcile(reason~)
    _ =>
      PendingReconcile(
        reason=OutcomeUnknown(code="idempotency.outcome_unknown"),
      )
  }
}

///|
/// Apply an event to one intent. The ledger is returned unchanged when the id is
/// unknown or the transition is illegal.
fn IntentLedger::apply_event(
  self : IntentLedger,
  intent_id : UInt64,
  event : IntentEvent,
) -> IntentLedger {
  match self.intents.get(intent_id) {
    None => self
    Some(intent) =>
      match intent.step(event) {
        None => self
        Some(next) => {
          let ledger = if next.transient_input && !next.is_pending() {
            self.replace({ ..next, canonical_json: Json::null(), })
          } else {
            self.replace(next)
          }
          if intent.is_pending() && !next.is_pending() {
            let settled_order = copy_array(self.settled_order)
            settled_order.push(intent_id)
            { ..ledger, settled_order, }
          } else {
            ledger
          }
        }
      }
  }
}

///|
fn IntentLedger::clear_closed_input(
  self : IntentLedger,
  form_instance_id : UInt64,
) -> IntentLedger {
  let mut ledger = self
  for _, intent in self.intents {
    if intent.form_instance_id == form_instance_id &&
      intent.transient_input &&
      intent.is_pending() {
      ledger = ledger.replace({ ..intent, canonical_json: Json::null(), })
    }
  }
  ledger
}

///|
/// Sweep every live intent of `scope` when its session is torn down, so none is
/// left stranded in `Prepared` holding a form hostage.
fn IntentLedger::quiesce_scope(
  self : IntentLedger,
  scope~ : IntentScope,
  reason~ : ReconcileReason,
) -> (IntentLedger, Array[UInt64]) {
  let swept : Array[UInt64] = []
  let mut ledger = self
  for id in self.intent_ids() {
    guard self.intents.get(id) is Some(intent) else { continue }
    if intent.scope == scope && intent.status is (Prepared | InFlight) {
      ledger = ledger.apply_event(id, Quiesce(reason~))
      swept.push(id)
    }
  }
  (ledger, swept)
}
