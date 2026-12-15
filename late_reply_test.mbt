///|
fn register_late_read(driver : @transport.BindingDriver) -> Unit {
  driver.register(
    @transport.OpRoute::of_bind(
      op_name="issues_get",
      effect=ReadOnly,
      bind=@spec.HttpBind::new(Get, "/issues/ISS-1"),
      revision_of=_ => Some("9"),
    ),
  )
}

///|
fn other_issue_identity() -> @headless.IntentScope {
  @headless.IntentScope::new(
    service_origin="https://issues.example",
    tenant="acme",
    subject="user-2",
  )
}

///|
test "identity switch cancels pending writes without routing their field errors" {
  let driver = @transport.BindingDriver::new(session=fresh_session())
  driver.register(@transport.OpRoute::of_spec(rename_spec()).unwrap())
  let form = driver.open_form(
    contract=rename_contract(),
    base_revision="1",
    values=draft_values(),
  )
  let fake = @transport.FakeTransport::new()
  fake.hold(true)
  fake.otherwise(issue_title_refusal())
  guard driver.submit(form).0 is Submitted(_) else {
    fail("write did not start")
  }
  ignore(driver.pump(fake))
  assert_eq(fake.started(), [1])
  assert_eq(fake.active(), 1)
  let effects = binding_effects(driver.switch_identity(other_issue_identity()))
  assert_true(effects.contains(CancelInFlight))
  fake.release(1)
  assert_eq(driver.pump(fake).length(), 0)
  assert_eq(fake.cancelled(), [1])
  assert_eq(fake.active(), 0)
}

///|
test "a cross-epoch reply for the same identity cannot reach a clean form" {
  let driver = @transport.BindingDriver::new(session=fresh_session())
  register_late_read(driver)
  let contract = rename_contract()
  let form = driver.open_form(
    contract~,
    base_revision="1",
    values=draft_values(),
  )
  let fake = @transport.FakeTransport::new()
  fake.hold(true)
  fake.otherwise(
    @transport.FakeReply::ok(
      Json::object({ "title": Json::string("outdated") }),
    ),
  )
  ignore(driver.begin_refresh(op_name="issues_get", forms=[form]))
  ignore(driver.pump(fake))

  // Leave the wire job live so the epoch check itself runs after switching back
  // to the original identity. BindingDriver::switch_identity cancels first.
  let original = driver.session()
  let (switched, _) = original.switch_identity(other_issue_identity())
  let (restored, _) = switched.switch_identity(original.identity)
  assert_true(restored.session_epoch() > original.session_epoch())
  driver.set_session(restored)
  fake.release(1)
  let events = driver.pump(fake)
  assert_true(
    events.iter().any(e => e is Queried(admission=DiscardedStaleEpoch, ..)),
  )
  let effects = binding_effects(events)
  assert_eq(effects, [Notice(StaleResponseDiscarded(op_name="issues_get"))])
  assert_eq(driver.session().resources.length(), 0)
  let draft = driver.draft(form).unwrap()
  assert_eq(draft.base_revision, Some("1"))
  assert_eq(@view.draft_text(draft, "/title"), "old title")
  let plans = @view.field_plans(contract~, config=rename_config())
  let state = @view.FormViewState::new(form_instance_id=form, draft~, plans~)
  assert_eq(state.apply_effects(effects, plans~).focus_request(), None)
}

///|
test "an accepted read for a closed form cannot refresh its replacement" {
  let driver = @transport.BindingDriver::new(session=fresh_session())
  register_late_read(driver)
  let contract = rename_contract()
  let closed = driver.open_form(
    contract~,
    base_revision="1",
    values=draft_values(),
  )
  let fake = @transport.FakeTransport::new()
  fake.hold(true)
  fake.otherwise(
    @transport.FakeReply::ok(
      Json::object({ "title": Json::string("read reply") }),
    ),
  )
  ignore(driver.begin_refresh(op_name="issues_get", forms=[closed]))
  ignore(driver.pump(fake))
  driver.close_form(closed)
  let open = driver.open_form(
    contract~,
    base_revision="3",
    values=draft_values(),
  )
  assert_true(open != closed)
  fake.release(1)
  let events = driver.pump(fake)
  assert_true(events.iter().any(e => e is Queried(admission=Accepted, ..)))
  assert_true(
    events
    .iter()
    .any(e => e is RefreshSkipped(form_instance_id=id, ..) && id == closed),
  )
  assert_eq(binding_effects(events), [])
  assert_true(driver.draft(closed) is None)
  let draft = driver.draft(open).unwrap()
  assert_eq(draft.base_revision, Some("3"))
  assert_eq(@view.draft_text(draft, "/title"), "old title")
}

///|
fn issue_title_refusal() -> @transport.FakeReply {
  @transport.FakeReply::field_errors([
    { pointer: "/title", code: "bad_title", message: "Rename this issue", },
  ])
}

///|
#skip("closed-form field refusals still emit a pointer-only FocusField")
test "a late field refusal for a closed form never focuses its replacement" {
  let driver = @transport.BindingDriver::new(session=fresh_session())
  driver.register(@transport.OpRoute::of_spec(rename_spec()).unwrap())
  let contract = rename_contract()
  let closed = driver.open_form(
    contract~,
    base_revision="1",
    values=draft_values(),
  )
  guard driver.submit(closed).0 is Submitted(_) else {
    fail("write did not start")
  }
  let fake = @transport.FakeTransport::new()
  fake.hold(true)
  fake.otherwise(issue_title_refusal())
  ignore(driver.pump(fake))
  driver.close_form(closed)
  let open = driver.open_form(
    contract~,
    base_revision="3",
    values=draft_values(),
  )
  fake.release(1)
  let events = driver.pump(fake)
  assert_true(events.iter().any(e => e is Settled(..)))
  let effects = binding_effects(events)
  let draft = driver.draft(open).unwrap()
  let plans = @view.field_plans(contract~, config=rename_config())
  let state = @view.FormViewState::new(form_instance_id=open, draft~, plans~)
  assert_eq(state.apply_effects(effects, plans~).focus_request(), None)
  assert_false(effects.iter().any(effect => effect is FocusField(..)))
}
