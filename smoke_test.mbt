// Smoke coverage for T6: proves the three layers compose through the facade.
//
// One test per claim the ticket makes that cannot be read off a signature:
// a field error reaches the accessibility tree bound to its own control; a
// required secret with no safe control refuses the submit before a key is
// minted; a write carries explicit credentials and its own frozen key; and a
// late read is discarded instead of being pushed into a clean draft.

///|
#derive(Debug, Eq)
struct RenameInput {
  id : String
  title : String
  secret_note : String
  expected_revision : String
}

///|
#derive(Debug, Eq)
struct RenameOutput {
  revision : String
}

///|
fn rename_spec() -> @spec.OpSpec[RenameInput, RenameOutput, Error] {
  let input : @schema.Schema[RenameInput] = @schema.object(b => {
    let id = b.req("id", @schema.string(), s => s.id)
    let title = b.req("title", @schema.string(min_len=1), s => s.title)
    let note = b.req(
      "secret_note",
      @schema.string(),
      s => s.secret_note,
      secret=true,
    )
    let rev = b.req("expected_revision", @schema.string(), s => {
      s.expected_revision
    })
    r => RenameInput::{
      id: r.get(id),
      title: r.get(title),
      secret_note: r.get(note),
      expected_revision: r.get(rev),
    }
  })
  let output : @schema.Schema[RenameOutput] = @schema.object(b => {
    let revision = b.req("revision", @schema.string(), s => s.revision)
    r => RenameOutput::{ revision: r.get(revision), }
  })
  @spec.OpSpec::new(
    name="issues_rename",
    summary="Rename an issue under an optimistic lock",
    effect=Mutating,
    replay=Required,
    input~,
    output~,
    http=@spec.HttpBind::new(Patch, "/issues/{id}"),
    reconcile_ops=["issues_get"],
  )
}

///|
fn rename_contract() -> @headless.OpContract {
  @headless.OpContract::of_spec(
    rename_spec(),
    contract_rev="rev-1",
    revision_pointer="/expected_revision",
  )
}

///|
fn fresh_session() -> @headless.BindingSession {
  @headless.BindingSession::new(
    identity=@headless.IntentScope::new(
      service_origin="https://issues.example",
      tenant="acme",
      subject="user-1",
    ),
    keys=@headless.KeyMint::new(@headless.SequenceKeySource::new(prefix="k")),
  )
}

///|
fn draft_values() -> Map[String, @headless.FieldDraft] {
  {
    "/id": @headless.FieldDraft::RawText("ISS-1"),
    "/title": RawText("old title"),
    "/secret_note": RawText("pa55word"),
  }
}

///|
/// The config a host writes: the id comes from the selected row, the baseline
/// from the draft, and the secret gets the host's own control.
fn rename_config() -> @view.FieldBindingConfig[@view.FieldEvent] {
  @view.FieldBindingConfig::new()
  .with_source(pointer="/id", source=ContextValue(Json::string("ISS-1")))
  .with_source(pointer="/expected_revision", source=ResourceRevision(Some("1")))
  .with_label(pointer="/title", label="Title")
  .with_order(["/title", "/secret_note"])
}

///|
/// The accessibility tree of one rendered form, plus the ids the runtime
/// publishes as invalid. The v5 INVALID bit lives outside `AxSnapshotNode`, so
/// both are needed to prove the relation holds.
fn ax_snapshot_of(
  root : @element.Element[@view.FieldEvent],
) -> (@element.AxSnapshot, Array[UInt64]) raise {
  let app : @element.App[Unit, @view.FieldEvent] = {
    update: (_, _) => (),
    view: _ => root,
    on_host: _ => None,
  }
  let rt = @element.Runtime::new(app, (), 400.0, 300.0, 1.0)
  rt.set_ax_capture(true)
  rt.set_shell_caps(@element.shell_cap_nbax_v5)
  let shaper = @engine.DeterministicMetricsShaper::new()
  ignore(rt.frame([], 1UL, shaper, _ => Accepted))
  let snapshot = rt.capture_ax_snapshot().unwrap()
  (snapshot, rt.ax_invalid_ids(snapshot))
}

///|
test "a field error reaches the accessibility tree bound to its own control" {
  let contract = rename_contract()
  let config = rename_config().with_custom_widget(pointer="/secret_note", render=ctx => {
    @element.div()
    .key(ctx.input_key)
    .ax(role=TextField, label=ctx.label)
    .focusable()
    .ax_invalid(ctx.invalid)
  })
  let (session, form) = fresh_session().open_form(
    contract~,
    base_revision="1",
    values=draft_values(),
  )
  let draft = session.draft(form).unwrap()
  let plans = @view.field_plans(contract~, config~)
  let state = @view.FormViewState::new(form_instance_id=form, draft~, plans~)

  // Published keys are non-zero and distinct: NBAX v5 names an error node's
  // owner by key, so a collision would read the error out on another control.
  let pointers : Array[String] = []
  for plan in plans {
    pointers.push(plan.pointer)
  }
  assert_eq(
    @view.key_collisions(form_instance_id=form, pointers~),
    ([] : Array[(String, String)]),
  )
  let errors = @view.FieldErrors::of_field_errors(
    [
      {
        pointer: "/title",
        code: "title_taken",
        message: "that title is taken",
      },
      { pointer: "/nowhere", code: "odd", message: "no control for this", },
    ],
    known=pointers,
  )
  assert_eq(errors.for_pointer("/title"), Some("that title is taken"))
  // A pointer naming no visible control stays in the form-level summary rather
  // than silently vanishing or attaching to the wrong box.
  assert_eq(errors.summary_lines(), ["/nowhere: no control for this"])
  let rendered = @view.render_form(
    state~,
    draft~,
    config~,
    plans~,
    errors~,
    theme=@base.Theme::dark(),
    lift=event => event,
  )
  let (snapshot, invalid_ids) = ax_snapshot_of(rendered.root)

  // The rejected control publishes the v5 INVALID bit...
  let mut title_idx = -1
  for i, node in snapshot.nodes {
    if node.role is TextField && node.label == "Title" {
      title_idx = i
    }
  }
  assert_true(title_idx >= 0)
  assert_true(invalid_ids.contains(snapshot.nodes[title_idx].packed_id))

  // ...and the error text names it as its owner. On a v5 `ErrorMessage`,
  // `row_index` carries the index of the earlier invalid node it belongs to, so
  // this is the `ax_error_for` relation itself and not a count of nodes.
  let mut owned = 0
  for node in snapshot.nodes {
    if node.role is ErrorMessage {
      assert_eq(node.row_index, title_idx)
      owned += 1
    }
  }
  assert_eq(owned, 1)
}

///|
test "a required secret with no safe control refuses the submit" {
  let contract = rename_contract()
  // No custom widget for `/secret_note`: there is no secure text entry to fall
  // back on, so the form refuses rather than echoing a secret into a plain box.
  let plans = @view.field_plans(contract~, config=rename_config())
  let blocks = @view.submit_blocks(plans)
  assert_eq(blocks, [UnsafeRequiredWriteOnly(pointer="/secret_note")])
  let mut secret_rendered = false
  for plan in plans {
    if plan.pointer == "/secret_note" {
      secret_rendered = plan.rendered
    }
  }
  assert_false(secret_rendered)

  // With the host's own control it is drawn, and nothing blocks.
  let supplied = rename_config().with_custom_widget(pointer="/secret_note", render=ctx => {
    @element.div().key(ctx.input_key)
  })
  assert_eq(
    @view.submit_blocks(@view.field_plans(contract~, config=supplied)),
    ([] : Array[@view.ViewBlock]),
  )
}

///|
test "a write carries explicit credentials and the key its intent is frozen under" {
  let driver = @transport.BindingDriver::new(
    session=fresh_session(),
    credentials=@transport.Credentials::bearer("tok-1").with_header(
      name="iDeMpOtEnCy-kEy",
      value="host-supplied",
    ),
  )
  driver.register(
    @transport.OpRoute::of_spec(rename_spec(), base_path="/api").unwrap(),
  )
  let (session, form) = driver
    .session()
    .open_form(
      contract=rename_contract(),
      base_revision="1",
      values=draft_values(),
    )
  driver.set_session(session)
  let (outcome, _) = driver.submit(form)
  assert_true(outcome is Submitted(_))
  let fake = @transport.FakeTransport::new()
  fake.otherwise(
    @transport.FakeReply::ok(Json::object({ "revision": Json::string("2") })),
  )
  let events = driver.pump(fake)
  let mut committed = false
  for event in events {
    if event is Settled(decision=Committed(_), ..) {
      committed = true
    }
  }
  assert_true(committed)
  let request = fake.request(1).unwrap()
  assert_eq(request.verb, @spec.HttpMethod::Patch)
  assert_eq(request.path, "/api/issues/ISS-1")
  assert_eq(request.header("Authorization"), Some("Bearer tok-1"))
  // The key is the one the intent froze, not one invented per request.
  assert_eq(request.header("Idempotency-Key"), Some("k-1"))
  let idempotency_headers = request
    .headers()
    .filter(entry => entry.0.to_lower() == "idempotency-key")
  assert_eq(idempotency_headers, [("Idempotency-Key", "k-1")])
  let wire = request.to_native(base_url="https://issues.example").unwrap()
  assert_true(wire.headers.contains("Authorization: Bearer tok-1"))
  assert_true(wire.headers.contains("Idempotency-Key: k-1"))
  assert_false(wire.headers.contains("host-supplied"))
}

///|
test "a late read is discarded instead of refreshing a clean draft" {
  let driver = @transport.BindingDriver::new(session=fresh_session())
  driver.register(
    @transport.OpRoute::of_bind(
      op_name="issues_get",
      effect=ReadOnly,
      bind=@spec.HttpBind::new(Get, "/issues/ISS-1"),
      base_path="/api",
      revision_of=value => {
        match value {
          Object(fields) =>
            match fields.get("revision") {
              Some(String(revision)) => Some(revision)
              _ => None
            }
          _ => None
        }
      },
    ),
  )
  let (session, form) = driver
    .session()
    .open_form(
      contract=rename_contract(),
      base_revision="1",
      values=draft_values(),
    )
  driver.set_session(session)
  let (stale, _) = driver.begin_refresh(op_name="issues_get", forms=[form])
  let (fresh, _) = driver.begin_refresh(op_name="issues_get", forms=[form])
  let fake = @transport.FakeTransport::new()
  fake.hold(true)
  // One held poll starts both reads; a ticket is allocated when a job is first
  // handed to the transport, so this is where a job id becomes a wire ticket.
  ignore(driver.pump(fake))
  let stale = driver.ticket_of(stale.unwrap()).unwrap()
  let fresh = driver.ticket_of(fresh.unwrap()).unwrap()
  assert_true(fresh > stale)
  fake.on(
    ticket=stale,
    reply=@transport.FakeReply::ok(
      Json::object({
        "title": Json::string("stale title"),
        "revision": Json::string("1"),
      }),
    ),
  )
  fake.on(
    ticket=fresh,
    reply=@transport.FakeReply::ok(
      Json::object({
        "title": Json::string("fresh title"),
        "revision": Json::string("3"),
      }),
    ),
  )

  // The newer read lands and reaches the clean draft.
  fake.release(fresh)
  let mut admitted : @headless.QueryAdmission? = None
  for event in driver.pump(fake) {
    if event is Queried(admission~, ..) {
      admitted = Some(admission)
    }
  }
  assert_eq(admitted, Some(@headless.QueryAdmission::Accepted))
  assert_eq(
    @view.draft_text(driver.session().draft(form).unwrap(), "/title"),
    "fresh title",
  )
  assert_eq(driver.session().draft(form).unwrap().base_revision, Some("3"))

  // The older one does not: the cache discards it, and because the refresh is
  // gated on that answer it never reaches the draft either.
  fake.release(stale)
  let mut late : @headless.QueryAdmission? = None
  let events = driver.pump(fake)
  for event in events {
    if event is Queried(admission~, ..) {
      late = Some(admission)
    }
  }
  assert_eq(late, Some(@headless.QueryAdmission::DiscardedLate))
  assert_eq(binding_effects(events), [
    Notice(StaleResponseDiscarded(op_name="issues_get")),
  ])
  assert_eq(
    @view.draft_text(driver.session().draft(form).unwrap(), "/title"),
    "fresh title",
  )
  assert_eq(driver.session().draft(form).unwrap().base_revision, Some("3"))
}

///|
test "moving the caret does not dirty the draft" {
  let contract = rename_contract()
  let config = rename_config()
  let (session, form) = fresh_session().open_form(
    contract~,
    base_revision="1",
    values=draft_values(),
  )
  let draft = session.draft(form).unwrap()
  assert_false(draft.dirty)
  let plans = @view.field_plans(contract~, config~)
  let state = @view.FormViewState::new(form_instance_id=form, draft~, plans~)
  let model = state.text_model("/title").unwrap()

  // A text control reports caret and selection changes with the same `Edit`
  // event as a keystroke. Treating one as an edit would set `dirty`, lock the
  // draft against every background refresh, and void a pending confirmation.
  let moved = @base.TextInputEvent::Edit({
    ..model.edit.edit,
    anchor: 3,
    focus: 3,
  })
  let (state, events) = state.apply(Text(pointer="/title", event=moved), draft~)
  assert_eq(events.length(), 0)

  // A real change still is one.
  let typed = @base.TextInputEvent::Edit(
    @engine.TextEditState::new(text="new title"),
  )
  let (_, events) = state.apply(Text(pointer="/title", event=typed), draft~)
  assert_eq(events.length(), 1)
  let (after, _) = draft.apply(events[0])
  assert_true(after.dirty)
  assert_eq(@view.draft_text(after, "/title"), "new title")
}

///|
test "a refresh carries only this form's own input fields" {
  let driver = @transport.BindingDriver::new(session=fresh_session())
  driver.register(
    @transport.OpRoute::of_bind(
      op_name="issues_get",
      effect=ReadOnly,
      bind=@spec.HttpBind::new(Get, "/issues/ISS-1"),
      revision_of=value => {
        match value {
          Object(fields) =>
            match fields.get("revision") {
              Some(String(revision)) => Some(revision)
              _ => None
            }
          _ => None
        }
      },
    ),
  )
  let form = driver.open_form(
    contract=rename_contract(),
    base_revision="1",
    values=draft_values(),
  )
  let (job, _) = driver.begin_refresh(op_name="issues_get", forms=[form])
  let fake = @transport.FakeTransport::new()
  fake.otherwise(
    @transport.FakeReply::ok(
      Json::object({
        "title": Json::string("fresh title"),
        "revision": Json::string("4"),
        "comment_count": Json::number(7.0),
        "secret_note": Json::string("leaked?"),
      }),
    ),
  )
  ignore(job)
  ignore(driver.pump(fake))
  let draft = driver.draft(form).unwrap()
  assert_eq(@view.draft_text(draft, "/title"), "fresh title")
  // `/revision` and `/comment_count` are not this operation's inputs: parking
  // them in the draft would send them back on the next submit, or fail
  // normalization outright. `/secret_note` is `writeOnly`: a secret never
  // arrives from a read, and the draft keeps the one the user typed.
  assert_false(draft.field_pointers().contains("/revision"))
  assert_false(draft.field_pointers().contains("/comment_count"))
  assert_eq(@view.draft_text(draft, "/secret_note"), "pa55word")
  assert_eq(draft.base_revision, Some("4"))
  // And it still submits: the refreshed draft normalizes against its own schema.
  let (outcome, _) = driver.submit(form)
  assert_true(outcome is Submitted(_))
}

///|
test "a refresh with no revision is not forwarded to a baselined draft" {
  let driver = @transport.BindingDriver::new(session=fresh_session())
  // No `revision_of`: this route cannot report where the record stands.
  driver.register(
    @transport.OpRoute::of_bind(
      op_name="issues_get",
      effect=ReadOnly,
      bind=@spec.HttpBind::new(Get, "/issues/ISS-1"),
    ),
  )
  let form = driver.open_form(
    contract=rename_contract(),
    base_revision="1",
    values=draft_values(),
  )
  ignore(driver.begin_refresh(op_name="issues_get", forms=[form]))
  let fake = @transport.FakeTransport::new()
  fake.otherwise(
    @transport.FakeReply::ok(
      Json::object({ "title": Json::string("fresh title") }),
    ),
  )
  let mut skipped = false
  for event in driver.pump(fake) {
    if event is RefreshSkipped(form_instance_id=id, ..) && id == form {
      skipped = true
    }
  }
  assert_true(skipped)
  // Forwarding it would have adopted `None` as the baseline, blocking the next
  // submit on `RevisionBaselineMissing` for a record that never moved.
  let draft = driver.draft(form).unwrap()
  assert_eq(draft.base_revision, Some("1"))
  assert_eq(@view.draft_text(draft, "/title"), "old title")
  let (outcome, _) = driver.submit(form)
  assert_true(outcome is Submitted(_))
}

///|
test "a request that never left releases its key instead of freezing it" {
  let driver = @transport.BindingDriver::new(session=fresh_session())
  driver.register(
    @transport.OpRoute::of_spec(rename_spec(), base_path="/api").unwrap(),
  )
  let form = driver.open_form(
    contract=rename_contract(),
    base_revision="1",
    values=draft_values(),
  )
  let (outcome, _) = driver.submit(form)
  assert_true(outcome is Submitted(_))
  let fake = @transport.FakeTransport::new()
  fake.otherwise(@transport.FakeReply::Unsendable(reason="header refused"))
  let mut decision : @headless.SettleDecision? = None
  for event in driver.pump(fake) {
    if event is Settled(decision=d, ..) {
      decision = Some(d)
    }
  }
  // The write did not happen, so its key is released and the form works again.
  // A lost reply would have frozen it for reconciliation instead.
  assert_eq(decision, Some(Rejected(code="transport.not_sent")))
  let (retry, _) = driver.submit(form)
  assert_true(retry is Submitted(_))
}

///|
test "a delayed replay starts under a ticket above everything already running" {
  let driver = @transport.BindingDriver::new(session=fresh_session())
  driver.register(
    @transport.OpRoute::of_spec(rename_spec(), base_path="/api").unwrap(),
  )
  driver.register(
    @transport.OpRoute::of_bind(
      op_name="issues_get",
      effect=ReadOnly,
      bind=@spec.HttpBind::new(Get, "/issues/ISS-1"),
    ),
  )
  let form = driver.open_form(
    contract=rename_contract(),
    base_revision="1",
    values=draft_values(),
  )
  ignore(driver.submit(form, now_ms=0UL))
  let fake = @transport.FakeTransport::new()
  fake.on(ticket=1, reply=@transport.FakeReply::in_flight(retry_after_ms=500))
  fake.otherwise(
    @transport.FakeReply::ok(Json::object({ "revision": Json::string("2") })),
  )
  // Replies are held, so a request stays started and its ticket stays visible.
  fake.hold(true)
  fake.release(1)

  // Still processing: the same key is retried, after a delay.
  let mut retrying = false
  for event in driver.pump(fake, now_ms=0UL) {
    if event is Settled(decision=RetrySameKey(..), ..) {
      retrying = true
    }
  }
  assert_true(retrying)
  let replay = driver.in_flight()[0]
  assert_eq(driver.ticket_of(replay), None)

  // A read goes out while the replay is still waiting, and takes the next
  // ticket because it is the next request actually started.
  ignore(driver.begin_refresh(op_name="issues_get", now_ms=100UL))
  ignore(driver.pump(fake, now_ms=100UL))

  // Only now does the replay start -- and it must take a ticket above the read.
  // `ClientGroup` admits a ticket only if it exceeds the highest it has already
  // started, so a ticket reserved when the replay was *scheduled* would be
  // refused for good and the one documented retry path would silently never run.
  ignore(driver.pump(fake, now_ms=600UL))
  assert_eq(driver.ticket_of(replay), Some(3))
  assert_eq(fake.started(), [1, 2, 3])
}
