///|
test "client pool reports wire refusals by ticket and disposes queued failures" {
  let pool = @macos.ClientPool::new(
    capacity=2,
    base_url="https://issues.example",
  )
  let transport : &@transport.HttpTransport = pool
  assert_eq(pool.capacity(), 2)
  assert_false(pool.active())
  let unsupported = @transport.OpHttpRequest::new(verb=Head, path="/issues")
  let reserved = @transport.OpHttpRequest::new(verb=Get, path="/issues", headers=[
    ("Host", "elsewhere.example"),
  ])
  guard transport.poll([(1, unsupported), (2, reserved)])
    is Some((ticket, Err(error))) else {
    fail("an unsupported verb should be refused before a transfer starts")
  }
  assert_eq(ticket, 1)
  assert_eq(error, NotSent(reason="HEAD has no transport mapping."))
  assert_false(pool.active())
  pool.dispose()
  assert_false(pool.active())
  assert_true(transport.poll([]) is None)
}

///|
test "a wire refusal for a ticket the caller dropped is forgotten" {
  let pool = @macos.ClientPool::new(
    capacity=2,
    base_url="https://issues.example",
  )
  let transport : &@transport.HttpTransport = pool
  let unsupported = @transport.OpHttpRequest::new(verb=Head, path="/issues")
  // Two refusals queue; one is reported, because a poll answers for a single
  // ticket.
  guard transport.poll([(1, unsupported), (2, unsupported)])
    is Some((1, Err(_))) else {
    fail("the first refusal should be reported")
  }
  // The caller then drops both. Ticket 2's refusal answers a request nobody is
  // waiting on, and reporting it would settle an intent that was already
  // cancelled.
  assert_true(transport.poll([]) is None)
  assert_true(transport.poll([]) is None)
  pool.dispose()
}

///|
test "a pool admits at least one request" {
  let pool = @macos.ClientPool::new(capacity=0)
  assert_eq(pool.capacity(), 1)
  pool.dispose()
}
