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
/// The one session generation counter, advanced by `switch_identity` and
/// `revoke_access`. It is read from `ResourceCache` rather than duplicated, so
/// the cache and the intents can never disagree about which session they are in.
pub fn BindingSession::session_epoch(self : BindingSession) -> UInt64 {
  self.resources.epoch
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
  let intents = self.intents.clear_closed_input(form_instance_id)
  { ..self, drafts, intents, }.enforce_retention()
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
  write_only~ : Map[String, String] = Map([]),
) -> (BindingSession, SubmitOutcome, Array[Effect]) {
  guard self.drafts.get(form_instance_id) is Some(draft) else {
    return self.block(UnknownForm(form_instance_id~))
  }
  let contract = draft.contract()
  // A halt stops writes, never reads: the reconciliation queries the user needs
  // in order to clear the halt must stay available.
  if !(contract.effect is ReadOnly) &&
    self.receipts.halted_for(self.identity) is Some(halted) {
    return self.block(ReceiptLedgerHalted(intent_id=halted.intent_id))
  }
  if self.intents.blocking_intent(
      form_instance_id~,
      op_name=contract.op_name,
      scope=self.identity,
    )
    is Some(pending) {
    return self.block(ReconcileLockHeld(intent_id=pending.intent_id))
  }
  if draft.pending_conflict() is Some(_) {
    return self.block(PendingConflictUnresolved)
  }
  if draft.composing_pointers() is [pointer, ..] {
    return self.block(ComposingInProgress(pointer~))
  }
  if contract.revision_pointer is Some(pointer) &&
    draft.base_revision is None &&
    contract.is_required(pointer) {
    return self.block(RevisionBaselineMissing(pointer~))
  }
  // Stage the isolated values on a temporary draft. The live draft keeps its
  // generation and never holds plaintext, even if validation blocks submit.
  let mut staged_draft = draft
  for pointer, text in write_only {
    if contract.is_write_only(pointer) && contract.schema_at(pointer) is Some(_) {
      staged_draft = staged_draft.apply(
          CompositionCancel(pointer~, value=RawText(text)),
        ).0
    }
  }
  let staged = match staged_draft.staged_input_json() {
    Err(errors) => return self.block(NormalizationFailed(errors))
    Ok(json) => json
  }
  for pointer in contract.required_pointers() {
    // Only top-level pointers are pre-checked. Anything nested -- a required
    // field inside an array row or inside an omitted optional object -- is the
    // normalizing decoder's business, and it runs before the key is minted.
    if is_top_level_pointer(pointer) && json_at_pointer(staged, pointer) is None {
      return self.block(MissingRequiredField(pointer~))
    }
  }
  let (canonical, redacted) = match contract.normalize_and_redact(staged) {
    Err(errors) => return self.block(NormalizationFailed(errors))
    Ok(pair) => pair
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
    redacted_json=redacted,
    base_revision=draft.base_revision,
    submitted_edit_gen=draft.edit_gen,
    epoch=self.session_epoch(),
    replay_key~,
    transient_input=!write_only.is_empty(),
  )
  (
    { ..self, keys, intents, }.enforce_retention(),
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
  let (session, decision, effects) = self.settle_reply(intent_id, signal)
  (session.enforce_retention(), decision, effects)
}

///|
fn BindingSession::settle_reply(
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
    return (
      self,
      StaleIntent(intent_id~),
      [Notice(StaleResponseDiscarded(op_name=intent.op_name))],
    )
  }
  // A reply stamped with an older session generation belongs to a session that
  // has since been torn down by a switch or a revocation; it settles nothing and
  // clears nothing.
  guard intent.epoch == self.session_epoch() else {
    return (
      self,
      StaleIntent(intent_id~),
      [Notice(StaleResponseDiscarded(op_name=intent.op_name))],
    )
  }
  // Only a live attempt may be settled: a duplicate reply for a settled write
  // must not record a second receipt, and a late `in_flight` must not revive an
  // intent that is already frozen for reconciliation.
  guard intent.status is (Prepared | InFlight) else {
    return (self, StaleIntent(intent_id~), [])
  }
  match signal {
    Succeeded(output~, revision~, invalidates~) =>
      self.commit(intent, output, revision, invalidates)
    // A write whose reply will not decode has an unknown outcome: it must not
    // land in a state that permits a resubmit under a fresh key.
    OutputDecodeFailed(errors~) =>
      if intent.is_read() {
        (
          self.step(intent_id, Refusal(code="internal.output_contract")),
          FieldErrors(errors),
          [],
        )
      } else {
        self.freeze_for_reconcile(intent, OutputUndecodable)
      }
    ResponseLost =>
      if intent.is_read() {
        (
          self.step(intent_id, Refusal(code="transport.response_lost")),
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
  // Highest priority, ahead of `in_flight` and ahead of 401/403: once a write's
  // outcome is unknown it stays frozen on its own key. A revocation arriving
  // here still clears the caches, but it may not unlock the intent to `Refused`
  // and nothing may auto-replay it -- either would open the door to a
  // fresh-key double write.
  if !intent.is_read() &&
    (fault.write_outcome is Unknown || intent.outcome_uncertain) {
    let reason = if fault.write_outcome is Unknown {
      OutcomeUnknown(code=fault.code)
    } else {
      OutcomeUnknown(code="idempotency.outcome_unknown")
    }
    let ops = if fault.suggested_ops.length() > 0 {
      fault.suggested_ops
    } else {
      intent.reconcile_ops
    }
    let (session, decision, frozen_effects) = self.freeze_for_reconcile_with_ops(
      intent, reason, ops,
    )
    if fault.category is (Unauthorized | Forbidden) {
      let (revoked, _, revoke_effects) = session.revoke_access()
      return (revoked, decision, revoke_effects + frozen_effects)
    }
    return (session, decision, frozen_effects)
  }
  // Still processing: the same key may be retried, bounded, while the identity
  // and the frozen arguments are unchanged by construction.
  if fault.code == "idempotency.in_flight" {
    if intent.attempts >= self.config.max_in_flight_retries {
      let ops = if fault.suggested_ops.length() > 0 {
        fault.suggested_ops
      } else {
        intent.reconcile_ops
      }
      return (
        self.step(
          intent_id,
          OutcomeUncertain(reason=OutcomeUnknown(code=fault.code)),
        ),
        RetryBudgetExhausted(intent_id~),
        [Notice(ReconcilePending(op_name=intent.op_name, reconcile_ops=ops))],
      )
    }
    return (
      self.step(intent_id, Replay(epoch=self.session_epoch())),
      RetrySameKey(intent_id~, after_ms=fault.retry_after_ms),
      [ReplayIntent(intent_id~, after_ms=fault.retry_after_ms)],
    )
  }
  // The key is already bound to other arguments: stop, and make the user pick
  // between restoring the original submit and starting a brand new intent.
  if fault.code == "idempotency.digest_mismatch" {
    return (
      self.step(intent_id, KeyCollision),
      KeyBoundToOtherArguments(intent_id~),
      [Notice(KeyBoundToOtherArguments(op_name=intent.op_name))],
    )
  }
  if fault.category is (Unauthorized | Forbidden) {
    // For a write whose outcome is *known* -- and the uncertain case returned
    // above -- a 401 / 403 says it did not happen, so settling the intent
    // releases the pending-item lock and the form works again after a re-login.
    let session = self.step(intent_id, Refusal(code=fault.code))
    return session.revoke_access()
  }
  // The conflict codes are read off the frozen intent, not off a live draft, so
  // closing the form mid-flight cannot change how its reply is classified.
  if intent.is_conflict_code(fault.code) {
    let session = self.step(intent_id, ConflictRefusal)
    // If the submitting form was already closed, there is no draft to attach a
    // conflict banner to; do not emit a spurious `SubmitBlocked(UnknownForm)`.
    guard session.drafts.contains(intent.form_instance_id) else {
      return (session, RevisionConflict(intent_id~, conflict_edit_gen=0UL), [])
    }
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
    // Moving focus mid-composition would tear down the candidate window, and a
    // pointer that addresses nothing has no control to move to. The errors are
    // still reported either way.
    let composing = match self.drafts.get(intent.form_instance_id) {
      Some(draft) => draft.is_composing()
      None => false
    }
    if !composing {
      for error in fault.field_errors {
        if is_pointer(error.pointer) {
          effects.push(FocusField(pointer=error.pointer))
        }
      }
    }
    return (
      self.step(intent_id, Refusal(code=fault.code)),
      FieldErrors(fault.field_errors),
      effects,
    )
  }
  (
    self.step(intent_id, Refusal(code=fault.code)),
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
    scope=intent.scope,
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
    intents: self.intents.apply_event(
      intent.intent_id,
      Committed(received_at_seq=record.received_at_seq),
    ),
  }
  let session = match session.drafts.get(intent.form_instance_id) {
    None => session
    // Only the submit the user is still looking at may re-baseline their draft.
    // If they kept typing, or the draft has already absorbed a newer revision,
    // both the text and the baseline stay exactly where they are -- otherwise a
    // reply in flight would clear `dirty` under them and the next background
    // refresh would overwrite what they typed.
    Some(draft) =>
      if draft.matches_submit(intent) {
        session.put_draft(
          draft.settle_submitted(
            revision=match revision {
              Some(_) => revision
              None => draft.base_revision
            },
            received_at_seq=record.received_at_seq,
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
fn DraftState::matches_submit(self : DraftState, intent : FrozenIntent) -> Bool {
  self.edit_gen == intent.submitted_edit_gen &&
  self.base_revision == intent.base_revision
}

///|
fn BindingSession::freeze_for_reconcile(
  self : BindingSession,
  intent : FrozenIntent,
  reason : ReconcileReason,
) -> (BindingSession, SettleDecision, Array[Effect]) {
  self.freeze_for_reconcile_with_ops(intent, reason, intent.reconcile_ops)
}

///|
fn BindingSession::freeze_for_reconcile_with_ops(
  self : BindingSession,
  intent : FrozenIntent,
  reason : ReconcileReason,
  reconcile_ops : Array[String],
) -> (BindingSession, SettleDecision, Array[Effect]) {
  (
    self.step(intent.intent_id, OutcomeUncertain(reason~)),
    FrozenForReconcile(intent_id=intent.intent_id, reconcile_ops~),
    [Notice(ReconcilePending(op_name=intent.op_name, reconcile_ops~))],
  )
}

///|
fn BindingSession::step(
  self : BindingSession,
  intent_id : UInt64,
  event : IntentEvent,
) -> BindingSession {
  { ..self, intents: self.intents.apply_event(intent_id, event), }
}

///|
/// Resolve a frozen or key-bound intent. These are the only exits: without one
/// of them a pending item stays locked forever, by design.
pub fn BindingSession::resolve(
  self : BindingSession,
  intent_id : UInt64,
  action : ReconcileAction,
  reconciled_snapshot? : ServerSnapshot,
) -> (BindingSession, Array[Effect]) {
  let (session, effects) = self.apply_resolution(
    intent_id, action, reconciled_snapshot,
  )
  (session.enforce_retention(), effects)
}

///|
fn BindingSession::apply_resolution(
  self : BindingSession,
  intent_id : UInt64,
  action : ReconcileAction,
  reconciled_snapshot : ServerSnapshot?,
) -> (BindingSession, Array[Effect]) {
  guard self.intents.get(intent_id) is Some(intent) else { return (self, []) }
  // These are exits from a frozen item only. A settled or abandoned intent has
  // no key left to replay, and reviving one would issue the write twice.
  guard intent.status is (PendingReconcile(_) | KeyCollided) else {
    return (self, [Notice(StaleReconcileIgnored(intent_id~))])
  }
  // Every exit, not just the replay, is scoped: a key is never reused across
  // identities, and another identity must not be able to close out or abandon
  // this one's items.
  guard intent.scope == self.identity else {
    return (self, [Notice(StaleReconcileIgnored(intent_id~))])
  }
  match action {
    ReplaySameKey =>
      // An undecodable receipt means the client cannot read what the server
      // already told it; resending on top of that is exactly the double write
      // the halt exists to prevent.
      if self.receipts.is_halted_for(self.identity) ||
        (
          intent.transient_input &&
          !self.drafts.contains(intent.form_instance_id)
        ) {
        (self, [Notice(StaleReconcileIgnored(intent_id~))])
      } else {
        (
          // Re-stamped to the current generation: this is a fresh attempt sent
          // now, so its reply must be settleable rather than rejected as stale.
          self.step(intent_id, Replay(epoch=self.session_epoch())),
          [ReplayIntent(intent_id~, after_ms=None)],
        )
      }
    MarkReconciled => {
      let session = self.step(intent_id, UserMarkReconciled)
      if reconciled_snapshot is Some(snapshot) &&
        session.draft(intent.form_instance_id) is Some(draft) &&
        draft.matches_submit(intent) {
        let revision = snapshot.revision.filter(value => value != "")
        if revision is Some(_) || draft.contract().revision_pointer is None {
          let baseline = if revision is Some(_) {
            revision
          } else {
            draft.base_revision
          }
          return (
            session.put_draft(draft.reload_snapshot(snapshot, baseline)),
            [],
          )
        }
      }
      (session, [])
    }
    Abandon => (self.step(intent_id, UserAbandon), [])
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
  // A receipt belongs to the identity whose intent produced it. One that names
  // another identity's intent -- or one whose owner can no longer be proved
  // because retention dropped both the intent and its receipt -- may not latch
  // a halt here: it would lock this user out over a payload that may not be
  // theirs.
  let op_name = match self.issued_owner(intent_id) {
    Some((scope, op_name)) if scope == self.identity => op_name
    Some((_, op_name)) =>
      return (self, [Notice(StaleResponseDiscarded(op_name~))])
    None =>
      // Nothing is latched or frozen. A halt this identity already holds is
      // still the one reconciliation points at, so the notice keeps naming it.
      return match self.receipts.halted_for(self.identity) {
        Some(halt) =>
          (self, [Notice(ReceiptDecodeHalted(intent_id=halt.intent_id))])
        None => (self, [Notice(StaleResponseDiscarded(op_name=""))])
      }
  }
  let receipts = self.receipts.halt_on_decode_failure(
    intent_id~,
    op_name~,
    scope=self.identity,
    raw_payload~,
    errors~,
  )
  // An undecodable receipt leaves this write's outcome unknown, so the intent
  // itself is frozen for reconciliation rather than left floating with a key no
  // exit reaches.
  let session = {
    ..self,
    receipts,
    intents: self.intents.apply_event(
      intent_id,
      OutcomeUncertain(reason=OutputUndecodable),
    ),
  }
  // The first halt of an identity wins, so the notice must name the record
  // reconciliation is pointed at -- not this call's intent, whose payload was
  // dropped on the floor.
  let halted_id = match receipts.halted_for(self.identity) {
    Some(halt) => halt.intent_id
    None => intent_id
  }
  (session, [Notice(ReceiptDecodeHalted(intent_id=halted_id))])
}

///|
/// The identity and operation an issued intent belongs to, read from the intent
/// or, once retention has evicted it, from its receipt. `None` when neither is
/// left: ownership is then unknown and callers must refuse, not assume it is
/// the current identity's.
fn BindingSession::issued_owner(
  self : BindingSession,
  intent_id : UInt64,
) -> (IntentScope, String)? {
  match self.intents.get(intent_id) {
    Some(intent) => Some((intent.scope, intent.op_name))
    None =>
      self.receipts.by_intent
      .get(intent_id)
      .map(record => (record.scope, record.op_name))
  }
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
  // A ticket cut for another identity never lands, whatever its generation says:
  // the cache is partitioned per identity and must stay that way.
  if ticket.key.service_origin != self.identity.service_origin ||
    ticket.key.tenant != self.identity.tenant ||
    ticket.key.subject != self.identity.subject {
    return (
      self,
      DiscardedStaleEpoch,
      [Notice(StaleResponseDiscarded(op_name=ticket.key.op_name))],
    )
  }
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
  // Sweep the outgoing identity's live intents before leaving. Without this an
  // intent stranded in `Prepared` could neither be settled (its generation is
  // gone) nor resolved (it is not frozen), and would lock that form for good if
  // the user ever signed back in.
  let (intents, _) = self.intents.quiesce_scope(
    scope=self.identity,
    reason=ScopeClosed,
  )
  (
    {
      ..self,
      identity,
      intents,
      resources: self.resources.clear_for_new_epoch(),
    }.enforce_retention(),
    [CancelInFlight, ClearResources, Notice(AccessRevoked)],
  )
}

///|
/// A `401` / `403`, or a local revocation event: same treatment, identity kept.
pub fn BindingSession::revoke_access(
  self : BindingSession,
) -> (BindingSession, SettleDecision, Array[Effect]) {
  // Everything this identity still had on the wire is now unaccountable: reads
  // are closed out, writes keep their keys and gain a reconciliation exit. None
  // may be left in `Prepared`, which no exit reaches.
  let (intents, _) = self.intents.quiesce_scope(
    scope=self.identity,
    reason=ScopeClosed,
  )
  (
    { ..self, intents, resources: self.resources.clear_for_new_epoch(), }.enforce_retention(),
    AccessRevoked,
    [CancelInFlight, ClearResources, Notice(AccessRevoked)],
  )
}

///|
/// Clear the receipt halt for the current identity once the user has reconciled
/// the undecodable record. The record is archived, not dropped, and writes may
/// flow again -- without this the session would be locked for good.
pub fn BindingSession::acknowledge_receipt_halt(
  self : BindingSession,
) -> (BindingSession, Array[Effect]) {
  let (receipts, halt) = self.receipts.acknowledge_halt(self.identity)
  match halt {
    None => (self, [])
    Some(record) =>
      (
        { ..self, receipts, },
        [Notice(ReceiptHaltAcknowledged(intent_id=record.intent_id))],
      )
  }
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
