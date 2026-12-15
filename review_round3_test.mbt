// Regressions for the cross-family review of T6.
//
// One test per defect, each failing on the code as it stood: a corrupt success
// forged into a committed receipt, a header smuggled past the wire rules, a
// cancelled or unroutable write that locked its form for good, a late 401 that
// tore down the session that replaced it, and the key and config rules that let
// two different controls claim one identity.

///|
/// A route with no output contract: whatever the server sends is the output.
/// This is the shape a corrupt body could be forged under, since there is no
/// schema to fail against -- `of_spec` happens to catch it by accident.
fn passthrough_rename_route() -> @transport.OpRoute {
  @transport.OpRoute::of_bind(
    op_name="issues_rename",
    effect=Mutating,
    bind=@spec.HttpBind::new(Patch, "/issues/{id}"),
  )
}

///|
fn passthrough_driver() -> @transport.BindingDriver {
  let driver = @transport.BindingDriver::new(session=fresh_session())
  driver.register(passthrough_rename_route())
  driver
}

///|
fn submitted_rename_form(
  driver : @transport.BindingDriver,
) -> (UInt64, UInt64) raise {
  let form = driver.open_form(
    contract=rename_contract(),
    base_revision="1",
    values=draft_values(),
  )
  guard driver.submit(form).0 is Submitted(intent_id~) else {
    fail("the write did not start")
  }
  (form, intent_id)
}

///|
test "a 2xx body that does not parse is not a committed write" {
  let driver = passthrough_driver()
  let (form, intent_id) = submitted_rename_form(driver)
  let fake = @transport.FakeTransport::new()
  fake.otherwise(Replied(status=200, body="{\"revision\": "))
  let events = driver.pump(fake)
  // Frozen for reconciliation, not committed: the write may well have landed,
  // and a reply nobody can read is no evidence either way.
  assert_true(
    recovery_decision(events) is FrozenForReconcile(intent_id=frozen, ..) &&
    frozen == intent_id,
  )
  // The intent keeps its key and its form, so the host still has the three
  // documented exits rather than a silently unlocked form.
  let intent = driver.session().intents.get(intent_id).unwrap()
  assert_eq(intent.form_instance_id, form)
  assert_true(intent.replay_key() is Some(_))
}

///|
test "an empty 2xx body is still a complete reply" {
  let driver = passthrough_driver()
  let (_, _) = submitted_rename_form(driver)
  let fake = @transport.FakeTransport::new()
  fake.otherwise(Replied(status=200, body=""))
  assert_true(recovery_decision(driver.pump(fake)) is Committed(..))
}

///|
test "a read whose body does not parse leaves the cache and the draft alone" {
  let driver = @transport.BindingDriver::new(session=fresh_session())
  register_late_read(driver)
  let form = driver.open_form(
    contract=rename_contract(),
    base_revision="1",
    values=draft_values(),
  )
  let fake = @transport.FakeTransport::new()
  fake.otherwise(@transport.FakeReply::ok(Json::object({ "title": "first" })))
  ignore(driver.begin_refresh(op_name="issues_get", forms=[form]))
  ignore(driver.pump(fake))
  let cached = driver.session().resources.length()
  assert_true(cached > 0)

  fake.otherwise(Replied(status=200, body="not json at all"))
  ignore(driver.begin_refresh(op_name="issues_get", forms=[form]))
  let events = driver.pump(fake)
  assert_true(events.iter().any(e => e is ReadFailed(..)))
  // Nothing was admitted, so neither the cache nor the draft moved.
  assert_false(events.iter().any(e => e is Queried(..)))
  assert_eq(driver.session().resources.length(), cached)
  assert_eq(@view.draft_text(driver.draft(form).unwrap(), "/title"), "first")
}

///|
test "a read whose payload fails the output contract is a failed read" {
  let driver = @transport.BindingDriver::new(session=fresh_session())
  // `issues_rename` decodes its output through `RenameOutput`, which requires
  // `revision`. A reply without it is well-formed JSON and still not this
  // operation's answer.
  driver.register(@transport.OpRoute::of_spec(rename_spec()).unwrap())
  let form = driver.open_form(
    contract=rename_contract(),
    base_revision="1",
    values=draft_values(),
  )
  let fake = @transport.FakeTransport::new()
  fake.otherwise(@transport.FakeReply::ok(Json::object({ "title": "drift" })))
  ignore(
    driver.begin_refresh_with(
      op_name="issues_rename",
      request=@transport.OpHttpRequest::new(verb=Get, path="/issues/ISS-1"),
      forms=[form],
    ),
  )
  let events = driver.pump(fake)
  assert_true(
    events
    .iter()
    .any(e => e is ReadFailed(reason="the reply did not match the contract", ..)),
  )
  assert_eq(driver.session().resources.length(), 0)
}

///|
test "a header cannot smuggle a second header in through a line break" {
  let poisoned = @transport.OpHttpRequest::new(
    verb=Patch,
    path="/issues/ISS-1",
    body=Json::object({ "title": "t" }),
  ).with_header(name="X-Note", value="fine\r\nX-Admin: 1")
  assert_true(
    poisoned.to_native(base_url="https://issues.example")
    is Err(Rejected(reason="Header values carry no line break.")),
  )
  let named = @transport.OpHttpRequest::new(verb=Get, path="/issues").with_header(
    name="X-Note: a\nX-Admin",
    value="1",
  )
  assert_true(
    named.to_native(base_url="https://issues.example") is Err(Rejected(..)),
  )
}

///|
test "a padded header name replaces the key rather than sitting beside it" {
  let request = @transport.OpHttpRequest::new(verb=Patch, path="/issues/ISS-1")
    .with_header(name="Idempotency-Key ", value="smuggled")
    .with_idempotency_key("k-1")
  assert_eq(request.header("Idempotency-Key"), Some("k-1"))
  assert_eq(request.headers().length(), 1)
  // And the request still renders, which it would not if two spellings of one
  // name had both survived into the block.
  assert_true(request.to_native(base_url="https://issues.example") is Ok(_))
}

///|
test "a base url with a trailing slash does not double the separator" {
  let request = @transport.OpHttpRequest::new(verb=Get, path="/issues/ISS-1")
  guard request.to_native(base_url="https://issues.example/") is Ok(native) else {
    fail("the request should render")
  }
  assert_eq(native.url, "https://issues.example/issues/ISS-1")
}

///|
test "cancelling a started write freezes it for reconciliation" {
  let driver = @transport.BindingDriver::new(session=fresh_session())
  driver.register(@transport.OpRoute::of_spec(rename_spec()).unwrap())
  let (form, intent_id) = submitted_rename_form(driver)
  let fake = @transport.FakeTransport::new()
  fake.hold(true)
  ignore(driver.pump(fake))
  let job = driver.in_flight()[0]
  assert_true(driver.ticket_of(job) is Some(_))
  let (cancelled, events) = driver.cancel(job)
  assert_true(cancelled)
  // The request may already have been applied, so the outcome is unknown and
  // the host reconciles. What must not happen is nothing at all: the form was
  // locked behind this intent.
  assert_true(
    recovery_decision(events) is FrozenForReconcile(intent_id=frozen, ..) &&
    frozen == intent_id,
  )
  assert_eq(driver.in_flight(), [])
  assert_eq(driver.draft(form).unwrap().form_instance_id, form)
}

///|
test "cancelling a write before it is sent unlocks the form" {
  let driver = @transport.BindingDriver::new(session=fresh_session())
  driver.register(@transport.OpRoute::of_spec(rename_spec()).unwrap())
  let (form, intent_id) = submitted_rename_form(driver)
  let job = driver.in_flight()[0]
  // Never pumped, so it never reached the transport: the write certainly did
  // not happen and the form has nothing to reconcile.
  assert_true(driver.ticket_of(job) is None)
  let (cancelled, events) = driver.cancel(job)
  assert_true(cancelled)
  assert_true(recovery_decision(events) is Rejected(code="transport.cancelled"))
  let intent = driver.session().intents.get(intent_id).unwrap()
  assert_true(intent.status is Refused(code="transport.cancelled"))
  assert_false(intent.is_pending())
  // The form takes a new submit, which it could not while the old intent held
  // the pending-item lock.
  assert_true(driver.submit(form).0 is Submitted(_))
}

///|
test "a write with no registered route settles instead of locking the form" {
  let driver = @transport.BindingDriver::new(session=fresh_session())
  let form = driver.open_form(
    contract=rename_contract(),
    base_revision="1",
    values=draft_values(),
  )
  let (outcome, events) = driver.submit(form)
  guard outcome is Submitted(intent_id~) else { fail("the submit was blocked") }
  assert_true(
    events.iter().any(e => e is Unroutable(op_name="issues_rename", ..)),
  )
  assert_true(
    recovery_decision(events) is Rejected(code="transport.unroutable"),
  )
  let intent = driver.session().intents.get(intent_id).unwrap()
  assert_true(intent.status is Refused(code="transport.unroutable"))
  assert_false(intent.is_pending())
  assert_eq(driver.in_flight(), [])
  // Register the route and the same form submits, proving the lock is gone.
  driver.register(@transport.OpRoute::of_spec(rename_spec()).unwrap())
  assert_true(driver.submit(form).0 is Submitted(_))
}

///|
test "a started request is not cancelled by a rewound clock" {
  let driver = @transport.BindingDriver::new(session=fresh_session())
  driver.register(@transport.OpRoute::of_spec(rename_spec()).unwrap())
  let (_, _) = submitted_rename_form(driver)
  let fake = @transport.FakeTransport::new()
  fake.hold(true)
  ignore(driver.pump(fake, now_ms=5_000UL))
  let job = driver.in_flight()[0]
  let ticket = driver.ticket_of(job).unwrap()
  // A later poll with an omitted (zero) `now_ms`. The job's delay already
  // elapsed; re-testing it would drop the ticket from the snapshot, which the
  // transport reads as a cancellation of a request nobody cancelled.
  ignore(driver.pump(fake))
  assert_eq(fake.cancelled(), [])
  assert_eq(driver.ticket_of(job), Some(ticket))
  fake.hold(false)
  fake.otherwise(@transport.FakeReply::ok(Json::object({ "revision": "2" })))
  assert_true(recovery_decision(driver.pump(fake)) is Committed(..))
}

///|
test "a late 401 from a superseded epoch does not revoke the new session" {
  let driver = @transport.BindingDriver::new(session=fresh_session())
  register_late_read(driver)
  let form = driver.open_form(
    contract=rename_contract(),
    base_revision="1",
    values=draft_values(),
  )
  let fake = @transport.FakeTransport::new()
  fake.hold(true)
  fake.otherwise(
    @transport.FakeReply::fault(
      @spec.Fault::unauthorized("the token expired", code="auth.expired"),
    ),
  )
  ignore(driver.begin_refresh(op_name="issues_get", forms=[form]))
  ignore(driver.pump(fake))

  // The session is torn down and rebuilt while the read is still out. The
  // wrapper cancels first, so the epoch is advanced on the session directly.
  let original = driver.session()
  let (switched, _) = original.switch_identity(other_issue_identity())
  let (restored, _) = switched.switch_identity(original.identity)
  driver.set_session(restored)
  let epoch = driver.session().session_epoch()
  driver.register(@transport.OpRoute::of_spec(rename_spec()).unwrap())
  let (new_form, intent_id) = submitted_rename_form(driver)
  ignore(driver.pump(fake))
  assert_true(driver.session().intents.get(intent_id) is Some(_))

  fake.release(1)
  let events = driver.pump(fake)
  assert_true(
    events.iter().any(e => e is ReadFailed(reason="auth.expired", ..)),
  )
  // The 401 answered a session that no longer exists: the write it never saw
  // is still live, and the epoch did not move again.
  assert_false(binding_effects(events).iter().any(e => e is CancelInFlight))
  assert_eq(driver.session().session_epoch(), epoch)
  assert_true(driver.session().intents.get(intent_id) is Some(_))
  assert_true(driver.draft(new_form) is Some(_))
}

///|
test "a composition anywhere in the form holds off a focus request" {
  let contract = rename_contract()
  let driver = @transport.BindingDriver::new(session=fresh_session())
  let form = driver.open_form(
    contract~,
    base_revision="1",
    values=draft_values(),
  )
  let plans = @view.field_plans(contract~, config=rename_config())
  let draft = driver.draft(form).unwrap()
  let state = @view.FormViewState::new(form_instance_id=form, draft~, plans~)

  // Compose in `/id`, then ask for focus on `/title`. Moving focus tears down
  // the candidate window of whichever control holds it, so the request waits.
  let composing = state.text_model("/id").unwrap().edit.edit.apply_set_marked_text(
    -1,
    0,
    1,
    0,
    "ni",
    [],
  )
  let mid = state.apply(Text(pointer="/id", event=Edit(composing)), draft~).0
  assert_true(mid.any_composing())
  assert_eq(mid.request_focus("/title", plans~).focus_request(), None)

  // Once the composition ends, the same request lands.
  let done = mid.apply(
      Text(pointer="/id", event=Edit(composing.apply_unmark_text())),
      draft~,
    ).0
  assert_false(done.any_composing())
  assert_eq(
    done.request_focus("/title", plans~).focus_request(),
    Some("/title"),
  )
}

///|
test "a composition the state machine alone knows about also holds off focus" {
  let contract = rename_contract()
  let driver = @transport.BindingDriver::new(session=fresh_session())
  let form = driver.open_form(
    contract~,
    base_revision="1",
    values=draft_values(),
  )
  let plans = @view.field_plans(contract~, config=rename_config())
  ignore(driver.edit(form, CompositionStart(pointer="/id")))
  let draft = driver.draft(form).unwrap()
  assert_true(draft.composing_pointers().length() > 0)
  let state = @view.FormViewState::new(form_instance_id=form, draft~, plans~)
  // The view's own controls are idle: only the draft knows, which is the case
  // for a `custom_widget` holding its own editor.
  assert_false(state.any_composing())
  assert_eq(
    state.request_focus("/title", plans~).focus_request(),
    Some("/title"),
  )
  assert_eq(state.request_focus("/title", plans~, draft~).focus_request(), None)
}

///|
test "opening a choice highlights the value the draft already holds" {
  let spec = issue_fields_spec()
  let contract = @headless.OpContract::of_spec(spec, contract_rev="1")
  let driver = @transport.BindingDriver::new(session=fresh_session())
  let values = issue_field_drafts()
  values["/status"] = RawText("done")
  let form = driver.open_form(contract~, values~)
  let plans = @view.field_plans(
    contract~,
    config=(
      @view.FieldBindingConfig::new() :
      @view.FieldBindingConfig[@view.FieldEvent]),
  )
  let draft = driver.draft(form).unwrap()
  assert_eq(@view.draft_text(draft, "/status"), "done")
  let state = @view.FormViewState::new(form_instance_id=form, draft~, plans~)
  let opened = state.apply(Choose(pointer="/status", action=Open), draft~).0
  let model = opened.select_model("/status")
  assert_true(model.open)
  // `done` is the second option (index 1), so a selected key the list
  // recognises puts the highlight on index 1 instead of defaulting to 0.
  let values = opened.choice_values("/status")
  assert_eq(model.active, 1)
  assert_eq(values[model.active], "done")
}

///|
test "a context value that is not a scalar is refused, not dropped" {
  let contract = rename_contract()
  let config = rename_config().with_source(
    pointer="/title",
    source=ContextValue(Json::object({ "text": "nested" })),
  )
  assert_true(
    config.validate(contract~).contains(NonScalarContextValue(pointer="/title")),
  )
  // And nothing is seeded for it, so the config cannot pass review in one place
  // and quietly lose the value in another.
  assert_true(config.seed_values(contract~).get("/title") is None)
}

///|
test "key segments cannot be rearranged into one another" {
  let id = 7UL
  assert_not_eq(
    @view.row_field_key(
      form_instance_id=id,
      pointer="/rows",
      row_id="a/b",
      field="c",
    ),
    @view.row_field_key(
      form_instance_id=id,
      pointer="/rows",
      row_id="a",
      field="b/c",
    ),
  )
  assert_not_eq(
    @view.option_key(form_instance_id=id, pointer="/a", value="b/c"),
    @view.option_key(form_instance_id=id, pointer="/a/b", value="c"),
  )
  assert_not_eq(
    @view.field_key(form_instance_id=id, pointer="/a"),
    @view.error_key(form_instance_id=id, pointer="/a"),
  )
}

///|
test "a repeated row id omits the array instead of colliding" {
  let twice = Json::object({
    "rows": Json::array([
      Json::object({ "id": "r1", "name": "first" }),
      Json::object({ "id": "r1", "name": "second" }),
    ]),
  })
  let identify = (_ : String, item : Json) => {
    match item {
      Object(cells) =>
        match cells.get("id") {
          Some(String(text)) => Some(text)
          _ => None
        }
      _ => None
    }
  }
  assert_true(
    @transport.project_draft_fields(twice, row_id_of=identify).get("/rows")
    is None,
  )
  let once = Json::object({
    "rows": Json::array([Json::object({ "id": "r1", "name": "first" })]),
  })
  assert_true(
    @transport.project_draft_fields(once, row_id_of=identify).get("/rows")
    is Some(Rows(_)),
  )
}

///|
test "an unrouted refresh opens no query generation" {
  let driver = @transport.BindingDriver::new(session=fresh_session())
  let before = driver.session().resources.length()
  let (job, events) = driver.begin_refresh_with(
    op_name="issues_missing",
    request=@transport.OpHttpRequest::new(verb=Get, path="/issues"),
  )
  assert_true(job is None)
  assert_true(
    events.iter().any(e => e is ReadFailed(reason="no route registered", ..)),
  )
  assert_eq(driver.session().resources.length(), before)
  assert_eq(driver.in_flight(), [])
}

///|
test "a host-built read does not carry a replay key" {
  let driver = @transport.BindingDriver::new(session=fresh_session())
  register_late_read(driver)
  ignore(
    driver.begin_refresh_with(
      op_name="issues_get",
      request=@transport.OpHttpRequest::new(verb=Get, path="/issues").with_header(
        name="Idempotency-Key",
        value="borrowed",
      ),
    ),
  )
  let fake = @transport.FakeTransport::new()
  fake.hold(true)
  ignore(driver.pump(fake))
  assert_true(fake.request(1).unwrap().header("Idempotency-Key") is None)
}

///|
test "an unmatched fault pointer is reported once" {
  let fault = @spec.Fault::conflict(
    code="bad_input",
    message="the shape is wrong",
    pointer="/gone",
  )
  let errors = @view.FieldErrors::of_fault(fault, known=["/title"])
  assert_eq(errors.summary_lines(), ["/gone: the shape is wrong"])
  assert_true(errors.for_pointer("/title") is None)
}

///|
test "cancelling a replay the server already holds does not unlock the form" {
  let driver = @transport.BindingDriver::new(session=fresh_session())
  driver.register(@transport.OpRoute::of_spec(rename_spec()).unwrap())
  let (form, intent_id) = submitted_rename_form(driver)
  let fake = @transport.FakeTransport::new()
  fake.otherwise(@transport.FakeReply::in_flight(retry_after_ms=1000))
  assert_true(recovery_decision(driver.pump(fake)) is RetrySameKey(..))
  // The replay is scheduled but not yet due, so it holds no ticket -- while the
  // server is holding its key and may be applying the write right now.
  let job = driver.in_flight()[0]
  assert_true(driver.ticket_of(job) is None)
  assert_eq(driver.session().intents.get(intent_id).unwrap().attempts, 1)

  let (cancelled, events) = driver.cancel(job)
  assert_true(cancelled)
  assert_true(
    recovery_decision(events) is FrozenForReconcile(intent_id=frozen, ..) &&
    frozen == intent_id,
  )
  // The form stays locked behind the frozen intent: unlocking it would let the
  // next submit mint a *fresh* key for a write already in progress.
  assert_true(driver.session().intents.get(intent_id).unwrap().is_pending())
  assert_true(driver.submit(form).0 is Blocked(_))
}

///|
test "a required field bound to a non-scalar blocks the submit" {
  let contract = rename_contract()
  let config = rename_config().with_source(
    pointer="/title",
    source=ContextValue(Json::object({ "text": "nested" })),
  )
  let plans = @view.field_plans(contract~, config~)
  let title = plans[plans.search_by(plan => plan.pointer == "/title").unwrap()]
  assert_true(title.required)
  assert_true(title.bound)
  assert_false(title.source_usable)
  // Still not drawn: a text box over a bound object is a worse answer than a
  // refusal, so the gate -- not the renderer -- is what reports this.
  assert_false(title.rendered)
  assert_true(
    @view.submit_blocks(plans).contains(UnusableFieldSource(pointer="/title")),
  )
  // A slot takes responsibility for it and the gate stands down.
  let slot = config.with_custom_widget(pointer="/title", render=ctx => {
    @element.div().key(ctx.input_key).ax(role=TextField, label=ctx.label)
  })
  assert_false(
    @view.submit_blocks(@view.field_plans(contract~, config=slot)).contains(
      UnusableFieldSource(pointer="/title"),
    ),
  )
}

///|
test "a custom widget is told its field is composing" {
  let contract = rename_contract()
  let driver = @transport.BindingDriver::new(session=fresh_session())
  let form = driver.open_form(
    contract~,
    base_revision="1",
    values=draft_values(),
  )
  let seen = Ref(false)
  let config = rename_config().with_custom_widget(pointer="/title", render=ctx => {
    seen.val = ctx.composing
    @element.div().key(ctx.input_key).ax(role=TextField, label=ctx.label)
  })
  let plans = @view.field_plans(contract~, config~)
  let render = (draft : @headless.DraftState) => {
    @view.render_form(
      state=@view.FormViewState::new(form_instance_id=form, draft~, plans~),
      draft~,
      config~,
      plans~,
      errors=@view.FieldErrors::empty(),
      theme=@base.Theme::dark(),
      lift=event => event,
    )
  }
  ignore(render(driver.draft(form).unwrap()))
  assert_false(seen.val)

  // The slot keeps its own editor, so only the state machine knows it is
  // mid-composition. The context has to read that, or the slot cannot tell.
  ignore(driver.edit(form, CompositionStart(pointer="/title")))
  ignore(render(driver.draft(form).unwrap()))
  assert_true(seen.val)
}

///|
test "misplaced ResourceRevision blocks submit even if validate is skipped" {
  let contract = rename_contract()
  let config = rename_config().with_source(
    pointer="/title",
    source=ResourceRevision(Some("1")),
  )
  let plans = @view.field_plans(contract~, config~)
  let title = plans[plans.search_by(plan => plan.pointer == "/title").unwrap()]
  assert_false(title.source_usable)
  assert_true(
    @view.submit_blocks(plans).contains(UnusableFieldSource(pointer="/title")),
  )
}

///|
test "writeOnly fields are never mirrored into FormViewState text models" {
  let contract = rename_contract()
  let driver = @transport.BindingDriver::new(session=fresh_session())
  let form = driver.open_form(
    contract~,
    base_revision="1",
    values=draft_values(),
  )
  let plans = @view.field_plans(contract~, config=rename_config())
  let draft = driver.draft(form).unwrap()
  let state = @view.FormViewState::new(form_instance_id=form, draft~, plans~)
  assert_true(state.text_model("/title") is Some(_))
  assert_true(state.text_model("/secret_note") is None)
}
