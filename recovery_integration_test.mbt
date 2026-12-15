///|
fn recovery_driver() -> @transport.BindingDriver {
  let session = @headless.BindingSession::new(
    identity=fresh_session().identity,
    keys=@headless.KeyMint::new(
      @headless.SequenceKeySource::new(prefix="recover"),
    ),
    config=@headless.SessionConfig::new(max_in_flight_retries=1),
  )
  let driver = @transport.BindingDriver::new(session~)
  driver.register(
    @transport.OpRoute::of_spec(rename_spec(), snapshot_of=_ => {
      Some(
        @headless.ServerSnapshot::new(revision="2", values={
          "/title": RawText("server title"),
        }),
      )
    }).unwrap(),
  )
  driver
}

///|
fn start_recovery_form(
  driver : @transport.BindingDriver,
  custom : Bool,
) -> (UInt64, UInt64) raise {
  let contract = rename_contract()
  let form = driver.open_form(
    contract~,
    base_revision="1",
    values=draft_values(),
  )
  edit_recovery_title(driver, form, custom, "requested title")
  assert_eq(
    @view.draft_text(driver.draft(form).unwrap(), "/title"),
    "requested title",
  )
  guard driver.submit(form).0 is Submitted(intent_id~) else {
    fail("the edited form should submit")
  }
  (form, intent_id)
}

///|
fn edit_recovery_title(
  driver : @transport.BindingDriver,
  form : UInt64,
  custom : Bool,
  title : String,
) -> Unit raise {
  let edit : @headless.DraftEvent = EditField(
    pointer="/title",
    value=RawText(title),
  )
  if !custom {
    assert_eq(binding_effects(driver.edit(form, edit)), [])
    return
  }
  let draft = driver.draft(form).unwrap()
  let contract = draft.contract()
  let config = rename_config()
    .with_custom_widget(pointer="/title", render=ctx => {
      @base.button("Set title", ctx.emit_draft(edit), ctx.theme, ctx.input_key)
    })
    .with_custom_widget(pointer="/secret_note", render=ctx => {
      @element.div().key(ctx.input_key)
    })
  let plans = @view.field_plans(contract~, config~)
  assert_eq(@view.submit_blocks(plans), [])
  let state = @view.FormViewState::new(form_instance_id=form, draft~, plans~)
  let root = @view.render_form(
      state~,
      draft~,
      config~,
      plans~,
      errors=@view.FieldErrors::empty(),
      theme=@base.Theme::dark(),
      lift=event => event,
    ).root
  let received : Ref[@view.FieldEvent?] = Ref(None)
  let app : @element.App[Unit, @view.FieldEvent] = {
    update: (_, msg) => received.val = Some(msg),
    view: _ => root,
    on_host: _ => None,
  }
  let rt = @element.Runtime::new(app, (), 400.0, 300.0, 1.0)
  rt.set_ax_capture(true)
  rt.set_shell_caps(@element.shell_cap_nbax_v5)
  let shaper = @engine.DeterministicMetricsShaper::new()
  ignore(rt.frame([], 1UL, shaper, _ => Accepted))
  let nodes = rt.capture_ax_snapshot().unwrap().nodes
  let index = nodes
    .search_by(node => node.role is Button && node.label == "Set title")
    .unwrap()
  assert_true(rt.apply_ax_action(Press(nodes[index].packed_id)))
  let (_, events) = state.apply(received.val.unwrap(), draft~)
  assert_eq(events.length(), 1)
  assert_eq(binding_effects(driver.edit(form, events[0])), [])
}

///|
fn recovery_decision(
  events : Array[@transport.DriverEvent],
) -> @headless.SettleDecision raise {
  for event in events {
    if event is Settled(decision~, ..) {
      return decision
    }
  }
  fail("expected a settled intent")
}

///|
fn latest_recovery_request(
  fake : @transport.FakeTransport,
) -> @transport.OpHttpRequest {
  fake.request(fake.started().last().unwrap()).unwrap()
}

///|
fn assert_replays_request(
  actual : @transport.OpHttpRequest,
  original : @transport.OpHttpRequest,
) -> Unit raise {
  assert_eq(actual.verb, original.verb)
  assert_eq(actual.path, original.path)
  assert_eq(actual.body, original.body)
  let idempotency_key = original.header("Idempotency-Key").unwrap()
  assert_eq(actual.header("Idempotency-Key"), Some(idempotency_key))
}

///|
test "custom field and headless host replay frozen settle_failed and outcome_unknown writes" {
  let driver = recovery_driver()
  let fake = @transport.FakeTransport::new()
  let cases = [
    (@transport.FakeReply::settle_failed(), "idempotency.settle_failed"),
    (@transport.FakeReply::outcome_unknown(), "idempotency.outcome_unknown"),
  ]
  for custom in [true, false] {
    for (reply, code) in cases {
      let (form, intent_id) = start_recovery_form(driver, custom)
      let key_count = driver.session().keys_issued_count()
      fake.otherwise(reply)
      assert_eq(
        recovery_decision(driver.pump(fake)),
        FrozenForReconcile(intent_id~, reconcile_ops=["issues_get"]),
      )
      let original = latest_recovery_request(fake)
      let frozen = driver.session().intents.get(intent_id).unwrap()
      assert_eq(frozen.status, PendingReconcile(reason=OutcomeUnknown(code~)))
      assert_eq(
        original.header("Idempotency-Key"),
        Some(frozen.replay_key().unwrap().as_str()),
      )
      assert_eq(driver.in_flight(), [])
      edit_recovery_title(driver, form, custom, "changed while frozen")
      assert_true(
        driver.submit(form).0 is Blocked(ReconcileLockHeld(intent_id=id)) &&
        id == intent_id,
      )
      assert_eq(driver.session().keys_issued_count(), key_count)

      ignore(driver.resolve(intent_id, ReplaySameKey))
      fake.otherwise(
        @transport.FakeReply::ok(
          Json::object({ "revision": Json::string("2") }),
        ),
      )
      assert_true(recovery_decision(driver.pump(fake)) is Committed(..))
      assert_replays_request(latest_recovery_request(fake), original)
      assert_eq(driver.session().keys_issued_count(), key_count)
      assert_eq(
        @view.draft_text(driver.draft(form).unwrap(), "/title"),
        "changed while frozen",
      )
    }
  }
}

///|
test "custom field and headless host distinguish a key collision from a revision conflict" {
  let driver = recovery_driver()
  let fake = @transport.FakeTransport::new()
  for custom in [true, false] {
    let (form, intent_id) = start_recovery_form(driver, custom)
    fake.otherwise(@transport.FakeReply::digest_mismatch())
    assert_eq(
      recovery_decision(driver.pump(fake)),
      KeyBoundToOtherArguments(intent_id~),
    )
    assert_eq(
      driver.session().intents.get(intent_id).unwrap().status,
      KeyCollided,
    )
    assert_true(driver.draft(form).unwrap().pending_conflict() is None)
    assert_eq(driver.in_flight(), [])

    let (form, intent_id) = start_recovery_form(driver, custom)
    fake.otherwise(@transport.FakeReply::revision_conflict(revision="2"))
    guard recovery_decision(driver.pump(fake))
      is RevisionConflict(intent_id=id, conflict_edit_gen~) else {
      fail("expected an optimistic-lock conflict")
    }
    assert_eq(id, intent_id)
    assert_eq(
      driver.session().intents.get(intent_id).unwrap().status,
      ConflictRefused,
    )
    assert_eq(driver.draft(form).unwrap().edit_gen, conflict_edit_gen)
    edit_recovery_title(driver, form, custom, "newer local edit")
    let events = driver.edit(
      form,
      ConfirmConflict(
        action=KeepLocalDraft,
        confirmed_edit_gen=conflict_edit_gen,
      ),
    )
    let draft = driver.draft(form).unwrap()
    assert_true(draft.pending_conflict() is Some(_))
    assert_eq(draft.base_revision, Some("1"))
    assert_eq(binding_effects(events), [
      Notice(
        StaleConfirmationIgnored(
          confirmed_edit_gen=conflict_edit_gen,
          edit_gen=draft.edit_gen,
        ),
      ),
    ])
    assert_true(driver.submit(form).0 is Blocked(PendingConflictUnresolved))
    ignore(
      driver.edit(
        form,
        ConfirmConflict(
          action=KeepLocalDraft,
          confirmed_edit_gen=draft.edit_gen,
        ),
      ),
    )
    let rebased = driver.draft(form).unwrap()
    assert_eq(rebased.base_revision, Some("2"))
    assert_true(rebased.pending_conflict() is None)
    assert_eq(@view.draft_text(rebased, "/title"), "newer local edit")
  }
}

///|
test "custom field and headless host retry in-flight writes up to the same budget" {
  let driver = recovery_driver()
  let fake = @transport.FakeTransport::new()
  fake.otherwise(@transport.FakeReply::in_flight(retry_after_ms=25))
  for index, custom in [true, false] {
    let (form, intent_id) = start_recovery_form(driver, custom)
    let now_ms = index.to_uint64() * 100UL
    let key_count = driver.session().keys_issued_count()
    assert_eq(
      recovery_decision(driver.pump(fake, now_ms~)),
      RetrySameKey(intent_id~, after_ms=Some(25)),
    )
    let original = latest_recovery_request(fake)
    let started = fake.started().length()
    assert_eq(driver.pump(fake, now_ms=now_ms + 24UL).length(), 0)
    assert_eq(fake.started().length(), started)
    assert_eq(
      recovery_decision(driver.pump(fake, now_ms=now_ms + 25UL)),
      RetryBudgetExhausted(intent_id~),
    )
    assert_eq(fake.started().length(), started + 1)
    assert_replays_request(latest_recovery_request(fake), original)
    assert_eq(driver.in_flight(), [])
    assert_true(
      driver.submit(form).0 is Blocked(ReconcileLockHeld(intent_id=id)) &&
      id == intent_id,
    )
    assert_eq(driver.session().keys_issued_count(), key_count)
  }
}
