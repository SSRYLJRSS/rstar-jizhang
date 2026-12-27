#!/usr/bin/env python3
# Local interactive wizard that writes an rstar-book-context.v1 JSON file.
# Uses the same strict validator as every ledger/photo validation command.
# Pure Python 3.8+ standard library, zero network, zero subprocess.

import json
import os
import sys
import tempfile

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import ledger_common as lc  # noqa: E402

DEFAULT_NAMES = {
    "CNY": "人民币",
    "USD": "美元",
    "EUR": "欧元",
    "JPY": "日元",
    "VND": "越南盾",
    "GBP": "英镑",
    "HKD": "港币",
    "TWD": "新台币",
}


def _print_usage(stream):
    stream.write("usage: make_book_context.py --out <work/book-context.v1.json>\n")


def _parse_args(argv):
    opts = {"out": None}
    index = 0
    while index < len(argv):
        arg = argv[index]
        if arg in ("-h", "--help"):
            return "HELP", None
        if arg == "--out":
            if index + 1 >= len(argv):
                return None, "missing value for --out"
            if opts["out"] is not None:
                return None, "duplicate option --out"
            opts["out"] = argv[index + 1]
            index += 2
        else:
            return None, "unknown or unexpected argument"
    if not opts["out"]:
        return None, "missing required option --out"
    return opts, None


def _read_line(prompt):
    sys.stdout.write(prompt)
    sys.stdout.flush()
    return input().rstrip("\r\n")


def _parse_bool(raw, default):
    text = raw.strip().lower()
    if text == "":
        return default
    if text in ("1", "true", "yes", "y"):
        return True
    if text in ("0", "false", "no", "n"):
        return False
    raise ValueError("boolean must be true/false or 1/0")


def _wizard_context():
    base_raw = _read_line("主币 3 位 ISO 代码 [CNY]: ").strip().upper()
    base_code = base_raw or "CNY"
    default_decimals = lc.SUPPORTED_ISO_DECIMALS.get(base_code, 2)
    decimals_raw = _read_line("主币小数位 0 或 2 [%d]: " % default_decimals).strip()
    if decimals_raw == "":
        base_decimals = default_decimals
    elif decimals_raw in ("0", "2"):
        base_decimals = int(decimals_raw, 10)
    else:
        raise ValueError("base currency decimals must be 0 or 2")
    default_name = DEFAULT_NAMES.get(base_code, base_code)
    base_name = _read_line("主币名称 [%s]: " % default_name).strip() or default_name

    currencies = [{
        "code": base_code,
        "name": base_name,
        "decimals": base_decimals,
        "enabled": True,
        "deleted": False,
        "decimals_unknown": False,
    }]
    sys.stdout.write(
        "其他币种（每行：代码,名称,小数位[,enabled[,deleted[,decimals_unknown]]]；直接回车结束）:\n"
    )
    while True:
        line = _read_line("币种> ").strip()
        if line == "":
            break
        parts = [part.strip() for part in line.split(",")]
        if len(parts) < 3 or len(parts) > 6:
            raise ValueError("currency line must have 3 to 6 comma-separated fields")
        while len(parts) < 6:
            parts.append("")
        code = parts[0].upper()
        name = parts[1]
        try:
            decimals = int(parts[2], 10)
        except ValueError:
            raise ValueError("currency decimals must be an integer")
        currencies.append({
            "code": code,
            "name": name,
            "decimals": decimals,
            "enabled": _parse_bool(parts[3], True),
            "deleted": _parse_bool(parts[4], False),
            "decimals_unknown": _parse_bool(parts[5], False),
        })

    accounts = []
    sys.stdout.write("账户（每行一个存活账户名；直接回车结束）:\n")
    while True:
        line = _read_line("账户> ").strip()
        if line == "":
            break
        accounts.append(line)

    groups = {}
    sys.stdout.write("分类（每行：类型,大类,小类1;小类2；直接回车结束）:\n")
    while True:
        line = _read_line("分类> ").strip()
        if line == "":
            break
        parts = line.split(",", 2)
        if len(parts) < 2:
            raise ValueError("group line must be 类型,大类[,小类1;小类2]")
        type_name = parts[0].strip()
        group_name = parts[1].strip()
        cats_text = parts[2].strip() if len(parts) == 3 else ""
        cats = [cat.strip() for cat in cats_text.split(";") if cat.strip() != ""]
        type_groups = groups.setdefault(type_name, {})
        if group_name in type_groups:
            raise ValueError("duplicate group in wizard input")
        type_groups[group_name] = cats

    members = []
    sys.stdout.write("借贷成员（每行一个成员名；直接回车结束，空列表即直接回车）:\n")
    while True:
        line = _read_line("成员> ").strip()
        if line == "":
            break
        members.append(line)

    return {
        "schema": lc.BOOK_CONTEXT_SCHEMA,
        "base_currency": base_code,
        "currencies": currencies,
        "accounts": accounts,
        "members": members,
        "groups": groups,
    }


def _write_atomic(out_path, raw):
    parent = os.path.dirname(os.path.abspath(out_path)) or "."
    if parent and not os.path.isdir(parent):
        os.makedirs(parent)
    tmp_path = None
    try:
        tmp_fd, tmp_path = tempfile.mkstemp(prefix=".book-context-", suffix=".part", dir=parent)
        os.close(tmp_fd)
        with open(tmp_path, "wb") as handle:
            handle.write(raw)
        os.replace(tmp_path, out_path)
        tmp_path = None
    finally:
        if tmp_path is not None and os.path.exists(tmp_path):
            try:
                os.remove(tmp_path)
            except OSError:
                pass


def main(argv):
    opts, error = _parse_args(argv)
    if opts == "HELP":
        _print_usage(sys.stdout)
        return 0
    if error is not None:
        sys.stderr.write("error: " + error + "\n")
        _print_usage(sys.stderr)
        return 2
    try:
        context = _wizard_context()
    except EOFError:
        sys.stderr.write("error: input ended before context was complete\n")
        return 1
    except ValueError as exc:
        sys.stderr.write("error: " + str(exc) + "\n")
        return 1
    try:
        lc.validate_strict_context(context)
    except lc.LedgerIOError as exc:
        sys.stderr.write("error: %s: %s\n" % (exc.code, exc.detail))
        return 2
    raw = (json.dumps(context, ensure_ascii=False, indent=2) + "\n").encode("utf-8")
    try:
        _write_atomic(opts["out"], raw)
    except OSError:
        sys.stderr.write("error: cannot write context file\n")
        return 2
    sys.stdout.write(json.dumps({
        "ok": True,
        "mode": "strict_context",
        "deliverable": True,
        "out": os.path.basename(opts["out"]),
    }, ensure_ascii=False, separators=(",", ":")) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
