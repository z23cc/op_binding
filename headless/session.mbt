// BindingSession: the four states under one roof, plus the failure-recovery
// matrix of the tech plan (§5) as a single total transition.

///|
pub struct SessionConfig {
  /// How many times `idempotency.in_flight` may be retried under the same key
  /// before the user is asked. The host decides; no TTL is invented here.
  max_in_flight_retries : Int32
}

///|
pub fn SessionConfig::new(max_in_flight_retries~ : Int32 = 3) -> SessionConfig {
  { max_in_flight_retries, }
}

///|
/// What the transport observed for a submitted intent.
pub(all) enum ResponseSignal {
  /// A decoded success payload.
  Succeeded(
    output~ : @json.Json,
    revision~ : String?,
    invalidates~ : Array[ResourceKey],
  )
  /// A fault the server reported. `server_snapshot` feeds the conflict view.
  Faulted(fault~ : @spec.Fault, server_snapshot~ : ServerSnapshot?)
  /// The response never arrived (socket dropped, process killed, timeout).
  ResponseLost
  /// A response arrived but did not decode against the output contract.
  OutputDecodeFailed(errors~ : Array[@schema.FieldError])
}

///|
/// The settled position of one submit.
#derive(Eq, Debug)
pub(all) enum SettleDecision {
  /// A receipt was recorded at this sequence.
  Committed(received_at_seq~ : UInt64)
  /// Outcome unknown. Key frozen, no automatic retry, reconciliation offered.
  FrozenForReconcile(intent_id~ : UInt64, reconcile_ops~ : Array[String])
  /// Still processing server-side; may be retried under the same key.
  RetrySameKey(intent_id~ : UInt64, after_ms~ : Int32?)
  /// The retry budget for `idempotency.in_flight` is spent; ask the user.
  RetryBudgetExhausted(intent_id~ : UInt64)
  /// The key is bound to other arguments; the user must choose.
  KeyBoundToOtherArguments(intent_id~ : UInt64)
  /// Optimistic-lock conflict, pinned to the draft's current edit generation.
  RevisionConflict(intent_id~ : UInt64, conflict_edit_gen~ : UInt64)
  /// Field-level validation errors, mapped to pointers.
  FieldErrors(Array[@schema.FieldError])
  /// `401` / `403`: caches gone, in-flight cancelled, draft kept.
  AccessRevoked
  /// A definitive refusal that needs none of the above.
  Rejected(code~ : String)
  /// No such intent.
  UnknownIntent(intent_id~ : UInt64)
  /// The intent no longer owns its key, or belongs to a superseded identity:
  /// it settles nothing and clears nothing.
  StaleIntent(intent_id~ : UInt64)
}

///|
/// How the user resolved a frozen or key-bound intent.
#derive(Eq, Debug)
pub(all) enum ReconcileAction {
  /// Resend the identical frozen intent under the identical key.
  ReplaySameKey
  /// A read proved the state; close the item out.
  MarkReconciled
  /// Give up on it, releasing the pending-item lock so a new intent (and a new
  /// key) may be submitted.
  Abandon
}

///|
/// Outcome of a submit attempt.
pub(all) enum SubmitOutcome {
  Submitted(intent_id~ : UInt64)
  Blocked(BlockReason)
}

///|
/// One client session: one service origin and one identity at a time.
pub struct BindingSession {
  identity : IntentScope
  config : SessionConfig
  intents : IntentLedger
  receipts : ReceiptLedger
  resources : ResourceCache
  next_form_instance_id : UInt64
  priv keys : KeyMint
  priv drafts : Map[UInt64, DraftState]
}

///|
pub fn BindingSession::new(
  identity~ : IntentScope,
  keys~ : KeyMint,
  config~ : SessionConfig = SessionConfig::new(),
) -> BindingSession {
  {
    identity,
    config,
    intents: IntentLedger::new(),
    receipts: ReceiptLedger::new(),
    resources: ResourceCache::new(),
    next_form_instance_id: 1UL,
    keys,
    drafts: Map([]),
  }
}

///|
pub fn BindingSession::draft(
  self : BindingSession,
  form_instance_id : UInt64,
) -> DraftState? {
  self.drafts.get(form_instance_id)
}

///|
/// How many replay keys this session has minted. A submit blocked before the
/// mint leaves this untouched.
pub fn BindingSession::keys_issued_count(self : BindingSession) -> Int32 {
  self.keys.issued_count()
}

///|
pub fn BindingSession::open_form_ids(self : BindingSession) -> Array[UInt64] {
  let out : Array[UInt64] = []
  for id, _ in self.drafts {
    out.push(id)
  }
  out.sort()
  out
}

///|
/// Open a form instance, locking the operation description and the baseline
/// revision for as long as the form stays open.
pub fn BindingSession::open_form(
  self : BindingSession,
  contract~ : OpContract,
  base_revision? : String,
  values~ : Map[String, FieldDraft] = Map([]),
) -> (BindingSession, UInt64) {
  let form_instance_id = self.next_form_instance_id
  let draft = DraftState::new(
    form_instance_id~,
    contract~,
    base_revision?,
    values~,
  )
  let drafts = copy_map(self.drafts)
  drafts[form_instance_id] = draft
  (
    { ..self, drafts, next_form_instance_id: form_instance_id + 1UL, },
    form_instance_id,
  )
}

///|
pub fn BindingSession::close_form(
  self : BindingSession,
  form_instance_id : UInt64,
) -> BindingSession {
  let drafts = copy_map(self.drafts)
  drafts.remove(form_instance_id)
  { ..self, drafts, }
}

///|
/// Route a draft event to one form instance.
pub fn BindingSession::edit(
  self : BindingSession,
  form_instance_id : UInt64,
  event : DraftEvent,
) -> (BindingSession, Array[Effect]) {
  match self.drafts.get(form_instance_id) {
    None => (self, [Notice(SubmitBlocked(UnknownForm(form_instance_id~)))])
    Some(draft) => {
      let (next, effects) = draft.apply(event)
      (self.put_draft(next), effects)
    }
  }
}

///|
fn BindingSession::put_draft(
  self : BindingSession,
  draft : DraftState,
) -> BindingSession {
  let drafts = copy_map(self.drafts)
  drafts[draft.form_instance_id] = draft
  { ..self, drafts, }
}

///|
/// Freeze and submit one logical write.
///
/// Order is fixed: the draft's own baseline is injected (never the cache's
/// latest), required pointers are checked locally, the locked schema
/// normalizes and refines, and only then is a key minted.
pub fn BindingSession::submit(
  self : BindingSession,
  form_instance_id : UInt64,
) -> (BindingSession, SubmitOutcome, Array[Effect]) {
  guard self.drafts.get(form_instance_id) is Some(draft) else {
    return self.block(UnknownForm(form_instance_id~))
  }
  let contract = draft.contract()
  if self.receipts.halted() is Some(halted) {
    return self.block(ReceiptLedgerHalted(intent_id=halted.intent_id))
  }
  if self.intents.blocking_intent(form_instance_id~, op_name=contract.op_name)
    is Some(pending) {
    return self.block(ReconcileLockHeld(intent_id=pending.intent_id))
  }
  if draft.pending_conflict() is Some(_) {
    return self.block(PendingConflictUnresolved)
  }
  if draft.composing_pointers() is [pointer, ..] {
    return self.block(ComposingInProgress(pointer~))
  }
  let raw = match draft.to_input_json() {
    Err(errors) => return self.block(NormalizationFailed(errors))
    Ok(json) => json
  }
  let staged = match contract.revision_pointer {
    None => raw
    Some(pointer) =>
      match draft.base_revision {
        Some(revision) => set_at_pointer(raw, pointer, Json::string(revision))
        None =>
          if contract.is_required(pointer) {
            return self.block(RevisionBaselineMissing(pointer~))
          } else {
            raw
          }
      }
  }
  for pointer in contract.required_pointers() {
    // Only top-level pointers are pre-checked. Anything nested -- a required
    // field inside an array row or inside an omitted optional object -- is the
    // normalizing decoder's business, and it runs before the key is minted.
    if is_top_level_pointer(pointer) && json_at_pointer(staged, pointer) is None {
      return self.block(MissingRequiredField(pointer~))
    }
  }
  let canonical = match contract.normalize(staged) {
    Err(errors) => return self.block(NormalizationFailed(errors))
    Ok(json) => json
  }
  // A read carries no key; every independent logical write mints a fresh one.
  let (keys, replay_key) = if contract.effect is ReadOnly {
    (self.keys, None)
  } else {
    match self.keys.mint() {
      Err(fault) => return self.block(KeyMintFailed(fault))
      Ok((next_keys, key)) => (next_keys, Some(key))
    }
  }
  let (intents, intent) = self.intents.freeze(
    form_instance_id~,
    scope=self.identity,
    contract~,
    canonical_json=canonical,
    base_revision=draft.base_revision,
    submitted_edit_gen=draft.edit_gen,
    replay_key~,
  )
  (
    { ..self, keys, intents, },
    Submitted(intent_id=intent.intent_id),
    [SendIntent(intent_id=intent.intent_id)],
  )
}

///|
fn BindingSession::block(
  self : BindingSession,
  reason : BlockReason,
) -> (BindingSession, SubmitOutcome, Array[Effect]) {
  (self, Blocked(reason), [Notice(SubmitBlocked(reason))])
}

///|
/// Settle a submitted intent against what the transport observed. This is the
/// whole failure-recovery matrix; every branch is reachable from here.
pub fn BindingSession::settle(
  self : BindingSession,
  intent_id : UInt64,
  signal : ResponseSignal,
) -> (BindingSession, SettleDecision, Array[Effect]) {
  guard self.intents.get(intent_id) is Some(intent) else {
    return (self, UnknownIntent(intent_id~), [])
  }
  // A key is only ever used inside the scope that minted it, so a reply
  // addressed to a superseded identity settles nothing -- and in particular
  // does not clear the caches the new identity has since filled.
  guard intent.scope == self.identity else {
    return (self, StaleIntent(intent_id~), [Notice(AccessRevoked)])
  }
  // Only an intent that still owns its key may be settled; a duplicate reply
  // for an already-settled write must not record a second receipt.
  guard intent.is_pending() else { return (self, StaleIntent(intent_id~), []) }
  match signal {
    Succeeded(output~, revision~, invalidates~) =>
      self.commit(intent, output, revision, invalidates)
    // A write whose reply will not decode has an unknown outcome: it must not
    // land in a state that permits a resubmit under a fresh key.
    OutputDecodeFailed(errors~) =>
      if intent.is_read() {
        (
          self.with_intents(
            self.intents.set_status(
              intent_id,
              Refused(code="internal.output_contract"),
            ),
          ),
          FieldErrors(errors),
          [],
        )
      } else {
        self.freeze_for_reconcile(intent, OutputUndecodable)
      }
    ResponseLost =>
      if intent.is_read() {
        (
          self.with_intents(
            self.intents.set_status(
              intent_id,
              Refused(code="transport.response_lost"),
            ),
          ),
          Rejected(code="transport.response_lost"),
          [],
        )
      } else {
        self.freeze_for_reconcile(intent, ResponseLost)
      }
    Faulted(fault~, server_snapshot~) =>
      self.settle_fault(intent, fault, server_snapshot)
  }
}

///|
fn BindingSession::settle_fault(
  self : BindingSession,
  intent : FrozenIntent,
  fault : @spec.Fault,
  server_snapshot : ServerSnapshot?,
) -> (BindingSession, SettleDecision, Array[Effect]) {
  let intent_id = intent.intent_id
  // Still processing: the same key may be retried, bounded, while the identity
  // and the frozen arguments are unchanged by construction.
  if fault.code == "idempotency.in_flight" {
    if intent.attempts >= self.config.max_in_flight_retries {
      return (
        self.with_intents(
          self.intents.set_status(
            intent_id,
            PendingReconcile(reason=OutcomeUnknown(code=fault.code)),
          ),
        ),
        RetryBudgetExhausted(intent_id~),
        [
          Notice(
            ReconcilePending(
              op_name=intent.op_name,
              reconcile_ops=fault.suggested_ops,
            ),
          ),
        ],
      )
    }
    return (
      self.with_intents(self.intents.count_attempt(intent_id)),
      RetrySameKey(intent_id~, after_ms=fault.retry_after_ms),
      [ReplayIntent(intent_id~, after_ms=fault.retry_after_ms)],
    )
  }
  // The key is already bound to other arguments: stop, and make the user pick
  // between restoring the original submit and starting a brand new intent.
  if fault.code == "idempotency.digest_mismatch" {
    return (
      self.with_intents(self.intents.set_status(intent_id, KeyCollided)),
      KeyBoundToOtherArguments(intent_id~),
      [Notice(KeyBoundToOtherArguments(op_name=intent.op_name))],
    )
  }
  if fault.category is (Unauthorized | Forbidden) {
    // A 401 / 403 is a definitive "this write did not happen". Settling the
    // intent releases the pending-item lock, so the form works again once the
    // user re-authenticates instead of staying frozen for good.
    let session = self.with_intents(
      self.intents.set_status(intent_id, Refused(code=fault.code)),
    )
    return session.revoke_access()
  }
  // `outcome_unknown`, `settle_failed`, and a write-path `output_contract`
  // violation all arrive as `write_outcome == "unknown"`.
  if fault.write_outcome is Unknown {
    return self.freeze_for_reconcile_with_ops(
      intent,
      OutcomeUnknown(code=fault.code),
      if fault.suggested_ops.length() > 0 {
        fault.suggested_ops
      } else {
        self.reconcile_ops_of(intent)
      },
    )
  }
  if self.contract_of(intent) is Some(contract) &&
    contract.is_conflict_code(fault.code) {
    let session = self.with_intents(
      self.intents.set_status(intent_id, ConflictRefused),
    )
    let snapshot = server_snapshot.unwrap_or(
      ServerSnapshot::new(values=Map([])),
    )
    let (session, effects) = session.edit(
      intent.form_instance_id,
      ConflictDetected(intent_id=Some(intent_id), server_snapshot=snapshot),
    )
    let edit_gen = match session.draft(intent.form_instance_id) {
      Some(draft) => draft.edit_gen
      None => 0UL
    }
    return (
      session,
      RevisionConflict(intent_id~, conflict_edit_gen=edit_gen),
      effects,
    )
  }
  if fault.field_errors.length() > 0 {
    let effects : Array[Effect] = [Notice(ValidationFailed(fault.field_errors))]
    for error in fault.field_errors {
      effects.push(FocusField(pointer=error.pointer))
    }
    return (
      self.with_intents(
        self.intents.set_status(intent.intent_id, Refused(code=fault.code)),
      ),
      FieldErrors(fault.field_errors),
      effects,
    )
  }
  (
    self.with_intents(
      self.intents.set_status(intent_id, Refused(code=fault.code)),
    ),
    Rejected(code=fault.code),
    [],
  )
}

///|
fn BindingSession::commit(
  self : BindingSession,
  intent : FrozenIntent,
  output : @json.Json,
  revision : String?,
  invalidates : Array[ResourceKey],
) -> (BindingSession, SettleDecision, Array[Effect]) {
  let (receipts, record) = self.receipts.record(
    intent_id=intent.intent_id,
    op_name=intent.op_name,
    contract_rev=intent.contract_rev,
    decoded_output=output,
  )
  // The receipt is never written into `ResourceCache`; the stale keys are
  // dropped and re-read instead, so a replayed receipt cannot overwrite a
  // newer observation.
  let resources = self.resources.invalidate(invalidates)
  let session = {
    ..self,
    receipts,
    resources,
    intents: self.intents.set_status(intent.intent_id, Succeeded),
  }
  let session = match session.drafts.get(intent.form_instance_id) {
    None => session
    // Only the submit the user is still looking at may re-baseline their draft.
    // If they kept typing, or the draft has already absorbed a newer revision,
    // both the text and the baseline stay exactly where they are -- otherwise a
    // reply in flight would clear `dirty` under them and the next background
    // refresh would overwrite what they typed.
    Some(draft) =>
      if draft.edit_gen == intent.submitted_edit_gen &&
        draft.base_revision == intent.base_revision {
        session.put_draft(
          draft.settle_submitted(
            revision=match revision {
              Some(_) => revision
              None => draft.base_revision
            },
          ),
        )
      } else {
        session
      }
  }
  let effects : Array[Effect] = []
  if invalidates.length() > 0 {
    effects.push(RefetchResources(invalidates))
  }
  (session, Committed(received_at_seq=record.received_at_seq), effects)
}

///|
fn BindingSession::freeze_for_reconcile(
  self : BindingSession,
  intent : FrozenIntent,
  reason : ReconcileReason,
) -> (BindingSession, SettleDecision, Array[Effect]) {
  self.freeze_for_reconcile_with_ops(
    intent,
    reason,
    self.reconcile_ops_of(intent),
  )
}

///|
fn BindingSession::freeze_for_reconcile_with_ops(
  self : BindingSession,
  intent : FrozenIntent,
  reason : ReconcileReason,
  reconcile_ops : Array[String],
) -> (BindingSession, SettleDecision, Array[Effect]) {
  (
    self.with_intents(
      self.intents.set_status(intent.intent_id, PendingReconcile(reason~)),
    ),
    FrozenForReconcile(intent_id=intent.intent_id, reconcile_ops~),
    [Notice(ReconcilePending(op_name=intent.op_name, reconcile_ops~))],
  )
}

///|
fn BindingSession::reconcile_ops_of(
  self : BindingSession,
  intent : FrozenIntent,
) -> Array[String] {
  match self.contract_of(intent) {
    Some(contract) => contract.reconcile_ops
    None => []
  }
}

///|
fn BindingSession::contract_of(
  self : BindingSession,
  intent : FrozenIntent,
) -> OpContract? {
  match self.drafts.get(intent.form_instance_id) {
    Some(draft) => Some(draft.contract())
    None => None
  }
}

///|
fn BindingSession::with_intents(
  self : BindingSession,
  intents : IntentLedger,
) -> BindingSession {
  { ..self, intents, }
}

///|
/// Resolve a frozen or key-bound intent. These are the only exits: without one
/// of them a pending item stays locked forever, by design.
pub fn BindingSession::resolve(
  self : BindingSession,
  intent_id : UInt64,
  action : ReconcileAction,
) -> (BindingSession, Array[Effect]) {
  guard self.intents.get(intent_id) is Some(intent) else { return (self, []) }
  // These are exits from a frozen item only. A settled or abandoned intent has
  // no key left to replay, and reviving one would issue the write twice.
  guard intent.status is (PendingReconcile(_) | KeyCollided) else {
    return (self, [Notice(StaleReconcileIgnored(intent_id~))])
  }
  match action {
    // Replaying must stay inside the scope that minted the key: a key is never
    // reused across identities.
    ReplaySameKey =>
      if intent.scope != self.identity {
        (self, [Notice(AccessRevoked)])
      } else {
        (
          self.with_intents(self.intents.count_attempt(intent_id)),
          [ReplayIntent(intent_id~, after_ms=None)],
        )
      }
    MarkReconciled =>
      (self.with_intents(self.intents.set_status(intent_id, Succeeded)), [])
    Abandon =>
      (self.with_intents(self.intents.set_status(intent_id, Abandoned)), [])
  }
}

///|
/// Record that a historical receipt would not decode: keep the original record,
/// halt further writes and route the user to reconciliation. No re-keying.
pub fn BindingSession::halt_on_receipt_decode_failure(
  self : BindingSession,
  intent_id~ : UInt64,
  raw_payload~ : @json.Json,
  errors~ : Array[@schema.FieldError],
) -> (BindingSession, Array[Effect]) {
  let op_name = match self.intents.get(intent_id) {
    Some(intent) => intent.op_name
    None => ""
  }
  let receipts = self.receipts.halt_on_decode_failure(
    intent_id~,
    op_name~,
    raw_payload~,
    errors~,
  )
  // The first halt wins, so the notice must name the record reconciliation is
  // actually pointed at -- not this call's intent, whose payload was dropped.
  let halted_id = match receipts.halted() {
    Some(halt) => halt.intent_id
    None => intent_id
  }
  ({ ..self, receipts, }, [Notice(ReceiptDecodeHalted(intent_id=halted_id))])
}

///|
/// Start a resource read under the current identity.
pub fn BindingSession::begin_query(
  self : BindingSession,
  op_name~ : String,
  canonical_query~ : String = "",
) -> (BindingSession, QueryTicket) {
  let key = self.identity.resource_key(op_name~, canonical_query~)
  let (resources, ticket) = self.resources.begin_query(key)
  ({ ..self, resources, }, ticket)
}

///|
/// Land a resource read. Late and cross-epoch replies are discarded, so an old
/// reply can never overwrite a newer view or steal focus.
pub fn BindingSession::apply_query_response(
  self : BindingSession,
  ticket : QueryTicket,
  value~ : @json.Json,
  revision? : String,
) -> (BindingSession, QueryAdmission, Array[Effect]) {
  let (resources, admission) = self.resources.admit(ticket, value~, revision?)
  let effects : Array[Effect] = match admission {
    Accepted => []
    DiscardedLate | DiscardedStaleEpoch =>
      [Notice(StaleResponseDiscarded(op_name=ticket.key.op_name))]
  }
  ({ ..self, resources, }, admission, effects)
}

///|
/// Switch identity or tenant: every cached observation goes, in-flight requests
/// are cancelled, and open drafts are kept so no typing is lost.
pub fn BindingSession::switch_identity(
  self : BindingSession,
  identity : IntentScope,
) -> (BindingSession, Array[Effect]) {
  if identity == self.identity {
    return (self, [])
  }
  (
    { ..self, identity, resources: self.resources.clear_for_new_epoch(), },
    [CancelInFlight, ClearResources, Notice(AccessRevoked)],
  )
}

///|
/// A `401` / `403`, or a local revocation event: same treatment, identity kept.
pub fn BindingSession::revoke_access(
  self : BindingSession,
) -> (BindingSession, SettleDecision, Array[Effect]) {
  (
    { ..self, resources: self.resources.clear_for_new_epoch(), },
    AccessRevoked,
    [CancelInFlight, ClearResources, Notice(AccessRevoked)],
  )
}

///|
/// Invalidate resource keys a write is declared to affect, and ask for a re-read.
pub fn BindingSession::invalidate_resources(
  self : BindingSession,
  keys : Array[ResourceKey],
) -> (BindingSession, Array[Effect]) {
  (
    { ..self, resources: self.resources.invalidate(keys), },
    [RefetchResources(keys)],
  )
}

///|
fn is_top_level_pointer(pointer : String) -> Bool {
  pointer.has_prefix("/") && !pointer[1:].contains("/")
}

///|
fn json_at_pointer(root : @json.Json, pointer : String) -> @json.Json? {
  let mut node = root
  guard pointer.has_prefix("/") else { return None }
  for token in pointer[1:].split("/") {
    let key = unescape_pointer_token(token.to_owned())
    guard node is Object(fields) else { return None }
    guard fields.get(key) is Some(child) else { return None }
    node = child
  }
  Some(node)
}

///|
fn set_at_pointer(
  root : @json.Json,
  pointer : String,
  value : @json.Json,
) -> @json.Json {
  guard root is Object(fields) else { return root }
  let out : Map[String, @json.Json] = Map([])
  for key, existing in fields {
    out[key] = existing
  }
  let mut cursor = out
  let tokens : Array[String] = []
  for token in pointer[1:].split("/") {
    tokens.push(unescape_pointer_token(token.to_owned()))
  }
  for index, token in tokens {
    if index == tokens.length() - 1 {
      cursor[token] = value
      break
    }
    let child : Map[String, @json.Json] = Map([])
    match cursor.get(token) {
      Some(Object(existing)) =>
        for k, v in existing {
          child[k] = v
        }
      _ => ()
    }
    cursor[token] = Json::object(child)
    cursor = child
  }
  Json::object(out)
}
