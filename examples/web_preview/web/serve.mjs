#!/usr/bin/env node
// Zero-dependency local preview server for `examples/web_preview`.
//
// Serves:
//   - `/` and `/app.mjs` from `examples/web_preview/web/`
//   - `/web_preview.wasm` from `_build/wasm-gc/debug/build/examples/web_preview/web_preview.wasm`
//   - `/nb/*` from `../nativebit/platform/web/`
//   - `/api/issues/ISS-1` (GET + PATCH with Idempotency-Key replay, 409 conflict, 422 validation)
//   - `/api/simulate/agent-rename` (POST: bumps revision concurrently as an Agent)
//   - `/api/simulate/drop-next` (POST: drops the next PATCH socket after committing, simulating ResponseLost)
//   - `/api/simulate/reset` (POST: resets server state to rev 1)

import http from "node:http";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(HERE, "../../..");
const NATIVEBIT_WEB = path.resolve(REPO_ROOT, "../nativebit/platform/web");
const WASM_CANDIDATES = [
  path.resolve(
    REPO_ROOT,
    "_build/wasm-gc/debug/build/z23cc/op_binding/examples/web_preview/web_preview.wasm",
  ),
  path.resolve(
    REPO_ROOT,
    "_build/wasm-gc/release/build/z23cc/op_binding/examples/web_preview/web_preview.wasm",
  ),
  path.resolve(
    REPO_ROOT,
    "_build/wasm-gc/debug/build/examples/web_preview/web_preview.wasm",
  ),
];

function resolveWasmPath() {
  for (const candidate of WASM_CANDIDATES) {
    if (fs.existsSync(candidate)) return candidate;
  }
  return WASM_CANDIDATES[0];
}

const PORT = Number(process.env.PORT ?? 8787);

const MIME = {
  ".html": "text/html; charset=utf-8",
  ".mjs": "text/javascript; charset=utf-8",
  ".js": "text/javascript; charset=utf-8",
  ".wasm": "application/wasm",
  ".json": "application/json; charset=utf-8",
};

function initialIssue() {
  return {
    id: "ISS-1",
    title: "Ship Wasm-GC WebPool",
    status: "open",
    revision: "1",
  };
}

let issue = initialIssue();
const receipts = new Map();
let dropNextPatch = false;

function readBody(req) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    req.on("data", chunk => chunks.push(chunk));
    req.on("end", () => resolve(Buffer.concat(chunks).toString("utf8")));
    req.on("error", reject);
  });
}

function sendJson(res, status, payload) {
  const body = JSON.stringify(payload);
  res.writeHead(status, {
    "Content-Type": "application/json; charset=utf-8",
    "Cache-Control": "no-store",
  });
  res.end(body);
}

function serveFile(res, filePath) {
  if (!fs.existsSync(filePath) || !fs.statSync(filePath).isFile()) {
    res.writeHead(404, { "Content-Type": "text/plain; charset=utf-8" });
    res.end("Not found: " + path.basename(filePath));
    return;
  }
  const ext = path.extname(filePath);
  res.writeHead(200, {
    "Content-Type": MIME[ext] ?? "application/octet-stream",
    "Cache-Control": "no-store",
  });
  fs.createReadStream(filePath).pipe(res);
}

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url ?? "/", `http://${req.headers.host ?? "127.0.0.1"}`);
  const pathname = url.pathname;

  if (req.method === "GET" && (pathname === "/" || pathname === "/index.html")) {
    return serveFile(res, path.join(HERE, "index.html"));
  }
  if (req.method === "GET" && pathname === "/app.mjs") {
    return serveFile(res, path.join(HERE, "app.mjs"));
  }
  if (req.method === "GET" && pathname === "/web_preview.wasm") {
    return serveFile(res, resolveWasmPath());
  }
  if (req.method === "GET" && pathname.startsWith("/nb/")) {
    const rel = pathname.slice("/nb/".length);
    const resolved = path.resolve(NATIVEBIT_WEB, rel);
    if (!resolved.startsWith(NATIVEBIT_WEB + path.sep)) {
      res.writeHead(403);
      return res.end("Forbidden");
    }
    return serveFile(res, resolved);
  }

  // --- Issues REST API (WebBit-compatible Problem / Idempotency-Key / 409) ---
  if (pathname === "/api/issues/ISS-1" && req.method === "GET") {
    return sendJson(res, 200, issue);
  }

  if (pathname === "/api/issues/ISS-1" && req.method === "PATCH") {
    const auth = req.headers["authorization"] ?? "";
    if (!auth.startsWith("Bearer ")) {
      return sendJson(res, 401, {
        category: "unauthorized",
        code: "auth.required",
        message: "Missing bearer token",
        retryable: false,
        write_outcome: "known",
      });
    }
    const key = req.headers["idempotency-key"];
    if (!key || typeof key !== "string") {
      return sendJson(res, 400, {
        category: "invalid_input",
        code: "idempotency.key_required",
        message: "Idempotency-Key header is required",
        retryable: false,
        write_outcome: "known",
      });
    }
    const raw = await readBody(req);
    let parsed;
    try {
      parsed = JSON.parse(raw);
    } catch {
      return sendJson(res, 400, {
        category: "invalid_input",
        code: "input.invalid_json",
        message: "Invalid JSON body",
        retryable: false,
        write_outcome: "known",
      });
    }
    const digest = JSON.stringify(parsed);
    if (receipts.has(key)) {
      const saved = receipts.get(key);
      if (saved.digest !== digest) {
        return sendJson(res, 409, {
          category: "conflict",
          code: "idempotency.digest_mismatch",
          message: "Idempotency-Key already bound to different arguments",
          retryable: false,
          write_outcome: "known",
        });
      }
      return sendJson(res, saved.status, saved.body);
    }
    if (typeof parsed.title !== "string" || parsed.title.trim().length < 3) {
      return sendJson(res, 422, {
        category: "invalid_input",
        code: "input.invalid",
        message: "Title must be at least 3 characters",
        retryable: false,
        write_outcome: "known",
        field_errors: [
          {
            pointer: "/title",
            code: "title.too_short",
            message: "Title must be at least 3 characters",
          },
        ],
      });
    }
    if (String(parsed.expected_revision) !== String(issue.revision)) {
      return sendJson(res, 409, {
        category: "conflict",
        code: "revision_conflict",
        message: `Expected revision ${parsed.expected_revision}, server is at ${issue.revision}`,
        retryable: false,
        write_outcome: "known",
        details: {
          revision: issue.revision,
          title: issue.title,
          status: issue.status,
        },
      });
    }
    issue = {
      id: "ISS-1",
      title: parsed.title,
      status: parsed.status ?? issue.status,
      revision: String(Number(issue.revision) + 1),
    };
    receipts.set(key, { digest, status: 200, body: issue });
    if (dropNextPatch) {
      dropNextPatch = false;
      // Write partial HTTP response headers and truncated body before cutting
      // the socket so the browser cannot silently retry on a fresh keep-alive
      // connection, reproducing a genuine mid-response network drop (status=0).
      res.writeHead(200, {
        "Content-Type": "application/json; charset=utf-8",
        "Content-Length": "128",
      });
      res.write('{"id":"ISS-1","revision":');
      setTimeout(() => res.destroy(), 10);
      return;
    }
    return sendJson(res, 200, issue);
  }

  if (pathname === "/api/simulate/agent-rename" && req.method === "POST") {
    const raw = await readBody(req);
    const parsed = raw ? JSON.parse(raw) : {};
    issue = {
      id: "ISS-1",
      title: parsed.title ?? "Agent renamed remotely",
      status: parsed.status ?? issue.status,
      revision: String(Number(issue.revision) + 1),
    };
    return sendJson(res, 200, issue);
  }

  if (pathname === "/api/simulate/drop-next" && req.method === "POST") {
    dropNextPatch = true;
    return sendJson(res, 200, { dropNextPatch: true });
  }

  if (pathname === "/api/simulate/reset" && req.method === "POST") {
    issue = initialIssue();
    receipts.clear();
    dropNextPatch = false;
    return sendJson(res, 200, issue);
  }

  res.writeHead(404, { "Content-Type": "text/plain; charset=utf-8" });
  res.end("Not found");
});

server.listen(PORT, "127.0.0.1", () => {
  console.log(`op_binding web preview listening on http://127.0.0.1:${PORT}/`);
});
