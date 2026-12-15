// Author facade for `z23cc/op_binding`.
//
// Three layers, one import: the headless four-state machine, the NativeBit view
// binding, and the portable transport with its deterministic fake. Everything
// named here builds on every target.
//
// The macOS `ClientGroup` adapter is deliberately *not* re-exported. It is a
// native-only package, and pulling it in here would make this facade -- and
// every host that imports it -- unbuildable on `js` and `wasm-gc`. Import
// `z23cc/op_binding/transport/macos` directly from a native executable.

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

///|
// View binding: field provenance, resolved fields, control state, rendering
pub using @view {
  type FieldSource,
  type FieldBindingConfig,
  type ConfigFault,

  // Resolved fields and the submit gate
  type WidgetKind,
  type FieldPlan,
  type ViewBlock,

  // Error routing onto controls
  type FieldErrors,

  // Control state and rendering
  type FieldEvent,
  type FormViewState,
  type NativeFieldCtx,
  type FormRender,

  // Entry points
  field_plans,
  submit_blocks,
  render_form,
  widget_kind_of,
  draft_text,
  draft_bool,
  is_scalar_json,

  // Stable control keys
  field_key,
  error_key,
  option_key,
  row_field_key,
  key_collisions,
}

///|
// Transport: the wire, the routes, the one shared effect loop
pub using @transport {
  type OpHttpRequest,
  type Credentials,
  type RequestFault,
  type HttpReply,
  type TransportError,
  trait HttpTransport,

  // Routes and reply classification
  type OpRoute,
  type TransportOutcome,
  type ReplyBody,

  // The one effect loop both escape hatches run through
  type DriverEvent,
  type BindingDriver,

  // Deterministic fault injection
  type FakeReply,
  type FakeTransport,

  // Entry points
  native_method,
  project_draft_fields,
  parse_body,
}
