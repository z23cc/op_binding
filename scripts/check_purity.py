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
"""

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
HEADLESS = ROOT / "headless"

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


def check_module_imports(failures: list[str]) -> None:
    body = strip_line_comments((ROOT / "moon.mod").read_text(encoding="utf-8"))
    block = re.search(r"import\s*\{(.*?)\}", body, flags=re.S)
    if block is None:
        return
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
    if failures:
        print("op_binding purity check FAILED:")
        for failure in failures:
            print(f"  - {failure}")
        return 1
    print(
        "op_binding purity check passed: "
        f"{len(manifest_files())} manifests clean, headless core free of "
        "core/html/mcp/nativebit, zero extern FFI."
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
