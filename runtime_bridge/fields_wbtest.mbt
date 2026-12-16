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
}

///|
fn issue_reply_schema() -> @schema.Schema[IssueReply] {
  @schema.object(b => {
    let id = b.req("id", @schema.string(), issue => issue.id)
    let title = b.req("title", @schema.string(), issue => issue.title)
    let revision = b.opt("revision", @schema.string(), issue => issue.revision)
    r => { id: r.get(id), title: r.get(title), revision: r.get(revision), }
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
) -> RuntimeBridge raise {
  let bridge = RuntimeBridge::new(
    identity=@headless.IntentScope::new(
      service_origin="https://issues.example",
      tenant="acme",
      subject="bridge-test",
    ),
    keys=@headless.KeyMint::new(
      @headless.SequenceKeySource::new(prefix="bridge-key"),
    ),
  )
  let write = issue_edit_spec()
  assert_eq(
    bridge.register_op(
      @headless.OpContract::of_spec(
        write,
        contract_rev="v1",
        revision_pointer="/expected_revision",
      ),
      @transport.OpRoute::of_spec(
        write,
        revision_of=issue_revision,
        snapshot_of?,
      ).unwrap(),
    ),
    0,
  )
  let read = issue_get_spec()
  assert_eq(
    bridge.register_op(
      @headless.OpContract::of_spec(read, contract_rev="v1"),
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
        code: "requires_review.{secret}",
        message: "Closed issues require review: {secret}",
      },
      { pointer: "/unknown/{secret}", code: secret, message: secret, },
    ],
    code="echoed.{secret}",
    message="Rejected audit note: {secret}",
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
      Json::array([Json::object({ "pointer": Json::string("/needs_review") })]),
    ),
  )
  assert_eq(status.get("secret_has_value"), Some(Json::boolean(false)))
  assert_true(bridge.forms[form].secrets.is_empty())
  let refused = bridge.driver.session().intents.get(intent).unwrap()
  assert_eq(refused.status, Refused(code=fault.code))
  assert_eq(refused.canonical_json(), Json::null())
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
