///|
test "each of the five resource key components isolates cache entries" {
  let components = [
    ("https://issues.example", "acme", "user-1", "issues_get", "ISS-1"),
    ("https://other.example", "acme", "user-1", "issues_get", "ISS-1"),
    ("https://issues.example", "other-tenant", "user-1", "issues_get", "ISS-1"),
    ("https://issues.example", "acme", "user-2", "issues_get", "ISS-1"),
    ("https://issues.example", "acme", "user-1", "issues_list", "ISS-1"),
    ("https://issues.example", "acme", "user-1", "issues_get", "ISS-2"),
  ]
  let keys = components.map(parts => {
    let (service_origin, tenant, subject, op_name, canonical_query) = parts
    @headless.ResourceKey::new(
      service_origin~,
      tenant~,
      subject~,
      op_name~,
      canonical_query~,
    )
  })
  let mut cache = @headless.ResourceCache::new()
  for index, key in keys {
    let (started, ticket) = cache.begin_query(key)
    let (next, admission) = started.admit(
      ticket,
      value=Json::number(index.to_double()),
    )
    assert_eq(admission, Accepted)
    cache = next
  }
  assert_eq(cache.length(), keys.length())
  assert_eq(cache.in_flight_count(), 0)
  for index, key in keys {
    assert_eq(cache.get(key).unwrap().value(), Json::number(index.to_double()))
  }
  let invalidated = cache.invalidate([keys[0]])
  assert_eq(invalidated.length(), keys.length() - 1)
  assert_true(invalidated.get(keys[0]) is None)
  for key in keys[1:] {
    assert_true(invalidated.get(key) is Some(_))
  }
}

///|
test "out-of-order query replies cannot replace a fresher observation" {
  let session = fresh_session()
  let (session, slow) = session.begin_query(
    op_name="issues_get",
    canonical_query="ISS-1",
  )
  let (session, fast) = session.begin_query(
    op_name="issues_get",
    canonical_query="ISS-1",
  )
  assert_true(slow.query_gen < fast.query_gen)
  assert_eq(session.resources.in_flight_count(), 2)
  let (session, admission, effects) = session.apply_query_response(
    fast,
    value=Json::number(2.0),
    revision="2",
  )
  assert_eq(admission, Accepted)
  assert_eq(effects, [])
  assert_eq(session.resources.in_flight_count(), 1)
  let (session, admission, effects) = session.apply_query_response(
    slow,
    value=Json::number(1.0),
    revision="1",
  )
  assert_eq(admission, DiscardedLate)
  assert_eq(effects, [Notice(StaleResponseDiscarded(op_name="issues_get"))])
  assert_eq(session.resources.in_flight_count(), 0)
  let observed = session.resources.get(fast.key).unwrap()
  assert_eq(observed.query_gen, fast.query_gen)
  assert_eq(observed.value(), Json::number(2.0))
  assert_eq(observed.revision, Some("2"))
}

///|
fn assert_resources_cleared(
  before : @headless.BindingSession,
  after : @headless.BindingSession,
  form : UInt64,
  pre_clear : @headless.QueryTicket,
  effects : Array[@headless.Effect],
) -> Unit raise {
  assert_eq(effects, [CancelInFlight, ClearResources, Notice(AccessRevoked)])
  assert_eq(before.resources.length(), 1)
  assert_eq(before.resources.in_flight_count(), 1)
  assert_eq(after.resources.length(), 0)
  assert_eq(after.resources.in_flight_count(), 0)
  assert_eq(after.resources.next_query_gen, before.resources.next_query_gen)
  assert_true(after.resources.epoch > before.resources.epoch)
  assert_eq(after.open_form_ids(), [form])
  let draft = after.draft(form).unwrap()
  assert_eq(
    draft.persistable_snapshot(),
    before.draft(form).unwrap().persistable_snapshot(),
  )
  assert_eq(draft.field("/title").unwrap().text(), Some("keep typing"))
  assert_eq(draft.base_revision, Some("1"))
  assert_true(draft.dirty)
  let (after, fresh) = after.begin_query(
    op_name=pre_clear.key.op_name,
    canonical_query=pre_clear.key.canonical_query,
  )
  assert_true(fresh.query_gen > pre_clear.query_gen)
  assert_eq(fresh.epoch, after.resources.epoch)
  let (after, admission, effects) = after.apply_query_response(
    pre_clear,
    value=Json::string("stale"),
  )
  assert_eq(admission, DiscardedStaleEpoch)
  assert_eq(effects, [
    Notice(StaleResponseDiscarded(op_name=pre_clear.key.op_name)),
  ])
  assert_eq(after.resources.in_flight_count(), 1)
  assert_eq(after.resources.length(), 0)
  let (after, admission, _) = after.apply_query_response(
    fresh,
    value=Json::string("fresh"),
  )
  assert_eq(admission, Accepted)
  assert_eq(
    after.resources.get(fresh.key).unwrap().value(),
    Json::string("fresh"),
  )
}

///|
test "identity switch and 401 or 403 clear resources and cancel queries while preserving drafts" {
  let (session, form) = open_rename(fresh_session())
  let (session, _) = session.edit(
    form,
    EditField(pointer="/title", value=RawText("keep typing")),
  )
  let (session, original) = submit_intent(session, form)
  let (session, cached) = session.begin_query(
    op_name="issues_get",
    canonical_query="ISS-1",
  )
  let (session, admission, _) = session.apply_query_response(
    cached,
    value=Json::string("old"),
  )
  assert_eq(admission, Accepted)
  let (session, pre_clear) = session.begin_query(
    op_name="issues_get",
    canonical_query="ISS-1",
  )
  let (switched, effects) = session.switch_identity(other_identity())
  assert_eq(switched.identity, other_identity())
  assert_resources_cleared(session, switched, form, pre_clear, effects)
  for
    fault in [
      @spec.Fault::unauthorized("sign in"),
      @spec.Fault::forbidden("access revoked"),
    ] {
    let (revoked, decision, effects) = session.settle(
      original.intent_id,
      Faulted(fault~, server_snapshot=None),
    )
    assert_eq(decision, AccessRevoked)
    assert_eq(revoked.identity, session.identity)
    assert_resources_cleared(session, revoked, form, pre_clear, effects)
  }
}
