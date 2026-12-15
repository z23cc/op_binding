///|
struct IssueFields {
  title : String
  pinned : Bool
  status : String
  note : String?
}

///|
fn issue_fields_spec(
  validate_title~ : (String) -> Bool = _ => true,
) -> @spec.OpSpec[IssueFields, Unit, Error] {
  let input : @schema.Schema[IssueFields] = @schema.object(b => {
    let title = b.req(
      "title",
      @schema.string().refine(
        code="title.invalid",
        message="Invalid title",
        validate_title,
      ),
      s => s.title,
    )
    let pinned = b.req("pinned", @schema.boolean(), s => s.pinned)
    let status = b.req(
      "status",
      @schema.enum_str([("open", "open"), ("done", "done")]),
      s => s.status,
    )
    let note = b.opt("note", @schema.string(), s => s.note, secret=true)
    r => {
      title: r.get(title),
      pinned: r.get(pinned),
      status: r.get(status),
      note: r.get(note),
    }
  })
  @spec.OpSpec::new(
    name="update_fields",
    summary="Update an issue",
    effect=Mutating,
    replay=Required,
    input~,
    output=@schema.empty_object(),
    http=@spec.HttpBind::new(Patch, "/issues/1"),
  )
}

///|
fn issue_field_drafts() -> Map[String, @headless.FieldDraft] {
  {
    "/title": RawText("Title"),
    "/pinned": Bool(true),
    "/status": RawText("open"),
  }
}

///|
test "server errors attach to TextField, CheckBox and ComboBox role nodes" {
  let spec = issue_fields_spec()
  let contract = @headless.OpContract::of_spec(spec, contract_rev="1")
  let driver = @transport.BindingDriver::new(session=fresh_session())
  driver.register(@transport.OpRoute::of_spec(spec).unwrap())
  let form = driver.open_form(contract~, values=issue_field_drafts())
  let fake = @transport.FakeTransport::new()
  fake.otherwise(
    @transport.FakeReply::fault(
      @spec.Fault::validation(
        [
          {
            pointer: "/title",
            code: "bad_title",
            message: "Rename this issue",
          },
          { pointer: "/pinned", code: "bad_pin", message: "Unpin this issue", },
          {
            pointer: "/status",
            code: "bad_status",
            message: "Select another status",
          },
          {
            pointer: "/note",
            code: "bad_note",
            message: "Contact the administrator",
          },
        ],
        message="Rename this issue",
      ),
    ),
  )
  guard driver.submit(form).0 is Submitted(_) else {
    fail("submit should start")
  }
  let config : @view.FieldBindingConfig[@view.FieldEvent] = @view.FieldBindingConfig::new()
  let draft = driver.draft(form).unwrap()
  let plans = @view.field_plans(contract~, config~)
  let known = plans.filter(plan => plan.rendered).map(plan => plan.pointer)
  let mut errors = @view.FieldErrors::empty()
  for event in driver.pump(fake) {
    if event is Settled(decision=FieldErrors(_), fault=Some(fault), ..) {
      errors = @view.FieldErrors::of_fault(fault, known~)
    }
  }
  let state = @view.FormViewState::new(form_instance_id=form, draft~, plans~)
  let rendered = @view.render_form(
    state~,
    draft~,
    config~,
    plans~,
    errors~,
    theme=@base.Theme::dark(),
    lift=event => event,
  )
  let (ax, invalid_ids) = ax_snapshot_of(rendered.root)
  let expected : Array[(@element.AxRole, String, String)] = [
    (TextField, "title", "Rename this issue"),
    (CheckBox(true), "pinned", "Unpin this issue"),
    (ComboBox(false), "status", "Select another status"),
  ]
  assert_eq(invalid_ids.length(), expected.length())
  let messages = ax.nodes.filter(node => node.role is ErrorMessage)
  assert_eq(messages.length(), expected.length())
  for (role, label, message) in expected {
    guard ax.nodes.search_by(node => node.role == role && node.label == label)
      is Some(index) else {
      fail("missing control for \{label}")
    }
    assert_true(
      invalid_ids.contains(ax.nodes[index].packed_id),
      msg="invalid bit on \{label}",
    )
    guard messages.search_by(node => node.label == message) is Some(error_index) else {
      fail("missing AX error for \{label}")
    }
    assert_eq(
      messages[error_index].row_index,
      index,
      msg="AX error owner for \{label}",
    )
  }
  assert_true(
    ax.nodes
    .iter()
    .any(node => {
      node.role is Status && node.label == "/note: Contact the administrator"
    }),
  )
}

///|
struct LargeFormInput {
  fields : Map[String, String]
  rows : Array[Map[String, String]]
}

///|
fn large_form_contract(names : Array[String]) -> @headless.OpContract {
  let input : @schema.Schema[LargeFormInput] = @schema.object(b => {
    let fields = names.map(name => {
      b.req(name, @schema.string(), value => value.fields[name])
    })
    let rows = b.req("rows", @schema.array(@schema.map(@schema.string())), value => {
      value.rows
    })
    r => {
      let values = Map([])
      for i, name in names {
        values[name] = r.get(fields[i])
      }
      LargeFormInput::{ fields: values, rows: r.get(rows), }
    }
  })
  let spec : @spec.OpSpec[LargeFormInput, Unit, Error] = @spec.OpSpec::new(
    name="edit_many",
    summary="Edit many fields",
    effect=Mutating,
    replay=Required,
    input~,
    output=@schema.empty_object(),
  )
  @headless.OpContract::of_spec(spec, contract_rev="1")
}

///|
test "field and array row keys stay distinct when stable rows reorder" {
  let names = Array::makei(128, i => "field-\{i}")
  names.push("tag/name")
  names.push("tag~name")
  let contract = large_form_contract(names)
  let rows = Array::makei(128, i => {
    @headless.DraftRow::new(row_id="issue-\{i}", fields={
      "name": RawText("row \{i}"),
      "detail": RawText(""),
    }).unwrap()
  })
  let driver = @transport.BindingDriver::new(session=fresh_session())
  let form = driver.open_form(contract~, values={ "/rows": Rows(rows) })
  let config : @view.FieldBindingConfig[Unit] = @view.FieldBindingConfig::new()
  let pointers = @view.field_plans(contract~, config~).map(plan => plan.pointer)
  assert_true(
    pointers.contains("/tag~1name") && pointers.contains("/tag~0name"),
  )
  assert_eq(@view.key_collisions(form_instance_id=form, pointers~), [])
  let occupied : Set[UInt64] = Set([])
  for (_, key) in @view.published_keys(form_instance_id=form, pointers~) {
    occupied.insert(key)
  }
  let keys : Map[(String, String), UInt64] = Map([])
  guard driver.draft(form).unwrap().field("/rows") is Some(Rows(original)) else {
    fail("missing original rows")
  }
  for row in original {
    for field in row.field_names() {
      let key = @view.row_field_key(
        form_instance_id=form,
        pointer="/rows",
        row_id=row.row_id,
        field~,
      )
      assert_true(key != 0UL && occupied.insert_and_check(key))
      keys[(row.row_id, field)] = key
    }
  }
  rows.rev_in_place()
  assert_eq(
    binding_effects(
      driver.edit(form, EditField(pointer="/rows", value=Rows(rows))),
    ),
    [],
  )
  guard driver.draft(form).unwrap().field("/rows") is Some(Rows(reordered)) else {
    fail("missing reordered rows")
  }
  assert_eq(reordered[0].row_id, original[original.length() - 1].row_id)
  for row in reordered {
    for field in row.field_names() {
      let actual = @view.row_field_key(
        form_instance_id=form,
        pointer="/rows",
        row_id=row.row_id,
        field~,
      )
      assert_eq(Some(actual), keys.get((row.row_id, field)))
    }
  }
}

///|
enum CompositionFrame {
  Widget
  Redraw(@view.FormViewState, @headless.DraftState)
}

///|
test "composition survives an accepted background refresh until commit or cancel" {
  for commit in [true, false] {
    let checks = Ref(0)
    let spec = issue_fields_spec(validate_title=_ => {
      checks.val += 1
      true
    })
    let contract = @headless.OpContract::of_spec(spec, contract_rev="1")
    let driver = @transport.BindingDriver::new(session=fresh_session())
    driver.register(
      @transport.OpRoute::of_bind(
        op_name="get_fields",
        effect=ReadOnly,
        bind=@spec.HttpBind::new(Get, "/issues/1"),
        revision_of=_ => Some("2"),
      ),
    )
    let form = driver.open_form(
      contract~,
      base_revision="1",
      values=issue_field_drafts(),
    )
    let config : @view.FieldBindingConfig[@view.FieldEvent] = @view.FieldBindingConfig::new()
    let plans = @view.field_plans(contract~, config~)
    let draft = driver.draft(form).unwrap()
    let state = @view.FormViewState::new(form_instance_id=form, draft~, plans~)
    let pointer = "/title"
    let base = state.text_model(pointer).unwrap().edit.edit
    let marked = base.apply_set_marked_text(-1, 0, 1, 0, "ni", [])
    let (state, events) = state.apply(
      Text(pointer~, event=Edit(marked)),
      draft~,
    )
    assert_true(
      events
      is [
        CompositionStart(pointer="/title"),
        CompositionUpdate(pointer="/title", value=RawText("Title")),
      ],
    )
    for event in events {
      assert_eq(driver.edit(form, event).length(), 0)
    }
    let marked = marked.apply_set_marked_text(-1, 0, 1, 0, "你", [])
    let (state, events) = state.apply(
      Text(pointer~, event=Edit(marked)),
      draft=driver.draft(form).unwrap(),
    )
    assert_true(
      events is [CompositionUpdate(pointer="/title", value=RawText("Title"))],
    )
    assert_eq(driver.edit(form, events[0]).length(), 0)
    assert_true(state.is_composing(pointer))
    assert_eq(state.text_model(pointer).unwrap().edit.edit, marked)
    let runtime_config : @view.FieldBindingConfig[CompositionFrame] = @view.FieldBindingConfig::new()
    let app : @element.App[
      (@view.FormViewState, @headless.DraftState),
      CompositionFrame,
    ] = {
      update: (model, msg) => {
        match msg {
          Widget => model
          Redraw(state, draft) => (state, draft)
        }
      },
      view: model => {
        @view.render_form(
          state=model.0,
          draft=model.1,
          config=runtime_config,
          plans~,
          errors=@view.FieldErrors::empty(),
          theme=@base.Theme::dark(),
          lift=_ => Widget,
        ).root
      },
      on_host: _ => None,
    }
    let rt = @element.Runtime::new(
      app,
      (state, driver.draft(form).unwrap()),
      400.0,
      300.0,
      1.0,
    )
    rt.set_ax_capture(true)
    rt.set_shell_caps(@element.shell_cap_nbax_v5)
    let shaper = @engine.DeterministicMetricsShaper::new()
    ignore(rt.frame([], 1UL, shaper, _ => Accepted))
    let ax = rt.capture_ax_snapshot().unwrap()
    let title_idx = ax.nodes
      .search_by(node => node.role is TextField && node.label == "title")
      .unwrap()
    let title_id = ax.nodes[title_idx].packed_id
    assert_true(rt.apply_ax_action(Focus(title_id)))
    ignore(driver.begin_refresh(op_name="get_fields", forms=[form]))
    let fake = @transport.FakeTransport::new()
    fake.otherwise(
      @transport.FakeReply::ok(
        Json::object({ "title": Json::string("remote") }),
      ),
    )
    let refresh_events = driver.pump(fake)
    assert_true(
      refresh_events
      .iter()
      .any(event => event is Queried(admission=Accepted, ..)),
    )
    assert_eq(binding_effects(refresh_events), [
      Notice(RemoteUpdated(revision=Some("2"))),
    ])
    let draft = driver.draft(form).unwrap()
    assert_eq(draft.base_revision, Some("1"))
    assert_eq(@view.draft_text(draft, pointer), "Title")
    assert_eq(draft.validate(), SuppressedWhileComposing([pointer]))
    assert_true(
      driver.submit(form).0 is Blocked(ComposingInProgress(pointer="/title")),
    )
    assert_eq(checks.val, 0)

    // Use a draft with different text to exercise the marked-range guard
    // independently of the driver's refresh admission.
    let unrelated_draft = @headless.DraftState::new(
      form_instance_id=form,
      contract~,
      values={ "/title": RawText("remote") },
    )
    let state = state
      .sync_from_draft(draft=unrelated_draft)
      .sync_from_draft(draft~)
    assert_eq(state.text_model(pointer).unwrap().edit.edit, marked)
    assert_eq(state.focus_request(), None)
    rt.dispatch_msg(Redraw(state, draft))
    ignore(rt.frame([], 2UL, shaper, _ => Accepted))
    let ax = rt.capture_ax_snapshot().unwrap()
    assert_true(ax.focused_idx >= 0)
    assert_eq(ax.nodes[ax.focused_idx].packed_id, title_id)
    assert_eq(ax.nodes[ax.focused_idx].value, marked.text)
    // Even correctly addressed, a focus request is refused while the control
    // holds an open composition.
    let state = state.request_focus(pointer, plans~)
    assert_eq(state.focus_request(), None)

    let ended = if commit {
      marked.apply_unmark_text()
    } else {
      marked.apply_set_marked_text(-1, 0, 0, 0, "", [])
    }
    let expected = if commit { marked.text } else { "Title" }
    let (state, events) = state.apply(Text(pointer~, event=Edit(ended)), draft~)
    if commit {
      assert_true(
        events is [CompositionCommit(pointer="/title", value=RawText(text))] &&
        text == expected,
      )
    } else {
      assert_true(
        events is [CompositionCancel(pointer="/title", value=RawText(text))] &&
        text == expected,
      )
    }
    assert_eq(driver.edit(form, events[0]).length(), 0)
    let draft = driver.draft(form).unwrap()
    assert_false(state.is_composing(pointer))
    assert_false(draft.is_composing())
    assert_eq(@view.draft_text(draft, pointer), expected)
    assert_eq(draft.base_revision, Some("1"))
    assert_eq(draft.validate(), Checked([]))
    assert_true(checks.val > 0)
  }
}

///|
fn binding_effects(
  events : Array[@transport.DriverEvent],
) -> Array[@headless.Effect] {
  events.filter_map(event => {
    match event {
      Raised(effect~) => Some(effect)
      _ => None
    }
  })
}
