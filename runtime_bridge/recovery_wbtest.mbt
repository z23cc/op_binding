///|
fn latest_issue_request(
  fake : @transport.FakeTransport,
) -> @transport.OpHttpRequest {
  fake.request(fake.started().last().unwrap()).unwrap()
}

///|
fn issue_reply(title : String, revision? : String) -> @transport.FakeReply {
  let body = { "id": Json::string("ISS-41"), "title": Json::string(title) }
  if revision is Some(revision) {
    body["revision"] = Json::string(revision)
  }
  @transport.FakeReply::ok(Json::object(body))
}

///|
fn open_conflicting_issue(
  bridge : RuntimeBridge,
  fake : @transport.FakeTransport,
) -> Int32 raise {
  let form = open_issue(bridge)
  assert_eq(bridge.apply_text_edit(form, "/title", "Local edit"), 0)
  assert_eq(bridge.submit_form(form, 0UL), 0)
  fake.otherwise(@transport.FakeReply::revision_conflict(revision="r2"))
  bridge.pump(fake, 0UL)
  assert_eq(
    issue_status(bridge, form).get("has_conflict"),
    Some(Json::boolean(true)),
  )
  assert_eq(bridge.submit_form(form, 1UL), -2)
  form
}

///|
fn assert_issue_draft(
  bridge : RuntimeBridge,
  form : Int32,
  revision : String,
  title : String,
  dirty : Bool,
) -> Unit raise {
  let draft = bridge.draft_at(form).unwrap()
  assert_eq(draft.base_revision, Some(revision))
  assert_eq(draft.field("/title").bind(value => value.text()), Some(title))
  assert_eq(draft.dirty, dirty)
}

///|
fn assert_issue_read(fake : @transport.FakeTransport) -> Unit raise {
  let request = latest_issue_request(fake)
  assert_eq(request.verb, Get)
  assert_eq(request.path, "/issues/ISS-41")
  assert_eq(request.body, None)
  assert_eq(request.header("Idempotency-Key"), None)
}

///|
test "409 reload and keep use the supplied snapshot and filter its write-only field" {
  let server_secret = "snapshot-secret-echo"
  for action in [1, 2] {
    let bridge = issue_bridge(snapshot_of=_ => {
      Some(
        @headless.ServerSnapshot::new(revision="r2", values={
          "/id": RawText("ISS-41"),
          "/title": RawText("Server title"),
          "/state": RawText("open"),
          "/priority": RawText("7"),
          "/needs_review": Bool(false),
          "/audit_note": RawText(server_secret),
        }),
      )
    })
    let fake = @transport.FakeTransport::new()
    let form = open_conflicting_issue(bridge, fake)
    assert_eq(bridge.resolve_conflict(form, action, 2UL), 0)
    assert_eq(
      issue_status(bridge, form).get("has_conflict"),
      Some(Json::boolean(false)),
    )
    assert_eq(bridge.driver.in_flight(), [])
    assert_eq(fake.started().length(), 1)
    let reload = action == 1
    let title = if reload { "Server title" } else { "Local edit" }
    assert_issue_draft(bridge, form, "r2", title, !reload)
    assert_true(bridge.draft_at(form).unwrap().field("/audit_note") is None)
    assert_secret_hidden(bridge, form, server_secret)
    assert_eq(bridge.submit_form(form, 3UL), 0)
    fake.otherwise(issue_reply(title, revision="r3"))
    bridge.pump(fake, 3UL)
    assert_eq(fake.started().length(), 2)
    let request = latest_issue_request(fake)
    assert_false(request.body_text().contains(server_secret))
    assert_false(request.body_text().contains("audit_note"))
    assert_true(
      request.body is Some(Object(fields)) &&
      fields.get("expected_revision") == Some(Json::string("r2")),
    )
  }
}

///|
test "409 without a snapshot reads the submitted issue id before reloading or keeping" {
  for action in [1, 2] {
    let bridge = issue_bridge()
    let fake = @transport.FakeTransport::new()
    let form = open_conflicting_issue(bridge, fake)
    assert_true(
      bridge.draft_at(form).unwrap().pending_conflict().unwrap().server_snapshot.revision
      is None,
    )
    assert_eq(bridge.apply_text_edit(form, "/id", "ISS-99"), 0)
    assert_eq(bridge.resolve_conflict(form, action, 2UL), 0)
    assert_issue_draft(bridge, form, "r1", "Local edit", true)
    fake.otherwise(issue_reply("Readback title", revision="r2"))
    bridge.pump(fake, 2UL)
    assert_eq(fake.started().length(), 2)
    assert_issue_read(fake)
    assert_eq(
      issue_status(bridge, form).get("has_conflict"),
      Some(Json::boolean(false)),
    )
    let reload = action == 1
    assert_issue_draft(
      bridge,
      form,
      "r2",
      if reload {
        "Readback title"
      } else {
        "Local edit"
      },
      !reload,
    )
    assert_eq(
      bridge.draft_at(form).unwrap().field("/id").bind(value => value.text()),
      Some(if reload { "ISS-41" } else { "ISS-99" }),
    )
  }
}

///|
test "failed or revisionless conflict readback leaves the conflict open for retry" {
  let bridge = issue_bridge()
  let fake = @transport.FakeTransport::new()
  let form = open_conflicting_issue(bridge, fake)
  for reply in [@transport.FakeReply::timeout(), issue_reply("No revision")] {
    assert_eq(bridge.resolve_conflict(form, 1, 2UL), 0)
    fake.otherwise(reply)
    bridge.pump(fake, 2UL)
    assert_issue_read(fake)
    assert_issue_draft(bridge, form, "r1", "Local edit", true)
    assert_eq(
      issue_status(bridge, form).get("has_conflict"),
      Some(Json::boolean(true)),
    )
    assert_eq(bridge.submit_form(form, 3UL), -2)
  }
  assert_eq(bridge.resolve_conflict(form, 1, 4UL), 0)
  fake.otherwise(issue_reply("Readback title", revision="r2"))
  bridge.pump(fake, 4UL)
  assert_eq(fake.started().length(), 4)
  assert_eq(
    issue_status(bridge, form).get("has_conflict"),
    Some(Json::boolean(false)),
  )
  assert_issue_draft(bridge, form, "r2", "Readback title", false)
}

///|
test "editing during a held readback invalidates the old reload confirmation" {
  let bridge = issue_bridge()
  let fake = @transport.FakeTransport::new()
  let form = open_conflicting_issue(bridge, fake)
  assert_eq(bridge.resolve_conflict(form, 1, 2UL), 0)
  fake.otherwise(issue_reply("Readback title", revision="r2"))
  fake.hold(true)
  bridge.pump(fake, 2UL)
  assert_issue_read(fake)
  assert_eq(fake.active(), 1)
  assert_eq(bridge.apply_text_edit(form, "/title", "Edited during readback"), 0)
  fake.release(fake.started().last().unwrap())
  bridge.pump(fake, 3UL)
  assert_issue_draft(bridge, form, "r1", "Edited during readback", true)
  assert_eq(
    issue_status(bridge, form).get("has_conflict"),
    Some(Json::boolean(true)),
  )
  assert_eq(bridge.resolve_conflict(form, 1, 4UL), 0)
  assert_issue_draft(bridge, form, "r2", "Readback title", false)
  assert_eq(
    issue_status(bridge, form).get("has_conflict"),
    Some(Json::boolean(false)),
  )
  assert_eq(fake.started().length(), 2)
  assert_eq(bridge.driver.in_flight(), [])
}

///|
test "lost and outcome-unknown replies replay identical bytes and clear transient buffers after one receipt" {
  let failures : Array[(@transport.FakeReply, @headless.ReconcileReason)] = [
    (@transport.FakeReply::timeout(), ResponseLost),
    (
      @transport.FakeReply::outcome_unknown(),
      OutcomeUnknown(code="idempotency.outcome_unknown"),
    ),
  ]
  for (reply, reason) in failures {
    let bridge = issue_bridge()
    let form = open_issue(bridge)
    let fake = @transport.FakeTransport::new()
    let secret = "one-shot-bridge-audit"
    assert_eq(bridge.apply_write_only_edit(form, "/audit_note", secret), 0)
    let buffer = bridge.forms[form].secrets["/audit_note"]
    assert_eq(buffer, secret.to_array())
    assert_eq(bridge.submit_form(form, 0UL), 0)
    let intent = bridge.forms[form].active.unwrap().id
    fake.otherwise(reply)
    bridge.pump(fake, 0UL)
    let original = latest_issue_request(fake)
    let key = original.header("Idempotency-Key").unwrap()
    let session = bridge.driver.session()
    assert_eq(
      session.intents.get(intent).unwrap().status,
      PendingReconcile(reason~),
    )
    assert_eq(session.keys_issued_count(), 1)
    assert_eq(session.receipts.records_for(session.identity).length(), 0)
    assert_true(original.body_text().contains(secret))
    assert_secret_hidden(bridge, form, secret)
    let status = issue_status(bridge, form)
    assert_eq(status.get("has_frozen"), Some(Json::boolean(true)))
    let encoded_handle = status.get("frozen_intent_h").unwrap()
    guard encoded_handle is Number(handle, ..) else {
      fail("expected frozen handle")
    }
    let frozen = handle.to_int()
    assert_true(frozen > 0)
    assert_eq(status.get("frozen_key_masked"), Some(Json::string("****ey-1")))
    assert_false(bridge.form_status_json(form).contains(key))

    assert_eq(bridge.apply_text_edit(form, "/title", "Edited while frozen"), 0)
    assert_eq(bridge.submit_form(form, 1UL), -2)
    assert_eq(bridge.resolve_frozen(frozen, 1, 2UL), 0)
    fake.otherwise(issue_reply("Original", revision="r2"))
    bridge.pump(fake, 2UL)
    let replay = latest_issue_request(fake)
    assert_eq(replay.verb, original.verb)
    assert_eq(replay.path, original.path)
    assert_eq(
      @utf8.encode(replay.body_text()),
      @utf8.encode(original.body_text()),
    )
    assert_eq(replay.header("Idempotency-Key"), Some(key))
    assert_eq(bridge.resolve_frozen(frozen, 1, 3UL), -1)
    bridge.pump(fake, 3UL)
    assert_eq(fake.started().length(), 2)
    let settled = bridge.driver.session()
    assert_eq(settled.keys_issued_count(), 1)
    assert_eq(settled.receipts.records_for(settled.identity).length(), 1)
    assert_true(
      settled.receipts.for_intent(intent, scope=settled.identity) is Some(_),
    )
    let committed = settled.intents.get(intent).unwrap()
    assert_eq(committed.status, Succeeded)
    assert_eq(committed.canonical_json(), Json::null())
    assert_eq(bridge.driver.in_flight(), [])
    assert_true(bridge.forms[form].secrets.is_empty())
    assert_true(buffer.iter().all(ch => ch == '\u0000'))
    assert_true(bridge.forms[form].active is None)
    assert_eq(
      issue_status(bridge, form).get("has_frozen"),
      Some(Json::boolean(false)),
    )
    assert_eq(
      issue_status(bridge, form).get("secret_has_value"),
      Some(Json::boolean(false)),
    )
    assert_secret_hidden(bridge, form, secret)
    assert_eq(
      bridge.draft_at(form).unwrap().field("/title").bind(value => value.text()),
      Some("Edited while frozen"),
    )
  }
}

///|
test "closed form and frozen intent handles stay stale after a new form opens" {
  let bridge = issue_bridge()
  let form = open_issue(bridge)
  let fake = @transport.FakeTransport::new()
  assert_eq(
    bridge.apply_write_only_edit(form, "/audit_note", "close-clears-secret"),
    0,
  )
  assert_eq(bridge.submit_form(form, 0UL), 0)
  let closed = bridge.forms[form]
  let buffer = closed.secrets["/audit_note"]
  assert_eq(buffer, "close-clears-secret".to_array())
  let active = closed.active.unwrap()
  fake.otherwise(@transport.FakeReply::timeout())
  bridge.pump(fake, 0UL)
  assert_eq(
    issue_status(bridge, form).get("frozen_intent_h"),
    Some(Json::number(active.handle.to_double())),
  )
  assert_eq(bridge.close_form(form), 0)
  let replacement = open_issue(bridge)
  assert_true(replacement != form && replacement != active.handle)
  assert_eq(bridge.form_status_json(form), "-1")
  assert_eq(bridge.persistable_snapshot(form), None)
  assert_eq(bridge.close_form(form), -1)
  assert_eq(bridge.submit_form(form, 1UL), -1)
  assert_eq(bridge.apply_text_edit(form, "/title", "stale edit"), -1)
  assert_eq(bridge.resolve_conflict(form, 1, 1UL), -1)
  assert_eq(bridge.resolve_frozen(active.handle, 1, 1UL), -1)
  assert_true(closed.secrets.is_empty())
  assert_true(buffer.iter().all(ch => ch == '\u0000'))
  assert_true(closed.active is None)
  assert_eq(
    bridge.driver.session().intents.get(active.id).unwrap().canonical_json(),
    Json::null(),
  )
  bridge.pump(fake, 1UL)
  assert_eq(fake.started().length(), 1)
  assert_issue_draft(bridge, replacement, "r1", "Original", false)
}

///|
test "409 Keep preserves the isolated secret and sends it against the read-back revision" {
  let bridge = issue_bridge()
  let form = open_issue(bridge)
  let fake = @transport.FakeTransport::new()
  let secret = "audit retained across conflict"
  assert_eq(bridge.apply_write_only_edit(form, "/audit_note", secret), 0)
  let buffer = bridge.forms[form].secrets["/audit_note"]
  assert_eq(bridge.submit_form(form, 0UL), 0)
  fake.otherwise(@transport.FakeReply::revision_conflict(revision="r2"))
  bridge.pump(fake, 0UL)
  assert_eq(
    issue_status(bridge, form).get("secret_has_value"),
    Some(Json::boolean(true)),
  )
  assert_eq(bridge.resolve_conflict(form, 2, 1UL), 0)
  assert_eq(
    issue_status(bridge, form).get("in_flight"),
    Some(Json::boolean(true)),
  )
  fake.otherwise(issue_reply("Server title", revision="r2"))
  bridge.pump(fake, 1UL)
  assert_issue_draft(bridge, form, "r2", "Original", true)
  assert_eq(buffer, secret.to_array())
  assert_secret_hidden(bridge, form, secret)
  assert_eq(bridge.submit_form(form, 2UL), 0)
  fake.otherwise(issue_reply("Original", revision="r3"))
  bridge.pump(fake, 2UL)
  assert_true(
    latest_issue_request(fake).body is Some(Object(fields)) &&
    fields.get("audit_note") == Some(Json::string(secret)) &&
    fields.get("expected_revision") == Some(Json::string("r2")),
  )
  assert_true(buffer.iter().all(ch => ch == '\u0000'))
}

///|
test "frozen readback becomes busy and Mark adopts its revision only for an unchanged submit" {
  for edited in [false, true] {
    let bridge = issue_bridge()
    let form = open_issue(bridge)
    let fake = @transport.FakeTransport::new()
    assert_eq(bridge.apply_text_edit(form, "/title", "Submitted"), 0)
    assert_eq(bridge.submit_form(form, 0UL), 0)
    let frozen = bridge.forms[form].active.unwrap().handle
    fake.otherwise(@transport.FakeReply::timeout())
    bridge.pump(fake, 0UL)
    assert_eq(bridge.resolve_frozen(frozen, 2, 1UL), 0)
    assert_true(bridge.form_status(form).unwrap().in_flight)
    assert_eq(
      issue_status(bridge, form).get("in_flight"),
      Some(Json::boolean(true)),
    )
    fake.otherwise(issue_reply("Server title", revision="r2"))
    fake.hold(true)
    bridge.pump(fake, 1UL)
    assert_issue_read(fake)
    assert_eq(bridge.resolve_frozen(frozen, 3, 1UL), -2)
    if edited {
      assert_eq(bridge.apply_text_edit(form, "/title", "New local text"), 0)
    }
    fake.release(fake.started().last().unwrap())
    bridge.pump(fake, 2UL)
    let status = issue_status(bridge, form)
    assert_eq(status.get("in_flight"), Some(Json::boolean(false)))
    assert_eq(status.get("reconcile_revision"), Some(Json::string("r2")))
    assert_eq(bridge.resolve_frozen(frozen, 3, 2UL), 0)
    assert_eq(bridge.resolve_frozen(frozen, 3, 2UL), -1)
    assert_eq(fake.started().length(), 2)
    if edited {
      assert_issue_draft(bridge, form, "r1", "New local text", true)
    } else {
      assert_issue_draft(bridge, form, "r2", "Server title", false)
    }
  }
}

///|
test "failed frozen reads report safe codes and retry before Mark can settle" {
  let bridge = issue_bridge(key_prefix="a")
  let form = open_issue(bridge)
  let fake = @transport.FakeTransport::new()
  assert_eq(
    bridge.apply_write_only_edit(form, "/audit_note", "captured audit"),
    0,
  )
  let buffer = bridge.forms[form].secrets["/audit_note"]
  assert_eq(bridge.submit_form(form, 0UL), 0)
  let frozen = bridge.forms[form].active.unwrap().handle
  fake.otherwise(@transport.FakeReply::timeout())
  bridge.pump(fake, 0UL)
  assert_eq(bridge.form_status(form).unwrap().frozen_key_masked, "****")
  let failures = [
    (@transport.FakeReply::Dropped(reason="captured audit"), "read_failed"),
    (issue_reply("Missing revision"), "revision_missing"),
  ]
  for (reply, code) in failures {
    assert_eq(bridge.resolve_frozen(frozen, 2, 1UL), 0)
    fake.otherwise(reply)
    bridge.pump(fake, 1UL)
    let status = bridge.form_status(form).unwrap()
    assert_false(status.in_flight)
    assert_eq(status.reconcile_revision, None)
    assert_eq(status.reconcile_error, Some(code))
    assert_secret_hidden(bridge, form, "captured audit")
    assert_eq(bridge.resolve_frozen(frozen, 3, 1UL), -2)
  }
  assert_eq(bridge.resolve_frozen(frozen, 2, 2UL), 0)
  fake.otherwise(issue_reply("Reconciled", revision="r2"))
  bridge.pump(fake, 2UL)
  let status = bridge.form_status(form).unwrap()
  assert_eq(status.reconcile_revision, Some("r2"))
  assert_eq(status.reconcile_error, None)
  assert_eq(bridge.resolve_frozen(frozen, 3, 2UL), 0)
  assert_issue_draft(bridge, form, "r2", "Reconciled", false)
  assert_true(buffer.iter().all(ch => ch == '\u0000'))
}

///|
test "409 Reload clears the user's write-only input and unlocks the rebased draft" {
  let bridge = issue_bridge()
  let form = open_issue(bridge)
  let fake = @transport.FakeTransport::new()
  assert_eq(
    bridge.apply_write_only_edit(form, "/audit_note", "discard after reload"),
    0,
  )
  let buffer = bridge.forms[form].secrets["/audit_note"]
  assert_eq(bridge.submit_form(form, 0UL), 0)
  fake.otherwise(@transport.FakeReply::revision_conflict(revision="r2"))
  bridge.pump(fake, 0UL)
  assert_true(bridge.form_status(form).unwrap().secret_has_value)
  assert_eq(bridge.resolve_conflict(form, 1, 1UL), 0)
  fake.otherwise(issue_reply("Reloaded", revision="r2"))
  bridge.pump(fake, 1UL)
  assert_issue_draft(bridge, form, "r2", "Reloaded", false)
  assert_false(bridge.form_status(form).unwrap().secret_has_value)
  assert_true(buffer.iter().all(ch => ch == '\u0000'))
}

///|
test "confirmed reconciliation of an unversioned operation can clear its draft" {
  let bridge = issue_bridge(revision_pointer=None)
  let seed =
    #|{"id":"ISS-41","title":"Original","state":"open","priority":7,"needs_review":false,"expected_revision":"r1"}
  let form = bridge.open_form("issue_edit", "", seed)
  let fake = @transport.FakeTransport::new()
  assert_eq(bridge.apply_text_edit(form, "/title", "Submitted"), 0)
  assert_eq(bridge.submit_form(form, 0UL), 0)
  let frozen = bridge.forms[form].active.unwrap().handle
  fake.otherwise(@transport.FakeReply::timeout())
  bridge.pump(fake, 0UL)
  assert_eq(bridge.resolve_frozen(frozen, 2, 1UL), 0)
  fake.otherwise(issue_reply("Observed without revision"))
  bridge.pump(fake, 1UL)
  assert_eq(bridge.form_status(form).unwrap().reconcile_error, None)
  assert_eq(bridge.resolve_frozen(frozen, 3, 1UL), 0)
  let draft = bridge.draft_at(form).unwrap()
  assert_false(draft.dirty)
  assert_eq(draft.base_revision, None)
  assert_eq(
    bridge.read_field(form, "/title"),
    Some("Observed without revision"),
  )
}

///|
test "conflict refresh records failures and fetches a snapshot without choosing an action" {
  for action in [1, 2, 3] {
    let bridge = issue_bridge(conflict_projection=true)
    let fake = @transport.FakeTransport::new()
    let form = open_conflicting_issue(bridge, fake)
    assert_false(bridge.draft_metadata(form).unwrap().conflict_ready)
    assert_true(bridge.conflict_snapshot_pointers(form) is None)
    assert_true(bridge.conflict_snapshot_pointers(-1) is None)
    assert_eq(bridge.refresh_conflict(form, 2UL), 0)
    fake.otherwise(@transport.FakeReply::timeout())
    bridge.pump(fake, 2UL)
    assert_true(bridge.draft_metadata(form).unwrap().conflict_read_failed)
    assert_eq(bridge.refresh_conflict(form, 3UL), 0)
    fake.otherwise(issue_reply("Server title", revision="r2"))
    bridge.pump(fake, 3UL)
    assert_issue_read(fake)
    let metadata = bridge.draft_metadata(form).unwrap()
    assert_true(metadata.conflict_ready)
    let before = issue_status(bridge, form)
    assert_eq(bridge.conflict_snapshot_pointers(form), Some(["/id", "/title"]))
    assert_eq(issue_status(bridge, form), before)
    assert_false(metadata.conflict_read_failed)
    assert_issue_draft(bridge, form, "r1", "Local edit", true)
    assert_eq(bridge.resolve_conflict(form, action, 4UL), 0)
    assert_false(bridge.form_status(form).unwrap().has_conflict)
    assert_issue_draft(
      bridge,
      form,
      if action == 3 {
        "r1"
      } else {
        "r2"
      },
      if action == 1 {
        "Server title"
      } else {
        "Local edit"
      },
      action != 1,
    )
    assert_eq(fake.started().length(), 3)
  }
}

///|
test "draft metadata uses the real generation and distinguishes frozen intents" {
  for collision in [false, true] {
    let secret = "test-only-metadata-secret"
    let bridge = issue_bridge(subject=secret)
    let form = open_issue(bridge)
    let gen = bridge.draft_metadata(form).unwrap().edit_gen
    assert_eq(bridge.apply_text_edit(form, "/title", "Draft title"), 0)
    assert_eq(bridge.apply_write_only_edit(form, "/audit_note", secret), 0)
    let wire = @transport.FakeTransport::new()
    assert_eq(bridge.submit_form(form, 0UL), 0)
    wire.otherwise(
      if collision {
        @transport.FakeReply::digest_mismatch()
      } else {
        @transport.FakeReply::timeout()
      },
    )
    bridge.pump(wire, 0UL)
    let metadata = bridge.draft_metadata(form).unwrap()
    assert_true(metadata.edit_gen > gen)
    assert_eq(metadata.edit_gen, bridge.draft_at(form).unwrap().edit_gen)
    assert_eq(
      metadata.frozen_kind,
      Some(if collision { KeyCollision } else { OutcomeUnknown }),
    )
    assert_eq(metadata.base_revision, Some("r1"))
  }
}

///|
test "conflict pointer projection excludes input and output write-only names" {
  let bridge = issue_bridge(conflict_projection=true, snapshot_of=_ => {
    Some(
      @headless.ServerSnapshot::new(revision="r2", values={
        "/id": RawText("ISS-41"),
        "/title": RawText("PRIVATE OUTPUT"),
        "/audit_note": RawText("PRIVATE INPUT"),
        "/DYNAMIC-SECRET-NAME": RawText("PRIVATE NAME"),
      }),
    )
  })
  let output : @schema.Schema[(String, String)] = @schema.object(b => {
    let id = b.req("id", @schema.string(), pair => pair.0)
    let title = b.req("title", @schema.string().secret(), pair => pair.1)
    r => (r.get(id), r.get(title))
  })
  bridge.contracts["issue_edit"] = @headless.OpContract::of_spec_with_conflict_snapshot(
    receipt_fixture_spec(output),
    contract_rev="v1",
    revision_pointer="/expected_revision",
  )
  let form = open_conflicting_issue(bridge, @transport.FakeTransport::new())
  let before = issue_status(bridge, form)
  assert_eq(bridge.conflict_snapshot_pointers(form), Some(["/id"]))
  assert_eq(issue_status(bridge, form), before)
}

///|
fn assert_private_read_title(
  input_private : Bool,
  output_private : Bool,
) -> Unit raise {
  let bridge = issue_bridge(conflict_projection=true)
  let input = @schema.object(b => {
    let id = b.req("id", @schema.string(), value => value)
    if input_private {
      b.opt("title", @schema.string(), _ => None, secret=true) |> ignore
    }
    r => r.get(id)
  })
  let read : @spec.OpSpec[String, IssueReply, Error] = @spec.OpSpec::new(
    name="issue_get",
    summary="Read a single issue",
    effect=ReadOnly,
    input~,
    output=issue_reply_schema(private_title=output_private),
    http=@spec.HttpBind::new(Get, "/issues/{id}"),
  )
  bridge.contracts["issue_get"] = @headless.OpContract::of_spec_with_conflict_snapshot(
    read,
    contract_rev="v1",
  )
  let wire = @transport.FakeTransport::new()
  let form = open_conflicting_issue(bridge, wire)
  assert_eq(bridge.refresh_conflict(form, 1UL), 0)
  wire.otherwise(issue_reply("Private read title", revision="r2"))
  bridge.pump(wire, 1UL)
  assert_true(bridge.draft_metadata(form).unwrap().conflict_ready)
  assert_eq(bridge.conflict_snapshot_pointers(form), Some(["/id"]))
}

///|
test "conflict projection excludes write-only fields in reconciliation inputs" {
  assert_private_read_title(true, false)
}

///|
test "conflict projection excludes write-only fields in reconciliation outputs" {
  assert_private_read_title(false, true)
}

///|
test "normal contracts do not project even a latched conflict snapshot" {
  let bridge = issue_bridge()
  let wire = @transport.FakeTransport::new()
  let form = open_conflicting_issue(bridge, wire)
  assert_eq(bridge.refresh_conflict(form, 1UL), 0)
  wire.otherwise(issue_reply("Remote", revision="r2"))
  bridge.pump(wire, 1UL)
  assert_true(bridge.draft_metadata(form).unwrap().conflict_ready)
  let before = issue_status(bridge, form)
  assert_true(bridge.conflict_snapshot_pointers(form) is None)
  assert_eq(issue_status(bridge, form), before)
  assert_eq(bridge.resolve_conflict(form, 2, 2UL), 0)
  assert_issue_draft(bridge, form, "r2", "Local edit", true)
}
