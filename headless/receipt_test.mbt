///|
test "historical receipt 3 and current resource 2 coexist, and commit only invalidates declared keys" {
  let (session, form) = open_rename(fresh_session())
  let (session, retained) = session.begin_query(
    op_name="issues_get",
    canonical_query="ISS-1",
  )
  let (session, discarded) = session.begin_query(
    op_name="issues_list",
    canonical_query="all",
  )
  let (session, admission, _) = session.apply_query_response(
    retained,
    value=Json::number(2.0),
    revision="2",
  )
  assert_eq(admission, Accepted)
  let (session, admission, _) = session.apply_query_response(
    discarded,
    value=Json::array([]),
  )
  assert_eq(admission, Accepted)
  let (session, intent) = submit_intent(session, form)
  let (session, frozen, _) = session.settle(intent.intent_id, ResponseLost)
  assert_eq(
    frozen,
    FrozenForReconcile(intent_id=intent.intent_id, reconcile_ops=["issues_get"]),
  )
  let (session, effects) = session.resolve(intent.intent_id, ReplaySameKey)
  assert_eq(effects, [ReplayIntent(intent_id=intent.intent_id, after_ms=None)])
  let (next, decision, effects) = session.settle(
    intent.intent_id,
    Succeeded(output=Json::number(3.0), revision=Some("3"), invalidates=[
      discarded.key,
    ]),
  )
  let receipt = next.receipts
    .for_intent(intent.intent_id, scope=next.identity)
    .unwrap()
  assert_eq(decision, Committed(received_at_seq=receipt.received_at_seq))
  assert_eq(receipt.received_at_seq, 1UL)
  assert_eq(receipt.contract_rev, intent.contract_rev)
  assert_eq(receipt.op_name, intent.op_name)
  assert_eq(receipt.decoded_output(), Json::number(3.0))
  assert_eq(next.intents.get(intent.intent_id).unwrap().status, Succeeded)
  assert_eq(effects, [RefetchResources([discarded.key])])
  assert_eq(next.resources.length(), 1)
  assert_true(next.resources.get(discarded.key) is None)
  let resource = next.resources.get(retained.key).unwrap()
  assert_eq(resource.value(), Json::number(2.0))
  assert_eq(resource.revision, Some("2"))
  assert_eq(resource.query_gen, retained.query_gen)
  assert_eq(session.resources.length(), 2)
  assert_true(
    session.receipts.for_intent(intent.intent_id, scope=session.identity)
    is None,
  )
}

///|
test "historical receipt decode failure latches the first payload and halts submits" {
  let (session, form) = open_rename(fresh_session())
  let (session, first) = submit_intent(session, form)
  let (session, second_form) = open_rename(session)
  let (session, second) = submit_intent(session, second_form)
  let raw_payload = Json::object({ "old_revision": Json::number(3.0) })
  let errors : Array[@schema.FieldError] = [
    { pointer: "/revision", code: "required", message: "missing revision", },
  ]
  assert_false(session.receipts.is_halted_for(session.identity))
  let (session, effects) = session.halt_on_receipt_decode_failure(
    intent_id=first.intent_id,
    raw_payload~,
    errors~,
  )
  assert_eq(effects, [Notice(ReceiptDecodeHalted(intent_id=first.intent_id))])
  assert_true(session.receipts.is_halted_for(session.identity))
  let (session, _) = session.halt_on_receipt_decode_failure(
    intent_id=second.intent_id,
    raw_payload=Json::string("replacement"),
    errors=[],
  )
  assert_true(session.receipts.is_halted_for(session.identity))
  let halted = session.receipts.halted_for(session.identity).unwrap()
  assert_eq(halted.intent_id, first.intent_id)
  assert_eq(halted.op_name, first.op_name)
  assert_eq(halted.errors(), errors)
  assert_eq(halted.raw_payload(), raw_payload)
  let (session, form) = open_rename(session)
  ignore(
    assert_blocked(
      session,
      form,
      ReceiptLedgerHalted(intent_id=first.intent_id),
    ),
  )
}

///|
struct Credentials {
  token : String
  nonce : String
}

///|
struct CredentialInput {
  label : String
  credentials : Credentials
}

///|
test "children of a writeOnly object appear only in transport input" {
  let credentials : @schema.Schema[Credentials] = @schema.object(b => {
    let token = b.req("token", @schema.string(), v => v.token)
    let nonce = b.req("nonce", @schema.string(), v => v.nonce)
    r => { token: r.get(token), nonce: r.get(nonce), }
  })
  let input : @schema.Schema[CredentialInput] = @schema.object(b => {
    let label = b.req("label", @schema.string(), v => v.label)
    let secret = b.req(
      "credentials",
      credentials,
      v => v.credentials,
      secret=true,
    )
    r => { label: r.get(label), credentials: r.get(secret), }
  })
  let spec : @spec.OpSpec[CredentialInput, Unit, Error] = @spec.OpSpec::new(
    name="credentials_set",
    summary="Set credentials",
    effect=Mutating,
    replay=Required,
    input~,
    output=@schema.empty_object(),
  )
  let contract = @headless.OpContract::of_spec(spec, contract_rev="1")
  assert_true(contract.is_write_only("/credentials/token"))
  assert_true(contract.is_write_only("/credentials/nonce"))
  assert_false(contract.is_write_only("/label"))
  let (session, form) = fresh_session().open_form(contract~, values={
    "/label": RawText("public-label"),
    "/credentials/token": RawText("sensitive-token"),
    "/credentials/nonce": RawText("sensitive-nonce"),
  })
  let draft = session.draft(form).unwrap()
  let snapshot = draft.persistable_snapshot().stringify()
  assert_true(snapshot.contains("public-label"))
  assert_false(snapshot.contains("/credentials"))
  let (_, intent) = submit_intent(session, form)
  let transport = intent.canonical_json()
  assert_eq(
    transport,
    Json::object({
      "label": Json::string("public-label"),
      "credentials": Json::object({
        "token": Json::string("sensitive-token"),
        "nonce": Json::string("sensitive-nonce"),
      }),
    }),
  )
  for secret in ["sensitive-token", "sensitive-nonce"] {
    assert_false(snapshot.contains(secret))
    assert_false(draft.diagnostic().stringify().contains(secret))
    assert_false(intent.diagnostic().stringify().contains(secret))
  }
  assert_true(intent.diagnostic().stringify().contains("public-label"))
}
