///|
/// A hand-written schema may name a required field it never declares. The
/// contract still reports the pointer as required, and `schema_at` has nothing
/// to answer with -- the pair a form cannot render. What the view does with it
/// is proven at the root, over a contract a typed builder can actually produce.
test "a required name with no declared property yields a pointer with no schema" {
  let spec : @spec.OpSpec[Unit, Unit, Error] = @spec.OpSpec::new(
    name="invalid_catalog_entry",
    summary="Catalog fixture",
    effect=Mutating,
    replay=Required,
    input=@schema.empty_object(),
    output=@schema.empty_object(),
  )
  let contract = OpContract::of_spec(spec, contract_rev="1")
  let input_schema : Json = {
    "type": "object",
    "properties": {},
    "required": ["unbound"],
  }
  let required_pointers : Set[String] = Set([])
  collect_required_pointers(input_schema, "", required_pointers)
  let contract = { ..contract, input_schema, required_pointers, }
  assert_eq(contract.required_pointers(), ["/unbound"])
  assert_true(contract.is_required("/unbound"))
  assert_true(contract.schema_at("/unbound") is None)
  assert_false(contract.is_write_only("/unbound"))
}

///|
test "required pointers include fields inside nested nullable wrappers" {
  let row : @schema.Schema[String] = @schema.object(b => {
    let name = b.req("name", @schema.string(), value => value)
    r => r.get(name)
  })
  let input = @schema.object(b => {
    let rows = b.req(
      "rows",
      @schema.nullable(@schema.nullable(@schema.array(row))),
      value => value,
    )
    r => r.get(rows)
  })
  let spec : @spec.OpSpec[_, Unit, Error] = @spec.OpSpec::new(
    name="nullable_rows",
    summary="Replace rows",
    effect=Mutating,
    replay=Required,
    input~,
    output=@schema.empty_object(),
  )
  let contract = OpContract::of_spec(spec, contract_rev="1")
  assert_eq(contract.required_pointers(), ["/rows", "/rows/-/name"])
  assert_true(contract.schema_at("/rows/0/name") is Some(_))
  assert_true(
    contract.schema_at("/rows/0/name", allow_array_items=false) is None,
  )
}
