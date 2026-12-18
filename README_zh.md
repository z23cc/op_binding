# op_binding

[![License](https://img.shields.io/badge/license-Apache--2.0-green)](https://github.com/z23cc/op_binding)
[![MoonBit](https://img.shields.io/badge/MoonBit-1.0--rc2-blue)](https://docs.moonbitlang.com)

[English](README.md) | **简体中文**

`z23cc/op_binding` 是面向 [WebBit](https://github.com/z23cc/webbit)（`0.6.0`）契约的无界面操作状态机与 [NativeBit](https://github.com/z23cc/nativebit) 原生 UI 绑定层。

它让原生桌面应用把类型化的 WebBit `OpSpec` 绑定到 NativeBit 表单（或完全自绘的界面），并将幂等重放、乐观并发锁、IME 组字保护、身份隔离与 NBAX v5 错误无障碍收口到同一套内核中，避免每个页面重复实现恢复状态机。

> **当前状态（`0.1.0`）**：处于 `0.x` 演进期的源码模块（暂未发布至 mooncakes.io），目前在多模块工作区中与 `z23cc/webbit@0.6.0`、`z23cc/nativebit@0.1.0` 配套开发与使用。

## 核心设计保证

- **四态严格分离**：
  - `DraftState`：单表单实例的编辑缓冲，初始化时锁定 `OpContract` 与 `base_revision`。只要草稿处于 `dirty`、IME 组字中或冲突待决状态，后台刷新既不会改写用户输入，也不会静默推进 `base_revision`。
  - `IntentLedger`：冻结的提交意图账本。每次逻辑写入在铸造新 `Idempotency-Key` 前先完成本地预检与单次 `Schema::decode` / `Schema::refine`，并冻结规范化参数、冲突码与 `reconcile_ops`。
  - `ReceiptLedger`：按身份隔离、按意图索引的客户端回执与停机闩锁。已结算回执最多保留 `SETTLED_RETENTION_LIMIT` 条，最旧的先淘汰，且不早于其意图；打开中表单和待处理冲突引用的回执保持固定。历史回执绝不覆写更新的 `ResourceCache`；遇到不可解码的历史回执时，仅阻断当前身份的后续写入，保持只读对账查询可用。
  - `ResourceCache`：按 `IntentScope` 分区的资源缓存，借助单调 `query_gen` 高水位与 `epoch` 屏障丢弃迟到或跨会话响应。
- **失败即封闭的恢复矩阵**：丢响应（`ResponseLost`）、不可解码的 `2xx`（`OutputDecodeFailed`）、`Fault.write_outcome == Unknown`（含 `settle_failed`）以及耗尽 `idempotency.in_flight` 重试预算时，一律冻结在原幂等键上，由用户显式选择 `ReplaySameKey` / `MarkReconciled` / `Abandon`，绝不静默换新键双写。
- **显式身份与会话代次边界**：`IntentScope`（`service_origin`、`tenant`、`subject`）隔离缓存、回执与停机态；收到 `401`/`403` 或切换身份时自动清空缓存、推进 `epoch` 并收口在途意图，防止旧会话迟到回包污染新会话。
- **双逃生舱、同一内核**：
  - 常规表单使用 `FieldBindingConfig`（`UserInput` / `ContextValue` / `ResourceRevision`）、`field_plans`、`submit_blocks` 与 `render_form`，自动获得稳定实例级控件键、IME 组字保护、`writeOnly` 屏蔽以及 NBAX v5 `ax_invalid` + `ErrorMessage` 绑定。
  - 可通过 `with_custom_widget` 逐字段替换为自绘控件，或完全绕开 `render_form`，直接驱动 `BindingDriver` / `BindingSession`。
- **机械校验的分层纯洁性**：由 [`scripts/check_purity.py`](scripts/check_purity.py) 强制守门——全仓零 `extern` FFI，`headless/` 不依赖 `z23cc/webbit/core` 及任何 UI/传输包，`view/` 不依赖传输，`transport/` 不依赖 UI，且内部只允许单向向下依赖。

## 包结构

| 包路径 | 支持目标 | 职责 |
| --- | --- | --- |
| `z23cc/op_binding` | `native`、`js`、`wasm-gc` | 根门面，通过 `pub using` 重导出 `headless`、`view` 与可移植 `transport`。 |
| `z23cc/op_binding/headless` | `native`、`js`、`wasm-gc` | 冻结 `OpContract`、`KeyMint`、四态机（`DraftState`/`IntentLedger`/`ReceiptLedger`/`ResourceCache`）、`BindingSession` 与恢复矩阵；仅依赖 `z23cc/webbit/spec` 与 `z23cc/webbit/schema`。 |
| `z23cc/op_binding/view` | `native`、`js`、`wasm-gc` | `FieldSource` 字段来源、`FieldBindingConfig`、`field_plans`、`submit_blocks` 门禁、`FieldErrors`、`FormViewState`、稳定控件键与 `render_form`（含 `NativeFieldCtx` 逐字段插槽）。 |
| `z23cc/op_binding/transport` | `native`、`js`、`wasm-gc` | `OpHttpRequest`、显式 `Credentials`、`OpRoute`、`HttpTransport` trait、`BindingDriver` 副作用循环与确定性 `FakeTransport`。 |
| `z23cc/op_binding/transport/web` | `native`、`js`、`wasm-gc` | `WebPool`，将 NativeBit 浏览器端 `connectHttpGroup`（`fetch`）快照 ABI 适配为 `HttpTransport`，零 `extern "js"` FFI。 |
| `z23cc/op_binding/transport/macos` | 仅 `native`（`-all+native`） | `ClientPool`，将 NativeBit macOS `ClientGroup`（需链接 `-lcurl`）适配为 `HttpTransport`；由原生可执行文件直接导入，保持根门面三目标可移植。 |

## 快速上手

```moonbit
// 1. 为单个表单实例冻结一份 OpContract（目录刷新不会热替换进行中的表单契约）
let contract = @ob.OpContract::of_spec(
  rename_spec,
  contract_rev="rev-1",
  revision_pointer="/expected_revision",
)

// 2. 创建显式身份作用域与密钥源的 BindingSession
let session = @ob.BindingSession::new(
  identity=@ob.IntentScope::new(
    service_origin="https://issues.example",
    tenant="acme",
    subject="user-1",
  ),
  keys=@ob.KeyMint::new(my_entropy_key_source),
)

// 3. 在 BindingDriver 注册路由并绑定显式凭证
let driver = @ob.BindingDriver::new(
  session~,
  credentials=@ob.Credentials::bearer("tok-1"),
)
driver.register(@ob.OpRoute::of_spec(rename_spec, base_path="/api").unwrap())

// 4. 配置字段来源，并在铸造幂等键前运行视图提交门禁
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

// 5. 在测试中用 FakeTransport 驱动，在 macOS 原生应用中换用 ClientPool
let events = driver.pump(transport)
```

在 macOS 原生可执行文件中，导入 `"z23cc/op_binding/transport/macos" @ob_macos`，构造 `@ob_macos.ClientPool::new(capacity=4, base_url="http://127.0.0.1:8080")` 传入 `driver.pump(pool)` 即可（链接参数需带 `-lcurl`）。完整可开窗口运行的 macOS 原生协作桌面应用（直连真实 WebBit `examples/issues` HTTP + MCP 服务）见 [`examples/macos_issues`](examples/macos_issues)：

```sh
# 启动真实 macOS 原生窗口（自动拉起本地 WebBit Issues 服务）
bash examples/macos_issues/run.sh

# 或运行直连真实服务端的确定性端到端冒烟验证
bash examples/macos_issues/run.sh --smoke
```

在 Wasm-GC 浏览器应用中，导入 `"z23cc/op_binding/transport/web" @ob_web`，构造 `@ob_web.WebPool::new(capacity=4, base_url=origin)`，导出 7 个 `connectHttpGroup` 接口（`request_count`、`request_ticket`、`request_method`、`request_url`、`request_headers`、`request_body`、`receive`）并在 JS 中接入 NativeBit 的 `connectHttpGroup(context, 4)`。完整可运行预览见 [`examples/web_preview`](examples/web_preview)：

```sh
moon build --target wasm-gc ./examples/web_preview
node examples/web_preview/web/serve.mjs
# 浏览器打开 http://127.0.0.1:8787/
```

## 工作区布局与验证命令

`moon.work` 要求与 `webbit`、`nativebit` 处于同级目录：

```text
parent/
├── webbit/       # z23cc/webbit@0.6.0（packages/webbit）
├── nativebit/    # z23cc/nativebit@0.1.0
└── op_binding/   # 本仓库
```

由于 `moon.work` 引入了同级成员，执行 `moon` 命令时**务必限定在本仓包路径内**：

```sh
# 1. 依赖与分层纯洁性检查
python3 scripts/check_purity.py

# 2. 三目标零警告检查
moon check --deny-warn --target native . ./headless ./view ./transport ./transport/web ./transport/macos
moon check --deny-warn --target js . ./headless ./view ./transport ./transport/web
moon check --deny-warn --target wasm-gc . ./headless ./view ./transport ./transport/web ./examples/web_preview

# 3. 三目标测试与真实 Wasm-GC connectHttpGroup 联调测试
moon test --target native . ./headless ./view ./transport ./transport/web ./transport/macos
moon test --target js . ./headless ./view ./transport ./transport/web
moon test --target wasm-gc . ./headless ./view ./transport ./transport/web
moon build --target wasm-gc ./examples/web_preview
node --test scripts/test_web_transport.mjs

# 4. 更新接口与格式化（限定本仓）
moon info . ./headless ./view ./transport ./transport/web ./transport/macos
moon fmt lib.mbt headless/ view/ transport/ examples/ *.mbt
```

## 开源协议

Apache-2.0
