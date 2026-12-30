#!/usr/bin/env python3
# Generate a synthetic Rstar fixture case that simulate_rule_pack.py can run.
# Python 3.8+ standard library only.
# Exit codes: 0 generated, 1 invalid input, 2 usage/IO/size limit.

import json
import os
import stat as stat_module
import sys

sys.dont_write_bytecode = True

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from rule_common import has_control_char  # noqa: E402
from rule_validate import is_valid_pkg_spec  # noqa: E402

USAGE = (
    "usage: make_fixture.py --mode <a11y|notice|ocr> --package <spec> "
    "--out <file|-> [--id <id>] [--activity <s>] [--version-name <s>] "
    "[--version-code <int>] [--now-ms <int>] [--hour <0-23>] "
    "[--utc-offset-ms <int>] [--ledger-currency <code>] [--text <text>]... "
    "[--expect <matched|no_match>] [--scene <scene-id>] [--template <name>]"
)
MAX_CASE_BYTES = 256 * 1024
MAX_TEXTS = 100
MAX_TEXT_CHARS = 2000


def write_stdout(text):
    data = (text + "\n").encode("utf-8")
    if hasattr(sys.stdout, "buffer"):
        sys.stdout.buffer.write(data)
        sys.stdout.buffer.flush()
    else:
        sys.stdout.write(text + "\n")


def write_stderr(text):
    data = (text + "\n").encode("utf-8")
    if hasattr(sys.stderr, "buffer"):
        sys.stderr.buffer.write(data)
        sys.stderr.buffer.flush()
    else:
        sys.stderr.write(text + "\n")


def parse_args(argv):
    options = {
        "mode": None,
        "package": None,
        "out": None,
        "id": None,
        "activity": "",
        "version_name": "1.0.0",
        "version_code": 100,
        "now_ms": 1767320400000,
        "hour": 12,
        "utc_offset_ms": 28800000,
        "ledger_currency": "CNY",
        "expect": None,
        "scene": None,
        "template": None,
    }
    texts = []
    index = 0
    while index < len(argv):
        arg = argv[index]
        if arg == "--text":
            if index + 1 >= len(argv):
                return options, texts, "missing value for --text"
            texts.append(argv[index + 1])
            index += 2
            continue
        value_options = {
            "--mode": "mode",
            "--package": "package",
            "--out": "out",
            "--id": "id",
            "--activity": "activity",
            "--version-name": "version_name",
            "--version-code": "version_code",
            "--now-ms": "now_ms",
            "--hour": "hour",
            "--utc-offset-ms": "utc_offset_ms",
            "--ledger-currency": "ledger_currency",
            "--expect": "expect",
            "--scene": "scene",
            "--template": "template",
        }
        if arg in value_options:
            key = value_options[arg]
            if index + 1 >= len(argv):
                return options, texts, "missing value for " + arg
            raw = argv[index + 1]
            if key in ("version_code", "now_ms", "hour", "utc_offset_ms"):
                try:
                    options[key] = int(raw, 10)
                except ValueError:
                    return options, texts, arg + " must be an integer"
            else:
                if key != "text" and options.get(key) is not None and key not in (
                    "activity",
                    "version_name",
                    "version_code",
                    "now_ms",
                    "hour",
                    "utc_offset_ms",
                    "ledger_currency",
                ):
                    return options, texts, "duplicate option " + arg
                options[key] = raw
            index += 2
            continue
        if arg.startswith("-"):
            return options, texts, "unknown option " + arg
        return options, texts, "unexpected argument " + arg
    if options["mode"] is None:
        return options, texts, "missing --mode"
    if options["package"] is None:
        return options, texts, "missing --package"
    if options["out"] is None:
        return options, texts, "missing --out"
    return options, texts, None


def default_texts(mode):
    if mode == "a11y":
        return ["支付成功", "¥12.34"]
    if mode == "notice":
        return ["支付通知", "支付成功 ¥12.34"]
    return ["账单详情", "支付成功", "¥12.34", "支付时间 2026-01-02 12:00:00"]


def default_id(out_path):
    if out_path == "-":
        return "synthetic.fixture"
    name = os.path.basename(out_path)
    if name.endswith(".case.json"):
        name = name[: -len(".case.json")]
    elif name.endswith(".json"):
        name = name[: -len(".json")]
    cleaned = []
    for ch in name:
        if ch.isalnum() or ch in "._-":
            cleaned.append(ch)
        else:
            cleaned.append("-")
    result = "".join(cleaned).strip("-")
    return result or "synthetic.fixture"


def build_case(options, texts):
    mode = options["mode"]
    package = options["package"]
    if mode not in ("a11y", "notice", "ocr"):
        raise ValueError("--mode must be a11y, notice or ocr")
    if not is_valid_pkg_spec(package) or package.endswith("."):
        raise ValueError("--package must be a valid exact package name")
    if options["hour"] < 0 or options["hour"] > 23:
        raise ValueError("--hour must be 0..23")
    if options["version_code"] < 0:
        raise ValueError("--version-code must be non-negative")
    if options["expect"] is not None and options["expect"] not in ("matched", "no_match"):
        raise ValueError("--expect must be matched or no_match")
    if options["ledger_currency"] in ("", None) or len(options["ledger_currency"]) != 3:
        raise ValueError("--ledger-currency must be a 3-letter currency code")
    for key in ("id", "activity", "version_name", "ledger_currency", "scene", "template"):
        value = options[key]
        if value is not None and has_control_char(value):
            raise ValueError("--" + key.replace("_", "-") + " contains control character")
    if len(texts) > MAX_TEXTS:
        raise ValueError("too many --text entries")
    for text in texts:
        if len(text) > MAX_TEXT_CHARS:
            raise ValueError("--text entry is too long")
        if has_control_char(text):
            raise ValueError("--text contains control character")

    chosen_texts = texts if texts else default_texts(mode)
    fixture = {
        "mode": mode,
        "package": package,
        "activity": "" if mode != "a11y" else options["activity"],
        "versionName": options["version_name"],
        "versionCode": options["version_code"],
        "nowMs": options["now_ms"],
        "hour": options["hour"],
        "utcOffsetMs": options["utc_offset_ms"],
        "ledgerCurrency": options["ledger_currency"],
        "texts": [],
        "lines": [],
    }
    if mode == "ocr":
        lines = []
        top = 0
        for text in chosen_texts:
            lines.append(
                {
                    "text": text,
                    "left": 0,
                    "top": top,
                    "right": 800,
                    "bottom": top + 32,
                    "confPermille": 900,
                }
            )
            top += 40
        fixture["lines"] = lines
    else:
        fixture["texts"] = list(chosen_texts)

    case = {
        "id": options["id"] if options["id"] else default_id(options["out"]),
        "synthetic": True,
    }
    if options["template"] is not None:
        case["template"] = options["template"]
    if options["scene"] is not None:
        case["scene"] = options["scene"]
    case["fixture"] = fixture
    case["overrides"] = {}
    if options["expect"] is not None:
        case["expect"] = {"outcome": options["expect"]}
    return case


def main(argv):
    options, texts, usage_error = parse_args(argv)
    if usage_error is not None:
        write_stderr("error: " + usage_error)
        write_stderr(USAGE)
        return 2
    try:
        case = build_case(options, texts)
    except ValueError as exc:
        write_stderr("error: " + str(exc))
        return 1

    data = (json.dumps(case, ensure_ascii=False, indent=2) + "\n").encode("utf-8")
    if len(data) > MAX_CASE_BYTES:
        write_stderr("error: generated fixture exceeds 256 KiB limit")
        return 2

    out_path = options["out"]
    if out_path == "-":
        if hasattr(sys.stdout, "buffer"):
            sys.stdout.buffer.write(data)
            sys.stdout.buffer.flush()
        else:
            sys.stdout.write(data.decode("utf-8"))
        return 0

    if os.path.exists(out_path):
        try:
            info = os.stat(out_path)
        except OSError:
            write_stderr("error: output path not readable")
            return 2
        if stat_module.S_ISDIR(info.st_mode):
            write_stderr("error: output path is a directory")
            return 2
    parent = os.path.dirname(os.path.abspath(out_path))
    try:
        if parent and not os.path.isdir(parent):
            os.makedirs(parent)
        with open(out_path, "wb") as handle:
            handle.write(data)
    except OSError:
        write_stderr("error: output file not writable")
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
