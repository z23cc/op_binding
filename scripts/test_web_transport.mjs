import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import test from "node:test";
import { setImmediate } from "node:timers/promises";
import { fileURLToPath, pathToFileURL } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(HERE, "..");
const WASM_PATH = path.resolve(
  REPO_ROOT,
  "_build/wasm-gc/debug/build/z23cc/op_binding/examples/web_preview/web_preview.wasm",
);
const HTTP_CLIENT_URL = pathToFileURL(
  path.resolve(REPO_ROOT, "../nativebit/platform/web/http_client.mjs"),
).href;
const SHAPER_URL = pathToFileURL(
  path.resolve(REPO_ROOT, "../nativebit/platform/web/js/nb_text_shaper.mjs"),
).href;

if (typeof globalThis.OffscreenCanvas !== "function") {
  globalThis.OffscreenCanvas = class {
    getContext() {
      return {
        font: "",
        textAlign: "left",
        textBaseline: "alphabetic",
        direction: "ltr",
        measureText(text) {
          const width = text.length * 8;
          return {
            width,
            fontBoundingBoxAscent: 12,
            fontBoundingBoxDescent: 4,
            actualBoundingBoxAscent: 11,
            actualBoundingBoxDescent: 3,
            actualBoundingBoxLeft: 0,
            actualBoundingBoxRight: width,
          };
        },
      };
    }
  };
}

const { connectHttpGroup } = await import(HTTP_CLIENT_URL);
const { createShaper } = await import(SHAPER_URL);

async function instantiatePreview(baseUrl) {
  const bytes = fs.readFileSync(WASM_PATH);
  const module = await WebAssembly.compile(bytes, {
    builtins: ["js-string"],
    importedStringConstants: "_",
  });
  let now = 16;
  const shaper = createShaper();
  const host = {
    ...shaper.imports,
    monotonic_ms: () => now,
    submit_frame_ext: () => 0,
    command_copy: () => 2,
  };
  for (const imp of WebAssembly.Module.imports(module)) {
    if (imp.module === "host" && !(imp.name in host)) {
      host[imp.name] = () => 0;
    }
  }
  const instance = await WebAssembly.instantiate(module, { host });
  const exports = instance.exports;
  let wakes = 0;
  const context = {
    exports,
    wake() {
      wakes++;
    },
  };
  const http = connectHttpGroup(context, 4);
  const initRc = exports.nb_wb_init(800, 600, 1, 8, 16 | 2048 | 4096 | 8192, baseUrl);
  assert.equal(initRc, 0);

  async function pumpSteps(rounds = 3) {
    for (let i = 0; i < rounds; i++) {
      http.beforeStep();
      await setImmediate();
      now += 16;
      exports.nb_wb_step(now, 800, 600, 1);
      http.beforeStep();
      await setImmediate();
    }
  }

  return {
    exports,
    http,
    get wakes() {
      return wakes;
    },
    state: () => JSON.parse(exports.nb_preview_state_json()),
    pumpSteps,
    dispose() {
      http.dispose();
      exports.nb_wb_dispose();
    },
  };
}

test("compiled web_preview.wasm drives real connectHttpGroup across GET, PATCH, 409 conflict, and status=0 replay", async t => {
  const calls = [];
  const originalFetch = globalThis.fetch;
  let nextMode = "ok";
  let serverIssue = {
    id: "ISS-1",
    title: "Initial from server",
    status: "open",
    revision: "1",
  };
  const receipts = new Map();

  globalThis.fetch = async (url, options) => {
    const method = options.method;
    const auth = options.headers.get("authorization");
    const key = options.headers.get("idempotency-key");
    const body = options.body;
    calls.push({ url, method, auth, key, body });

    if (method === "GET") {
      return new Response(JSON.stringify(serverIssue), { status: 200 });
    }
    if (method === "PATCH") {
      if (nextMode === "drop") {
        nextMode = "ok";
        // Simulate server committing before socket drops (fetch rejects -> status 0).
        const parsed = JSON.parse(body);
        serverIssue = {
          ...serverIssue,
          title: parsed.title,
          status: parsed.status,
          revision: String(Number(serverIssue.revision) + 1),
        };
        receipts.set(key, serverIssue);
        throw new TypeError("socket hang up");
      }
      if (receipts.has(key)) {
        return new Response(JSON.stringify(receipts.get(key)), { status: 200 });
      }
      const parsed = JSON.parse(body);
      if (parsed.expected_revision !== serverIssue.revision) {
        return new Response(
          JSON.stringify({
            category: "conflict",
            code: "revision_conflict",
            message: "revision moved",
            retryable: false,
            write_outcome: "known",
            details: serverIssue,
          }),
          { status: 409 },
        );
      }
      serverIssue = {
        ...serverIssue,
        title: parsed.title,
        status: parsed.status,
        revision: String(Number(serverIssue.revision) + 1),
      };
      receipts.set(key, serverIssue);
      return new Response(JSON.stringify(serverIssue), { status: 200 });
    }
    return new Response("not found", { status: 404 });
  };

  const app = await instantiatePreview("http://127.0.0.1:8787");
  t.after(() => {
    app.dispose();
    globalThis.fetch = originalFetch;
  });

  // 1. Initial GET loads issue revision 1 from server.
  await app.pumpSteps(3);
  assert.equal(calls.length, 1);
  assert.equal(calls[0].method, "GET");
  assert.equal(calls[0].url, "http://127.0.0.1:8787/api/issues/ISS-1");
  assert.equal(calls[0].key, null);
  assert.equal(app.state().revision, "1");
  assert.equal(app.state().title, "Initial from server");

  // 2. User edits title and saves -> PATCH with explicit Bearer + Idempotency-Key.
  assert.equal(app.exports.nb_preview_set_title("Renamed via Wasm-GC"), 1);
  assert.equal(app.exports.nb_preview_action("submit"), 1);
  await app.pumpSteps(4);
  assert.equal(calls.length, 2);
  assert.equal(calls[1].method, "PATCH");
  assert.equal(calls[1].auth, "Bearer preview-token");
  assert.equal(calls[1].key, "webkey-1");
  assert.equal(app.state().revision, "2");
  assert.equal(app.state().dirty, false);
  assert.equal(app.state().receipt_count, 1);

  // 3. Concurrent agent moves server to rev 3 -> user save hits 409 conflict.
  serverIssue = { ...serverIssue, title: "Agent edit", revision: "3" };
  assert.equal(app.exports.nb_preview_set_title("Human concurrent edit"), 1);
  assert.equal(app.exports.nb_preview_action("submit"), 1);
  await app.pumpSteps(4);
  assert.equal(calls[2].key, "webkey-2");
  assert.equal(app.state().pending_conflict, true);
  assert.equal(app.state().revision, "2");

  // User keeps local draft -> re-baselines to rev 3 without losing text.
  assert.equal(app.exports.nb_preview_action("conflict_keep"), 1);
  await app.pumpSteps(2);
  assert.equal(app.state().pending_conflict, false);
  assert.equal(app.state().revision, "3");
  assert.equal(app.state().title, "Human concurrent edit");

  // 4. Dropped response (fetch rejects -> connectHttpGroup sends status 0)
  // freezes the write on webkey-3; explicit ReplaySameKey replays webkey-3.
  nextMode = "drop";
  assert.equal(app.exports.nb_preview_action("submit"), 1);
  await app.pumpSteps(4);
  assert.equal(calls[3].key, "webkey-3");
  assert.equal(app.state().frozen_intent, true);
  assert.equal(app.state().last_key, "webkey-3");

  assert.equal(app.exports.nb_preview_action("replay_frozen"), 1);
  await app.pumpSteps(4);
  assert.equal(calls[4].key, "webkey-3");
  assert.equal(app.state().frozen_intent, false);
  assert.equal(app.state().revision, "4");
  assert.equal(app.state().receipt_count, 2);
});
