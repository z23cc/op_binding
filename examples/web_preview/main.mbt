// Browser preview for `z23cc/op_binding/transport/web` + NativeBit Wasm-GC.
//
// Binds one typed WebBit `OpSpec` (`issues_rename` + `issues_get`) to a live
// NativeBit form rendered with `@ob.render_form` and driven over real browser
// `fetch` via `@ob_web.WebPool` and NativeBit's `connectHttpGroup`.

///|
#derive(Debug, Eq)
struct RenameIssueInput {
  id : String
  title : String
  status : String
  expected_revision : String
}

///|
#derive(Debug, Eq)
struct RenameIssueOutput {
  id : String
  title : String
  status : String
  revision : String
}

///|
fn issues_rename_spec() -> @spec.OpSpec[
  RenameIssueInput,
  RenameIssueOutput,
  Error,
] {
  let input : @schema.Schema[RenameIssueInput] = @schema.object(b => {
    let id = b.req("id", @schema.string(min_len=1), v => v.id)
    let title = b.req("title", @schema.string(min_len=1), v => v.title)
    let status = b.req(
      "status",
      @schema.enum_str([
        ("open", "open"),
        ("in_progress", "in_progress"),
        ("done", "done"),
      ]),
      v => v.status,
    )
    let expected_revision = b.req("expected_revision", @schema.string(), v => {
      v.expected_revision
    })
    r => {
      id: r.get(id),
      title: r.get(title),
      status: r.get(status),
      expected_revision: r.get(expected_revision),
    }
  })
  let output : @schema.Schema[RenameIssueOutput] = @schema.object(b => {
    let id = b.req("id", @schema.string(), v => v.id)
    let title = b.req("title", @schema.string(), v => v.title)
    let status = b.req("status", @schema.string(), v => v.status)
    let revision = b.req("revision", @schema.string(), v => v.revision)
    r => {
      id: r.get(id),
      title: r.get(title),
      status: r.get(status),
      revision: r.get(revision),
    }
  })
  @spec.OpSpec::new(
    name="issues_rename",
    summary="Update issue title and status under an optimistic lock",
    effect=Mutating,
    replay=Required,
    input~,
    output~,
    http=@spec.HttpBind::new(Patch, "/issues/{id}"),
    reconcile_ops=["issues_get"],
  )
}

///|
fn extract_revision(json : @json.Json) -> String? {
  match json {
    Object(fields) =>
      match fields.get("revision") {
        Some(String(rev)) => Some(rev)
        Some(Number(n, ..)) => Some(n.to_int().to_string())
        _ => None
      }
    _ => None
  }
}

///|
fn extract_conflict_snapshot(json : @json.Json) -> @ob.ServerSnapshot? {
  guard json is Object(root) else { return None }
  let body = match root.get("details") {
    Some(Object(details)) => details
    _ => root
  }
  let revision = match body.get("revision") {
    Some(String(rev)) => Some(rev)
    Some(Number(n, ..)) => Some(n.to_int().to_string())
    _ => None
  }
  let values : Map[String, @ob.FieldDraft] = Map([])
  if body.get("title") is Some(String(title)) {
    values["/title"] = RawText(title)
  }
  if body.get("status") is Some(String(status)) {
    values["/status"] = RawText(status)
  }
  match revision {
    Some(rev) => Some(@ob.ServerSnapshot::new(revision=rev, values~))
    None => None
  }
}

///|
priv enum PreviewMsg {
  Field(@ob.FieldEvent)
  Refresh
  Submit
  HttpWake
  ConflictReload
  ConflictKeep
  ReplayFrozen
  AbandonFrozen
  ToggleTheme
}

///|
priv struct PreviewState {
  driver : @ob.BindingDriver
  config : @ob.FieldBindingConfig[PreviewMsg]
  plans : Array[@ob.FieldPlan]
  form_id : UInt64
  mut view_state : @ob.FormViewState
  mut errors : @ob.FieldErrors
  mut status_line : String
  mut frozen_intent : UInt64?
  mut last_key : String
  mut dark : Bool
  mut now_ms : UInt64
}

///|
fn block_reason_label(reason : @ob.BlockReason) -> String {
  match reason {
    UnknownForm(_) => "unknown form"
    ReceiptLedgerHalted(intent_id~) => "receipt ledger halted (#\{intent_id})"
    ReconcileLockHeld(intent_id~) => "pending reconciliation (#\{intent_id})"
    PendingConflictUnresolved => "unresolved 409 conflict"
    ComposingInProgress(pointer~) => "IME composition in progress on \{pointer}"
    RevisionBaselineMissing(pointer~) => "missing revision baseline \{pointer}"
    MissingRequiredField(pointer~) => "missing required field \{pointer}"
    NormalizationFailed(_) => "schema validation failed"
    KeyMintFailed(_) => "replay key mint failed"
  }
}

///|
let http_pool : Ref[@ob_web.WebPool] = Ref(@ob_web.WebPool::new(capacity=4))

///|
let web_driver : @nb_web.WebDriver[PreviewState, PreviewMsg] = @nb_web.WebDriver::new(
  after_input=rt => {
    let theme = if rt.state().dark {
      @base.Theme::dark()
    } else {
      @base.Theme::light()
    }
    rt.set_clear_color(theme.bg_surface)
  },
  nbax_v2=true,
  nbax_v3=true,
  nbax_v4=true,
)

///|
fn make_config() -> @ob.FieldBindingConfig[PreviewMsg] {
  @ob.FieldBindingConfig::new()
  .with_source(pointer="/id", source=ContextValue(Json::string("ISS-1")))
  .with_source(pointer="/expected_revision", source=ResourceRevision(None))
  .with_label(pointer="/title", label="Issue Title")
  .with_label(pointer="/status", label="Status")
  .with_order(["/title", "/status"])
}

///|
fn known_rendered_pointers(plans : Array[@ob.FieldPlan]) -> Array[String] {
  plans.filter(plan => plan.rendered).map(plan => plan.pointer)
}

///|
fn sync_and_record_events(
  state : PreviewState,
  events : Array[@ob.DriverEvent],
) -> Unit {
  let known = known_rendered_pointers(state.plans)
  for event in events {
    match event {
      Settled(intent_id~, decision~, fault~) => {
        if state.driver.session().intents.get(intent_id) is Some(intent) &&
          intent.replay_key() is Some(key) {
          state.last_key = key.as_str()
        }
        match decision {
          Committed(received_at_seq~) => {
            state.frozen_intent = None
            state.errors = @ob.FieldErrors::empty()
            state.status_line = "Saved (receipt seq \{received_at_seq})"
          }
          RevisionConflict(conflict_edit_gen~, ..) => {
            state.frozen_intent = None
            state.status_line = "409 conflict at edit gen \{conflict_edit_gen}: choose Reload or Keep Draft"
          }
          FrozenForReconcile(intent_id~, reconcile_ops~) => {
            state.frozen_intent = Some(intent_id)
            let ops = reconcile_ops.join(", ")
            state.status_line = "Write outcome unknown (intent #\{intent_id}); reconcile via [\{ops}] or replay same key"
          }
          RetryBudgetExhausted(intent_id~) => {
            state.frozen_intent = Some(intent_id)
            state.status_line = "In-flight retries exhausted (intent #\{intent_id}); replay same key or abandon"
          }
          RetrySameKey(after_ms~, ..) => {
            let ms = after_ms.unwrap_or(0)
            state.status_line = "Server busy (in_flight), retrying same key in \{ms}ms"
          }
          FieldErrors(field_errors) => {
            state.frozen_intent = None
            state.errors = match fault {
              Some(f) => @ob.FieldErrors::of_fault(f, known~)
              None => @ob.FieldErrors::of_field_errors(field_errors, known~)
            }
            state.status_line = "Validation failed"
          }
          Rejected(code~) => {
            state.frozen_intent = None
            state.errors = match fault {
              Some(f) => @ob.FieldErrors::of_fault(f, known~)
              None => @ob.FieldErrors::empty()
            }
            state.status_line = "Rejected: \{code}"
          }
          KeyBoundToOtherArguments(intent_id~) => {
            state.frozen_intent = Some(intent_id)
            state.status_line = "Idempotency key collision (intent #\{intent_id})"
          }
          AccessRevoked => {
            state.frozen_intent = None
            state.status_line = "Access revoked (401/403); cache cleared"
          }
          UnknownIntent(_) | StaleIntent(_) => ()
        }
      }
      Queried(admission~, ..) =>
        match admission {
          Accepted =>
            if state.driver.draft(state.form_id) is Some(draft) {
              let rev = draft.base_revision.unwrap_or("none")
              state.status_line = "Loaded from server (rev \{rev})"
            }
          DiscardedLate => state.status_line = "Ignored late refresh response"
          DiscardedStaleEpoch =>
            state.status_line = "Ignored stale-epoch refresh response"
        }
      ReadFailed(reason~, ..) => state.status_line = "Refresh failed: \{reason}"
      FocusRequested(form_instance_id~, pointer~) =>
        if form_instance_id == state.form_id {
          if state.driver.draft(state.form_id) is Some(draft) {
            state.view_state = state.view_state.request_focus(
              pointer,
              plans=state.plans,
              draft~,
            )
          }
        }
      Raised(effect~) =>
        match effect {
          Notice(RemoteUpdated(revision~)) =>
            if state.driver.draft(state.form_id) is Some(draft) &&
              draft.is_locked() {
              let rev = revision.unwrap_or("?")
              state.status_line = "Server moved to rev \{rev}; local draft kept untouched"
            }
          Notice(SubmitBlocked(reason)) =>
            state.status_line = "Submit blocked: \{block_reason_label(reason)}"
          _ => ()
        }
      RefreshSkipped(reason~, ..) =>
        state.status_line = "Refresh skipped: \{reason}"
      Unroutable(op_name~, ..) => state.status_line = "Unroutable op: \{op_name}"
    }
  }
  if state.driver.draft(state.form_id) is Some(draft) {
    state.view_state = state.view_state.sync_from_draft(draft~)
  }
}

///|
fn drain_http(state : PreviewState) -> Unit {
  let pool = http_pool.val
  let mut guard_steps = 0
  while guard_steps < 16 {
    guard_steps += 1
    let events = state.driver.pump(pool, now_ms=state.now_ms)
    if events.is_empty() {
      break
    }
    sync_and_record_events(state, events)
  }
}

///|
fn preview_update(state : PreviewState, msg : PreviewMsg) -> PreviewState {
  match msg {
    Field(event) => {
      if state.driver.draft(state.form_id) is Some(draft) {
        let (next_view, draft_events) = state.view_state.apply(event, draft~)
        state.view_state = next_view.clear_focus_request()
        for draft_event in draft_events {
          let raised = state.driver.edit(state.form_id, draft_event)
          sync_and_record_events(state, raised)
        }
        if !draft_events.is_empty() {
          state.errors = @ob.FieldErrors::empty()
        }
      }
      state
    }
    Refresh => {
      let (_, events) = state.driver.begin_refresh(
        op_name="issues_get",
        forms=[state.form_id],
        now_ms=state.now_ms,
      )
      sync_and_record_events(state, events)
      state.status_line = "Refreshing GET /api/issues/ISS-1..."
      drain_http(state)
      state
    }
    Submit => {
      let blocks = @ob.submit_blocks(state.plans)
      if !blocks.is_empty() {
        state.errors = @ob.FieldErrors::empty().with_blocks(blocks)
        state.status_line = "Blocked by view submit gate"
        return state
      }
      let (outcome, events) = state.driver.submit(
        state.form_id,
        now_ms=state.now_ms,
      )
      sync_and_record_events(state, events)
      match outcome {
        Submitted(intent_id~) => {
          if state.driver.session().intents.get(intent_id) is Some(intent) &&
            intent.replay_key() is Some(key) {
            state.last_key = key.as_str()
          }
          state.status_line = "Submitting PATCH /api/issues/ISS-1 (key \{state.last_key})..."
          drain_http(state)
        }
        Blocked(NormalizationFailed(field_errors)) => {
          state.errors = @ob.FieldErrors::of_field_errors(
            field_errors,
            known=known_rendered_pointers(state.plans),
          )
          state.status_line = "Local schema validation failed"
        }
        Blocked(reason) =>
          state.status_line = "Blocked: \{block_reason_label(reason)}"
      }
      state
    }
    HttpWake => {
      drain_http(state)
      state
    }
    ConflictReload => {
      if state.driver.draft(state.form_id) is Some(draft) {
        let events = state.driver.edit(
          state.form_id,
          ConfirmConflict(
            action=ReloadFromServer,
            confirmed_edit_gen=draft.edit_gen,
          ),
        )
        sync_and_record_events(state, events)
        state.errors = @ob.FieldErrors::empty()
        state.status_line = "Reloaded server revision into draft"
      }
      state
    }
    ConflictKeep => {
      if state.driver.draft(state.form_id) is Some(draft) {
        let events = state.driver.edit(
          state.form_id,
          ConfirmConflict(
            action=KeepLocalDraft,
            confirmed_edit_gen=draft.edit_gen,
          ),
        )
        sync_and_record_events(state, events)
        state.status_line = "Kept local draft on new server revision; click Save to retry"
      }
      state
    }
    ReplayFrozen => {
      if state.frozen_intent is Some(intent_id) {
        let events = state.driver.resolve(
          intent_id,
          ReplaySameKey,
          now_ms=state.now_ms,
        )
        sync_and_record_events(state, events)
        state.status_line = "Replaying frozen intent #\{intent_id} under key \{state.last_key}..."
        drain_http(state)
      }
      state
    }
    AbandonFrozen => {
      if state.frozen_intent is Some(intent_id) {
        let events = state.driver.resolve(
          intent_id,
          Abandon,
          now_ms=state.now_ms,
        )
        sync_and_record_events(state, events)
        state.frozen_intent = None
        state.status_line = "Abandoned frozen intent #\{intent_id}"
      }
      state
    }
    ToggleTheme => {
      state.dark = !state.dark
      state
    }
  }
}

///|
fn status_badge(
  label : String,
  theme : @base.Theme,
  highlight~ : Bool = false,
) -> @element.Element[PreviewMsg] {
  @element.div()
  .padding_xy(8.0, 4.0)
  .radius(6.0)
  .bg(if highlight { theme.accent } else { theme.bg_elevated })
  .border(1.0, theme.border)
  .child(
    @element.text(
      label,
      size_pt=theme.label_size_pt,
      color=theme.text_primary,
      wrap=false,
    ),
  )
}

///|
fn preview_view(state : PreviewState) -> @element.Element[PreviewMsg] {
  let theme = if state.dark { @base.Theme::dark() } else { @base.Theme::light() }
  guard state.driver.draft(state.form_id) is Some(draft) else {
    return @element.div()
      .padding(20.0)
      .bg(theme.bg_surface)
      .child(@element.text("Form closed", color=theme.text_primary))
  }
  let rendered = @ob.render_form(
    state=state.view_state,
    draft~,
    config=state.config,
    plans=state.plans,
    errors=state.errors,
    theme~,
    lift=ev => Field(ev),
    width_pt=460.0,
  )
  let rev = draft.base_revision.unwrap_or("none")
  let in_flight = http_pool.val.request_count()
  let header = @base.row(
    [
      @element.text(
        "op_binding · Web (Wasm-GC) Preview",
        size_pt=18.0,
        color=theme.text_primary,
        wrap=false,
      ),
      @base.spacer(),
      @base.button(
        if state.dark { "Light" } else { "Dark" },
        ToggleTheme,
        theme,
        1001UL,
      ),
    ],
    gap=12.0,
  )
  let badges = @base.row(
    [
      status_badge("rev: \{rev}", theme),
      status_badge("edit_gen: \{draft.edit_gen}", theme),
      status_badge("dirty: \{draft.dirty}", theme, highlight=draft.dirty),
      status_badge("in_flight: \{in_flight}", theme, highlight=in_flight > 0),
    ],
    gap=8.0,
  )
  let actions = @base.row(
    [
      @base.button("Refresh (GET)", Refresh, theme, 1002UL),
      @base.button(
        "Save (PATCH)",
        Submit,
        theme,
        1003UL,
        primary=true,
        disabled=state.frozen_intent is Some(_) ||
          draft.pending_conflict() is Some(_),
      ),
    ],
    gap=10.0,
  )
  let sections : Array[@element.Element[PreviewMsg]] = [
    header,
    badges,
    @base.divider(theme),
    rendered.root,
    actions,
  ]
  if draft.pending_conflict() is Some(conflict) {
    let server_rev = conflict.server_snapshot.revision.unwrap_or("?")
    let server_title = match conflict.server_snapshot.field("/title") {
      Some(RawText(t)) => t
      _ => ""
    }
    sections.push(
      @element.div()
      .col()
      .w_pt(460.0)
      .padding(12.0)
      .gap(8.0)
      .radius(8.0)
      .bg(theme.bg_elevated)
      .border(1.0, theme.border_error)
      .child(
        @element.text(
          "409 Conflict: server is at rev \{server_rev} (title: \"\{server_title}\")",
          size_pt=theme.label_size_pt,
          color=theme.text_error,
          wrap=true,
        ),
      )
      .child(
        @base.row(
          [
            @base.button("Reload from Server", ConflictReload, theme, 1004UL),
            @base.button(
              "Keep Local Draft",
              ConflictKeep,
              theme,
              1005UL,
              primary=true,
            ),
          ],
          gap=8.0,
        ),
      ),
    )
  }
  if state.frozen_intent is Some(intent_id) {
    sections.push(
      @element.div()
      .col()
      .w_pt(460.0)
      .padding(12.0)
      .gap(8.0)
      .radius(8.0)
      .bg(theme.bg_elevated)
      .border(1.0, theme.border_error)
      .child(
        @element.text(
          "Outcome unknown for intent #\{intent_id} (key: \{state.last_key})",
          size_pt=theme.label_size_pt,
          color=theme.text_error,
          wrap=true,
        ),
      )
      .child(
        @base.row(
          [
            @base.button(
              "Replay Same Key",
              ReplayFrozen,
              theme,
              1006UL,
              primary=true,
            ),
            @base.button("Abandon", AbandonFrozen, theme, 1007UL),
          ],
          gap=8.0,
        ),
      ),
    )
  }
  sections.push(
    @element.text(
      state.status_line,
      size_pt=theme.label_size_pt,
      color=theme.text_muted,
      wrap=true,
    ),
  )
  let root = @element.div()
    .col()
    .w(Pct(100.0))
    .h(Pct(100.0))
    .padding(24.0)
    .gap(14.0)
    .bg(theme.bg_surface)
    .children(sections)
  @element.layer_stack(root, rendered.overlays)
}

///|
fn build_initial_state(base_url : String) -> PreviewState {
  let spec = issues_rename_spec()
  let contract = @ob.OpContract::of_spec(
    spec,
    contract_rev="web-preview-1",
    revision_pointer="/expected_revision",
  )
  let config = make_config()
  let plans = @ob.field_plans(contract~, config~)
  let session = @ob.BindingSession::new(
    identity=@ob.IntentScope::new(
      service_origin=base_url,
      tenant="preview",
      subject="browser-user",
    ),
    keys=@ob.KeyMint::new(@ob.SequenceKeySource::new(prefix="webkey")),
  )
  let driver = @ob.BindingDriver::new(
    session~,
    credentials=@ob.Credentials::bearer("preview-token"),
  )
  if @ob.OpRoute::of_spec(
      spec,
      base_path="/api",
      revision_of=extract_revision,
      snapshot_of=extract_conflict_snapshot,
    )
    is Some(route) {
    driver.register(route)
  }
  driver.register(
    @ob.OpRoute::of_bind(
      op_name="issues_get",
      effect=ReadOnly,
      bind=@spec.HttpBind::new(Get, "/issues/ISS-1"),
      base_path="/api",
      revision_of=extract_revision,
    ),
  )
  let seeded = config.seed_values(contract~)
  seeded["/title"] = RawText("Loading...")
  seeded["/status"] = RawText("open")
  let form_id = driver.open_form(contract~, values=seeded)
  let draft = match driver.draft(form_id) {
    Some(d) => d
    None =>
      @ob.DraftState::new(form_instance_id=form_id, contract~, values=seeded)
  }
  let state : PreviewState = {
    driver,
    config,
    plans,
    form_id,
    view_state: @ob.FormViewState::new(
      form_instance_id=form_id,
      draft~,
      plans~,
    ),
    errors: @ob.FieldErrors::empty(),
    status_line: "Connecting to \{base_url}/api/issues/ISS-1...",
    frozen_intent: None,
    last_key: "",
    dark: true,
    now_ms: 0UL,
  }
  ignore(driver.begin_refresh(op_name="issues_get", forms=[form_id]))
  drain_http(state)
  state
}

///|
#export_name("nb_wb_protocol_version")
pub fn nb_wb_protocol_version(index : Int32) -> Int32 {
  web_driver.protocol_version(index)
}

///|
#export_name("nb_wb_init")
pub fn nb_wb_init(
  vw : Float,
  vh : Float,
  dpr : Float,
  primary_mod : Int32,
  shell_caps : Int32,
  base_url : String,
) -> Int32 {
  let origin = if base_url == "" { "http://127.0.0.1:8787" } else { base_url }
  http_pool.val = @ob_web.WebPool::new(capacity=4, base_url=origin)
  web_driver.init(dpr, primary_mod, shell_caps, scale => {
    let state = build_initial_state(origin)
    let app : @element.App[PreviewState, PreviewMsg] = {
      update: preview_update,
      view: preview_view,
      on_host: _ => None,
    }
    @element.Runtime::new(
      app,
      state,
      vw,
      vh,
      scale,
      clear_color=@base.Theme::dark().bg_surface,
    )
  })
}

///|
#export_name("nb_wb_step")
pub fn nb_wb_step(
  now_ms : Double,
  vw : Float,
  vh : Float,
  dpr : Float,
) -> Int32 {
  if web_driver.runtime() is Some(rt) {
    if now_ms >= 0.0 {
      rt.state().now_ms = now_ms.to_uint64()
    }
  }
  web_driver.step(now_ms, vw, vh, dpr)
}

///|
#export_name("nb_wb_needs_frame")
pub fn nb_wb_needs_frame() -> Int32 {
  web_driver.needs_frame()
}

///|
#export_name("nb_wb_dispose")
pub fn nb_wb_dispose() -> Int32 {
  http_pool.val.dispose()
  web_driver.dispose()
}

///|
#export_name("nb_wb_push_pointer")
pub fn nb_wb_push_pointer(
  x : Float,
  y : Float,
  phase : Int32,
  button : Int32,
  mods : Int32,
  seq : Int32,
) -> Unit {
  web_driver.push_pointer(x, y, phase, button, mods, seq)
}

///|
#export_name("nb_wb_push_scroll")
pub fn nb_wb_push_scroll(
  x : Float,
  y : Float,
  dx : Float,
  dy : Float,
  precise : Int32,
  phase : Int32,
  momentum : Int32,
  mods : Int32,
) -> Unit {
  web_driver.push_scroll(x, y, dx, dy, precise, phase, momentum, mods)
}

///|
#export_name("nb_wb_push_key")
pub fn nb_wb_push_key(
  vk : Int32,
  mods : Int32,
  phase : Int32,
  composing : Int32,
  unmod_text : String,
  insert_text : String,
) -> Unit {
  web_driver.push_key(vk, mods, phase, composing, unmod_text, insert_text)
}

///|
#export_name("nb_wb_push_ime_marked")
pub fn nb_wb_push_ime_marked(
  text : String,
  sel_start : Int32,
  sel_len : Int32,
  clause_start : Int32,
  clause_len : Int32,
  clause_style : Int32,
) -> Unit {
  web_driver.push_ime_marked(
    text, sel_start, sel_len, clause_start, clause_len, clause_style,
  )
}

///|
#export_name("nb_wb_push_ime_commit")
pub fn nb_wb_push_ime_commit(text : String) -> Unit {
  web_driver.push_ime_commit(text)
}

///|
#export_name("nb_wb_push_ime_unmark")
pub fn nb_wb_push_ime_unmark() -> Unit {
  web_driver.push_ime_unmark()
}

///|
#export_name("nb_wb_push_paste")
pub fn nb_wb_push_paste(text : String) -> Unit {
  web_driver.push_paste(text)
}

///|
#export_name("nb_wb_push_ax_action")
pub fn nb_wb_push_ax_action(
  action_kind : Int32,
  ax_rev : Int32,
  id_lo : Int32,
  id_hi : Int32,
  value : String,
) -> Unit {
  web_driver.push_ax_action(action_kind, ax_rev, id_lo, id_hi, value)
}

///|
#export_name("nb_wb_font_ready")
pub fn nb_wb_font_ready() -> Unit {
  web_driver.font_ready()
}

///|
#export_name("nb_wb_debug_stat")
pub fn nb_wb_debug_stat(kind : Int32) -> Int32 {
  web_driver.stat(kind)
}

// --- NativeBit `connectHttpGroup` exports ---

///|
#export_name("request_count")
pub fn request_count() -> Int32 {
  http_pool.val.request_count()
}

///|
#export_name("request_ticket")
pub fn request_ticket(index : Int32) -> Int32 {
  http_pool.val.request_ticket(index)
}

///|
#export_name("request_method")
pub fn request_method(index : Int32) -> String {
  http_pool.val.request_method(index)
}

///|
#export_name("request_url")
pub fn request_url(index : Int32) -> String {
  http_pool.val.request_url(index)
}

///|
#export_name("request_headers")
pub fn request_headers(index : Int32) -> String {
  http_pool.val.request_headers(index)
}

///|
#export_name("request_body")
pub fn request_body(index : Int32) -> String {
  http_pool.val.request_body(index)
}

///|
#export_name("receive")
pub fn receive(
  ticket : Int32,
  status : Int32,
  ms : Int32,
  body : String,
) -> Int32 {
  if http_pool.val.receive(ticket, status, elapsed_ms=ms, body~) &&
    web_driver.post_message(HttpWake) {
    1
  } else {
    0
  }
}

// --- Preview inspection & test helpers ---

///|
#export_name("nb_preview_state_json")
pub fn nb_preview_state_json() -> String {
  guard web_driver.runtime() is Some(rt) else { return "{}" }
  let state = rt.state()
  let draft_opt = state.driver.draft(state.form_id)
  let rev = match draft_opt {
    Some(d) => d.base_revision.unwrap_or("")
    None => ""
  }
  let title = match draft_opt {
    Some(d) => @ob.draft_text(d, "/title")
    None => ""
  }
  let status = match draft_opt {
    Some(d) => @ob.draft_text(d, "/status")
    None => ""
  }
  let dirty = match draft_opt {
    Some(d) => d.dirty
    None => false
  }
  let edit_gen = match draft_opt {
    Some(d) => d.edit_gen.to_string()
    None => "0"
  }
  let conflict = match draft_opt {
    Some(d) => d.pending_conflict() is Some(_)
    None => false
  }
  let receipts = state.driver
    .session()
    .receipts.records_for(state.driver.session().identity)
    .length()
  Json::object({
    "revision": Json::string(rev),
    "title": Json::string(title),
    "status": Json::string(status),
    "dirty": Json::boolean(dirty),
    "edit_gen": Json::string(edit_gen),
    "pending_conflict": Json::boolean(conflict),
    "frozen_intent": Json::boolean(state.frozen_intent is Some(_)),
    "last_key": Json::string(state.last_key),
    "receipt_count": Json::number(receipts.to_double()),
    "in_flight": Json::number(http_pool.val.request_count().to_double()),
    "status_line": Json::string(state.status_line),
  }).stringify()
}

///|
#export_name("nb_preview_set_title")
pub fn nb_preview_set_title(title : String) -> Int32 {
  if web_driver.post_message(
      Field(Draft(event=EditField(pointer="/title", value=RawText(title)))),
    ) {
    1
  } else {
    0
  }
}

///|
#export_name("nb_preview_action")
pub fn nb_preview_action(action : String) -> Int32 {
  let msg : PreviewMsg? = match action {
    "refresh" => Some(Refresh)
    "submit" => Some(Submit)
    "conflict_reload" => Some(ConflictReload)
    "conflict_keep" => Some(ConflictKeep)
    "replay_frozen" => Some(ReplayFrozen)
    "abandon_frozen" => Some(AbandonFrozen)
    "toggle_theme" => Some(ToggleTheme)
    _ => None
  }
  match msg {
    Some(m) => if web_driver.post_message(m) { 1 } else { 0 }
    None => 0
  }
}
