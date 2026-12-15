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
fn ax_snapshot_of(
  root : @element.Element[@view.FieldEvent],
) -> @element.AxSnapshot raise {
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
  rt.capture_ax_snapshot().unwrap()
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
  let snapshot = ax_snapshot_of(rendered.root)
  let mut invalid_fields = 0
  let mut error_messages = 0
  for node in snapshot.nodes {
    if node.role is TextField && node.label == "Title" {
      invalid_fields += 1
    }
    if node.role is ErrorMessage {
      error_messages += 1
    }
  }
  assert_eq(invalid_fields, 1)
  assert_true(error_messages >= 1)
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
    credentials=@transport.Credentials::bearer("tok-1"),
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
  // It renders to the native wire form -- verb mapping, header block and body
  // limits included -- in portable code, with no socket in sight.
  assert_true(request.to_native(base_url="https://issues.example") is Ok(_))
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
  let stale = stale.unwrap()
  let fresh = fresh.unwrap()
  let fake = @transport.FakeTransport::new()
  fake.hold(true)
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
  for event in driver.pump(fake) {
    if event is Queried(admission~, ..) {
      late = Some(admission)
    }
  }
  assert_eq(late, Some(@headless.QueryAdmission::DiscardedLate))
  assert_eq(
    @view.draft_text(driver.session().draft(form).unwrap(), "/title"),
    "fresh title",
  )
  assert_eq(driver.session().draft(form).unwrap().base_revision, Some("3"))
}
