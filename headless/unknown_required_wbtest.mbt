///|
test "the view blocks a required pointer that has no property or bound source" {
  let spec : @spec.OpSpec[Unit, Unit, Error] = @spec.OpSpec::new(
    name="invalid_catalog_entry",
    summary="Catalog fixture",
    effect=Mutating,
    replay=Required,
    input=@schema.empty_object(),
    output=@schema.empty_object(),
  )
  let contract = OpContract::of_spec(spec, contract_rev="1")
  // Typed schema builders always declare a property for every required name.
  let input_schema : Json = {
    "type": "object",
    "properties": {},
    "required": ["unbound"],
  }
  let required_pointers : Set[String] = Set([])
  collect_required_pointers(input_schema, "", required_pointers)
  let contract = { ..contract, input_schema, required_pointers, }
  let config : @view.FieldBindingConfig[Unit] = @view.FieldBindingConfig::new()
  let plans = @view.field_plans(contract~, config~)
  assert_eq(plans.length(), 1)
  assert_eq(plans[0].pointer, "/unbound")
  assert_true(contract.schema_at("/unbound") is None)
  assert_true(plans[0].required)
  assert_false(plans[0].rendered)
  assert_false(plans[0].bound)
  assert_eq(@view.submit_blocks(plans), [
    UnknownRequiredField(pointer="/unbound"),
  ])
}
