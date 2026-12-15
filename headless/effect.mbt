// Transitions in this package are `(state, event) -> (state', effects)`.
// Nothing here performs I/O; every consequence is returned as inert data for the
// transport and view layers (T6) to carry out.

///|
/// Something the host must do as a result of a transition.
#derive(Eq, Debug)
pub(all) enum Effect {
  /// Send this frozen intent over the wire, with its `Idempotency-Key`.
  SendIntent(intent_id~ : UInt64)
  /// Resend the *same* frozen intent under the *same* key.
  ReplayIntent(intent_id~ : UInt64, after_ms~ : Int32?)
  /// Abandon in-flight requests; they can no longer be trusted.
  CancelInFlight
  /// Drop every cached resource observation.
  ClearResources
  /// Re-read these resource keys after a successful write.
  RefetchResources(Array[ResourceKey])
  /// Move keyboard focus to the field carrying a server-reported error.
  FocusField(pointer~ : String)
  /// Something the user should be told, in words the host chooses.
  Notice(NoticeKind)
}

///|
/// A user-facing signal. Carries no `writeOnly` value and no raw canonical
/// input, so it is safe to log.
#derive(Eq, Debug)
pub(all) enum NoticeKind {
  /// A newer server revision exists but the local draft was left untouched.
  RemoteUpdated(revision~ : String?)
  /// The server refused the write on an optimistic-lock conflict.
  ConflictPending(conflict_edit_gen~ : UInt64)
  /// A confirmation arrived for a conflict the user has since edited past.
  StaleConfirmationIgnored(confirmed_edit_gen~ : UInt64, edit_gen~ : UInt64)
  /// A write whose result is unknown; show `reconcile_ops`, never retry it
  /// automatically and never mint a new key for it.
  ReconcilePending(op_name~ : String, reconcile_ops~ : Array[String])
  /// The key is already bound to different arguments.
  KeyBoundToOtherArguments(op_name~ : String)
  /// Identity change or `401` / `403`: caches gone, draft kept.
  AccessRevoked
  /// A historical receipt failed to decode; the record is kept verbatim and no
  /// further writes are issued for it.
  ReceiptDecodeHalted(intent_id~ : UInt64)
  /// A reconciliation exit arrived for an intent that is no longer frozen.
  StaleReconcileIgnored(intent_id~ : UInt64)
  /// The conflict cannot be resolved yet: the server sent no usable revision,
  /// so the host must re-read before the user is asked to decide.
  ConflictNeedsRefresh(op_name~ : String, conflict_edit_gen~ : UInt64)
  /// A reload would have overwritten text an IME composition still owns, so
  /// the conflict is held until the composition closes.
  ConflictHeldWhileComposing(pointers~ : Array[String])
  /// The user reconciled an undecodable receipt; writes may flow again and the
  /// record is archived for audit.
  ReceiptHaltAcknowledged(intent_id~ : UInt64)
  /// Local validation refused the submit.
  ValidationFailed(Array[@schema.FieldError])
  /// The submit never left the client.
  SubmitBlocked(BlockReason)
  /// A late or cross-identity response was discarded.
  StaleResponseDiscarded(op_name~ : String)
  /// An event addressed a pointer that is not RFC 6901 shaped, or a row with no
  /// stable `row_id`.
  MalformedEdit(pointer~ : String, reason~ : String)
}

///|
/// Why a submit was refused before any key was minted.
#derive(Eq, Debug)
pub(all) enum BlockReason {
  /// The locked schema requires this pointer and the draft has no value.
  MissingRequiredField(pointer~ : String)
  /// The operation declares a revision pointer, the schema requires it, and the
  /// draft never locked a baseline.
  RevisionBaselineMissing(pointer~ : String)
  /// An IME composition is still open on this pointer.
  ComposingInProgress(pointer~ : String)
  /// A conflict is awaiting the user's explicit decision.
  PendingConflictUnresolved
  /// The same pending item is frozen for reconciliation.
  ReconcileLockHeld(intent_id~ : UInt64)
  /// A historical receipt for this form failed to decode.
  ReceiptLedgerHalted(intent_id~ : UInt64)
  /// Normalization, including every `refine`, rejected the draft.
  NormalizationFailed(Array[@schema.FieldError])
  /// The host entropy source produced an unusable key.
  KeyMintFailed(KeyFault)
  /// No such form instance is open.
  UnknownForm(form_instance_id~ : UInt64)
}
