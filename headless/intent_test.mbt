///|
fn open_rename(
  session : @headless.BindingSession,
) -> (@headless.BindingSession, UInt64) {
  session.open_form(
    contract=rename_contract(),
    base_revision="1",
    values=draft_values(),
  )
}

///|
fn submit_intent(
  session : @headless.BindingSession,
  form : UInt64,
) -> (@headless.BindingSession, @headless.FrozenIntent) raise {
  let (next, outcome, effects) = session.submit(form)
  guard outcome is Submitted(intent_id~) else {
    fail("submit unexpectedly blocked")
  }
  assert_eq(effects, [SendIntent(intent_id~)])
  (next, next.intents.get(intent_id).unwrap())
}

///|
fn assert_blocked(
  session : @headless.BindingSession,
  form : UInt64,
  reason : @headless.BlockReason,
) -> @headless.BindingSession raise {
  let (next, outcome, effects) = session.submit(form)
  guard outcome is Blocked(actual) else {
    fail("expected submit to be blocked")
  }
  assert_eq(actual, reason)
  assert_eq(effects, [Notice(SubmitBlocked(reason))])
  assert_eq(next.keys_issued_count(), session.keys_issued_count())
  assert_eq(next.intents.next_intent_id, session.intents.next_intent_id)
  assert_eq(next.intents.next_request_seq, session.intents.next_request_seq)
  next
}

///|
fn other_identity() -> @headless.IntentScope {
  @headless.IntentScope::new(
    service_origin="https://issues.example",
    tenant="acme",
    subject="user-2",
  )
}

///|
struct FixedKeySource(String)

///|
impl @headless.ReplayKeySource for FixedKeySource with fn next_key(self) {
  self.0
}

///|
fn assert_mint_failed(
  mint : @headless.KeyMint,
  expected : @headless.KeyFault,
) -> Unit raise {
  guard mint.mint() is Err(actual) else {
    fail("mint unexpectedly issued a key")
  }
  assert_eq(actual, expected)
}

///|
test "key mint fails closed on empty, unsafe and duplicate entropy" {
  for
    (candidate, reason) in [
      ("", @headless.KeyFault::EmptyKey),
      ("   ", EmptyKey),
      ("  padded  ", UnsafeKeyChars),
      ("two words", UnsafeKeyChars),
      ("a\nb", UnsafeKeyChars),
    ] {
    let mint = @headless.KeyMint::new(FixedKeySource(candidate))
    assert_mint_failed(mint, reason)
    assert_eq(mint.issued_count(), 0)
  }
  let initial = @headless.KeyMint::new(FixedKeySource("same-key"))
  guard initial.mint() is Ok((mint, key)) else {
    fail("first key should be issued")
  }
  assert_eq(key.as_str(), "same-key")
  assert_true(mint.has_issued("same-key"))
  assert_eq(initial.issued_count(), 0)
  assert_mint_failed(mint, DuplicateKey)
  assert_eq(mint.issued_count(), 1)
}

///|
test "two edits of the same item at the same revision freeze distinct keys" {
  let (session, form) = open_rename(fresh_session())
  let (session, _) = session.edit(
    form,
    EditField(pointer="/title", value=RawText("first edit")),
  )
  let (session, first) = submit_intent(session, form)
  let (session, form) = open_rename(session)
  let (session, _) = session.edit(
    form,
    EditField(pointer="/title", value=RawText("second edit")),
  )
  let (session, second) = submit_intent(session, form)
  assert_eq(first.base_revision, Some("1"))
  assert_eq(second.base_revision, first.base_revision)
  guard first.canonical_json() is Object(first_input) &&
    second.canonical_json() is Object(second_input) else {
    fail("expected object inputs")
  }
  assert_eq(first_input.get("id"), Some(Json::string("ISS-1")))
  assert_eq(second_input.get("id"), first_input.get("id"))
  assert_eq(first_input.get("expected_revision"), Some(Json::string("1")))
  assert_eq(
    second_input.get("expected_revision"),
    first_input.get("expected_revision"),
  )
  assert_eq(first_input.get("title"), Some(Json::string("first edit")))
  assert_eq(second_input.get("title"), Some(Json::string("second edit")))
  assert_eq(first.replay_key().unwrap().as_str(), "k-1")
  assert_eq(second.replay_key().unwrap().as_str(), "k-2")
  assert_eq(session.keys_issued_count(), 2)
}

///|
fn read_contract() -> @headless.OpContract {
  let spec : @spec.OpSpec[Unit, Unit, Error] = @spec.OpSpec::new(
    name="issues_get",
    summary="Read issue",
    effect=ReadOnly,
    input=@schema.empty_object(),
    output=@schema.empty_object(),
  )
  @headless.OpContract::of_spec(spec, contract_rev="1")
}

///|
test "read-only submits carry no replay key and consume no entropy" {
  let session = @headless.BindingSession::new(
    identity=other_identity(),
    keys=@headless.KeyMint::new(FixedKeySource("")),
  )
  let (session, form) = session.open_form(contract=read_contract())
  let (session, intent) = submit_intent(session, form)
  assert_true(intent.is_read())
  assert_true(intent.replay_key() is None)
  assert_eq(session.keys_issued_count(), 0)
}

///|
test "missing revision and other required fields block before a key is minted" {
  let session = @headless.BindingSession::new(
    identity=other_identity(),
    keys=@headless.KeyMint::new(FixedKeySource("")),
  )
  let (session, no_baseline) = session.open_form(
    contract=rename_contract(),
    values=draft_values(),
  )
  let session = assert_blocked(
    session,
    no_baseline,
    RevisionBaselineMissing(pointer="/expected_revision"),
  )
  let (session, no_title) = open_rename(session)
  let (session, _) = session.edit(
    no_title,
    EditField(pointer="/title", value=Absent),
  )
  let session = assert_blocked(
    session,
    no_title,
    MissingRequiredField(pointer="/title"),
  )
  let (session, complete) = open_rename(session)
  ignore(assert_blocked(session, complete, KeyMintFailed(EmptyKey)))
}

///|
test "intent IDs and request sequences increase across identity switches" {
  let (session, form) = open_rename(fresh_session())
  let (session, first) = submit_intent(session, form)
  let (session, second_form) = open_rename(session)
  let (session, second) = submit_intent(session, second_form)
  let (session, _) = session.switch_identity(other_identity())
  let (session, third_form) = open_rename(session)
  let (session, third) = submit_intent(session, third_form)
  assert_true(
    first.intent_id < second.intent_id && second.intent_id < third.intent_id,
  )
  assert_true(
    first.request_seq < second.request_seq &&
    second.request_seq < third.request_seq,
  )
  assert_eq(session.intents.next_intent_id, third.intent_id + 1UL)
  assert_eq(session.intents.next_request_seq, third.request_seq + 1UL)
  assert_eq(third.scope, other_identity())
}

///|
test "submit decodes and runs Schema::refine exactly once while redacting secrets" {
  let refine_calls = Ref(0)
  let input : @schema.Schema[(String, String)] = @schema.object(b => {
    let title = b.req(
      "title",
      @schema.string().refine(code="title.check", message="non-empty", s => {
        refine_calls.val += 1
        s != ""
      }),
      pair => pair.0,
    )
    let token = b.req("token", @schema.string(), pair => pair.1, secret=true)
    r => (r.get(title), r.get(token))
  })
  let spec : @spec.OpSpec[(String, String), Unit, Error] = @spec.OpSpec::new(
    name="secret_write",
    summary="Write with secret and refine",
    effect=Mutating,
    replay=Required,
    input~,
    output=@schema.empty_object(),
  )
  let contract = @headless.OpContract::of_spec(spec, contract_rev="1")
  let (session, form) = fresh_session().open_form(contract~, values={
    "/title": RawText("hello"),
    "/token": RawText("top-secret"),
  })
  let (_, intent) = submit_intent(session, form)
  assert_eq(refine_calls.val, 1)
  assert_eq(
    intent.canonical_json(),
    Json::object({
      "title": Json::string("hello"),
      "token": Json::string("top-secret"),
    }),
  )
  guard intent.diagnostic() is Object(diag) else {
    fail("expected object diagnostic")
  }
  assert_eq(
    diag.get("input"),
    Some(
      Json::object({
        "title": Json::string("hello"),
        "token": Json::string("[REDACTED]"),
      }),
    ),
  )
}
