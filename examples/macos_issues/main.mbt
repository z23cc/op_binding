// Real windowed macOS native collaborative Issues workbench.
//
// Connects `z23cc/op_binding` + `z23cc/op_binding/transport/macos` (`ClientPool`)
// + NativeBit (`@macos.run` with NBAX v5 accessibility and zero-spin
// `@element.WindowSource` polling) directly to a live `z23cc/webbit`
// `examples/issues` HTTP + Streamable HTTP MCP server.
//
// Usage:
//   macos_issues.exe --url http://127.0.0.1:8080 [--smoke]

///|
priv struct IssueSummary {
  id : String
  title : String
  status : String
  tags : Array[String]
  revision : Int32
}

///|
priv struct RenameInput {
  id : String
  title : String
  expected_revision : Int32
}

///|
priv struct CreateInput {
  title : String
  audit_token : String?
}

///|
priv struct IssueOutput {
  id : String
  title : String
  status : String
  tags : Array[String]
  revision : Int32
}

///|
fn issue_output_schema() -> @schema.Schema[IssueOutput] {
  @schema.object(b => {
    let id = b.req("id", @schema.string(min_len=1), s => s.id)
    let title = b.req("title", @schema.string(min_len=1), s => s.title)
    let status = b.req("status", @schema.string(min_len=1), s => s.status)
    let tags = b.req("tags", @schema.array(@schema.string(min_len=1)), s => {
      s.tags
    })
    let revision = b.req("revision", @schema.int(min=1), s => s.revision)
    r => {
      id: r.get(id),
      title: r.get(title),
      status: r.get(status),
      tags: r.get(tags),
      revision: r.get(revision),
    }
  })
}

///|
fn rename_issue_spec() -> @spec.OpSpec[RenameInput, IssueOutput, Error] {
  let input : @schema.Schema[RenameInput] = @schema.object(b => {
    let id = b.req("id", @schema.string(min_len=1, trim=true), s => s.id)
    let title = b.req(
      "title",
      @schema.string(min_len=3, max_len=120, trim=true),
      s => s.title,
    )
    let expected_revision = b.req("expected_revision", @schema.int(min=1), s => {
      s.expected_revision
    })
    r => {
      id: r.get(id),
      title: r.get(title),
      expected_revision: r.get(expected_revision),
    }
  })
  @spec.OpSpec::new(
    name="issues_rename",
    summary="Rename an existing issue under an optimistic lock",
    effect=Mutating,
    idempotent=false,
    replay=Required,
    input~,
    output=issue_output_schema(),
    http=@spec.HttpBind::new(Patch, "/issues/{id}"),
    reconcile_ops=["issues_list"],
  )
}

///|
fn create_issue_spec() -> @spec.OpSpec[CreateInput, IssueOutput, Error] {
  let input : @schema.Schema[CreateInput] = @schema.object(b => {
    let title = b.req(
      "title",
      @schema.string(min_len=3, max_len=120, trim=true),
      s => s.title,
    )
    let audit_token = b.opt(
      "audit_token",
      @schema.string(min_len=4),
      s => s.audit_token,
      secret=true,
    )
    r => { title: r.get(title), audit_token: r.get(audit_token), }
  })
  @spec.OpSpec::new(
    name="issues_create",
    summary="Create a new issue",
    effect=Mutating,
    idempotent=false,
    replay=Required,
    input~,
    output=issue_output_schema(),
    http=@spec.HttpBind::new(Post, "/issues", success_status=201),
    reconcile_ops=["issues_list"],
  )
}

///|
fn extract_revision(json : @json.Json) -> String? {
  match json {
    Object(fields) =>
      match fields.get("revision") {
        Some(Number(n, ..)) => Some(n.to_int().to_string())
        Some(String(s)) => Some(s)
        _ => None
      }
    _ => None
  }
}

///|
fn parse_issue_item(json : @json.Json) -> IssueSummary? {
  guard json is Object(fields) else { return None }
  guard fields.get("id") is Some(String(id)) else { return None }
  guard fields.get("title") is Some(String(title)) else { return None }
  let status = match fields.get("status") {
    Some(String(s)) => s
    _ => "open"
  }
  let revision = match fields.get("revision") {
    Some(Number(n, ..)) => n.to_int()
    _ => 1
  }
  let tags : Array[String] = []
  if fields.get("tags") is Some(Array(items)) {
    for item in items {
      if item is String(tag) {
        tags.push(tag)
      }
    }
  }
  Some({ id, title, status, tags, revision, })
}

///|
fn parse_issue_list(json : @json.Json) -> Array[IssueSummary] {
  let out : Array[IssueSummary] = []
  guard json is Object(fields) else { return out }
  guard fields.get("items") is Some(Array(items)) else { return out }
  for item in items {
    if parse_issue_item(item) is Some(summary) {
      out.push(summary)
    }
  }
  out.sort_by((a, b) => a.id.compare(b.id))
  out
}

///|
priv enum ActivePane {
  EditIssue
  CreateIssue
}

///|
priv enum WorkbenchMsg {
  RenameField(@ob.FieldEvent)
  CreateField(@ob.FieldEvent)
  CreateSecretEdit(@base.TextInputEvent)
  SelectIssue(String)
  SwitchPane(ActivePane)
  RefreshList
  SubmitRename
  SubmitCreate
  SimulateAgentMcpRename
  ConflictReload
  ConflictKeep
  ReplayFrozen
  ReconcileFrozen
  AbandonFrozen
  ToggleTheme
  DriverTick(Array[@ob.DriverEvent])
  AgentTick(String)
}

///|
priv struct WorkbenchState {
  base_url : String
  driver : @ob.BindingDriver
  pool : @ob_macos.ClientPool
  agent_pool : @ob_macos.ClientPool
  mut agent_ticket : Int32
  mut agent_in_flight : (Int32, @ob.OpHttpRequest)?
  mut agent_step : Int32
  rename_contract : @ob.OpContract
  create_contract : @ob.OpContract
  mut issues : Array[IssueSummary]
  mut selected_id : String
  mut pane : ActivePane
  // Rename form state for the currently selected issue
  mut rename_config : @ob.FieldBindingConfig[WorkbenchMsg]
  mut rename_plans : Array[@ob.FieldPlan]
  mut rename_form_id : UInt64
  mut rename_view : @ob.FormViewState
  mut rename_errors : @ob.FieldErrors
  // Create form state with a custom writeOnly slot for `/audit_token`
  create_config : @ob.FieldBindingConfig[WorkbenchMsg]
  create_plans : Array[@ob.FieldPlan]
  mut create_form_id : UInt64
  mut create_view : @ob.FormViewState
  mut create_errors : @ob.FieldErrors
  mut secret_input : @base.TextInputModel
  // Recovery & status
  mut pending_conflict_intent : UInt64?
  mut needs_conflict_refresh : Bool
  mut frozen_intent : UInt64?
  mut last_key : String
  mut status_line : String
  mut dark : Bool
}

///|
fn now_ms() -> UInt64 {
  @macos.host_now_ns() / 1_000_000UL
}

///|
fn make_rename_config(
  issue_id : String,
  revision : String?,
) -> @ob.FieldBindingConfig[WorkbenchMsg] {
  @ob.FieldBindingConfig::new()
  .with_source(pointer="/id", source=ContextValue(Json::string(issue_id)))
  .with_source(pointer="/expected_revision", source=ResourceRevision(revision))
  .with_label(pointer="/title", label="Issue Title (min 3 chars)")
  .with_order(["/title"])
}

///|
fn make_create_config(
  secret_model : () -> @base.TextInputModel,
) -> @ob.FieldBindingConfig[WorkbenchMsg] {
  @ob.FieldBindingConfig::new()
  .with_label(pointer="/title", label="New Issue Title (min 3 chars)")
  .with_label(
    pointer="/audit_token",
    label="Audit Token (writeOnly custom slot)",
  )
  .with_order(["/title", "/audit_token"])
  .with_custom_widget(pointer="/audit_token", render=ctx => {
    // Demonstrate per-field escape hatch on a writeOnly field: render our own
    // controlled input bound to `ctx.input_key`, preserving NBAX v5 `ax_invalid`
    // and error node wiring while keeping the secret out of FormViewState.
    let masked_count = match ctx.value {
      RawText(s) => s.length()
      _ => 0
    }
    @element.div()
    .col()
    .gap(4.0)
    .child(
      @base.text_input_view(
        secret_model(),
        ev => CreateSecretEdit(ev),
        ctx.theme,
        ctx.input_key,
        label="\{ctx.label} [\{masked_count} chars]",
        error=ctx.error,
        width_pt=480.0,
      ),
    )
  })
}

///|
fn find_issue(issues : Array[IssueSummary], id : String) -> IssueSummary? {
  for item in issues {
    if item.id == id {
      return Some(item)
    }
  }
  None
}

///|
fn open_rename_for_issue(state : WorkbenchState, issue : IssueSummary) -> Unit {
  if state.rename_form_id != 0UL {
    state.driver.close_form(state.rename_form_id)
  }
  let rev = issue.revision.to_string()
  let config = make_rename_config(issue.id, Some(rev))
  let plans = @ob.field_plans(contract=state.rename_contract, config~)
  let seeded = config.seed_values(contract=state.rename_contract)
  seeded["/title"] = RawText(issue.title)
  let form_id = state.driver.open_form(
    contract=state.rename_contract,
    base_revision=rev,
    values=seeded,
  )
  let draft = match state.driver.draft(form_id) {
    Some(d) => d
    None =>
      @ob.DraftState::new(
        form_instance_id=form_id,
        contract=state.rename_contract,
        base_revision=rev,
        values=seeded,
      )
  }
  state.selected_id = issue.id
  state.rename_config = config
  state.rename_plans = plans
  state.rename_form_id = form_id
  state.rename_view = @ob.FormViewState::new(
    form_instance_id=form_id,
    draft~,
    plans~,
  )
  state.rename_errors = @ob.FieldErrors::empty()
  state.pending_conflict_intent = None
  state.needs_conflict_refresh = false
}

///|
fn reset_create_form(state : WorkbenchState) -> Unit {
  if state.create_form_id != 0UL {
    state.driver.close_form(state.create_form_id)
  }
  let seeded = state.create_config.seed_values(contract=state.create_contract)
  seeded["/title"] = RawText("")
  let form_id = state.driver.open_form(
    contract=state.create_contract,
    values=seeded,
  )
  let draft = match state.driver.draft(form_id) {
    Some(d) => d
    None =>
      @ob.DraftState::new(
        form_instance_id=form_id,
        contract=state.create_contract,
        values=seeded,
      )
  }
  state.create_form_id = form_id
  state.create_view = @ob.FormViewState::new(
    form_instance_id=form_id,
    draft~,
    plans=state.create_plans,
  )
  state.create_errors = @ob.FieldErrors::empty()
  state.secret_input = @base.TextInputModel::new(text="")
}

///|
fn rendered_pointers(plans : Array[@ob.FieldPlan]) -> Array[String] {
  plans.filter(p => p.rendered).map(p => p.pointer)
}

///|
fn schedule_list_refresh(state : WorkbenchState) -> Unit {
  let (_, events) = state.driver.begin_refresh(
    op_name="issues_list",
    canonical_query="all",
    now_ms=now_ms(),
  )
  handle_driver_events(state, events)
  ignore(state.driver.pump(state.pool, now_ms=now_ms()))
}

///|
fn apply_list_from_cache(state : WorkbenchState) -> Unit {
  let key = state.driver.session().identity.resource_key(
    op_name="issues_list",
    canonical_query="all",
  )
  guard state.driver.session().resources.get(key) is Some(entry) else { return }
  let parsed = parse_issue_list(entry.value())
  state.issues = parsed
  if state.issues.is_empty() {
    return
  }
  // If we have not opened a detail form yet, open the first issue.
  if state.rename_form_id == 0UL {
    open_rename_for_issue(state, state.issues[0])
    return
  }
  guard find_issue(state.issues, state.selected_id) is Some(latest) else {
    open_rename_for_issue(state, state.issues[0])
    return
  }
  let latest_rev = latest.revision.to_string()
  if state.needs_conflict_refresh {
    // The real WebBit `examples/issues` server's 409 fault carries no embedded
    // snapshot; now that `GET /issues` returned the authoritative newer title
    // and revision, feed `ServerSnapshot` into `ConflictDetected` so the user
    // can inspect the Agent's title and pick Reload or Keep Local Draft.
    state.needs_conflict_refresh = false
    let snapshot = @ob.ServerSnapshot::new(revision=latest_rev, values={
      "/title": RawText(latest.title),
    })
    let evs = state.driver.edit(
      state.rename_form_id,
      ConflictDetected(
        intent_id=state.pending_conflict_intent,
        server_snapshot=snapshot,
      ),
    )
    handle_driver_events(state, evs)
    state.status_line = "409 conflict: server is at r\{latest_rev} (\"\{latest.title}\"). Choose Reload or Keep Draft."
    return
  }
  // Push fresh server values into the open rename form; if the draft is dirty
  // or composing, `DraftState` automatically protects user text & base_revision.
  let refresh_events = state.driver.edit(
    state.rename_form_id,
    ResourceRefresh(revision=Some(latest_rev), values={
      "/title": RawText(latest.title),
    }),
  )
  handle_driver_events(state, refresh_events)
  if state.driver.draft(state.rename_form_id) is Some(draft) {
    state.rename_view = state.rename_view.sync_from_draft(draft~)
  }
}

///|
fn handle_driver_events(
  state : WorkbenchState,
  events : Array[@ob.DriverEvent],
) -> Unit {
  for event in events {
    match event {
      Queried(ticket~, admission~) =>
        if ticket.key.op_name == "issues_list" {
          match admission {
            Accepted => {
              apply_list_from_cache(state)
              if !state.needs_conflict_refresh &&
                !(state.driver.draft(state.rename_form_id) is Some(d) &&
                d.pending_conflict() is Some(_)) {
                state.status_line = "Synced \{state.issues.length()} issues from \{state.base_url}"
              }
            }
            DiscardedLate =>
              state.status_line = "Ignored late GET /issues response"
            DiscardedStaleEpoch =>
              state.status_line = "Ignored stale-epoch response"
          }
        }
      Settled(intent_id~, decision~, fault~) => {
        let intent_opt = state.driver.session().intents.get(intent_id)
        let is_create = match intent_opt {
          Some(i) => i.op_name == "issues_create"
          None => false
        }
        if intent_opt is Some(i) && i.replay_key() is Some(k) {
          state.last_key = k.as_str()
        }
        match decision {
          Committed(received_at_seq~) => {
            state.frozen_intent = None
            state.pending_conflict_intent = None
            state.needs_conflict_refresh = false
            if is_create {
              state.create_errors = @ob.FieldErrors::empty()
              // Switch to the newly created issue if present in receipt output.
              if state.driver.session().receipts.for_intent(
                  intent_id,
                  scope=state.driver.session().identity,
                )
                is Some(rec) &&
                parse_issue_item(rec.decoded_output()) is Some(created) {
                state.selected_id = created.id
                open_rename_for_issue(state, created)
                state.pane = EditIssue
              }
              reset_create_form(state)
              state.status_line = "Created issue (receipt #\{received_at_seq})"
            } else {
              state.rename_errors = @ob.FieldErrors::empty()
              state.status_line = "Saved rename (receipt #\{received_at_seq}, key \{state.last_key})"
            }
            schedule_list_refresh(state)
          }
          RevisionConflict(..) => {
            state.frozen_intent = None
            state.pending_conflict_intent = Some(intent_id)
            state.needs_conflict_refresh = true
            state.status_line = "409 revision_conflict — fetching latest issue from server..."
            schedule_list_refresh(state)
          }
          FrozenForReconcile(intent_id~, reconcile_ops~) => {
            state.frozen_intent = Some(intent_id)
            let ops = reconcile_ops.join(", ")
            state.status_line = "Write outcome unknown (intent #\{intent_id}); reconcile [\{ops}] or replay \{state.last_key}"
          }
          RetryBudgetExhausted(intent_id~) => {
            state.frozen_intent = Some(intent_id)
            state.status_line = "In-flight retries exhausted (intent #\{intent_id})"
          }
          RetrySameKey(after_ms~, ..) => {
            let ms = after_ms.unwrap_or(0)
            state.status_line = "Server busy (in_flight); retrying same key in \{ms}ms"
          }
          FieldErrors(field_errors) => {
            state.frozen_intent = None
            let known = if is_create {
              rendered_pointers(state.create_plans)
            } else {
              rendered_pointers(state.rename_plans)
            }
            let errs = match fault {
              Some(f) => @ob.FieldErrors::of_fault(f, known~)
              None => @ob.FieldErrors::of_field_errors(field_errors, known~)
            }
            if is_create {
              state.create_errors = errs
            } else {
              state.rename_errors = errs
            }
            state.status_line = "Server validation failed (422)"
          }
          Rejected(code~) => {
            state.frozen_intent = None
            let known = if is_create {
              rendered_pointers(state.create_plans)
            } else {
              rendered_pointers(state.rename_plans)
            }
            let errs = match fault {
              Some(f) => @ob.FieldErrors::of_fault(f, known~)
              None => @ob.FieldErrors::empty()
            }
            if is_create {
              state.create_errors = errs
            } else {
              state.rename_errors = errs
            }
            state.status_line = "Rejected: \{code}"
          }
          KeyBoundToOtherArguments(intent_id~) => {
            state.frozen_intent = Some(intent_id)
            state.status_line = "Key collision on intent #\{intent_id}"
          }
          AccessRevoked => {
            state.frozen_intent = None
            state.status_line = "401/403 access revoked; cache cleared"
          }
          UnknownIntent(_) | StaleIntent(_) => ()
        }
      }
      FocusRequested(form_instance_id~, pointer~) =>
        if form_instance_id == state.rename_form_id {
          if state.driver.draft(state.rename_form_id) is Some(draft) {
            state.rename_view = state.rename_view.request_focus(
              pointer,
              plans=state.rename_plans,
              draft~,
            )
          }
        } else if form_instance_id == state.create_form_id {
          if state.driver.draft(state.create_form_id) is Some(draft) {
            state.create_view = state.create_view.request_focus(
              pointer,
              plans=state.create_plans,
              draft~,
            )
          }
        }
      ReadFailed(reason~, ..) => state.status_line = "Read failed: \{reason}"
      Raised(effect~) =>
        match effect {
          Notice(RemoteUpdated(revision~)) =>
            if state.driver.draft(state.rename_form_id) is Some(d) &&
              d.is_locked() &&
              d.pending_conflict() is None {
              let rev = revision.unwrap_or("?")
              state.status_line = "Remote moved to r\{rev}; dirty/composing draft protected"
            }
          _ => ()
        }
      RefreshSkipped(reason~, ..) =>
        state.status_line = "Refresh skipped: \{reason}"
      Unroutable(op_name~, ..) => state.status_line = "Unroutable: \{op_name}"
    }
  }
  if state.driver.draft(state.rename_form_id) is Some(draft) {
    state.rename_view = state.rename_view.sync_from_draft(draft~)
  }
  if state.driver.draft(state.create_form_id) is Some(draft) {
    state.create_view = state.create_view.sync_from_draft(draft~)
  }
}

///|
/// Build a real Streamable HTTP MCP `tools/call` (`issues_rename`) request
/// simulating an AI Agent concurrently renaming the selected issue.
fn build_agent_mcp_rename(
  issue : IssueSummary,
  step : Int32,
) -> @ob.OpHttpRequest {
  let payload = Json::object({
    "jsonrpc": Json::string("2.0"),
    "id": Json::number(step.to_double()),
    "method": Json::string("tools/call"),
    "params": Json::object({
      "name": Json::string("issues_rename"),
      "arguments": Json::object({
        "id": Json::string(issue.id),
        "title": Json::string("Agent MCP rename #\{step}"),
        "expected_revision": Json::number(issue.revision.to_double()),
      }),
    }),
  })
  @ob.OpHttpRequest::new(verb=Post, path="/mcp", body=payload, headers=[
    ("Authorization", "Bearer editor-tok"),
    ("Idempotency-Key", "agent-mcp-\{issue.id}-\{issue.revision}-\{step}"),
  ])
}

///|
fn workbench_update(
  state : WorkbenchState,
  msg : WorkbenchMsg,
) -> WorkbenchState {
  match msg {
    RenameField(event) => {
      if state.driver.draft(state.rename_form_id) is Some(draft) {
        let (next_view, draft_events) = state.rename_view.apply(event, draft~)
        state.rename_view = next_view.clear_focus_request()
        for ev in draft_events {
          handle_driver_events(
            state,
            state.driver.edit(state.rename_form_id, ev),
          )
        }
        if !draft_events.is_empty() {
          state.rename_errors = @ob.FieldErrors::empty()
        }
      }
      state
    }
    CreateField(event) => {
      if state.driver.draft(state.create_form_id) is Some(draft) {
        let (next_view, draft_events) = state.create_view.apply(event, draft~)
        state.create_view = next_view.clear_focus_request()
        for ev in draft_events {
          handle_driver_events(
            state,
            state.driver.edit(state.create_form_id, ev),
          )
        }
        if !draft_events.is_empty() {
          state.create_errors = @ob.FieldErrors::empty()
        }
      }
      state
    }
    CreateSecretEdit(ev) => {
      let (next_model, _) = @base.text_input_update(state.secret_input, ev)
      state.secret_input = next_model
      let text = next_model.edit.committed_text()
      let value : @ob.FieldDraft = if text == "" {
        Absent
      } else {
        RawText(text)
      }
      handle_driver_events(
        state,
        state.driver.edit(
          state.create_form_id,
          EditField(pointer="/audit_token", value~),
        ),
      )
      state
    }
    SelectIssue(id) => {
      if find_issue(state.issues, id) is Some(issue) {
        open_rename_for_issue(state, issue)
        state.pane = EditIssue
        state.status_line = "Selected \{issue.id} (r\{issue.revision})"
      }
      state
    }
    SwitchPane(pane) => {
      state.pane = pane
      state
    }
    RefreshList => {
      state.status_line = "Refreshing GET /issues..."
      schedule_list_refresh(state)
      state
    }
    SubmitRename => {
      let blocks = @ob.submit_blocks(state.rename_plans)
      if !blocks.is_empty() {
        state.rename_errors = @ob.FieldErrors::empty().with_blocks(blocks)
        state.status_line = "Blocked by view submit gate"
        return state
      }
      let (outcome, events) = state.driver.submit(
        state.rename_form_id,
        now_ms=now_ms(),
      )
      handle_driver_events(state, events)
      match outcome {
        Submitted(intent_id~) => {
          if state.driver.session().intents.get(intent_id) is Some(i) &&
            i.replay_key() is Some(k) {
            state.last_key = k.as_str()
          }
          state.status_line = "PATCH /issues/\{state.selected_id} (key \{state.last_key})..."
          ignore(state.driver.pump(state.pool, now_ms=now_ms()))
        }
        Blocked(NormalizationFailed(errs)) => {
          state.rename_errors = @ob.FieldErrors::of_field_errors(
            errs,
            known=rendered_pointers(state.rename_plans),
          )
          state.status_line = "Local validation failed (title min 3 chars)"
        }
        Blocked(ComposingInProgress(_)) =>
          state.status_line = "Finish IME composition before saving"
        Blocked(_) => state.status_line = "Submit blocked by session guard"
      }
      state
    }
    SubmitCreate => {
      let blocks = @ob.submit_blocks(state.create_plans)
      if !blocks.is_empty() {
        state.create_errors = @ob.FieldErrors::empty().with_blocks(blocks)
        state.status_line = "Blocked by view submit gate"
        return state
      }
      let (outcome, events) = state.driver.submit(
        state.create_form_id,
        now_ms=now_ms(),
      )
      handle_driver_events(state, events)
      match outcome {
        Submitted(intent_id~) => {
          if state.driver.session().intents.get(intent_id) is Some(i) &&
            i.replay_key() is Some(k) {
            state.last_key = k.as_str()
          }
          state.status_line = "POST /issues (key \{state.last_key})..."
          ignore(state.driver.pump(state.pool, now_ms=now_ms()))
        }
        Blocked(NormalizationFailed(errs)) => {
          state.create_errors = @ob.FieldErrors::of_field_errors(
            errs,
            known=rendered_pointers(state.create_plans),
          )
          state.status_line = "Local validation failed (title min 3 chars)"
        }
        Blocked(_) => state.status_line = "Create blocked by session guard"
      }
      state
    }
    SimulateAgentMcpRename => {
      guard state.agent_in_flight is None else {
        state.status_line = "Agent MCP call already in flight"
        return state
      }
      guard find_issue(state.issues, state.selected_id) is Some(issue) else {
        state.status_line = "Select an issue first"
        return state
      }
      state.agent_step += 1
      state.agent_ticket += 1
      let req = build_agent_mcp_rename(issue, state.agent_step)
      state.agent_in_flight = Some((state.agent_ticket, req))
      ignore(
        @ob.HttpTransport::poll(state.agent_pool, [(state.agent_ticket, req)]),
      )
      state.status_line = "Agent sent MCP tools/call issues_rename on \{issue.id}..."
      state
    }
    ConflictReload => {
      if state.driver.draft(state.rename_form_id) is Some(draft) {
        let evs = state.driver.edit(
          state.rename_form_id,
          ConfirmConflict(
            action=ReloadFromServer,
            confirmed_edit_gen=draft.edit_gen,
          ),
        )
        handle_driver_events(state, evs)
        state.rename_errors = @ob.FieldErrors::empty()
        state.pending_conflict_intent = None
        state.status_line = "Reloaded server title and revision into draft"
      }
      state
    }
    ConflictKeep => {
      if state.driver.draft(state.rename_form_id) is Some(draft) {
        let evs = state.driver.edit(
          state.rename_form_id,
          ConfirmConflict(
            action=KeepLocalDraft,
            confirmed_edit_gen=draft.edit_gen,
          ),
        )
        handle_driver_events(state, evs)
        state.pending_conflict_intent = None
        state.status_line = "Kept local draft on new server revision; click Save to submit"
      }
      state
    }
    ReplayFrozen => {
      if state.frozen_intent is Some(intent_id) {
        handle_driver_events(
          state,
          state.driver.resolve(intent_id, ReplaySameKey, now_ms=now_ms()),
        )
        ignore(state.driver.pump(state.pool, now_ms=now_ms()))
        state.status_line = "Replaying frozen intent #\{intent_id} under key \{state.last_key}..."
      }
      state
    }
    ReconcileFrozen => {
      state.status_line = "Reconciling via GET /issues..."
      schedule_list_refresh(state)
      state
    }
    AbandonFrozen => {
      if state.frozen_intent is Some(intent_id) {
        handle_driver_events(
          state,
          state.driver.resolve(intent_id, Abandon, now_ms=now_ms()),
        )
        state.frozen_intent = None
        state.status_line = "Abandoned frozen intent #\{intent_id}"
      }
      state
    }
    ToggleTheme => {
      state.dark = !state.dark
      state
    }
    DriverTick(events) => {
      handle_driver_events(state, events)
      state
    }
    AgentTick(summary) => {
      state.status_line = summary
      schedule_list_refresh(state)
      state
    }
  }
}

///|
fn pill(
  text : String,
  theme : @base.Theme,
  accent~ : Bool = false,
) -> @element.Element[WorkbenchMsg] {
  @element.div()
  .padding_xy(8.0, 3.0)
  .radius(6.0)
  .bg(if accent { theme.bg_selected } else { theme.bg_elevated })
  .border(1.0, if accent { theme.bg_selected } else { theme.border })
  .child(
    @element.text(
      text,
      size_pt=theme.label_size_pt,
      color=if accent {
        @nb.Color::rgb(255, 255, 255)
      } else {
        theme.text_primary
      },
      wrap=false,
    ),
  )
}

///|
fn issue_row(
  issue : IssueSummary,
  selected : Bool,
  theme : @base.Theme,
  idx : Int32,
) -> @element.Element[WorkbenchMsg] {
  let tag_text = if issue.tags.is_empty() {
    ""
  } else {
    issue.tags.map(t => "#\{t}").join(" ")
  }
  let on_selected_primary = @nb.Color::rgb(255, 255, 255)
  let on_selected_subtle = @nb.Color::rgb(219, 234, 254)
  let selected_border = @nb.Color::rgb(147, 197, 253)
  @element.div()
  .key(2000UL + idx.to_uint64())
  .col()
  .w_pt(256.0)
  .padding(10.0)
  .gap(4.0)
  .radius(8.0)
  .bg(if selected { theme.bg_selected } else { theme.bg_elevated })
  .border(1.0, if selected { selected_border } else { theme.border })
  .on_click(SelectIssue(issue.id))
  .child(
    @base.row(
      [
        @element.text(
          issue.id,
          size_pt=theme.label_size_pt,
          color=if selected { on_selected_subtle } else { theme.accent },
          wrap=false,
        ),
        @base.spacer(),
        @element.text(
          "\{issue.status} · r\{issue.revision}",
          size_pt=theme.label_size_pt,
          color=if selected { on_selected_subtle } else { theme.text_muted },
          wrap=false,
        ),
      ],
      gap=6.0,
    ),
  )
  .child(
    @element.text(
      issue.title,
      size_pt=theme.font_size_pt,
      color=if selected { on_selected_primary } else { theme.text_primary },
      wrap=true,
    ),
  )
  .child_opt(
    if tag_text == "" {
      None
    } else {
      Some(
        @element.text(
          tag_text,
          size_pt=theme.label_size_pt,
          color=if selected { on_selected_subtle } else { theme.text_muted },
          wrap=false,
        ),
      )
    },
  )
}

///|
fn workbench_view(state : WorkbenchState) -> @element.Element[WorkbenchMsg] {
  let theme = if state.dark {
    @base.Theme::dark()
  } else {
    @base.Theme::light()
  }
  let overlays : Array[@element.OverlayEntry[WorkbenchMsg]] = []

  // Top bar
  let top_bar = @base.row(
    [
      @element.text(
        "Issues · NativeBit × WebBit",
        size_pt=18.0,
        color=theme.text_primary,
        wrap=false,
      ),
      pill(state.base_url, theme),
      @base.spacer(),
      @base.button("Refresh", RefreshList, theme, 1001UL),
      @base.button("+ New Issue", SwitchPane(CreateIssue), theme, 1002UL),
      @base.button(
        "Agent MCP Edit",
        SimulateAgentMcpRename,
        theme,
        1003UL,
        disabled=state.agent_in_flight is Some(_) || state.selected_id == "",
      ),
      @base.button(
        if state.dark {
          "Light"
        } else {
          "Dark"
        },
        ToggleTheme,
        theme,
        1004UL,
      ),
    ],
    gap=8.0,
  )

  // Left master list
  let rows : Array[@element.Element[WorkbenchMsg]] = [
    @element.text(
      "Issues (\{state.issues.length()})",
      size_pt=theme.label_size_pt,
      color=theme.text_muted,
      wrap=false,
    ),
  ]
  for i, issue in state.issues {
    rows.push(
      issue_row(
        issue,
        state.pane is EditIssue && issue.id == state.selected_id,
        theme,
        i,
      ),
    )
  }
  let sidebar = @element.div()
    .col()
    .w_pt(276.0)
    .h(Pct(100.0))
    .padding(10.0)
    .gap(8.0)
    .radius(10.0)
    .bg(theme.bg_input)
    .border(1.0, theme.border)
    .children(rows)

  // Right detail pane
  let detail_children : Array[@element.Element[WorkbenchMsg]] = []
  let receipts = state.driver.session().receipts
    .records_for(state.driver.session().identity)
    .length()
  let in_flight = state.driver.in_flight().length()

  match state.pane {
    EditIssue =>
      if state.driver.draft(state.rename_form_id) is Some(draft) {
        let rev = draft.base_revision.unwrap_or("?")
        detail_children.push(
          @base.row(
            [
              @element.text(
                "Edit \{state.selected_id}",
                size_pt=16.0,
                color=theme.text_primary,
                wrap=false,
              ),
              pill("rev: \{rev}", theme),
              pill("gen: \{draft.edit_gen}", theme),
              pill("dirty: \{draft.dirty}", theme, accent=draft.dirty),
              pill(
                "composing: \{draft.is_composing()}",
                theme,
                accent=draft.is_composing(),
              ),
              pill("receipts: \{receipts}", theme),
              pill("in_flight: \{in_flight}", theme, accent=in_flight > 0),
            ],
            gap=6.0,
          ),
        )
        let rendered = @ob.render_form(
          state=state.rename_view,
          draft~,
          config=state.rename_config,
          plans=state.rename_plans,
          errors=state.rename_errors,
          theme~,
          lift=ev => RenameField(ev),
          width_pt=480.0,
        )
        for o in rendered.overlays {
          overlays.push(o)
        }
        detail_children.push(rendered.root)
        detail_children.push(
          @base.row(
            [
              @base.button(
                "Save Rename (PATCH)",
                SubmitRename,
                theme,
                1010UL,
                primary=true,
                disabled=state.frozen_intent is Some(_) ||
                  draft.pending_conflict() is Some(_),
              ),
            ],
            gap=8.0,
          ),
        )
        if draft.pending_conflict() is Some(conflict) {
          let server_rev = conflict.server_snapshot.revision.unwrap_or("?")
          let server_title = match conflict.server_snapshot.field("/title") {
            Some(RawText(t)) => t
            _ => "(loading latest server title...)"
          }
          detail_children.push(
            @element.div()
            .col()
            .w_pt(480.0)
            .padding(12.0)
            .gap(8.0)
            .radius(8.0)
            .bg(theme.bg_elevated)
            .border(1.0, theme.border_error)
            .child(
              @element.text(
                "409 Conflict · server is at r\{server_rev}: \"\{server_title}\"",
                size_pt=theme.label_size_pt,
                color=theme.text_error,
                wrap=true,
              ),
            )
            .child(
              @base.row(
                [
                  @base.button(
                    "Reload from Server",
                    ConflictReload,
                    theme,
                    1011UL,
                    disabled=conflict.server_snapshot.revision is None,
                  ),
                  @base.button(
                    "Keep Local Draft",
                    ConflictKeep,
                    theme,
                    1012UL,
                    primary=true,
                    disabled=conflict.server_snapshot.revision is None,
                  ),
                ],
                gap=8.0,
              ),
            ),
          )
        }
      } else {
        detail_children.push(
          @element.text(
            "Loading issues from \{state.base_url}...",
            color=theme.text_muted,
          ),
        )
      }
    CreateIssue =>
      if state.driver.draft(state.create_form_id) is Some(draft) {
        detail_children.push(
          @base.row(
            [
              @element.text(
                "Create New Issue (POST /issues)",
                size_pt=16.0,
                color=theme.text_primary,
                wrap=false,
              ),
              @base.spacer(),
              @base.button("Back to Edit", SwitchPane(EditIssue), theme, 1020UL),
            ],
            gap=8.0,
          ),
        )
        let rendered = @ob.render_form(
          state=state.create_view,
          draft~,
          config=state.create_config,
          plans=state.create_plans,
          errors=state.create_errors,
          theme~,
          lift=ev => CreateField(ev),
          width_pt=480.0,
        )
        for o in rendered.overlays {
          overlays.push(o)
        }
        detail_children.push(rendered.root)
        detail_children.push(
          @base.row(
            [
              @base.button(
                "Create Issue (POST)",
                SubmitCreate,
                theme,
                1021UL,
                primary=true,
                disabled=state.frozen_intent is Some(_),
              ),
            ],
            gap=8.0,
          ),
        )
      }
  }

  if state.frozen_intent is Some(intent_id) {
    detail_children.push(
      @element.div()
      .col()
      .w_pt(480.0)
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
              1030UL,
              primary=true,
            ),
            @base.button(
              "Reconcile (GET /issues)",
              ReconcileFrozen,
              theme,
              1031UL,
            ),
            @base.button("Abandon", AbandonFrozen, theme, 1032UL),
          ],
          gap=8.0,
        ),
      ),
    )
  }

  let detail = @element.div()
    .col()
    .flex_grow(1.0)
    .h(Pct(100.0))
    .padding(16.0)
    .gap(12.0)
    .radius(10.0)
    .bg(theme.bg_input)
    .border(1.0, theme.border)
    .children(detail_children)

  let body = @element.div()
    .row()
    .w(Pct(100.0))
    .flex_grow(1.0)
    .gap(14.0)
    .child(sidebar)
    .child(detail)

  let footer = @element.text(
    state.status_line,
    size_pt=theme.label_size_pt,
    color=theme.text_muted,
    wrap=true,
  )

  let root = @element.div()
    .col()
    .w(Pct(100.0))
    .h(Pct(100.0))
    .padding(16.0)
    .gap(12.0)
    .bg(theme.bg_surface)
    .child(top_bar)
    .child(@base.divider(theme))
    .child(body)
    .child(footer)

  @element.layer_stack(root, overlays)
}

///|
fn build_state(base_url : String) -> WorkbenchState {
  let rename_spec = rename_issue_spec()
  let create_spec = create_issue_spec()
  let rename_contract = @ob.OpContract::of_spec(
    rename_spec,
    contract_rev="issues-macos-1",
    revision_pointer="/expected_revision",
  )
  let create_contract = @ob.OpContract::of_spec(
    create_spec,
    contract_rev="issues-macos-1",
  )
  let session = @ob.BindingSession::new(
    identity=@ob.IntentScope::new(
      service_origin=base_url,
      tenant="acme",
      subject="agent-alice",
    ),
    keys=@ob.KeyMint::new(@ob.SequenceKeySource::new(prefix="mac")),
  )
  let driver = @ob.BindingDriver::new(
    session~,
    credentials=@ob.Credentials::bearer("editor-tok"),
  )
  if @ob.OpRoute::of_spec(rename_spec, revision_of=extract_revision)
    is Some(route) {
    driver.register(route)
  }
  if @ob.OpRoute::of_spec(create_spec, revision_of=extract_revision)
    is Some(route) {
    driver.register(route)
  }
  driver.register(
    @ob.OpRoute::of_bind(
      op_name="issues_list",
      effect=ReadOnly,
      bind=@spec.HttpBind::new(Get, "/issues"),
    ),
  )
  let secret_ref : Ref[@base.TextInputModel] = Ref(
    @base.TextInputModel::new(text=""),
  )
  let create_config = make_create_config(() => secret_ref.val)
  let create_plans = @ob.field_plans(
    contract=create_contract,
    config=create_config,
  )
  let empty_rename_config = make_rename_config("ISS-1", None)
  let empty_rename_plans = @ob.field_plans(
    contract=rename_contract,
    config=empty_rename_config,
  )
  let dummy_draft = @ob.DraftState::new(
    form_instance_id=0UL,
    contract=rename_contract,
  )
  let state : WorkbenchState = {
    base_url,
    driver,
    pool: @ob_macos.ClientPool::new(capacity=4, base_url~),
    agent_pool: @ob_macos.ClientPool::new(capacity=2, base_url~),
    agent_ticket: 0,
    agent_in_flight: None,
    agent_step: 0,
    rename_contract,
    create_contract,
    issues: [],
    selected_id: "",
    pane: EditIssue,
    rename_config: empty_rename_config,
    rename_plans: empty_rename_plans,
    rename_form_id: 0UL,
    rename_view: @ob.FormViewState::new(
      form_instance_id=0UL,
      draft=dummy_draft,
      plans=empty_rename_plans,
    ),
    rename_errors: @ob.FieldErrors::empty(),
    create_config,
    create_plans,
    create_form_id: 0UL,
    create_view: @ob.FormViewState::new(
      form_instance_id=0UL,
      draft=dummy_draft,
      plans=create_plans,
    ),
    create_errors: @ob.FieldErrors::empty(),
    secret_input: secret_ref.val,
    pending_conflict_intent: None,
    needs_conflict_refresh: false,
    frozen_intent: None,
    last_key: "",
    status_line: "Connecting to \{base_url}...",
    dark: true,
  }
  // Keep the custom widget closure reading the live `state.secret_input`.
  let live_create_config = make_create_config(() => state.secret_input)
  let state = { ..state, create_config: live_create_config, }
  reset_create_form(state)
  schedule_list_refresh(state)
  state
}

///|
fn poll_agent_pool(state : WorkbenchState) -> String? {
  guard state.agent_in_flight is Some((ticket, req)) else { return None }
  match @ob.HttpTransport::poll(state.agent_pool, [(ticket, req)]) {
    None => None
    Some((_, Ok(reply))) => {
      state.agent_in_flight = None
      Some("Agent MCP rename returned HTTP \{reply.status}; syncing list...")
    }
    Some((_, Err(err))) => {
      state.agent_in_flight = None
      Some("Agent MCP rename failed: \{err.reason()}")
    }
  }
}

///|
fn wait_until(
  state : WorkbenchState,
  pred : () -> Bool,
  label : String,
) -> Unit raise {
  let deadline = now_ms() + 5000UL
  while now_ms() < deadline {
    let evs = state.driver.pump(state.pool, now_ms=now_ms())
    if !evs.is_empty() {
      handle_driver_events(state, evs)
    }
    if poll_agent_pool(state) is Some(summary) {
      ignore(workbench_update(state, AgentTick(summary)))
    }
    if pred() {
      return
    }
  }
  fail("Timed out waiting for: \{label} (status: \{state.status_line})")
}

///|
fn run_smoke(base_url : String) -> Unit raise {
  println("== macos_issues --smoke against \{base_url} ==")
  let state = build_state(base_url)
  defer {
    state.pool.dispose()
    state.agent_pool.dispose()
  }

  // 1. Initial GET /issues loads ISS-1 and ISS-2.
  wait_until(
    state,
    () => state.issues.length() >= 2 && state.rename_form_id != 0UL,
    "initial GET /issues",
  )
  println(
    "[ok] loaded \{state.issues.length()} issues; selected \{state.selected_id}",
  )

  // 2. Create a new issue with writeOnly audit_token via custom slot.
  ignore(workbench_update(state, SwitchPane(CreateIssue)))
  ignore(
    workbench_update(
      state,
      CreateField(
        Draft(
          event=EditField(pointer="/title", value=RawText("Native macOS issue")),
        ),
      ),
    ),
  )
  ignore(
    workbench_update(
      state,
      CreateField(
        Draft(
          event=EditField(pointer="/audit_token", value=RawText("top-secret")),
        ),
      ),
    ),
  )
  // Verify persistable snapshot drops writeOnly audit_token.
  guard state.driver.draft(state.create_form_id) is Some(create_draft) else {
    fail("create draft missing")
  }
  let snap = create_draft.persistable_snapshot().stringify()
  if snap.contains("top-secret") {
    fail("writeOnly audit_token leaked into persistable_snapshot")
  }
  ignore(workbench_update(state, SubmitCreate))
  wait_until(
    state,
    () => state.issues.length() >= 3 && state.selected_id == "ISS-3",
    "POST /issues created ISS-3",
  )
  println("[ok] POST /issues created ISS-3 with writeOnly audit_token redacted")

  // 3. Select ISS-1 and rename it cleanly (rev 1 -> 2).
  ignore(workbench_update(state, SelectIssue("ISS-1")))
  ignore(
    workbench_update(
      state,
      RenameField(
        Draft(
          event=EditField(pointer="/title", value=RawText("Renamed from macOS")),
        ),
      ),
    ),
  )
  ignore(workbench_update(state, SubmitRename))
  wait_until(
    state,
    () => {
      find_issue(state.issues, "ISS-1") is Some(i) &&
      i.revision == 2 &&
      i.title == "Renamed from macOS"
    },
    "PATCH /issues/ISS-1 rev 1 -> 2",
  )
  println("[ok] PATCH /issues/ISS-1 committed rev 1 -> 2")

  // 4. Local/server validation error attaches NBAX v5 ax_invalid + ErrorMessage.
  ignore(
    workbench_update(
      state,
      RenameField(Draft(event=EditField(pointer="/title", value=RawText("ab")))),
    ),
  )
  ignore(workbench_update(state, SubmitRename))
  let app : @element.App[WorkbenchState, WorkbenchMsg] = {
    update: workbench_update,
    view: workbench_view,
    on_host: _ => None,
  }
  let rt = @element.Runtime::new(app, state, 980.0, 640.0, 1.0)
  rt.set_ax_capture(true)
  rt.set_shell_caps(@element.shell_cap_nbax_v5)
  let shaper = @engine.DeterministicMetricsShaper::new()
  ignore(rt.frame([], 1UL, shaper, _ => Accepted))
  guard rt.capture_ax_snapshot() is Some(ax) else {
    fail("expected NBAX v5 snapshot")
  }
  let invalid_ids = rt.ax_invalid_ids(ax)
  let err_nodes = ax.nodes.filter(n => n.role is ErrorMessage)
  if invalid_ids.is_empty() || err_nodes.is_empty() {
    fail(
      "expected NBAX v5 invalid bit and ErrorMessage node on validation error",
    )
  }
  println(
    "[ok] NBAX v5 published \{invalid_ids.length()} invalid control(s) and \{err_nodes.length()} ErrorMessage node(s)",
  )

  // 5. Real concurrent Agent MCP HTTP rename (rev 2 -> 3) while human draft is dirty.
  ignore(
    workbench_update(
      state,
      RenameField(
        Draft(
          event=EditField(
            pointer="/title",
            value=RawText("Human Chinese draft 中文草稿"),
          ),
        ),
      ),
    ),
  )
  ignore(workbench_update(state, SimulateAgentMcpRename))
  wait_until(
    state,
    () => find_issue(state.issues, "ISS-1") is Some(i) && i.revision == 3,
    "Agent MCP HTTP rename rev 2 -> 3",
  )
  guard state.driver.draft(state.rename_form_id) is Some(dirty_draft) else {
    fail("rename draft missing")
  }
  if dirty_draft.base_revision != Some("2") {
    fail("dirty draft base_revision moved under remote MCP write")
  }
  println(
    "[ok] Agent MCP HTTP rename advanced server to rev 3 while dirty draft stayed at rev 2",
  )

  // 6. Submitting stale draft hits real 409 -> auto-refresh fetches Agent's title -> KeepLocalDraft -> commit rev 4.
  ignore(workbench_update(state, SubmitRename))
  wait_until(
    state,
    () => {
      state.driver.draft(state.rename_form_id) is Some(d) &&
      d.pending_conflict() is Some(c) &&
      c.server_snapshot.revision == Some("3")
    },
    "409 conflict with refreshed rev 3 server snapshot",
  )
  println("[ok] real 409 revision_conflict refreshed server snapshot (rev 3)")

  ignore(workbench_update(state, ConflictKeep))
  ignore(workbench_update(state, SubmitRename))
  wait_until(
    state,
    () => {
      find_issue(state.issues, "ISS-1") is Some(i) &&
      i.revision == 4 &&
      i.title == "Human Chinese draft 中文草稿"
    },
    "KeepLocalDraft resubmit committed rev 4",
  )
  println(
    "[ok] KeepLocalDraft re-baselined and committed rev 4 with UTF-8 title intact",
  )
  println("MACOS_ISSUES_SMOKE_PASS")
}

///|
fn parse_cli() -> (String, Bool) {
  let args = @env.args()
  let mut url = "http://127.0.0.1:8080"
  let mut smoke = false
  let mut i = 1
  while i < args.length() {
    if args[i] == "--url" && i + 1 < args.length() {
      url = args[i + 1]
      i += 2
    } else if args[i] == "--smoke" {
      smoke = true
      i += 1
    } else {
      i += 1
    }
  }
  (url, smoke)
}

///|
fn main {
  let (base_url, smoke) = parse_cli()
  if smoke {
    run_smoke(base_url) catch {
      err => {
        println("SMOKE FAILED: \{err}")
        @env.exit(1)
      }
    }
    return
  }
  let state = build_state(base_url)
  defer {
    state.pool.dispose()
    state.agent_pool.dispose()
  }
  let app : @element.App[WorkbenchState, WorkbenchMsg] = {
    update: workbench_update,
    view: workbench_view,
    on_host: _ => None,
  }
  let source : @element.WindowSource[WorkbenchState, WorkbenchMsg] = @element.WindowSource::new(
    st => {
      let evs = st.driver.pump(st.pool, now_ms=now_ms())
      if !evs.is_empty() {
        return Message(DriverTick(evs))
      }
      if poll_agent_pool(st) is Some(summary) {
        return Message(AgentTick(summary))
      }
      Waiting
    },
    active=() => {
      state.pool.active() ||
      !state.driver.in_flight().is_empty() ||
      state.agent_in_flight is Some(_)
    },
  )
  @macos.run(
    app,
    state,
    source~,
    title="Issues · NativeBit × WebBit",
    width=980,
    height=640,
    nbax_v2=true,
    nbax_v3=true,
    nbax_v4=true,
    nbax_v5=true,
  ) catch {
    err => {
      println("macos_issues exited with error: \{err}")
      @env.exit(1)
    }
  }
}
