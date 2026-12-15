///|
test "operation verbs keep their native mapping and body rules" {
  let cases : Array[(@spec.HttpMethod, String, Bool)] = [
    (Get, "GET", false),
    (Post, "POST", true),
    (Put, "PUT", true),
    (Patch, "PATCH", true),
    (Delete, "DELETE", false),
  ]
  let base_url = "https://issues.example"
  let body = Json::object({ "title": Json::string("updated") })
  for (verb, name, allows_body) in cases {
    let native_verb = @transport.native_method(verb).unwrap()
    assert_eq(native_verb.as_str(), name)
    assert_eq(native_verb.allows_body(), allows_body)
    let bare = @transport.OpHttpRequest::new(verb~, path="/issues/1")
    let bare_native = bare.to_native(base_url~).unwrap()
    assert_eq(bare_native.verb, native_verb)
    assert_eq(bare_native.url, base_url + "/issues/1")
    assert_eq(bare_native.body, "")
    let payload = @transport.OpHttpRequest::new(verb~, path="/issues/1", body~)
    if allows_body {
      let prepared = payload.to_native(base_url~).unwrap()
      assert_eq(prepared.verb, native_verb)
      assert_eq(prepared.body, body.stringify())
      assert_eq(prepared.headers, "Content-Type: application/json")
    } else {
      assert_eq(bare_native.headers, "")
      guard payload.to_native(base_url~) is Err(Rejected(reason~)) else {
        fail("a body for \{name} should be rejected")
      }
      assert_eq(reason, "\{name} cannot have a body.")
    }
  }
  let unsupported : Array[(@spec.HttpMethod, String)] = [
    (Head, "HEAD"),
    (Options, "OPTIONS"),
  ]
  for (verb, name) in unsupported {
    assert_eq(@transport.native_method(verb), None)
    let request = @transport.OpHttpRequest::new(verb~, path="/issues/1")
    guard request.to_native(base_url~) is Err(UnsupportedVerb(verb=refused)) else {
      fail("\{name} should be refused before reaching the transport")
    }
    assert_eq(refused, name)
  }
}

///|
test "wire headers refuse reserved names and case-insensitive duplicates" {
  let cases = [
    (
      [("hOsT", "elsewhere.example")],
      "This header is managed by the transport.",
    ),
    ([("X-Trace", "first"), ("x-TRACE", "second")], "Duplicate header name."),
  ]
  for (headers, expected) in cases {
    let request = @transport.OpHttpRequest::new(
      verb=Get,
      path="/issues",
      headers~,
    )
    guard request.to_native(base_url="https://issues.example")
      is Err(Rejected(reason~)) else {
      fail("the request should have been rejected")
    }
    assert_eq(reason, expected)
  }
}

///|
test "fake transport cancels just the missing ticket from the live snapshot" {
  let fake = @transport.FakeTransport::new()
  let transport : &@transport.HttpTransport = fake
  let read = @transport.OpHttpRequest::new(verb=Get, path="/issues")
  let write = @transport.OpHttpRequest::new(
    verb=Patch,
    path="/issues/1",
    body=Json::object({}),
  )
  fake.hold(true)
  fake.on(ticket=1, reply=@transport.FakeReply::ok(Json::array([])))
  fake.on(ticket=2, reply=Unsendable(reason="start refused"))
  assert_true(transport.poll([(1, read), (2, write)]) is None)
  assert_eq(fake.started(), [1, 2])
  assert_eq(fake.active(), 2)
  assert_true(transport.poll([(2, write)]) is None)
  assert_eq(fake.cancelled(), [1])
  assert_eq(fake.active(), 1)
  fake.release(1)
  assert_true(transport.poll([(2, write)]) is None)
  fake.release(2)
  guard transport.poll([(2, write)]) is Some((ticket, Err(error))) else {
    fail("the surviving ticket should report its own refusal")
  }
  assert_eq(ticket, 2)
  assert_eq(error, NotSent(reason="start refused"))
  assert_eq(fake.cancelled(), [1])
  assert_eq(fake.active(), 0)
  assert_true(transport.poll([]) is None)
}
