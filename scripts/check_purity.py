#!/usr/bin/env python3
"""Enforce the z23cc/op_binding dependency red lines.

1. `moon.mod` and every `moon.pkg` in this repository import nothing from
   `z23cc/webbit_browser`, `z23cc/webbit_native` or `moonbitlang/async`.
2. No `extern "js"` exists anywhere in this repository's MoonBit sources.
3. The headless state machine (`headless/`) stays free of `z23cc/webbit/core`,
   `z23cc/webbit/html`, `z23cc/webbit/mcp` and every `z23cc/nativebit` package:
   with `core` unimportable, the server's `StoredReplay` / `ReplayOutcome` /
   `BeginReplay` are not merely unmirrored but unnameable, and with `html` /
   `mcp` / `nativebit` out, the four-state core carries zero rendering or
   transport dependency for T6 to build on.
4. `moon.mod` declares no module dependency beyond `z23cc/webbit` and
   `z23cc/nativebit`.
5. The layer boundaries T6 builds on hold in the manifests, not just in review:
   `view/` carries no transport (no `webbit/core`, `webbit/http`, no NativeBit
   `platform/`), the portable `transport/` carries no UI (no NativeBit
   `element` / `base` / `engine`, no `platform/`), and `transport/macos` is the
   one package allowed to reach `platform/macos/http_client`.
6. `transport/macos` is the only target-restricted package, and the root facade
   does not import it: everything the facade re-exports must build on `native`,
   `js` and `wasm-gc`, or a portable host could not import it at all.
7. No package imports a layer above itself, in any import block -- `for "test"`
   and `for "wbtest"` included. A white-box test that reaches upward is the one
   way rule 3 can be satisfied in letter and broken in fact: `headless` importing
   `op_binding/view` would drag NativeBit into the headless test build without
   a single banned name appearing in `headless/moon.pkg`.
"""

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
HEADLESS = ROOT / "headless"
VIEW = ROOT / "view"
RUNTIME_BRIDGE = ROOT / "runtime_bridge"
TRANSPORT = ROOT / "transport"
TRANSPORT_MACOS = TRANSPORT / "macos"
TRANSPORT_WEB = TRANSPORT / "web"
EXAMPLES = ROOT / "examples"

BANNED_EVERYWHERE = (
    "z23cc/webbit_browser",
    "z23cc/webbit_native",
    "moonbitlang/async",
)

BANNED_IN_HEADLESS = (
    "z23cc/webbit/core",
    "z23cc/webbit/html",
    "z23cc/webbit/mcp",
    "z23cc/nativebit",
)

# The view renders; it never sends. Pulling the HTTP kernel or the server core
# in here is what would let a control reach a socket behind the state machine's
# back, and a platform package would pin the view to one target.
BANNED_IN_VIEW = (
    "z23cc/webbit/core",
    "z23cc/webbit/http",
    "z23cc/webbit/html",
    "z23cc/webbit/mcp",
    "z23cc/nativebit/http",
    "z23cc/nativebit/platform",
)

# The portable transport sends; it never renders. Keeping NativeBit's UI
# packages out is what keeps `FakeTransport` runs on `js` / `wasm-gc` a real
# proof of what the native adapter does.
BANNED_IN_TRANSPORT = (
    "z23cc/webbit/core",
    "z23cc/webbit/html",
    "z23cc/webbit/mcp",
    "z23cc/nativebit/element",
    "z23cc/nativebit/base",
    "z23cc/nativebit/engine",
    "z23cc/nativebit/platform",
)

PLATFORM_HTTP = "z23cc/nativebit/platform/macos/http_client"

SELF_MODULE = "z23cc/op_binding"

# What each layer is allowed to import from this module, in every import block.
# Most specific directory wins. A layer absent from this table -- the root
# facade -- may import anything beneath it.
LAYER_IMPORTS_BELOW: tuple[tuple[pathlib.Path, tuple[str, ...]], ...] = (
    (TRANSPORT_MACOS, (f"{SELF_MODULE}/headless", f"{SELF_MODULE}/transport")),
    (TRANSPORT_WEB, (f"{SELF_MODULE}/headless", f"{SELF_MODULE}/transport")),
    (RUNTIME_BRIDGE, (f"{SELF_MODULE}/headless", f"{SELF_MODULE}/transport")),
    (HEADLESS, ()),
    (VIEW, (f"{SELF_MODULE}/headless",)),
    (TRANSPORT, (f"{SELF_MODULE}/headless",)),
)

QUOTED = re.compile(r'"([^"]+)"')

ALLOWED_MODULE_IMPORTS = ("z23cc/webbit", "z23cc/nativebit")

SKIP_DIRS = {"_build", ".mooncakes", ".git", "__pycache__"}


def repo_files(*suffixes: str) -> list[pathlib.Path]:
    out: list[pathlib.Path] = []
    for path in ROOT.rglob("*"):
        if not path.is_file() or path.suffix not in suffixes:
            continue
        if SKIP_DIRS & set(path.relative_to(ROOT).parts):
            continue
        out.append(path)
    return sorted(out)


def manifest_files() -> list[pathlib.Path]:
    files = [ROOT / "moon.mod"]
    files.extend(p for p in repo_files(".pkg") if p.name == "moon.pkg")
    return [p for p in files if p.exists()]


def strip_line_comments(text: str) -> str:
    return "\n".join(re.sub(r"//.*", "", line) for line in text.splitlines())


def quoted_strings(text: str) -> list[str]:
    return re.findall(r'"((?:[^"\\]|\\.)*)"', text)


def mbt_source_outside_strings(text: str) -> str:
    """Blank out every double-quoted literal so a banned token inside a string
    (a test fixture, a doc example) is not mistaken for real code."""
    out: list[str] = []
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if text.startswith("//", i) or text.startswith("#|", i) or text.startswith("$|", i):
            nl = text.find("\n", i)
            if nl == -1:
                break
            out.append("\n")
            i = nl + 1
            continue
        if ch == "'":
            j = i + 1
            while j < n and text[j] != "'":
                j += 2 if text[j] == "\\" else 1
            out.append("''")
            i = j + 1
            continue
        if ch == '"':
            j = i + 1
            while j < n and text[j] != '"':
                j += 2 if text[j] == "\\" else 1
            out.append('""')
            i = j + 1
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def check_manifests(failures: list[str]) -> None:
    for path in manifest_files():
        rel = path.relative_to(ROOT)
        body = strip_line_comments(path.read_text(encoding="utf-8"))
        for banned in BANNED_EVERYWHERE:
            if banned in body:
                failures.append(f"{rel}: imports banned dependency {banned!r}")
        if path.is_relative_to(HEADLESS):
            for banned in BANNED_IN_HEADLESS:
                if banned in body:
                    failures.append(
                        f"{rel}: headless core must not import {banned!r}"
                    )
        if path.is_relative_to(VIEW):
            for banned in BANNED_IN_VIEW:
                if banned in body:
                    failures.append(
                        f"{rel}: the view layer must not import {banned!r}"
                    )
        if path.is_relative_to(TRANSPORT) and not path.is_relative_to(
            TRANSPORT_MACOS
        ):
            for banned in BANNED_IN_TRANSPORT:
                if banned in body:
                    failures.append(
                        f"{rel}: the portable transport must not import {banned!r}"
                    )
        if PLATFORM_HTTP in body and not path.is_relative_to(TRANSPORT_MACOS):
            failures.append(
                f"{rel}: only transport/macos may import {PLATFORM_HTTP!r}"
            )
        check_layering(path, rel, body, failures)


def check_layering(
    path: pathlib.Path,
    rel: pathlib.Path,
    body: str,
    failures: list[str],
) -> None:
    """No package imports a layer above itself, test blocks included."""
    for layer, allowed in LAYER_IMPORTS_BELOW:
        if not path.is_relative_to(layer):
            continue
        for name in QUOTED.findall(body):
            if name != SELF_MODULE and not name.startswith(f"{SELF_MODULE}/"):
                if layer == RUNTIME_BRIDGE and not name.startswith(
                    ("moonbitlang/core/", "z23cc/webbit/")
                ) and "/" in name:
                    failures.append(f"{rel}: runtime_bridge must not import {name!r}")
                continue
            if name not in allowed:
                failures.append(
                    f"{rel}: {layer.relative_to(ROOT)} must not import {name!r}"
                    " -- it sits at or above this layer"
                )
        return


def check_target_restrictions(failures: list[str]) -> None:
    """Only the native adapter may be target-restricted.

    Everything else -- the headless core, the view, the portable transport and
    the root facade -- must build on `native`, `js` and `wasm-gc`. A
    `supported_targets` line anywhere else would silently make the facade
    unimportable on a target it claims to support.
    """
    for path in manifest_files():
        if path.name != "moon.pkg":
            continue
        rel = path.relative_to(ROOT)
        body = strip_line_comments(path.read_text(encoding="utf-8"))
        restricted = "supported_targets" in body
        if path.is_relative_to(TRANSPORT_MACOS):
            matches = re.findall(r'supported_targets\s*=\s*"([^"]+)"', body)
            if not restricted or not matches:
                failures.append(
                    f"{rel}: the native adapter must declare "
                    '`supported_targets = "-all+native"`'
                )
            elif matches != ["-all+native"]:
                failures.append(
                    f"{rel}: the native adapter's `supported_targets` must be "
                    'exactly "-all+native"; a bare "+native" does not exclude '
                    "the other targets"
                )
        elif path.is_relative_to(EXAMPLES):
            # Standalone example hosts (e.g. a wasm-gc browser preview) may
            # restrict their own target without affecting the portable library.
            continue
        elif restricted:
            failures.append(
                f"{rel}: only transport/macos (and example hosts) may restrict "
                "targets; every other library package must build on native, js "
                "and wasm-gc"
            )


def check_facade_portability(failures: list[str]) -> None:
    """The root facade must not reach the native-only adapter."""
    body = strip_line_comments((ROOT / "moon.pkg").read_text(encoding="utf-8"))
    if "z23cc/op_binding/transport/macos" in body:
        failures.append(
            "moon.pkg: the root facade must not import "
            "'z23cc/op_binding/transport/macos'; it is native-only and would "
            "make the facade unbuildable on js and wasm-gc"
        )


def check_module_imports(failures: list[str]) -> None:
    body = strip_line_comments((ROOT / "moon.mod").read_text(encoding="utf-8"))
    for block in re.finditer(r"import\s*\{(.*?)\}", body, flags=re.S):
        for raw in quoted_strings(block.group(1)):
            name = raw.split("@", 1)[0]
            if name not in ALLOWED_MODULE_IMPORTS:
                failures.append(
                    f"moon.mod: unexpected module dependency {name!r}; "
                    f"allowed: {', '.join(ALLOWED_MODULE_IMPORTS)}"
                )


def check_no_extern_js(failures: list[str]) -> None:
    for path in repo_files(".mbt", ".mbti", ".mbtx"):
        code = mbt_source_outside_strings(path.read_text(encoding="utf-8"))
        if re.search(r'\bextern\s*""', code):
            failures.append(
                f"{path.relative_to(ROOT)}: contains an `extern \"...\"` FFI "
                "declaration; this repository is pure MoonBit"
            )


def main() -> int:
    failures: list[str] = []
    check_manifests(failures)
    check_module_imports(failures)
    check_no_extern_js(failures)
    check_target_restrictions(failures)
    check_facade_portability(failures)
    if failures:
        print("op_binding purity check FAILED:")
        for failure in failures:
            print(f"  - {failure}")
        return 1
    print(
        "op_binding purity check passed: "
        f"{len(manifest_files())} manifests clean, headless core free of "
        "core/html/mcp/nativebit, view free of transport, portable transport "
        "free of UI, no package importing a layer above itself, macOS adapter "
        "the only native-only package, zero extern FFI."
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
