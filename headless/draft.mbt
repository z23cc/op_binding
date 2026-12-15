// DraftState: one form instance's edit buffer.
//
// Enforced here, not documented here:
//   * while `dirty` or composing, no background resource refresh and no receipt
//     may rewrite a field or move `base_revision` forward;
//   * validation does not run while an IME composition is open;
//   * every keystroke -- composition events included -- advances `edit_gen`, so
//     a conflict confirmation minted against an older generation is refused.

///|
/// One field's draft value. `Absent` and `ExplicitNull` are distinct, and
/// `RawText("")` keeps an emptied text box apart from an omitted key, so a
/// half-typed number survives a redraw.
#derive(Eq)
pub(all) enum FieldDraft {
  /// The key is omitted from the submitted JSON entirely.
  Absent
  /// The key is submitted as JSON `null`.
  ExplicitNull
  /// Verbatim control text, coerced against the locked schema only at submit.
  RawText(String)
  Bool(Bool)
  /// An array field. Rows carry caller-supplied stable ids, never indices.
  Rows(Array[DraftRow])
}

///|
/// The verbatim text of a `RawText` draft, if this is one.
pub fn FieldDraft::text(self : FieldDraft) -> String? {
  match self {
    RawText(s) => Some(s)
    _ => None
  }
}

///|
/// A value-free label, safe to log.
pub fn FieldDraft::kind_label(self : FieldDraft) -> String {
  match self {
    Absent => "absent"
    ExplicitNull => "explicit_null"
    RawText(_) => "raw_text"
    Bool(_) => "bool"
    Rows(_) => "rows"
  }
}

///|
/// One row of an array field, addressed by a stable id supplied by the caller.
/// Reordering rows therefore cannot steal focus or drop a composition.
#derive(Eq)
pub struct DraftRow {
  row_id : String
  priv fields : Map[String, FieldDraft]
}

///|
/// Build a row. Returns `None` for an empty `row_id`: positional rows are not
/// representable.
pub fn DraftRow::new(
  row_id~ : String,
  fields~ : Map[String, FieldDraft],
) -> DraftRow? {
  guard row_id.trim() != "" else { return None }
  Some({ row_id, fields: copy_string_map(fields), })
}

///|
pub fn DraftRow::field(self : DraftRow, name : String) -> FieldDraft? {
  self.fields.get(name)
}

///|
pub fn DraftRow::field_names(self : DraftRow) -> Array[String] {
  let out : Array[String] = []
  for name, _ in self.fields {
    out.push(name)
  }
  out.sort()
  out
}

///|
/// The server's view of the record at the moment a conflict was reported.
pub struct ServerSnapshot {
  revision : String?
  priv values : Map[String, FieldDraft]
}

///|
pub fn ServerSnapshot::new(
  revision? : String,
  values~ : Map[String, FieldDraft],
) -> ServerSnapshot {
  { revision, values: copy_string_map(values), }
}

///|
pub fn ServerSnapshot::field(
  self : ServerSnapshot,
  pointer : String,
) -> FieldDraft? {
  self.values.get(pointer)
}

///|
/// A conflict awaiting the user's explicit decision, pinned to the edit
/// generation it was raised against.
pub struct PendingConflict {
  conflict_edit_gen : UInt64
  intent_id : UInt64?
  server_snapshot : ServerSnapshot
}

///|
/// How the user resolved a conflict.
#derive(Eq, Debug)
pub(all) enum ConflictAction {
  /// Discard the local draft and adopt the server snapshot.
  ReloadFromServer
  /// Keep the local text and re-baseline onto the server revision.
  KeepLocalDraft
}

///|
/// What `DraftState::validate` did.
#derive(Eq, Debug)
pub(all) enum ValidationGate {
  /// Not run: a composition is open on these pointers.
  SuppressedWhileComposing(Array[String])
  /// Run: these are the errors the locked schema reported.
  Checked(Array[@schema.FieldError])
}

///|
/// Everything that can change a draft.
pub(all) enum DraftEvent {
  /// A committed edit to one field.
  EditField(pointer~ : String, value~ : FieldDraft)
  /// An IME composition opened on `pointer`.
  CompositionStart(pointer~ : String)
  /// Preedit text changed; still composing.
  CompositionUpdate(pointer~ : String, value~ : FieldDraft)
  /// The composition was accepted.
  CompositionCommit(pointer~ : String, value~ : FieldDraft)
  /// The composition was abandoned; `value` is the text to restore.
  CompositionCancel(pointer~ : String, value~ : FieldDraft)
  /// A background read observed the record at `revision`.
  ResourceRefresh(revision~ : String?, values~ : Map[String, FieldDraft])
  /// A receipt observed the record at `revision`. Ignored when older than the
  /// last applied sequence.
  ReceiptApply(
    received_at_seq~ : UInt64,
    revision~ : String?,
    values~ : Map[String, FieldDraft],
  )
  /// The server refused a write on an optimistic-lock conflict.
  ConflictDetected(intent_id~ : UInt64?, server_snapshot~ : ServerSnapshot)
  /// The user chose how to resolve the conflict, from generation
  /// `confirmed_edit_gen`.
  ConfirmConflict(action~ : ConflictAction, confirmed_edit_gen~ : UInt64)
  /// The user dismissed the conflict banner without deciding.
  DismissConflict
}

///|
/// One form instance's draft. Fields are private: the invariants above cannot be
/// stepped around by a caller holding the struct.
pub struct DraftState {
  form_instance_id : UInt64
  base_revision : String?
  edit_gen : UInt64
  dirty : Bool
  priv contract : OpContract
  priv fields : Map[String, FieldDraft]
  priv composing : Set[String]
  priv pending_conflict : PendingConflict?
  priv applied_seq : UInt64
}

///|
/// Open a draft against a locked contract and a locked baseline revision.
pub fn DraftState::new(
  form_instance_id~ : UInt64,
  contract~ : OpContract,
  base_revision? : String,
  values~ : Map[String, FieldDraft] = Map([]),
) -> DraftState {
  {
    form_instance_id,
    base_revision,
    edit_gen: 0UL,
    dirty: false,
    contract,
    fields: copy_string_map(values),
    composing: Set([]),
    pending_conflict: None,
    applied_seq: 0UL,
  }
}

///|
/// The operation description this form locked at init. A catalog refresh does
/// not reach it.
pub fn DraftState::contract(self : DraftState) -> OpContract {
  self.contract
}

///|
pub fn DraftState::field(self : DraftState, pointer : String) -> FieldDraft? {
  self.fields.get(pointer)
}

///|
pub fn DraftState::field_pointers(self : DraftState) -> Array[String] {
  let out : Array[String] = []
  for pointer, _ in self.fields {
    out.push(pointer)
  }
  out.sort()
  out
}

///|
pub fn DraftState::composing_pointers(self : DraftState) -> Array[String] {
  sorted_pointers(self.composing)
}

///|
pub fn DraftState::is_composing(self : DraftState) -> Bool {
  !self.composing.is_empty()
}

///|
/// True while a background refresh or a receipt must leave this draft alone.
pub fn DraftState::is_locked(self : DraftState) -> Bool {
  self.dirty || !self.composing.is_empty()
}

///|
pub fn DraftState::pending_conflict(self : DraftState) -> PendingConflict? {
  self.pending_conflict
}

///|
/// Decode the draft through the locked schema, running every `refine`.
/// Suppressed while a composition is open: a half-composed syllable is not an
/// error, and reporting it steals the candidate window.
pub fn DraftState::validate(self : DraftState) -> ValidationGate {
  if !self.composing.is_empty() {
    return SuppressedWhileComposing(sorted_pointers(self.composing))
  }
  match self.to_input_json() {
    Err(errors) => Checked(errors)
    Ok(raw) =>
      match self.contract.normalize(raw) {
        Err(errors) => Checked(errors)
        Ok(_) => Checked([])
      }
  }
}

///|
/// Assemble the draft into raw JSON, coercing `RawText` with the same property
/// schema the server decodes with.
pub fn DraftState::to_input_json(
  self : DraftState,
) -> Result[@json.Json, Array[@schema.FieldError]] {
  let out : Map[String, @json.Json] = Map([])
  let errors : Array[@schema.FieldError] = []
  for pointer in self.field_pointers() {
    let value = self.fields.get(pointer).unwrap()
    match self.encode_draft(value, pointer) {
      Err(errs) => errors.append(errs)
      Ok(None) => ()
      Ok(Some(json)) =>
        match insert_at_pointer(out, pointer, json) {
          Some(err) => errors.push(err)
          None => ()
        }
    }
  }
  if errors.length() > 0 {
    Err(errors)
  } else {
    Ok(Json::object(out))
  }
}

///|
/// `Ok(None)` means "omit this key".
fn DraftState::encode_draft(
  self : DraftState,
  value : FieldDraft,
  pointer : String,
) -> Result[@json.Json?, Array[@schema.FieldError]] {
  match value {
    Absent => Ok(None)
    ExplicitNull => Ok(Some(Json::null()))
    Bool(b) => Ok(Some(Json::boolean(b)))
    RawText(raw) =>
      match
        @schema.coerce_url_scalar(
          raw,
          self.contract.schema_at(pointer),
          pointer,
        ) {
        Ok(json) => Ok(Some(json))
        Err(err) => Err([err])
      }
    Rows(rows) => {
      let items : Array[@json.Json] = []
      let errors : Array[@schema.FieldError] = []
      for index, row in rows {
        let row_pointer = pointer + "/" + index.to_string()
        let fields : Map[String, @json.Json] = Map([])
        for name in row.field_names() {
          let child_pointer = row_pointer +
            "/" +
            @schema.escape_pointer_token(name)
          match self.encode_draft(row.field(name).unwrap(), child_pointer) {
            Err(errs) => errors.append(errs)
            Ok(None) => ()
            Ok(Some(json)) => fields[name] = json
          }
        }
        items.push(Json::object(fields))
      }
      if errors.length() > 0 {
        Err(errors)
      } else {
        Ok(Some(Json::array(items)))
      }
    }
  }
}

///|
/// A snapshot safe to persist: every `writeOnly` pointer is dropped outright,
/// not redacted in place, so a saved draft can never carry a secret.
pub fn DraftState::persistable_snapshot(self : DraftState) -> @json.Json {
  let fields : Map[String, @json.Json] = Map([])
  for pointer in self.field_pointers() {
    if self.contract.is_write_only(pointer) {
      continue
    }
    fields[pointer] = self.snapshot_json(
      self.fields.get(pointer).unwrap(),
      pointer,
    )
  }
  Json::object({
    "form_instance_id": Json::string(self.form_instance_id.to_string()),
    "op_name": Json::string(self.contract.op_name),
    "contract_rev": Json::string(self.contract.contract_rev),
    "base_revision": match self.base_revision {
      Some(rev) => Json::string(rev)
      None => Json::null()
    },
    "edit_gen": Json::string(self.edit_gen.to_string()),
    "dirty": Json::boolean(self.dirty),
    "fields": Json::object(fields),
  })
}

///|
/// A diagnostics view: field *kinds* only, never values.
pub fn DraftState::diagnostic(self : DraftState) -> @json.Json {
  let kinds : Map[String, @json.Json] = Map([])
  for pointer in self.field_pointers() {
    kinds[pointer] = Json::string(
      self.fields.get(pointer).unwrap().kind_label(),
    )
  }
  Json::object({
    "form_instance_id": Json::string(self.form_instance_id.to_string()),
    "op_name": Json::string(self.contract.op_name),
    "contract_rev": Json::string(self.contract.contract_rev),
    "edit_gen": Json::string(self.edit_gen.to_string()),
    "dirty": Json::boolean(self.dirty),
    "composing": Json::array(
      self.composing_pointers().map(p => Json::string(p)),
    ),
    "pending_conflict": Json::boolean(self.pending_conflict is Some(_)),
    "field_kinds": Json::object(kinds),
  })
}

///|
/// Snapshot one field. Row children are checked against the schema pointer of
/// the array's items, so a `writeOnly` field *inside* a row is dropped too.
fn DraftState::snapshot_json(
  self : DraftState,
  value : FieldDraft,
  pointer : String,
) -> @json.Json {
  match value {
    Absent => Json::object({ "kind": Json::string("absent") })
    ExplicitNull => Json::object({ "kind": Json::string("explicit_null") })
    RawText(s) =>
      Json::object({ "kind": Json::string("raw_text"), "text": Json::string(s) })
    Bool(b) =>
      Json::object({ "kind": Json::string("bool"), "value": Json::boolean(b) })
    Rows(rows) => {
      let out : Array[@json.Json] = []
      for row in rows {
        let fields : Map[String, @json.Json] = Map([])
        for name in row.field_names() {
          let child = pointer + "/-/" + @schema.escape_pointer_token(name)
          if self.contract.is_write_only(child) {
            continue
          }
          fields[name] = self.snapshot_json(row.field(name).unwrap(), child)
        }
        out.push(
          Json::object({
            "row_id": Json::string(row.row_id),
            "fields": Json::object(fields),
          }),
        )
      }
      Json::object({ "kind": Json::string("rows"), "rows": Json::array(out) })
    }
  }
}

///|
/// The user's own submit landed. This is the one path on which a dirty draft
/// re-baselines, because the user explicitly asked for it.
fn DraftState::settle_submitted(
  self : DraftState,
  revision~ : String?,
) -> DraftState {
  { ..self, base_revision: revision, dirty: false, pending_conflict: None, }
}

///|
/// Apply one event. Returns the next draft and the effects the host owes.
pub fn DraftState::apply(
  self : DraftState,
  event : DraftEvent,
) -> (DraftState, Array[Effect]) {
  match event {
    EditField(pointer~, value~) =>
      self.write_field(pointer, value, composing=None, marks_dirty=true)
    CompositionStart(pointer~) => {
      guard is_pointer(pointer) else { return self.malformed(pointer) }
      let composing = copy_string_set(self.composing)
      composing.insert(pointer)
      ({ ..self, composing, edit_gen: self.edit_gen + 1UL, }, [])
    }
    CompositionUpdate(pointer~, value~) =>
      self.write_field(pointer, value, composing=Some(true), marks_dirty=true)
    CompositionCommit(pointer~, value~) =>
      self.write_field(pointer, value, composing=Some(false), marks_dirty=true)
    CompositionCancel(pointer~, value~) =>
      self.write_field(pointer, value, composing=Some(false), marks_dirty=false)
    ResourceRefresh(revision~, values~) =>
      self.absorb_remote(revision, values, applied_seq=None)
    ReceiptApply(received_at_seq~, revision~, values~) =>
      if received_at_seq <= self.applied_seq {
        (self, [Notice(RemoteUpdated(revision~))])
      } else {
        self.absorb_remote(revision, values, applied_seq=Some(received_at_seq))
      }
    ConflictDetected(intent_id~, server_snapshot~) => {
      let pending = {
        conflict_edit_gen: self.edit_gen,
        intent_id,
        server_snapshot,
      }
      (
        { ..self, pending_conflict: Some(pending), },
        [Notice(ConflictPending(conflict_edit_gen=self.edit_gen))],
      )
    }
    ConfirmConflict(action~, confirmed_edit_gen~) =>
      match self.pending_conflict {
        None => (self, [])
        Some(pending) =>
          // A keystroke voids the confirmation the user was looking at, not the
          // conflict itself: the generation the confirmation was minted against
          // is the whole test, so the user can still decide from the current
          // state. Comparing against `pending.conflict_edit_gen` instead would
          // make the conflict permanently unconfirmable after any edit.
          if confirmed_edit_gen != self.edit_gen {
            (
              self,
              [
                Notice(
                  StaleConfirmationIgnored(
                    confirmed_edit_gen~,
                    edit_gen=self.edit_gen,
                  ),
                ),
              ],
            )
          } else {
            self.resolve_conflict(action, pending)
          }
      }
    DismissConflict => ({ ..self, pending_conflict: None, }, [])
  }
}

///|
fn DraftState::malformed(
  self : DraftState,
  pointer : String,
) -> (DraftState, Array[Effect]) {
  (
    self,
    [
      Notice(
        MalformedEdit(pointer~, reason="pointer must be RFC 6901 and non-empty"),
      ),
    ],
  )
}

///|
fn DraftState::write_field(
  self : DraftState,
  pointer : String,
  value : FieldDraft,
  composing~ : Bool?,
  marks_dirty~ : Bool,
) -> (DraftState, Array[Effect]) {
  guard is_pointer(pointer) else { return self.malformed(pointer) }
  if value is Rows(rows) && !rows_have_stable_ids(rows) {
    return (
      self,
      [
        Notice(
          MalformedEdit(
            pointer~,
            reason="array rows need unique non-empty row_id values",
          ),
        ),
      ],
    )
  }
  let fields = copy_string_map(self.fields)
  fields[pointer] = value
  let composing_set = copy_string_set(self.composing)
  match composing {
    Some(true) => composing_set.insert(pointer)
    Some(false) => composing_set.remove(pointer)
    None => composing_set.remove(pointer)
  }
  (
    {
      ..self,
      fields,
      composing: composing_set,
      dirty: self.dirty || marks_dirty,
      edit_gen: self.edit_gen + 1UL,
    },
    [],
  )
}

///|
/// Absorb a remote observation. A locked draft keeps its text *and* its
/// baseline; the user is told, and nothing moves under their cursor.
fn DraftState::absorb_remote(
  self : DraftState,
  revision : String?,
  values : Map[String, FieldDraft],
  applied_seq~ : UInt64?,
) -> (DraftState, Array[Effect]) {
  let next_seq = applied_seq.unwrap_or(self.applied_seq)
  if self.is_locked() {
    return (
      { ..self, applied_seq: next_seq, },
      [Notice(RemoteUpdated(revision~))],
    )
  }
  let fields = copy_string_map(self.fields)
  for pointer, value in values {
    if is_pointer(pointer) {
      fields[pointer] = value
    }
  }
  (
    { ..self, fields, base_revision: revision, applied_seq: next_seq, },
    [Notice(RemoteUpdated(revision~))],
  )
}

///|
fn DraftState::resolve_conflict(
  self : DraftState,
  action : ConflictAction,
  pending : PendingConflict,
) -> (DraftState, Array[Effect]) {
  match action {
    ReloadFromServer => {
      let fields : Map[String, FieldDraft] = Map([])
      for pointer in self.field_pointers() {
        match pending.server_snapshot.field(pointer) {
          Some(value) => fields[pointer] = value
          None => fields[pointer] = self.fields.get(pointer).unwrap()
        }
      }
      (
        {
          ..self,
          fields,
          base_revision: pending.server_snapshot.revision,
          dirty: false,
          pending_conflict: None,
          edit_gen: self.edit_gen + 1UL,
        },
        [],
      )
    }
    // Keeping the local text re-baselines onto the server revision, which is
    // the one explicit, user-authorized way `base_revision` moves while dirty.
    KeepLocalDraft =>
      (
        {
          ..self,
          base_revision: pending.server_snapshot.revision,
          pending_conflict: None,
          edit_gen: self.edit_gen + 1UL,
        },
        [],
      )
  }
}

///|
fn is_pointer(pointer : String) -> Bool {
  pointer.has_prefix("/") && pointer != "/"
}

///|
fn rows_have_stable_ids(rows : Array[DraftRow]) -> Bool {
  let seen : Set[String] = Set([])
  for row in rows {
    if row.row_id.trim() == "" || seen.contains(row.row_id) {
      return false
    }
    seen.insert(row.row_id)
  }
  true
}

///|
/// Write `value` into a nested object tree addressed by `pointer`.
/// Returns a `FieldError` when the pointer collides with an existing scalar.
fn insert_at_pointer(
  root : Map[String, @json.Json],
  pointer : String,
  value : @json.Json,
) -> @schema.FieldError? {
  let tokens : Array[String] = []
  for token in pointer[1:].split("/") {
    tokens.push(unescape_pointer_token(token.to_owned()))
  }
  let mut cursor = root
  for index, token in tokens {
    if index == tokens.length() - 1 {
      cursor[token] = value
      return None
    }
    match cursor.get(token) {
      Some(Object(child)) => cursor = child
      Some(_) =>
        return Some({
          pointer,
          code: "input.pointer_conflict",
          message: "a parent of this pointer already holds a scalar value",
        })
      None => {
        let child : Map[String, @json.Json] = Map([])
        cursor[token] = Json::object(child)
        cursor = child
      }
    }
  }
  None
}
