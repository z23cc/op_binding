///|
struct IssueEdit {
  id : String
  title : String
  state : String
  priority : Int32
  needs_review : Bool
  expected_revision : String
  audit_note : String?
  reviewers : Array[String?]?
}

///|
struct IssueReply {
  id : String
  title : String
  revision : String?
  audit_note : String?
  token : String?
}

///|
fn issue_reply_schema(
  private_title~ : Bool = false,
) -> @schema.Schema[IssueReply] {
  @schema.object(b => {
    let id = b.req("id", @schema.string(), issue => issue.id)
    let title = b.req(
      "title",
      @schema.string(),
      issue => issue.title,
      secret=private_title,
    )
    let revision = b.opt("revision", @schema.string(), issue => issue.revision)
    let audit = b.opt("audit_note", @schema.string(), issue => issue.audit_note)
    let token = b.opt(
      "token",
      @schema.string(),
      issue => issue.token,
      secret=true,
    )
    r => {
      id: r.get(id),
      title: r.get(title),
      revision: r.get(revision),
      audit_note: r.get(audit),
      token: r.get(token),
    }
  })
}

///|
fn issue_edit_spec() -> @spec.OpSpec[IssueEdit, IssueReply, Error] {
  let reviewer : @schema.Schema[String?] = @schema.object(b => {
    let token = b.opt("token", @schema.string(), value => value, secret=true)
    r => r.get(token)
  })
  let input : @schema.Schema[IssueEdit] = @schema.object(b => {
    let id = b.req("id", @schema.string(), edit => edit.id)
    let title = b.req("title", @schema.string(), edit => edit.title)
    let state = b.req(
      "state",
      @schema.enum_str([("open", "open"), ("closed", "closed")]),
      edit => edit.state,
    )
    let priority = b.req("priority", @schema.int(), edit => edit.priority)
    let needs_review = b.req("needs_review", @schema.boolean(), edit => {
      edit.needs_review
    })
    let revision = b.req("expected_revision", @schema.string(), edit => {
      edit.expected_revision
    })
    let note = b.opt(
      "audit_note",
      @schema.string(),
      edit => edit.audit_note,
      secret=true,
    )
    let reviewers = b.opt("reviewers", @schema.array(reviewer), edit => {
      edit.reviewers
    })
    r => {
      id: r.get(id),
      title: r.get(title),
      state: r.get(state),
      priority: r.get(priority),
      needs_review: r.get(needs_review),
      expected_revision: r.get(revision),
      audit_note: r.get(note),
      reviewers: r.get(reviewers),
    }
  })
  @spec.OpSpec::new(
    name="issue_edit",
    summary="Edit an issue",
    effect=Mutating,
    replay=Required,
    input~,
    output=issue_reply_schema(),
    http=@spec.HttpBind::new(Patch, "/issues/{id}"),
    reconcile_ops=["issue_get"],
  )
}

///|
fn issue_get_spec() -> @spec.OpSpec[String, IssueReply, Error] {
  let input = @schema.object(b => {
    let id = b.req("id", @schema.string(), value => value)
    r => r.get(id)
  })
  @spec.OpSpec::new(
    name="issue_get",
    summary="Read a single issue",
    effect=ReadOnly,
    input~,
    output=issue_reply_schema(),
    http=@spec.HttpBind::new(Get, "/issues/{id}"),
  )
}

///|
fn issue_revision(value : Json) -> String? {
  if value is Object(fields) && fields.get("revision") is Some(String(revision)) {
    Some(revision)
  } else {
    None
  }
}

///|
fn issue_bridge(
  snapshot_of? : (Json) -> @headless.ServerSnapshot?,
  key_prefix~ : String = "bridge-key",
  revision_pointer~ : String? = Some("/expected_revision"),
  subject~ : String = "bridge-test",
  conflict_projection~ : Bool = false,
  credentials~ : @transport.Credentials = @transport.Credentials::none(),
) -> RuntimeBridge raise {
  let bridge = RuntimeBridge::new(
    identity=@headless.IntentScope::new(
      service_origin="https://issues.example",
      tenant="acme",
      subject~,
    ),
    keys=@headless.KeyMint::new(
      @headless.SequenceKeySource::new(prefix=key_prefix),
    ),
    credentials~,
  )
  let write = issue_edit_spec()
  let write_contract = if conflict_projection {
    @headless.OpContract::of_spec_with_conflict_snapshot(
      write,
      contract_rev="v1",
      revision_pointer?,
    )
  } else {
    @headless.OpContract::of_spec(write, contract_rev="v1", revision_pointer?)
  }
  assert_eq(
    bridge.register_op(
      write_contract,
      @transport.OpRoute::of_spec(
        write,
        revision_of=issue_revision,
        snapshot_of?,
      ).unwrap(),
    ),
    0,
  )
  let read = issue_get_spec()
  let read_contract = if conflict_projection {
    @headless.OpContract::of_spec_with_conflict_snapshot(
      read,
      contract_rev="v1",
    )
  } else {
    @headless.OpContract::of_spec(read, contract_rev="v1")
  }
  assert_eq(
    bridge.register_op(
      read_contract,
      @transport.OpRoute::of_spec(read, revision_of=issue_revision).unwrap(),
    ),
    0,
  )
  bridge
}

///|
fn open_issue(bridge : RuntimeBridge) -> Int32 raise {
  let seed =
    #|{"id":"ISS-41","title":"Original","state":"open","priority":7,"needs_review":false}
  let form = bridge.open_form("issue_edit", "r1", seed)
  assert_true(form > 0)
  form
}

///|
fn issue_status(
  bridge : RuntimeBridge,
  form : Int32,
) -> Map[String, Json] raise {
  guard @transport.parse_body(bridge.form_status_json(form))
    is Parsed(Object(fields)) else {
    fail("expected a form status object")
  }
  fields
}

///|
fn assert_secret_hidden(
  bridge : RuntimeBridge,
  form : Int32,
  secret : String,
) -> Unit raise {
  assert_false(bridge.form_status_json(form).contains(secret))
  let snapshot = bridge.persistable_snapshot(form).unwrap().stringify()
  assert_false(snapshot.contains(secret))
  assert_false(snapshot.contains("/audit_note"))
}

///|
test "seed injection is rejected for top-level and array-row write-only fields" {
  let bridge = issue_bridge()
  let direct =
    #|{"id":"ISS-41","audit_note":"seeded-secret"}
  let row =
    #|{"id":"ISS-41","reviewers":[{},{"token":"seeded-row-secret"}]}
  for attack in [direct, row] {
    assert_eq(bridge.open_form("issue_edit", "r1", attack), -4)
  }
  assert_eq(bridge.driver.session().open_form_ids(), [])
  let readable =
    #|{"id":"ISS-41","reviewers":[{},{}]}
  assert_true(bridge.open_form("issue_edit", "r1", readable) > 0)
}

///|
test "422 exposes the cross-field pointer and hides echoed write-only text" {
  let bridge = issue_bridge()
  let form = open_issue(bridge)
  let fake = @transport.FakeTransport::new()
  let secret = "echo-this-bridge-secret"
  assert_eq(bridge.apply_enum_edit(form, "/state", "closed"), 0)
  assert_eq(bridge.apply_write_only_edit(form, "/audit_note", secret), 0)
  assert_eq(
    issue_status(bridge, form).get("secret_has_value"),
    Some(Json::boolean(true)),
  )
  assert_secret_hidden(bridge, form, secret)
  let fault = @spec.Fault::validation(
    [
      {
        pointer: "/needs_review",
        code: "requires_review.\{secret}",
        message: "Closed issues require review: \{secret}",
      },
      { pointer: "/unknown/\{secret}", code: secret, message: secret, },
    ],
    code="echoed.\{secret}",
    message="Rejected audit note: \{secret}",
  )
  fake.otherwise(@transport.FakeReply::fault(fault))
  assert_eq(bridge.submit_form(form, 0UL), 0)
  assert_eq(
    issue_status(bridge, form).get("in_flight"),
    Some(Json::boolean(true)),
  )
  assert_secret_hidden(bridge, form, secret)
  let intent = bridge.forms[form].active.unwrap().id
  bridge.pump(fake, 0UL)
  assert_true(latest_issue_request(fake).body_text().contains(secret))
  assert_secret_hidden(bridge, form, secret)
  let status = issue_status(bridge, form)
  assert_eq(
    status.get("field_errors"),
    Some(
      Json::array([
        Json::object({
          "pointer": Json::string("/needs_review"),
          "code": Json::string("invalid_field"),
        }),
      ]),
    ),
  )
  assert_eq(status.get("secret_has_value"), Some(Json::boolean(true)))
  assert_eq(bridge.form_status(form).unwrap().field_errors, [
    ("/needs_review", "invalid_field"),
  ])
  let refused = bridge.driver.session().intents.get(intent).unwrap()
  assert_eq(refused.status, Refused(code=fault.code))
  assert_eq(refused.canonical_json(), Json::null())
  assert_eq(bridge.apply_bool_edit(form, "/needs_review", true), 0)
  assert_eq(bridge.submit_form(form, 1UL), 0)
  fake.otherwise(issue_reply("Original", revision="r2"))
  bridge.pump(fake, 1UL)
  assert_true(
    latest_issue_request(fake).body is Some(Object(fields)) &&
    fields.get("audit_note") == Some(Json::string(secret)) &&
    fields.get("needs_review") == Some(Json::boolean(true)),
  )
  assert_true(bridge.forms[form].secrets.is_empty())
}

///|
test "same-value edits leave text, enum, integer and boolean fields clean" {
  let bridge = issue_bridge()
  let form = open_issue(bridge)
  let original = bridge.persistable_snapshot(form)
  assert_eq(bridge.apply_text_edit(form, "/title", "Original"), 0)
  assert_eq(bridge.apply_enum_edit(form, "/state", "open"), 0)
  assert_eq(bridge.apply_int_edit(form, "/priority", 7), 0)
  assert_eq(bridge.apply_bool_edit(form, "/needs_review", false), 0)
  assert_eq(issue_status(bridge, form).get("dirty"), Some(Json::boolean(false)))
  assert_eq(bridge.persistable_snapshot(form), original)
  assert_eq(bridge.apply_bool_edit(form, "/needs_review", true), 0)
  assert_eq(issue_status(bridge, form).get("dirty"), Some(Json::boolean(true)))
}

///|
test "secret-only edits lock the same draft and baseline reported to persistence" {
  let bridge = issue_bridge()
  let form = open_issue(bridge)
  let draft = bridge.draft_at(form).unwrap()
  let secret = "secret-only edit"
  assert_eq(bridge.apply_write_only_edit(form, "/audit_note", secret), 0)
  ignore(
    bridge.driver.edit(
      draft.form_instance_id,
      ResourceRefresh(revision=Some("r2"), values={
        "/title": RawText("Background update"),
      }),
    ),
  )
  assert_issue_draft(bridge, form, "r1", "Original", true)
  assert_true(bridge.draft_at(form).unwrap().is_locked())
  let snapshot = bridge.persistable_snapshot(form).unwrap()
  guard snapshot is Object(fields) else { fail("expected persisted draft") }
  assert_eq(fields.get("dirty"), issue_status(bridge, form).get("dirty"))
  assert_secret_hidden(bridge, form, secret)
}

///|
test "array indices and container paths are not widget binding addresses" {
  let bridge = issue_bridge()
  let form = open_issue(bridge)
  for
    pointer in [
      "/reviewers", "/reviewers/0", "/reviewers/0/token", "/reviewers/-/token",
    ] {
    assert_eq(bridge.pointer_kind(form, pointer), -3)
    assert_eq(bridge.validate_field_bind(form, pointer, false), -3)
    assert_eq(bridge.validate_field_bind(form, pointer, true), -3)
  }
}

///|
test "FormPort seam reads scalar values and classifies the contract before opening" {
  let bridge = issue_bridge()
  assert_eq(bridge.op_pointer_kind("issue_edit", "/title"), 1)
  assert_eq(bridge.op_pointer_kind("issue_edit", "/audit_note"), 2)
  assert_eq(bridge.op_pointer_kind("missing", "/title"), -5)
  for
    pointer in [
      "", "/reviewers", "/reviewers/0/token", "/reviewers/-/token", "/title/~2",
    ] {
    assert_eq(bridge.op_pointer_kind("issue_edit", pointer), -3)
  }
  let form = open_issue(bridge)
  assert_eq(bridge.read_field(form, "/title"), Some("Original"))
  assert_eq(bridge.read_field(form, "/priority"), Some("7"))
  assert_eq(bridge.read_field(form, "/needs_review"), Some("false"))
  assert_eq(bridge.read_field(form, "/expected_revision"), Some("r1"))
  assert_eq(bridge.apply_bool_edit(form, "/needs_review", true), 0)
  assert_eq(bridge.read_field(form, "/needs_review"), Some("true"))
  assert_eq(bridge.validate_field_bind(form, "/title", true), -4)
  assert_eq(bridge.validate_field_bind(form, "/audit_note", false), -4)
  assert_eq(bridge.apply_write_only_edit(form, "/audit_note", "private"), 0)
  assert_eq(bridge.read_field(form, "/audit_note"), None)
  assert_eq(bridge.close_form(form), 0)
  assert_true(bridge.form_status(form) is None)
  assert_eq(bridge.read_field(form, "/title"), None)
}

///|
test "access refusal keeps the buffer available for a corrected submit" {
  for
    fault in [
      @spec.Fault::unauthorized("Sign in"),
      @spec.Fault::forbidden("Access denied"),
    ] {
    let bridge = issue_bridge()
    let form = open_issue(bridge)
    let fake = @transport.FakeTransport::new()
    let secret = "retain after access refusal"
    assert_eq(bridge.apply_write_only_edit(form, "/audit_note", secret), 0)
    assert_eq(bridge.submit_form(form, 0UL), 0)
    fake.otherwise(@transport.FakeReply::fault(fault))
    bridge.pump(fake, 0UL)
    let status = bridge.form_status(form).unwrap()
    assert_true(status.secret_has_value)
    assert_true(status.dirty)
    assert_false(status.in_flight)
    assert_false(status.has_frozen)
    assert_secret_hidden(bridge, form, secret)
    assert_eq(bridge.submit_form(form, 1UL), 0)
    fake.otherwise(issue_reply("Original", revision="r2"))
    bridge.pump(fake, 1UL)
    assert_true(
      latest_issue_request(fake).body is Some(Object(fields)) &&
      fields.get("audit_note") == Some(Json::string(secret)),
    )
    assert_false(bridge.form_status(form).unwrap().secret_has_value)
  }
}
