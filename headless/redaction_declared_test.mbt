// `OpContract::observed_fields` reads privacy from `writeOnly` declarations
// alone. That is only as complete as WebBit's own redaction: every node its
// `redact` changes must sit under a `writeOnly` declaration of the same schema.

///|
/// Walks `plain` and `redacted` with `node`, returning how many redacted nodes
/// were found under a `writeOnly` declaration. Fails on any other difference.
fn redactions_declared(
  plain : Json,
  redacted : Json,
  node : Json?,
  pointer : String,
) -> Int32 raise {
  let mut current = node
  while current is Some(Object(fields) as json) {
    if fields.get("writeOnly") is Some(True) {
      return if plain == redacted { 0 } else { 1 }
    }
    guard fields.get("anyOf") is Some(_) else { break }
    let inner = @schema.unwrap_nullable_schema(json)
    if inner == json {
      break
    }
    current = Some(inner)
  }
  let fields = match current {
    Some(Object(fields)) => fields
    _ => Map([])
  }
  match (plain, redacted) {
    (Object(values), Object(masked)) => {
      assert_eq(values.keys().collect(), masked.keys().collect())
      let mut found = 0
      for key, value in values {
        let child = match fields.get("properties") {
          Some(Object(props)) if props.get(key) is Some(child) => Some(child)
          _ => fields.get("additionalProperties")
        }
        found += redactions_declared(
          value,
          masked[key],
          child,
          pointer + "/" + key,
        )
      }
      found
    }
    (Array(items), Array(masked)) => {
      assert_eq(items.length(), masked.length())
      let mut found = 0
      for index, item in items {
        found += redactions_declared(
          item,
          masked[index],
          fields.get("items"),
          pointer + "/" + index.to_string(),
        )
      }
      found
    }
    _ => {
      if plain != redacted {
        fail("\{pointer} is redacted without a writeOnly declaration")
      }
      0
    }
  }
}

///|
fn[T] count_declared_redactions(
  schema : @schema.Schema[T],
  value : T,
) -> Int32 raise {
  redactions_declared(
    schema.encode(value),
    schema.redact(value),
    Some(schema.json_schema()),
    "",
  )
}

///|
struct SecretSample {
  text : String
  count : Int32?
  flag : Bool
  ratio : Double
  mode : String
  inner_nullable : String?
  outer_nullable : String?
  rows : Array[String]
  tags : Map[String, Int32]
  empty : Unit
  people : Array[(String, String)]
  public : String
}

///|
fn secret_sample_schema() -> @schema.Schema[SecretSample] {
  let person : @schema.Schema[(String, String)] = @schema.object(b => {
    let name = b.req("name", @schema.string(), x => x.0)
    let token = b.req("token", @schema.string(), x => x.1, secret=true)
    r => (r.get(name), r.get(token))
  })
  @schema.object(b => {
    let text = b.req("text", @schema.string(), x => x.text, secret=true)
    let count = b.opt("count", @schema.int(), x => x.count, secret=true)
    let flag = b.req_default(
      "flag",
      @schema.boolean(),
      false,
      x => x.flag,
      secret=true,
    )
    let ratio = b.req("ratio", @schema.double().secret(), x => x.ratio)
    let mode = b.req(
      "mode",
      @schema.enum_str([("on", "on"), ("off", "off")]).secret(),
      x => x.mode,
    )
    let inner_nullable = b.req(
      "inner_nullable",
      @schema.nullable(@schema.string().secret()),
      x => x.inner_nullable,
    )
    let outer_nullable = b.req(
      "outer_nullable",
      @schema.nullable(@schema.string()).secret(),
      x => x.outer_nullable,
    )
    let rows = b.req("rows", @schema.array(@schema.string().secret()), x => {
      x.rows
    })
    let tags = b.req("tags", @schema.map(@schema.int().secret()), x => x.tags)
    let empty = b.req("empty", @schema.empty_object().secret(), x => x.empty)
    let people = b.req("people", @schema.array(person), x => x.people)
    let public = b.req("public", @schema.string(), x => x.public)
    r => {
      text: r.get(text),
      count: r.get(count),
      flag: r.get(flag),
      ratio: r.get(ratio),
      mode: r.get(mode),
      inner_nullable: r.get(inner_nullable),
      outer_nullable: r.get(outer_nullable),
      rows: r.get(rows),
      tags: r.get(tags),
      empty: r.get(empty),
      people: r.get(people),
      public: r.get(public),
    }
  })
}

///|
test "every WebBit redaction is declared writeOnly" {
  let schema = secret_sample_schema()
  let full = {
    text: "t",
    count: Some(1),
    flag: true,
    ratio: 0.5,
    mode: "on",
    inner_nullable: Some("i"),
    outer_nullable: Some("o"),
    rows: ["a", "b"],
    tags: { "k": 1 },
    empty: (),
    people: [("Ann", "secret")],
    public: "p",
  }
  // text, count, flag, ratio, mode, both nullables, two rows, the tag, empty
  // and the token.
  assert_eq(count_declared_redactions(schema, full), 12)
  let sparse = {
    ..full,
    count: None,
    inner_nullable: None,
    outer_nullable: None,
    rows: [],
    tags: {},
    people: [],
  }
  // An omitted or null inner value is not redacted; a secret null still is.
  assert_eq(count_declared_redactions(schema, sparse), 6)
  assert_eq(count_declared_redactions(@schema.string().secret(), "root"), 1)
  assert_eq(
    count_declared_redactions(
      @schema.nullable(@schema.nullable(@schema.string().secret())),
      Some(Some("twice")),
    ),
    1,
  )
}
