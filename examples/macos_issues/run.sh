#!/usr/bin/env bash
# Launch the macOS native collaborative Issues desktop app against a live
# `z23cc/webbit` `examples/issues` HTTP + MCP server.
#
# Usage:
#   bash examples/macos_issues/run.sh            # interactive macOS window
#   bash examples/macos_issues/run.sh --smoke    # deterministic E2E smoke test
#   bash examples/macos_issues/run.sh --url http://127.0.0.1:8080
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
OP_BINDING_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
NATIVEBIT_ROOT="$(cd "${OP_BINDING_ROOT}/../nativebit" && pwd)"
WEBBIT_ROOT="$(cd "${OP_BINDING_ROOT}/../webbit" && pwd)"

EXTERNAL_URL=""
EXTRA_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --url) EXTERNAL_URL="$2"; shift 2 ;;
    *) EXTRA_ARGS+=("$1"); shift ;;
  esac
done

# 1. Ensure NativeBit's macOS host library is compiled.
if [[ ! -f "${NATIVEBIT_ROOT}/_build/macos/libnb_host_macos.a" ]]; then
  echo "== Building NativeBit macOS host library =="
  bash "${NATIVEBIT_ROOT}/scripts/build_macos_host.sh"
fi

# 2. Build the macOS desktop app.
echo "== Building examples/macos_issues =="
(cd "${OP_BINDING_ROOT}" && moon build --target native ./examples/macos_issues)
APP_BIN="${OP_BINDING_ROOT}/_build/native/debug/build/z23cc/op_binding/examples/macos_issues/macos_issues.exe"
if [[ ! -x "${APP_BIN}" ]]; then
  APP_BIN="${OP_BINDING_ROOT}/_build/native/debug/build/examples/macos_issues/macos_issues.exe"
fi

if [[ -n "${EXTERNAL_URL}" ]]; then
  exec "${APP_BIN}" --url "${EXTERNAL_URL}" "${EXTRA_ARGS[@]}"
fi

# 3. Build and start the real WebBit Issues HTTP + MCP server on an ephemeral port.
echo "== Building WebBit examples/issues server =="
(cd "${WEBBIT_ROOT}" && moon build --target native examples/issues/cmd/main)
SERVER_BIN="${WEBBIT_ROOT}/_build/native/debug/build/z23cc/issues_example/cmd/main/main.exe"

PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
BASE_URL="http://127.0.0.1:${PORT}"

"${SERVER_BIN}" --http --addr "127.0.0.1:${PORT}" >/tmp/webbit-issues-server.log 2>&1 &
SERVER_PID=$!
cleanup() {
  kill "${SERVER_PID}" 2>/dev/null || true
  wait "${SERVER_PID}" 2>/dev/null || true
}
trap cleanup EXIT

for _ in $(seq 1 50); do
  if curl -fsS "${BASE_URL}/ping" >/dev/null 2>&1; then
    break
  fi
  sleep 0.1
done
curl -fsS "${BASE_URL}/ping" >/dev/null

echo "== Running macos_issues against live WebBit server (${BASE_URL}) =="
"${APP_BIN}" --url "${BASE_URL}" "${EXTRA_ARGS[@]}"
