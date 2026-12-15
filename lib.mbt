// Author facade for `z23cc/op_binding`.
//
// A host that only drives the headless state machine imports this one package.
// The view and transport layers land beside it in T6; nothing re-exported here
// renders anything or touches a socket.

///|
pub fn op_binding_version() -> String {
  "0.1.0"
}

///|
// Frozen operation description
pub using @headless {
  type OpContract,

  // Replay keys
  type ReplayKey,
  trait ReplayKeySource,
  type SequenceKeySource,
  type KeyFault,
  type KeyMint,

  // Draft
  type FieldDraft,
  type DraftRow,
  type ServerSnapshot,
  type PendingConflict,
  type ConflictAction,
  type ValidationGate,
  type DraftEvent,
  type DraftState,

  // Intent
  type IntentScope,
  type ReconcileReason,
  type IntentStatus,
  type FrozenIntent,
  type IntentLedger,

  // Receipt
  type ReceiptRecord,
  type HaltedReceipt,
  type ReceiptLedger,

  // Resource
  type ResourceKey,
  type QueryTicket,
  type ResourceEntry,
  type QueryAdmission,
  type ResourceCache,

  // Session and effects
  type Effect,
  type NoticeKind,
  type BlockReason,
  type SessionConfig,
  type ResponseSignal,
  type SettleDecision,
  type ReconcileAction,
  type SubmitOutcome,
  type BindingSession,
}
