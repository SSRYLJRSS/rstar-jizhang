#!/usr/bin/env python3
# Offline validator for Rstar rstar-account-init-v1 account initialization CSV.
# Pure Python 3.8+ standard library, zero network, zero subprocess, read-only.
# Mirrors crates/rstar-storage/src/account_init.rs parsing/validation/error codes.
# Requires a strict rstar-book-context.v1 JSON via --ledger-context.
# Exit codes: 0 valid, 1 format/row rejection, 2 usage/context/IO error.
# Issues only contain source line number, stable code, and desensitized reason.

import json
import os
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import ledger_common  # noqa: E402

FORMAT_VERSION = "rstar-account-init-v1"
FILE_MARKER = "#rstar-account-init-v1"
HEADER_LINE = "名称,类型,图标,币种,期初余额,信用卡额度,账单日,还款日,计入净资产"
HEADERS = (
    "名称",
    "类型",
    "图标",
    "币种",
    "期初余额",
    "信用卡额度",
    "账单日",
    "还款日",
    "计入净资产",
)
HEADER_COUNT = len(HEADERS)
MAX_FILE_BYTES = 64 * 1024 * 1024
MAX_DATA_ROWS = 2000
MAX_ISSUES = 200
CURRENCY_INVALID_CODE = "FX_ERR:currency_invalid"
IO_INVALID_CODE = "CSV_ERR:io"
CREDIT_CARD_KIND = 2
I64_MAX = (1 << 63) - 1
MAX_CONVERT_AMOUNT_CENTS = ledger_common.MAX_CONVERT_AMOUNT_CENTS

KIND_TOKENS = {
    "现金": 0,
    "储蓄卡": 1,
    "信用卡": 2,
    "净资产": 3,
    "投资": 4,
    "储值卡": 5,
    "虚拟": 6,
    "借款负债": 7,
}

ISSUE_REASONS = {
    "column_count": "数据行列数不等于 9",
    "account_name_invalid": "账户名称为空或包含非法字符",
    "account_dup_in_file": "文件内账户名称重复",
    "account_type_invalid": "账户类型不在允许范围",
    "account_icon_too_long": "图标超过 64 个字符",
    CURRENCY_INVALID_CODE: "币种仅支持当前账本主币",
    "account_opening_invalid": "期初余额格式非法或超出范围",
    "account_limit_invalid": "信用卡额度格式非法或超出范围",
    "account_field_not_allowed": "非信用卡账户不能填写额度或日期",
    "account_billing_date_invalid": "账单日必须为 0 或 1 到 31",
    "account_repay_date_invalid": "还款日必须为 0 或 1 到 31",
    "include_in_net_invalid": "计入净资产仅允许留空、是或否",
    "account_ambiguous": "当前账本存在多个同名存活账户",
}

# Rust str::trim removes Unicode White_Space; Python strip also removes 0x1c-0x1f.
RUST_WHITESPACE = (
    "\t\n\x0b\x0c\r \x85\xa0\u1680"
    "\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200a"
    "\u2028\u2029\u202f\u205f\u3000"
)


class _AccountInitFileError(Exception):
    def __init__(self, code, reason, line=0):
        Exception.__init__(self, reason)
        self.code = code
        self.reason = reason
        self.line = line


class _CsvParseError(Exception):
    def __init__(self, line, reason):
        Exception.__init__(self, reason)
        self.line = line
        self.reason = reason


def _trim(value):
    return value.strip(RUST_WHITESPACE)


def _is_ascii_digits(value):
    if value == "":
        return False
    for ch in value:
        if ch < "0" or ch > "9":
            return False
    return True


def _parse_i64_digits(value):
    # Rust i64::from_str accepts leading zeros and rejects overflow.
    trimmed = value.lstrip("0")
    if trimmed == "":
        trimmed = "0"
    if len(trimmed) > 19:
        return None
    parsed = int(trimmed)
    if parsed > I64_MAX:
        return None
    return parsed


def _ascii_lower(value):
    out = []
    for ch in value:
        code = ord(ch)
        if 65 <= code <= 90:
            out.append(chr(code + 32))
        else:
            out.append(ch)
    return "".join(out)


def _ascii_eq_ignore_case(left, right):
    return _ascii_lower(left) == _ascii_lower(right)


def parse_strict_amount_cents(raw, decimals):
    """Mirror tabular_import::parse_strict_amount_cents (non-negative, x100)."""
    if decimals != 0 and decimals != 2:
        return None
    text = _trim(raw)
    if text == "":
        return None
    dot = text.find(".")
    if dot >= 0:
        if decimals == 0:
            return None
        int_part = text[:dot]
        frac_part = text[dot + 1 :]
    else:
        int_part = text
        frac_part = None
    if not _is_ascii_digits(int_part):
        return None
    whole = _parse_i64_digits(int_part)
    if whole is None:
        return None
    if frac_part is None:
        frac = 0
    else:
        if len(frac_part) == 0 or len(frac_part) > 2 or not _is_ascii_digits(frac_part):
            return None
        if len(frac_part) == 1:
            frac = int(frac_part) * 10
        else:
            frac = int(frac_part)
    cents = whole * 100 + frac
    if cents < 0 or cents > MAX_CONVERT_AMOUNT_CENTS:
        return None
    return cents


def parse_opening_cents(raw, decimals):
    """Mirror account_init::parse_opening_cents (empty=0, optional leading '-')."""
    text = _trim(raw)
    if text == "":
        return 0
    negative = False
    if text.startswith("-"):
        negative = True
        body = text[1:]
    else:
        body = text
    if body == "" or body.startswith("-") or body.startswith("+"):
        return None
    cents = parse_strict_amount_cents(body, decimals)
    if cents is None:
        return None
    if negative:
        return -cents
    return cents


def parse_limit_cents(raw, decimals):
    text = _trim(raw)
    if text == "":
        return 0
    return parse_strict_amount_cents(text, decimals)


def parse_optional_day(raw):
    text = _trim(raw)
    if text == "":
        return 0
    if not _is_ascii_digits(text):
        return None
    value = _parse_i64_digits(text)
    if value is None:
        return None
    if value == 0 or (1 <= value <= 31):
        return value
    return None


def _parse_csv_records_raw(text):
    """Mirror csvio::parse_csv_records_raw byte-for-byte semantics."""
    if text.startswith("\ufeff"):
        text = text[1:]
    records = []
    current_row = []
    field = ""
    in_quotes = False
    field_started_quoted = False
    line_no = 1
    record_start_line = 1
    index = 0
    length = len(text)
    while index < length:
        ch = text[index]
        index += 1
        if in_quotes:
            if ch == '"':
                if index < length and text[index] == '"':
                    index += 1
                    field = field + '"'
                else:
                    in_quotes = False
            else:
                if ch == "\n":
                    line_no += 1
                elif ch == "\r":
                    if index < length and text[index] == "\n":
                        index += 1
                    line_no += 1
                    field = field + "\n"
                    continue
                field = field + ch
            continue
        if ch == '"':
            if field == "" and not field_started_quoted:
                in_quotes = True
                field_started_quoted = True
            else:
                raise _CsvParseError(line_no, "存在未转义引号")
        elif ch == ",":
            current_row.append(field)
            field = ""
            field_started_quoted = False
        elif ch == "\r":
            if index < length and text[index] == "\n":
                index += 1
            current_row.append(field)
            field = ""
            records.append((record_start_line, current_row))
            current_row = []
            field_started_quoted = False
            line_no += 1
            record_start_line = line_no
        elif ch == "\n":
            current_row.append(field)
            field = ""
            records.append((record_start_line, current_row))
            current_row = []
            field_started_quoted = False
            line_no += 1
            record_start_line = line_no
        else:
            if field_started_quoted:
                raise _CsvParseError(line_no, "引号闭合后存在多余字符")
            field = field + ch
    if in_quotes:
        raise _CsvParseError(record_start_line, "存在未闭合引号")
    if field != "" or len(current_row) != 0:
        current_row.append(field)
        records.append((record_start_line, current_row))
    return records


def _read_source_bytes(path):
    if not isinstance(path, str) or path == "":
        raise _AccountInitFileError(IO_INVALID_CODE, "读取账户初始化包失败")
    try:
        stat_result = os.stat(path)
    except OSError:
        raise _AccountInitFileError(IO_INVALID_CODE, "读取账户初始化包失败")
    if stat_result.st_size > MAX_FILE_BYTES:
        raise _AccountInitFileError(
            "CSV_ERR:too_many_rows", "账户初始化包超过 64 MiB 上限"
        )
    try:
        with open(path, "rb") as handle:
            data = handle.read()
    except OSError:
        raise _AccountInitFileError(IO_INVALID_CODE, "读取账户初始化包失败")
    if len(data) > MAX_FILE_BYTES:
        raise _AccountInitFileError(
            "CSV_ERR:too_many_rows", "账户初始化包超过 64 MiB 上限"
        )
    return data


def _parse_source_rows(data):
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        raise _AccountInitFileError(
            "CSV_ERR:invalid_utf8", "账户初始化包须为 UTF-8 编码"
        )
    try:
        records = _parse_csv_records_raw(text)
    except _CsvParseError as exc:
        raise _AccountInitFileError(
            "CSV_ERR:invalid_csv", "第 %d 行%s" % (exc.line, exc.reason), exc.line
        )
    non_empty = []
    for line, fields in records:
        if not all(_trim(cell) == "" for cell in fields):
            non_empty.append((line, fields))
    if len(non_empty) == 0:
        raise _AccountInitFileError(
            "CSV_ERR:invalid_header", "缺少 rstar-account-init-v1 标记"
        )
    _marker_line, marker = non_empty[0]
    if len(marker) == 1 and marker[0] == FILE_MARKER:
        pass
    elif len(marker) == 1 and marker[0].startswith("#rstar-account-init-"):
        raise _AccountInitFileError(
            "CSV_ERR:account_init_version_unsupported",
            "此账户初始化包版本需要新版 Rstar",
        )
    else:
        raise _AccountInitFileError(
            "CSV_ERR:invalid_header", "首行不是账户初始化包标记"
        )
    if len(non_empty) < 2:
        raise _AccountInitFileError(
            "CSV_ERR:invalid_header", "缺少账户初始化包表头"
        )
    _header_line, header = non_empty[1]
    if len(header) != HEADER_COUNT or tuple(header) != HEADERS:
        raise _AccountInitFileError(
            "CSV_ERR:invalid_header", "账户初始化包表头不匹配"
        )
    rows = []
    for line, fields in non_empty[2:]:
        if all(_trim(cell) == "" for cell in fields):
            continue
        if len(rows) >= MAX_DATA_ROWS:
            raise _AccountInitFileError(
                "CSV_ERR:too_many_rows", "账户初始化包数据行超过 2000 行上限"
            )
        rows.append((line, fields))
    return rows


def _parse_row_fields(cells, main_code, main_name, decimals):
    kind = KIND_TOKENS.get(_trim(cells[1]))
    if kind is None:
        return "account_type_invalid"
    icon = _trim(cells[2])
    if len(icon) > 64:
        return "account_icon_too_long"
    currency_raw = _trim(cells[3])
    if (
        currency_raw != ""
        and not _ascii_eq_ignore_case(currency_raw, main_code)
        and currency_raw != main_name
    ):
        return CURRENCY_INVALID_CODE
    if parse_opening_cents(cells[4], decimals) is None:
        return "account_opening_invalid"
    limit = parse_limit_cents(cells[5], decimals)
    if limit is None:
        return "account_limit_invalid"
    billing = parse_optional_day(cells[6])
    if billing is None:
        return "account_billing_date_invalid"
    repay = parse_optional_day(cells[7])
    if repay is None:
        return "account_repay_date_invalid"
    if kind != CREDIT_CARD_KIND and (limit != 0 or billing != 0 or repay != 0):
        return "account_field_not_allowed"
    include_in_net = _trim(cells[8])
    if include_in_net not in ("", "是", "否"):
        return "include_in_net_invalid"
    return None


def _issue(line, code):
    return {
        "line": line,
        "code": code,
        "reason": ISSUE_REASONS.get(code, "账户行校验失败"),
    }


def _payload(ok, total, valid_rows, invalid_rows, issues):
    return {
        "ok": bool(ok),
        "format_version": FORMAT_VERSION,
        "total": total,
        "valid_rows": valid_rows,
        "invalid_rows": invalid_rows,
        "issues": issues,
    }


def _failure(code, detail):
    return _payload(False, 0, 0, 0, [{"line": 0, "code": code, "reason": detail}])


def validate_account_init_file(path, ledger_ctx):
    """Validate an account init CSV against a normalized strict context."""
    base_code = ledger_ctx["base_code"]
    base_entry = ledger_ctx["currencies_by_code"].get(base_code)
    if base_entry is None:
        return _failure("currency_unknown", "base_currency must be listed in currencies")
    base_name = base_entry["name"]
    decimals = ledger_ctx["base_decimals"]
    try:
        data = _read_source_bytes(path)
        rows = _parse_source_rows(data)
    except _AccountInitFileError as exc:
        return _payload(
            False,
            0,
            0,
            0,
            [{"line": exc.line, "code": exc.code, "reason": exc.reason}],
        )
    issues = []
    invalid_rows = 0
    valid_rows = 0
    seen_names = set()
    for line, cells in rows:
        if len(cells) != HEADER_COUNT:
            if len(issues) < MAX_ISSUES:
                issues.append(_issue(line, "column_count"))
            invalid_rows += 1
            continue
        name = _trim(cells[0])
        if name == "" or "\x00" in name:
            if len(issues) < MAX_ISSUES:
                issues.append(_issue(line, "account_name_invalid"))
            invalid_rows += 1
            continue
        if name in seen_names:
            if len(issues) < MAX_ISSUES:
                issues.append(_issue(line, "account_dup_in_file"))
            invalid_rows += 1
            continue
        seen_names.add(name)
        code = _parse_row_fields(cells, base_code, base_name, decimals)
        if code is not None:
            if len(issues) < MAX_ISSUES:
                issues.append(_issue(line, code))
            invalid_rows += 1
            continue
        valid_rows += 1
    return _payload(invalid_rows == 0, len(rows), valid_rows, invalid_rows, issues)


def _print_usage(stream):
    stream.write(
        "usage: validate_account_init.py <rstar-account-init-v1.csv> "
        "--ledger-context <ctx.json> [--json]\n"
    )


def _emit_json(payload):
    line = json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n"
    stream = sys.stdout
    buffer = getattr(stream, "buffer", None)
    if buffer is not None:
        # JSON consumers expect UTF-8 even when Windows pipes default to a locale code page.
        buffer.write(line.encode("utf-8"))
        stream.flush()
    else:
        stream.write(line)


def _emit_text(payload):
    if payload["ok"]:
        sys.stdout.write(
            "OK %s total=%d valid_rows=%d invalid_rows=%d\n"
            % (
                payload["format_version"],
                payload["total"],
                payload["valid_rows"],
                payload["invalid_rows"],
            )
        )
        return
    for issue in payload["issues"]:
        sys.stderr.write(
            "ERROR line=%d %s: %s\n"
            % (issue["line"], issue["code"], issue["reason"])
        )


def _parse_args(argv):
    opts = {
        "input": None,
        "json": False,
        "ledger_context": None,
        "book_base": None,
        "book_decimals": None,
    }
    index = 0
    while index < len(argv):
        arg = argv[index]
        if arg in ("-h", "--help"):
            return "HELP", None
        if arg == "--json":
            opts["json"] = True
            index += 1
        elif arg == "--ledger-context":
            if index + 1 >= len(argv):
                return None, "missing value for --ledger-context"
            if opts["ledger_context"] is not None:
                return None, "duplicate option --ledger-context"
            opts["ledger_context"] = argv[index + 1]
            index += 2
        elif arg == "--book-base":
            if index + 1 >= len(argv):
                return None, "missing value for --book-base"
            opts["book_base"] = argv[index + 1]
            index += 2
        elif arg == "--book-decimals":
            if index + 1 >= len(argv):
                return None, "missing value for --book-decimals"
            raw_decimals = argv[index + 1]
            if raw_decimals not in ("0", "2"):
                return None, "--book-decimals must be 0 or 2"
            opts["book_decimals"] = int(raw_decimals, 10)
            index += 2
        elif arg.startswith("-"):
            return None, "unknown option"
        else:
            if opts["input"] is not None:
                return None, "unexpected extra positional argument"
            opts["input"] = arg
            index += 1
    return opts, None


def _exit_code(result):
    if result["ok"]:
        return 0
    if any(issue.get("code") == IO_INVALID_CODE for issue in result["issues"]):
        # File-open/read failures are IO errors (exit 2), not row violations.
        return 2
    return 1


def main(argv):
    opts, error = _parse_args(argv)
    if opts == "HELP":
        _print_usage(sys.stdout)
        return 0
    if error is not None:
        sys.stderr.write("error: " + error + "\n")
        _print_usage(sys.stderr)
        return 2
    as_json = opts["json"]
    if not opts["ledger_context"]:
        payload = _failure("context_required", "missing required --ledger-context")
        if as_json:
            _emit_json(payload)
        else:
            sys.stderr.write(
                "error: context_required: missing required --ledger-context\n"
            )
            _print_usage(sys.stderr)
        return 2
    if opts["book_base"] is not None or opts["book_decimals"] is not None:
        payload = _failure(
            "context_option_conflict",
            "--book-base and --book-decimals cannot be used with strict --ledger-context",
        )
        if as_json:
            _emit_json(payload)
        else:
            sys.stderr.write(
                "error: context_option_conflict: --book-base and --book-decimals "
                "cannot be used with strict --ledger-context\n"
            )
        return 2
    if opts["input"] is None:
        sys.stderr.write("error: missing input file path\n")
        _print_usage(sys.stderr)
        return 2
    try:
        ledger_ctx = ledger_common.load_strict_context(opts["ledger_context"])
    except ledger_common.LedgerIOError as exc:
        payload = _failure(exc.code, exc.detail)
        if as_json:
            _emit_json(payload)
        else:
            sys.stderr.write("error: %s: %s\n" % (exc.code, exc.detail))
        return 2
    result = validate_account_init_file(opts["input"], ledger_ctx)
    if as_json:
        _emit_json(result)
    else:
        _emit_text(result)
    return _exit_code(result)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
