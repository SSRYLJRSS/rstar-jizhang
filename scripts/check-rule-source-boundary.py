#!/usr/bin/env python3
"""V2-7 / ADR-0101 rule-source boundary guard.

Asserts that the deleted built-in and v1 rule engines stay deleted from the
Rust and Dart rule sources, and that the shrunken candidate structs carry no
`builtin` field. Standard library only; no repo writes.
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SCAN_ROOTS = (
    REPO_ROOT / "crates" / "rstar-autoparse" / "src",
    REPO_ROOT / "crates" / "rstar-bridge" / "src",
)
DART_AUTO_ROOT = REPO_ROOT / "app" / "lib" / "src" / "pages" / "auto"
REMOVED_MODULES = (
    REPO_ROOT / "crates" / "rstar-autoparse" / "src" / "alipay.rs",
    REPO_ROOT / "crates" / "rstar-autoparse" / "src" / "wechat.rs",
    REPO_ROOT / "crates" / "rstar-autoparse" / "src" / "others.rs",
    REPO_ROOT / "crates" / "rstar-autoparse" / "src" / "v1export.rs",
    REPO_ROOT / "crates" / "rstar-autoparse" / "src" / "v1rules.rs",
)
LIB_RS = REPO_ROOT / "crates" / "rstar-autoparse" / "src" / "lib.rs"

FORBIDDEN = (
    (
        "removed built-in rule symbol",
        re.compile(
            r"\b(?:OCR_RULES|OcrRule|RuleMeta|VersionSpec|export_builtin_v1_json"
            r"|version_dto_builtin|builtin_scene_effective_modes|builtin_scene_declares_mode"
            r"|is_builtin_scene_id|builtin_only)\b"
        ),
    ),
    (
        "removed built-in parse entry",
        re.compile(
            r"\b(?:parse_with_rules|parse_with_overrides|parse_notification"
            r"|parse_notification_with_overrides|parse_ocr|parse_ocr_with_overrides"
            r"|candidates\.builtin)\b"
        ),
    ),
    (
        "removed *_builtin entry",
        re.compile(r"\b(?:parse_notification_builtin|parse_ocr_builtin_with_rules)\b"),
    ),
    (
        "removed crate-level parse entry",
        re.compile(r"rstar_autoparse::(?:parse|parse_notification|parse_ocr)\s*\("),
    ),
    (
        "removed v1 runtime",
        re.compile(
            r"\b(?:V1RulePack|compile_pack_v1_legacy|_validateV1|kEngineV1"
            r"|parseSubscriptionPackV1Legacy)\b|v1rules\.rs"
        ),
    ),
)
LIB_PARSE_DEF = re.compile(
    r"(?m)^\s*pub\s+fn\s+parse\s*\(\s*input:\s*PageInput\b"
)
CANDIDATE_NAMES = ("RuleCandidates", "OcrCandidates")
CANDIDATE_BUILTIN_FIELD = re.compile(r"\bbuiltin\s*:")
CANDIDATE_NAME = re.compile(r"\b(?:RuleCandidates|OcrCandidates)\b")


def find_matching_brace(text: str, open_idx: int) -> int | None:
    """Return index of the `}` matching `text[open_idx] == '{'` (skipping strings/comments)."""
    depth = 0
    i = open_idx
    n = len(text)
    while i < n:
        ch = text[i]
        nxt = text[i + 1] if i + 1 < n else ""
        if ch == "/" and nxt == "/":
            end = text.find("\n", i + 2)
            i = n if end < 0 else end + 1
            continue
        if ch == "/" and nxt == "*":
            end = text.find("*/", i + 2)
            i = n if end < 0 else end + 2
            continue
        if ch == '"':
            i += 1
            while i < n:
                if text[i] == "\\":
                    i += 2
                    continue
                if text[i] == '"':
                    break
                i += 1
            i += 1
            continue
        if ch == "'":
            # Lifetime ('a) vs char literal ('{' / '\n').
            if i + 1 < n and text[i + 1] == "\\":
                end = text.find("'", i + 2)
                i = n if end < 0 else end + 1
                continue
            if i + 2 < n and text[i + 2] == "'":
                i += 3
                continue
            i += 1
            continue
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return i
        i += 1
    return None


def line_of(text: str, index: int) -> int:
    return text.count("\n", 0, index) + 1


def scan_text(path: Path, text: str) -> list[str]:
    rel = path.relative_to(REPO_ROOT).as_posix() if path.is_relative_to(REPO_ROOT) else str(path)
    hits: list[str] = []
    labels: dict[re.Pattern[str], str] = {}
    for label, pattern in FORBIDDEN:
        labels[pattern] = label
        for match in pattern.finditer(text):
            hits.append(
                f"{rel}:{line_of(text, match.start())}: {label}: {match.group(0)!r}"
            )
    if path.resolve() == LIB_RS.resolve():
        for match in LIB_PARSE_DEF.finditer(text):
            hits.append(
                f"{rel}:{line_of(text, match.start())}: removed lib.rs parse entry: "
                f"{match.group(0).strip()!r}"
            )
    for name_match in CANDIDATE_NAME.finditer(text):
        # Locate the opening brace that starts this candidate struct definition/literal.
        j = name_match.end()
        brace = None
        limit = min(len(text), j + 160)
        while j < limit:
            ch = text[j]
            if ch == "{":
                brace = j
                break
            if ch in ";}":
                break
            j += 1
        if brace is None:
            continue
        close = find_matching_brace(text, brace)
        if close is None:
            continue
        body = text[brace + 1 : close]
        for field in CANDIDATE_BUILTIN_FIELD.finditer(body):
            abs_idx = brace + 1 + field.start()
            hits.append(
                f"{rel}:{line_of(text, abs_idx)}: candidate struct exposes builtin field: "
                f"{name_match.group(0)} {field.group(0).strip()!r}"
            )
    return hits


def collect_default_files() -> list[Path]:
    files: list[Path] = []
    for root in SCAN_ROOTS:
        files.extend(sorted(root.rglob("*.rs")))
    files.extend(sorted(DART_AUTO_ROOT.rglob("*.dart")))
    return files


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--paths",
        nargs="*",
        default=None,
        help="explicit files to scan (dry-run); skips default roots and removed-module check",
    )
    args = parser.parse_args(argv)

    problems: list[str] = []
    if args.paths is None:
        for removed in REMOVED_MODULES:
            if removed.exists():
                rel = removed.relative_to(REPO_ROOT).as_posix()
                problems.append(f"{rel}: removed built-in module still exists")
        files = collect_default_files()
    else:
        files = [Path(p) for p in args.paths]
        missing = [str(p) for p in files if not p.is_file()]
        if missing:
            print(f"rule-source boundary: missing paths: {', '.join(missing)}", file=sys.stderr)
            return 2

    matches = 0
    for path in files:
        text = path.read_text(encoding="utf-8")
        hits = scan_text(path, text)
        for hit in hits:
            print(hit)
        matches += len(hits)

    for problem in problems:
        print(problem)
    total_problems = matches + len(problems)
    print(f"rule-source boundary: {len(files)} files, {matches} matches")
    return 0 if total_problems == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
