///|
test "an optional write-only field is omitted from the form and wire payload" {
  let spec = issue_fields_spec()
  let contract = @headless.OpContract::of_spec(spec, contract_rev="1")
  let driver = @transport.BindingDriver::new(session=fresh_session())
  driver.register(@transport.OpRoute::of_spec(spec).unwrap())
  let form = driver.open_form(contract~, values=issue_field_drafts())
  let config : @view.FieldBindingConfig[@view.FieldEvent] = @view.FieldBindingConfig::new()
  let plans = @view.field_plans(contract~, config~)
  let note = plans[plans.search_by(plan => plan.pointer == "/note").unwrap()]
  assert_true(note.write_only)
  assert_false(note.required)
  assert_false(note.rendered)
  assert_eq(@view.submit_blocks(plans), [])
  guard driver.submit(form).0 is Submitted(intent_id~) else {
    fail("the omitted optional secret should not block the form")
  }
  let intent = driver.session().intents.get(intent_id).unwrap()
  let expected = Json::object({
    "title": Json::string("Title"),
    "pinned": Json::boolean(true),
    "status": Json::string("open"),
  })
  assert_eq(intent.canonical_json(), expected)
  let fake = @transport.FakeTransport::new()
  assert_true(recovery_decision(driver.pump(fake)) is Committed(..))
  let request = fake.request(1).unwrap()
  assert_eq(request.body, Some(expected))
}

///|
test "a required write-only field keeps a bound form from issuing a key until it has a slot" {
  let contract = rename_contract()
  let driver = @transport.BindingDriver::new(session=fresh_session())
  driver.register(@transport.OpRoute::of_spec(rename_spec()).unwrap())
  let form = driver.open_form(
    contract~,
    base_revision="1",
    values=draft_values(),
  )
  let config = rename_config()
  let plans = @view.field_plans(contract~, config~)
  let draft = driver.draft(form).unwrap()
  let blocks = @view.submit_blocks(plans)
  assert_eq(blocks, [UnsafeRequiredWriteOnly(pointer="/secret_note")])
  let state = @view.FormViewState::new(form_instance_id=form, draft~, plans~)
  let rendered = @view.render_form(
    state~,
    draft~,
    config~,
    plans~,
    errors=@view.FieldErrors::empty().with_blocks(blocks),
    theme=@base.Theme::dark(),
    lift=event => event,
  )
  let (snapshot, _) = ax_snapshot_of(rendered.root)
  assert_true(
    snapshot.nodes
    .iter()
    .any(node => {
      node.role is Status &&
      node.label.contains("/secret_note") &&
      node.label.contains("no secure control")
    }),
  )
  assert_false(
    snapshot.nodes
    .iter()
    .any(node => node.role is TextField && node.label == "secret_note"),
  )

  // The host checks the view's gate before calling the headless submit.
  if blocks.is_empty() {
    ignore(driver.submit(form))
  }
  assert_eq(driver.session().keys_issued_count(), 0)
  assert_eq(driver.in_flight(), [])

  let slot = config.with_custom_widget(pointer="/secret_note", render=ctx => {
    @element.div().key(ctx.input_key).ax(role=TextField, label=ctx.label)
  })
  assert_eq(@view.submit_blocks(@view.field_plans(contract~, config=slot)), [])
  assert_true(driver.submit(form).0 is Submitted(_))
  assert_eq(driver.session().keys_issued_count(), 1)
}

///|
test "config validation rejects misplaced revisions, unknown pointers and secret context" {
  let contract = rename_contract()
  let config = rename_config()
    .with_source(pointer="/title", source=ResourceRevision(Some("2")))
    .with_label(pointer="/gone", label="Unknown")
    .with_source(
      pointer="/secret_note",
      source=ContextValue(Json::string("injected")),
    )
  let faults = config.validate(contract~)
  assert_eq(faults.length(), 3)
  assert_true(faults.contains(UnknownPointer(pointer="/gone")))
  assert_true(faults.contains(WriteOnlyContextValue(pointer="/secret_note")))
  assert_true(
    faults.contains(
      RevisionSourceMisplaced(
        pointer="/title",
        expected=Some("/expected_revision"),
      ),
    ),
  )
  let seeds = config.seed_values(contract~)
  assert_true(seeds.get("/id") is Some(RawText("ISS-1")))
  assert_true(seeds.get("/secret_note") is None)
}
