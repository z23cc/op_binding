# op_binding

[![License](https://img.shields.io/badge/license-Apache--2.0-green)](https://github.com/z23cc/op_binding)
[![MoonBit](https://img.shields.io/badge/MoonBit-1.0--rc2-blue)](https://docs.moonbitlang.com)

**English** | [简体中文](README_zh.md)

`z23cc/op_binding` is a headless operation state machine and [NativeBit](https://github.com/z23cc/nativebit) UI binding for [WebBit](https://github.com/z23cc/webbit) (`0.6.0`) contracts.

It lets native desktop applications bind typed WebBit `OpSpec` operations to NativeBit forms—or drive completely custom views—while keeping idempotent replay, optimistic concurrency, IME composition safety, identity isolation, and NBAX v5 accessibility guarantees in one shared core.

> **Status (`0.1.0`)**: Source module under active `0.x` evolution (not yet published to mooncakes.io). Develop and consume it in a multi-module workspace alongside `z23cc/webbit@0.6.0` and `z23cc/nativebit@0.1.0`.

## Why `op_binding`

- **Four decoupled client states**:
  - `DraftState` — per-form edit buffer with locked `OpContract` and `base_revision`. A dirty, IME-composing, or conflict-pending draft never loses user text or advances `base_revision` under a background refresh.
  - `IntentLedger` — frozen submission intents. Every logical write runs single-pass `Schema::decode` / `Schema::refine` before minting a fresh `Idempotency-Key`, and keeps its frozen arguments and `reconcile_ops` across retries.
  - `ReceiptLedger` — identity-partitioned client receipts, indexed by intent, and halt latches. Settled receipts are kept up to `SETTLED_RETENTION_LIMIT`; the oldest go first and never before their intent, while those of open forms and pending conflicts stay pinned. A historical receipt never overwrites a newer `ResourceCache` entry, and an undecodable receipt halts further writes for that identity without blocking read-only reconciliation queries.
  - `ResourceCache` — identity-scoped observations protected by monotonic `query_gen` high-water marks and `epoch` barriers so late responses from invalidated or revoked sessions are discarded.
- **Fail-closed recovery matrix**: network loss (`ResponseLost`), undecodable `2xx` responses (`OutputDecodeFailed`), `Fault.write_outcome == Unknown` (including `settle_failed`), and exhausted `idempotency.in_flight` retries freeze the intent on its original key and expose explicit exits (`ReplaySameKey`, `MarkReconciled`, `Abandon`) rather than silently minting a new key.
- **Identity & session-epoch boundaries**: `IntentScope` (`service_origin`, `tenant`, `subject`) isolates caches, receipts, and halts. `401`/`403` revocations and identity switches clear caches, advance the session epoch, and quiesce live intents.
- **Two UI escape hatches, one state machine**:
  - Use `FieldBindingConfig` (`UserInput`, `ContextValue`, `ResourceRevision`), `field_plans`, `submit_blocks`, and `render_form` to render schema-driven NativeBit forms with stable instance-scoped keys, IME composition guards, `writeOnly` protection, and NBAX v5 `ax_invalid` + `ErrorMessage` relations.
  - Replace any single field via `with_custom_widget`, or skip `render_form` entirely and drive `BindingDriver` / `BindingSession` from a fully custom UI.
- **Enforced layered purity**: verified by [`scripts/check_purity.py`](scripts/check_purity.py) — zero `extern` FFI, zero `z23cc/webbit/core` or UI imports in `headless/`, zero transport imports in `view/`, zero UI imports in `transport/`, and strict downward-only internal imports.

## Package Layout

| Package | Targets | Responsibility |
| --- | --- | --- |
| `z23cc/op_binding` | `native`, `js`, `wasm-gc` | Author facade re-exporting `headless`, `view`, and portable `transport` (`pub using`). |
| `z23cc/op_binding/headless` | `native`, `js`, `wasm-gc` | Frozen `OpContract`, `KeyMint`, four-state machine (`DraftState`, `IntentLedger`, `ReceiptLedger`, `ResourceCache`), `BindingSession`, and failure-recovery matrix. Imports only `z23cc/webbit/spec` and `z23cc/webbit/schema`. |
| `z23cc/op_binding/view` | `native`, `js`, `wasm-gc` | `FieldSource` provenance, `FieldBindingConfig`, `field_plans`, `submit_blocks` gate, `FieldErrors`, `FormViewState`, stable keys, and `render_form` (`NativeFieldCtx` per-field escape hatch). |
| `z23cc/op_binding/transport` | `native`, `js`, `wasm-gc` | `OpHttpRequest`, explicit `Credentials`, `OpRoute`, `HttpTransport` trait, `BindingDriver` effect loop, and deterministic `FakeTransport`. |
| `z23cc/op_binding/transport/web` | `native`, `js`, `wasm-gc` | `WebPool` adapting NativeBit's browser `connectHttpGroup` (`fetch`) snapshot ABI to `HttpTransport` with zero `extern "js"` FFI. |
| `z23cc/op_binding/transport/macos` | `native` (`-all+native`) | `ClientPool` adapting NativeBit's macOS `ClientGroup` (`-lcurl`) to `HttpTransport`. Import directly from native executables so the root facade stays portable. |

## Quick Walkthrough

```moonbit nocheck
// 1. Freeze a WebBit OpSpec once per form instance (catalog refreshes never hot-swap it)
let contract = @ob.OpContract::of_spec(
  rename_spec,
  contract_rev="rev-1",
  revision_pointer="/expected_revision",
)

// 2. Build a session with an explicit identity scope and key source
let session = @ob.BindingSession::new(
  identity=@ob.IntentScope::new(
    service_origin="https://issues.example",
    tenant="acme",
    subject="user-1",
  ),
  keys=@ob.KeyMint::new(my_entropy_key_source),
)

// 3. Attach routes and explicit credentials to BindingDriver
let driver = @ob.BindingDriver::new(
  session~,
  credentials=@ob.Credentials::bearer("tok-1"),
)
driver.register(@ob.OpRoute::of_spec(rename_spec, base_path="/api").unwrap())

// 4. Configure field provenance and gate submission before minting a replay key
let config : @ob.FieldBindingConfig[@ob.FieldEvent] = @ob.FieldBindingConfig::new()
  .with_source(pointer="/id", source=ContextValue(Json::string("ISS-1")))
  .with_source(pointer="/expected_revision", source=ResourceRevision(Some("1")))
  .with_label(pointer="/title", label="Title")

let form = driver.open_form(
  contract~,
  base_revision="1",
  values=config.seed_values(contract~),
)
let plans = @ob.field_plans(contract~, config~)
if @ob.submit_blocks(plans).is_empty() {
  ignore(driver.submit(form))
}

// 5. Pump the driver with FakeTransport (portable tests) or macOS ClientPool (native app)
let events = driver.pump(transport)
```

For native macOS executables, import `"z23cc/op_binding/transport/macos" @ob_macos` and pass `@ob_macos.ClientPool::new(capacity=4, base_url="http://127.0.0.1:8080")` into `driver.pump(pool)` (link `-lcurl`). See [`examples/macos_issues`](examples/macos_issues) for a complete windowed macOS collaborative desktop workbench talking to a live WebBit `examples/issues` HTTP + MCP server:

```sh
# Launch the interactive macOS window (starts a live WebBit Issues server automatically)
bash examples/macos_issues/run.sh

# Or run the deterministic E2E smoke test against the live server
bash examples/macos_issues/run.sh --smoke
```

For Wasm-GC browser apps, import `"z23cc/op_binding/transport/web" @ob_web`, create `@ob_web.WebPool::new(capacity=4, base_url=origin)`, export the seven `connectHttpGroup` functions (`request_count`, `request_ticket`, `request_method`, `request_url`, `request_headers`, `request_body`, `receive`), and wire NativeBit's `connectHttpGroup(context, 4)` in JS. See [`examples/web_preview`](examples/web_preview) for a complete runnable browser preview:

```sh
moon build --target wasm-gc ./examples/web_preview
node examples/web_preview/web/serve.mjs
# Open http://127.0.0.1:8787/
```

## Workspace Setup & Verification

`moon.work` expects sibling checkouts of `webbit` and `nativebit`:

```text
parent/
├── webbit/       # z23cc/webbit@0.6.0 (packages/webbit)
├── nativebit/    # z23cc/nativebit@0.1.0
└── op_binding/   # this repository
```

Because `moon.work` lists `../webbit/packages/webbit` and `../nativebit` as workspace members, **always scope `moon` commands to `op_binding`'s own packages**:

```sh
# 1. Dependency and layering purity gate
python3 scripts/check_purity.py

# 2. Zero-warning checks across all supported targets
moon check --deny-warn --target native . ./headless ./view ./transport ./transport/web ./transport/macos
moon check --deny-warn --target js . ./headless ./view ./transport ./transport/web
moon check --deny-warn --target wasm-gc . ./headless ./view ./transport ./transport/web ./examples/web_preview

# 3. Tests across all three targets + compiled Wasm-GC connectHttpGroup bridge
moon test --target native . ./headless ./view ./transport ./transport/web ./transport/macos
moon test --target js . ./headless ./view ./transport ./transport/web
moon test --target wasm-gc . ./headless ./view ./transport ./transport/web
moon build --target wasm-gc ./examples/web_preview
node --test scripts/test_web_transport.mjs

# 4. Interface and formatting (scoped to this repository)
moon info . ./headless ./view ./transport ./transport/web ./transport/macos
moon fmt lib.mbt headless/ view/ transport/ examples/ *.mbt
```

## License

Apache-2.0
