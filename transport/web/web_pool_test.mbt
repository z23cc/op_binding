///|
fn rename_spec() -> @spec.OpSpec[(String, String, String), String, Error] {
  let input : @schema.Schema[(String, String, String)] = @schema.object(b => {
    let id = b.req("id", @schema.string(), v => v.0)
    let title = b.req("title", @schema.string(min_len=1), v => v.1)
    let rev = b.req("expected_revision", @schema.string(), v => v.2)
    r => (r.get(id), r.get(title), r.get(rev))
  })
  let output : @schema.Schema[String] = @schema.object(b => {
    let rev = b.req("revision", @schema.string(), v => v)
    r => r.get(rev)
  })
  @spec.OpSpec::new(
    name="issues_rename",
    summary="Rename an issue",
    effect=Mutating,
    replay=Required,
    input~,
    output~,
    http=@spec.HttpBind::new(Patch, "/issues/{id}"),
    reconcile_ops=["issues_get"],
  )
}

///|
fn fresh_driver() -> @transport.BindingDriver {
  let session = @headless.BindingSession::new(
    identity=@headless.IntentScope::new(
      service_origin="https://issues.example",
      tenant="acme",
      subject="user-1",
    ),
    keys=@headless.KeyMint::new(@headless.SequenceKeySource::new(prefix="wk")),
  )
  let driver = @transport.BindingDriver::new(
    session~,
    credentials=@transport.Credentials::bearer("web-tok-1"),
  )
  driver.register(
    @transport.OpRoute::of_spec(rename_spec(), base_path="/api").unwrap(),
  )
  driver.register(
    @transport.OpRoute::of_bind(
      op_name="issues_get",
      effect=ReadOnly,
      bind=@spec.HttpBind::new(Get, "/issues/ISS-1"),
      base_path="/api",
    ),
  )
  driver
}

///|
test "WebPool exposes validated requests for all five HTTP verbs and guards bounds" {
  let pool = @web.WebPool::new(capacity=2, base_url="https://issues.example")
  assert_eq(pool.capacity(), 2)
  assert_false(pool.active())
  assert_eq(pool.request_count(), 0)
  assert_eq(pool.request_ticket(-1), 0)
  assert_eq(pool.request_ticket(0), 0)
  assert_eq(pool.request_method(0), "")
  assert_eq(pool.request_url(0), "")
  assert_eq(pool.request_headers(0), "")
  assert_eq(pool.request_body(0), "")

  let verbs : Array[(@spec.HttpMethod, String, @json.Json?)] = [
    (Get, "GET", None),
    (Post, "POST", Some(Json::object({ "a": Json::number(1.0) }))),
    (Put, "PUT", Some(Json::object({ "b": Json::number(2.0) }))),
    (Patch, "PATCH", Some(Json::object({ "c": Json::number(3.0) }))),
    (Delete, "DELETE", None),
  ]
  let pending : Array[(Int32, @transport.OpHttpRequest)] = []
  for i, entry in verbs {
    let req = @transport.OpHttpRequest::new(
      verb=entry.0,
      path="/items/\{i}",
      body?=entry.2,
      headers=[("X-Step", "\{i}")],
    )
    pending.push((i + 1, req))
  }
  assert_true(@transport.HttpTransport::poll(pool, pending) is None)
  // All 5 stay in the snapshot (waiting tickets beyond capacity remain visible
  // to connectHttpGroup so it can admit them as earlier slots finish).
  assert_eq(pool.request_count(), 5)
  assert_true(pool.active())
  for i, entry in verbs {
    assert_eq(pool.request_ticket(i), i + 1)
    assert_eq(pool.request_method(i), entry.1)
    assert_eq(pool.request_url(i), "https://issues.example/items/\{i}")
    assert_true(pool.request_headers(i).contains("X-Step: \{i}"))
  }
  assert_eq(pool.request_body(0), "")
  assert_eq(pool.request_body(3), "{\"c\":3}")
  assert_eq(pool.request_body(4), "")
}

///|
test "WebPool receive delivers replies, rejects duplicates, and maps status 0 to Lost" {
  let driver = fresh_driver()
  let contract = @headless.OpContract::of_spec(
    rename_spec(),
    contract_rev="1",
    revision_pointer="/expected_revision",
  )
  let form = driver.open_form(contract~, base_revision="1", values={
    "/id": RawText("ISS-1"),
    "/title": RawText("Web Rename"),
  })
  guard driver.submit(form).0 is Submitted(intent_id~) else {
    fail("submit should start")
  }
  let pool = @web.WebPool::new(capacity=4, base_url="https://issues.example")
  assert_true(driver.pump(pool).is_empty())
  assert_eq(pool.request_count(), 1)
  let ticket = pool.request_ticket(0)
  assert_eq(pool.request_method(0), "PATCH")
  assert_eq(pool.request_url(0), "https://issues.example/api/issues/ISS-1")
  assert_true(pool.request_headers(0).contains("Authorization: Bearer web-tok-1"))
  assert_true(pool.request_headers(0).contains("Idempotency-Key: wk-1"))

  // Status 0 from connectHttpGroup signals a transport failure after fetch
  // started: the write must freeze on its original key, never settle as NotSent.
  assert_true(pool.receive(ticket, 0, elapsed_ms=15000, body="Request timed out."))
  // Immediately dropped from the JS snapshot and duplicate receive is refused.
  assert_eq(pool.request_count(), 0)
  assert_false(pool.receive(ticket, 200, body="{\"revision\":\"2\"}"))
  assert_true(pool.has_completed())

  let events = driver.pump(pool)
  assert_true(
    events
    .iter()
    .any(e => {
      e is Settled(
        intent_id=id,
        decision=FrozenForReconcile(reconcile_ops=["issues_get"], ..),
        ..,
      ) &&
      id == intent_id
    }),
  )
  assert_false(pool.active())

  // Explicit replay uses the exact same key and succeeds on 200.
  ignore(driver.resolve(intent_id, ReplaySameKey))
  assert_true(driver.pump(pool).is_empty())
  assert_eq(pool.request_count(), 1)
  let replay_ticket = pool.request_ticket(0)
  assert_true(replay_ticket > ticket)
  assert_true(pool.request_headers(0).contains("Idempotency-Key: wk-1"))
  assert_true(pool.receive(replay_ticket, 200, elapsed_ms=18, body="{\"revision\":\"2\"}"))
  let settled = driver.pump(pool)
  assert_true(
    settled
    .iter()
    .any(e => e is Settled(intent_id=id, decision=Committed(_), ..) && id == intent_id),
  )
}

///|
test "WebPool cancels omitted tickets and reports unsendable requests as NotSent" {
  let pool = @web.WebPool::new(capacity=2, base_url="https://issues.example")
  let ok_req = @transport.OpHttpRequest::new(verb=Get, path="/issues/ISS-1")
  let bad_req = @transport.OpHttpRequest::new(
    verb=Head,
    path="/issues/ISS-1",
  )
  // First poll exposes ticket 1 in the snapshot and immediately returns NotSent
  // for ticket 2 (which never entered the browser snapshot).
  guard @transport.HttpTransport::poll(pool, [(1, ok_req), (2, bad_req)])
    is Some((2, Err(NotSent(_)))) else {
    fail("expected Head request to fail locally as NotSent")
  }
  assert_eq(pool.request_count(), 1)
  assert_eq(pool.request_ticket(0), 1)

  // Queue a reply for ticket 1, then omit ticket 1 before draining: the
  // cancelled ticket's queued completion must be discarded rather than delivered.
  assert_true(pool.receive(1, 200, body="{}"))
  assert_true(@transport.HttpTransport::poll(pool, []) is None)
  assert_false(pool.active())
  assert_false(pool.receive(1, 200, body="{}"))
}

///|
test "WebPool dispose clears live state and rejects subsequent receives" {
  let pool = @web.WebPool::new(capacity=2, base_url="https://issues.example")
  let req = @transport.OpHttpRequest::new(verb=Get, path="/issues/ISS-1")
  assert_true(@transport.HttpTransport::poll(pool, [(1, req)]) is None)
  assert_eq(pool.request_count(), 1)
  pool.dispose()
  assert_eq(pool.request_count(), 0)
  assert_false(pool.active())
  assert_false(pool.receive(1, 200, body="{}"))
  assert_true(@transport.HttpTransport::poll(pool, [(2, req)]) is None)
  assert_eq(pool.request_count(), 0)
}
