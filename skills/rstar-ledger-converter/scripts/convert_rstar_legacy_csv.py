#!/usr/bin/env python3
# Fixed adapter for legacy Rstar CSV exports (v4 / v1 / v2 / v3) to the
# frozen standard-ledger-v1 18-column table.
#
# Evidence in this repository: legacy header vectors in
# crates/rstar-storage/tests/s59_v12.rs and test-vectors/validation-cases.json,
# ADR-0081 §12/§13, and the synthetic fixtures under examples/legacy-fixtures/.
# Source headers must match one exact adapter version fingerprint; mismatches
# never fall through to generic mapping. User confirmation via the interactive
# confirm subcommand is required before run/verify; no float, no network, no
# subprocess, and outputs are deterministic standard-ledger-v1 18 columns.

import os
import re
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import ledger_common as lc  # noqa: E402
import convert_legacy_common as common  # noqa: E402

ADAPTER_ID = "legacy-rstar-csv"
ADAPTER_VERSION = "1.0.0"
MAX_SOURCE_BYTES = lc.MAX_CSV_BYTES

HEADERS = {
    "v4": tuple(lc.LEGACY_CSV_V4_HEADER),
    "v1": tuple(lc.LEGACY_CSV_V1_HEADER),
    "v2": tuple(lc.LEGACY_CSV_V2_HEADER),
    "v3": tuple(lc.LEGACY_CSV_V3_HEADER),
}
HEADER_FINGERPRINTS = {
    "v4": "4977f2e7f13f0177fed63b11bbfbdec621ece6d8f132d52dac6c68a41d39a387",
    "v1": "d87846b675bdc741adf7888836c02c34eb2493b812cb847595e3e5140724a17f",
    "v2": "3513a94134704d2e6af07b44744e4c2962de5471b6cba8bcf2884bb05da0e3ff",
    "v3": "edfa0ffe21c1cc1b7cae983a3b98a5fee3f49800043f7d20a8b01c745a258964",
}
VERSION_ORDER = ("v4", "v1", "v2", "v3")
WATCHED_COLUMNS = {
    "v4": ("图片",),
    "v1": ("图片", "角色", "标签", "商家"),
    "v2": ("图片", "角色", "标签", "商家"),
    "v3": ("图片", "角色", "标签", "商家", "汇率日期", "汇率来源"),
}
REFUND_CLUE_KEYWORDS = ("退款", "退回", "退单", "差额", "冲销", "refund")
REFUND_SKIP_CHOICE = "排除该行（reason=refund）"
REFUND_KEEP_CHOICE = "按普通收支导入（用户已核对不是退款/差额）"
V1_PROVIDE_CHOICE = "提供基准金额、原币金额与汇率x1000后导入"
V1_SKIP_CHOICE = "跳过该行（reason=user_excluded）"
V3_RATE_CONFIRM_CHOICE = "确认按 half-up 整数规则换算 汇率e8→汇率x1000"
DROPPED_IGNORE_CHOICE = "确认忽略这些旧列数据（仅记录列名与非空计数）"

HHMM_RE = re.compile(r"^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}$", re.ASCII)
UINT_RE = re.compile(r"^[0-9]+$", re.ASCII)


def _classify_header_mismatch(header):
    best_version = None
    best_overlap = -1
    for version in VERSION_ORDER:
        expected = HEADERS[version]
        overlap = len(set(header) & set(expected))
        if overlap > best_overlap:
            best_overlap = overlap
            best_version = version
    if best_version is None or best_overlap <= 0:
        return "adapter_unknown_version", "source header does not match any known legacy Rstar CSV version"
    expected = HEADERS[best_version]
    if len(header) < len(expected):
        return "adapter_missing_header", "source header is missing columns for legacy Rstar CSV " + best_version
    if len(header) > len(expected):
        return "adapter_unexpected_header", "source header has extra columns for legacy Rstar CSV " + best_version
    return "adapter_header_mismatch", "source header differs from legacy Rstar CSV " + best_version


def _select_version(header, version_override):
    actual_sha = lc.canonical_header_sha256(header)
    if version_override is not None:
        if version_override not in HEADERS:
            raise lc.LedgerIOError("adapter_unknown_version", "unknown legacy Rstar CSV adapter version")
        if header != HEADERS[version_override] or actual_sha != HEADER_FINGERPRINTS[version_override]:
            raise lc.LedgerIOError("adapter_header_mismatch", "source header does not match requested legacy Rstar CSV version")
        return version_override, actual_sha
    for version in VERSION_ORDER:
        if header == HEADERS[version]:
            if actual_sha != HEADER_FINGERPRINTS[version]:
                raise lc.LedgerIOError("adapter_header_mismatch", "legacy Rstar CSV header fingerprint mismatch")
            return version, actual_sha
    code, detail = _classify_header_mismatch(header)
    raise lc.LedgerIOError(code, detail)


def _resolve_currency(raw, ledger_ctx):
    entry, error_code = lc._resolve_currency(raw, ledger_ctx)
    if error_code is not None:
        raise lc.LedgerIOError(error_code, "source currency is unknown, disabled, or has unsupported decimals")
    return entry


def _normalize_datetime(raw):
    formatted, status = lc.normalize_source_datetime(raw)
    if status == "ok":
        return formatted
    if status == "ambiguous":
        raise lc.LedgerIOError(
            "needs_user_confirmation",
            "legacy source date is missing time or ambiguous; ask user to confirm date/time before converting",
        )
    return raw.strip()


def _clean_amount(raw):
    text = lc.normalize_amount_text(
        raw,
        lc.DEFAULT_AMOUNT_CURRENCY_SYMBOLS,
        strip_thousands=True,
    )
    if text.startswith("-"):
        raise lc.LedgerIOError(
            "needs_user_confirmation",
            "legacy source amount has a negative sign; ask user to confirm sign and type before converting",
        )
    if text.startswith("+"):
        text = text[1:].strip()
    return text


def _clean_confirmed_amount(raw):
    text = lc.normalize_amount_text(
        raw,
        lc.DEFAULT_AMOUNT_CURRENCY_SYMBOLS,
        strip_thousands=True,
    )
    if text.startswith(("+", "-")):
        raise lc.LedgerIOError("adapter_confirmation_invalid", "confirmed amount values must be non-negative")
    return text


def _is_refund_clue(remark):
    folded = remark.casefold()
    for keyword in REFUND_CLUE_KEYWORDS:
        if keyword.casefold() in folded:
            return True
    return False


def _ensure_amounts_equal(first, second, decimals):
    first_cents, first_error = lc.parse_decimal_cents(_clean_amount(first), decimals)
    second_cents, second_error = lc.parse_decimal_cents(_clean_amount(second), decimals)
    if first_error is not None or second_error is not None:
        raise lc.LedgerIOError("adapter_row_invalid", "legacy row amount fields are malformed")
    if first_cents != second_cents:
        raise lc.LedgerIOError("adapter_row_invalid", "legacy row amount fields disagree")


def _v3_rate_to_x1000(raw):
    text = lc.normalize_fullwidth_ascii(raw).strip()
    if text == "" or not UINT_RE.match(text):
        raise lc.LedgerIOError("rate_invalid", "legacy v3 rate_e8 must be a non-negative integer")
    value = int(text, 10)
    if value < 1 or value > lc.MAX_RATE_E8:
        raise lc.LedgerIOError("rate_invalid", "legacy v3 rate_e8 is out of range")
    rate_x1000 = lc.round_div_half_up_pos(value, 100000)
    if rate_x1000 < 0 or rate_x1000 > lc.MAX_RATE_X1000:
        raise lc.LedgerIOError("rate_invalid", "converted legacy v3 rate_x1000 is out of range")
    return str(rate_x1000)


def load_source(path, source_raw, context_raw, ledger_ctx, version_override):
    if not isinstance(path, str) or not path.lower().endswith(".csv"):
        raise lc.LedgerIOError("unsupported_extension", "legacy Rstar CSV adapter requires a .csv source file")
    header, raw_rows = lc.read_csv_bytes(source_raw)
    version, header_sha = _select_version(header, version_override)
    col = {}
    for index, name in enumerate(header):
        col[name] = index
    currency_key = "币种代码" if version == "v3" else "币种"
    watched = WATCHED_COLUMNS[version]
    dropped_counts = {}
    for name in watched:
        dropped_counts[name] = 0
    for row_num, cells in raw_rows:
        if len(cells) != len(header):
            raise lc.LedgerIOError(
                "column_count_mismatch",
                "source row %d has %d columns, expected %d" % (row_num, len(cells), len(header)),
            )
        for name in watched:
            if cells[col[name]].strip() != "":
                dropped_counts[name] += 1
    dropped_summary = []
    for name in watched:
        if dropped_counts[name] > 0:
            dropped_summary.append({"column": name, "non_empty_count": dropped_counts[name]})

    row_confirmations = []
    v3_snapshot_rows = []
    if version == "v3":
        for row_num, cells in raw_rows:
            if cells[col["原币金额"]].strip() != "" and cells[col["类型"]].strip() != "系统":
                v3_snapshot_rows.append(row_num)

    for row_num, cells in raw_rows:
        type_raw = cells[col["类型"]].strip()
        if type_raw == "系统":
            continue
        remark = cells[col["备注"]]
        if _is_refund_clue(remark):
            row_confirmations.append({
                "id": "refund-clue-row-%d" % row_num,
                "topic": "refund_or_adjustment_clue",
                "question": (
                    "源 CSV 第 %d 行备注疑似含退款/差额/冲销线索；仅凭备注不能当作普通收支导入，请选择处理方式："
                    % row_num
                ),
                "candidates": [REFUND_SKIP_CHOICE, REFUND_KEEP_CHOICE, common.CANCEL_CHOICE],
                "draft_choice": REFUND_SKIP_CHOICE,
            })
        if version == "v1":
            currency_raw = cells[col["币种"]].strip()
            if currency_raw != "":
                entry = _resolve_currency(currency_raw, ledger_ctx)
                if entry["code"] != ledger_ctx["base_code"]:
                    row_confirmations.append({
                        "id": "v1-foreign-row-%d" % row_num,
                        "topic": "v1_foreign_missing_base",
                        "question": (
                            "旧 Rstar CSV v1 第 %d 行是外币行（币种 %s），文件没有基准金额/原币金额/汇率列；"
                            "不能猜主币金额，请选择提供用户确认的数值、跳过或取消：" % (row_num, entry["code"])
                        ),
                        "candidates": [V1_PROVIDE_CHOICE, V1_SKIP_CHOICE, common.CANCEL_CHOICE],
                        "draft_choice": V1_PROVIDE_CHOICE,
                        "value_prompts": {
                            V1_PROVIDE_CHOICE: [
                                {"key": "base_amount", "prompt": "请输入用户确认的账本主币金额（如 71.23）："},
                                {"key": "orig_amount", "prompt": "请输入用户确认的原币金额（如 10.00）："},
                                {"key": "rate_x1000", "prompt": "请输入用户确认的汇率x1000整数（如 7123）："},
                            ]
                        },
                    })
        if version in ("v2", "v4", "v3"):
            currency_raw = cells[col[currency_key]].strip()
            if currency_raw != "":
                _resolve_currency(currency_raw, ledger_ctx)
        if version == "v3":
            rate_e8 = cells[col["汇率e8"]].strip()
            if cells[col["原币金额"]].strip() != "" and cells[col["类型"]].strip() != "系统":
                _v3_rate_to_x1000(rate_e8)

    confirmations = []
    if version == "v3" and v3_snapshot_rows:
        rows_text = ",".join(str(row_num) for row_num in v3_snapshot_rows)
        confirmations.append({
            "id": "v3-rate-e8-half-up",
            "topic": "v3_rate_e8_conversion",
            "question": (
                "旧 Rstar CSV v3 的外币快照行（源行 " + rows_text + "）只有 汇率e8；"
                "请确认是否按固定 half-up 整数规则换算为 汇率x1000 = (汇率e8 + 50000) // 100000？"
            ),
            "candidates": [V3_RATE_CONFIRM_CHOICE, common.CANCEL_CHOICE],
            "draft_choice": V3_RATE_CONFIRM_CHOICE,
        })
    confirmations.extend(row_confirmations)
    if dropped_summary:
        counts_text = "、".join(
            "%s(%d 行非空)" % (entry["column"], entry["non_empty_count"]) for entry in dropped_summary
        )
        confirmations.append({
            "id": "legacy-dropped-columns",
            "topic": "legacy_columns_not_in_standard_18",
            "question": (
                "旧 CSV 的这些列在源中有非空数据：" + counts_text +
                "；它们不随 standard-ledger-v1 的 18 列往返，请确认是否忽略（只在 receipt 记录列名与非空计数）？"
            ),
            "candidates": [DROPPED_IGNORE_CHOICE, common.CANCEL_CHOICE],
            "draft_choice": DROPPED_IGNORE_CHOICE,
        })

    plan_fields = {
        "source_version": version,
        "header_sha256": header_sha,
        "input_data_rows": len(raw_rows),
        "legacy_columns": list(watched),
        "confirmations": confirmations,
    }
    plan, plan_sha = common.finalize_plan(
        sys.modules[__name__], plan_fields, source_raw, context_raw, ledger_ctx
    )
    return {
        "header": header,
        "col": col,
        "version": version,
        "rows": raw_rows,
        "watched": watched,
        "dropped_summary": dropped_summary,
        "plan": plan,
        "plan_sha": plan_sha,
        "preview_lines": [
            "format: legacy Rstar CSV " + version,
            "target: standard-ledger-v1 18 columns (no v2 import key)",
        ],
        "preview_rows": [("row %d" % row_num, list(cells)) for row_num, cells in raw_rows],
    }


def convert(state, ledger_ctx, resolutions):
    version = state["version"]
    col = state["col"]
    rows = state["rows"]
    plan = state["plan"]
    plan_items = dict((item["id"], item) for item in plan["confirmations"])
    res_map = dict((res["id"], res) for res in resolutions)
    if "legacy-dropped-columns" in plan_items:
        dropped_res = res_map.get("legacy-dropped-columns")
        if dropped_res is None or dropped_res.get("choice") != DROPPED_IGNORE_CHOICE:
            raise lc.LedgerIOError("needs_user_confirmation", "dropped legacy columns require user confirmation")
    output_rows = []
    excluded = []
    currency_key = "币种代码" if version == "v3" else "币种"
    base_code = ledger_ctx["base_code"]
    for row_num, raw_cells in rows:
        if len(raw_cells) != len(state["header"]):
            raise lc.LedgerIOError("column_count_mismatch", "source row has wrong column count")
        cells = list(raw_cells)
        type_raw = cells[col["类型"]].strip()
        if type_raw == "系统":
            excluded.append({"source_unit": "main", "source_row": row_num, "reason": "system_row"})
            continue
        remark = cells[col["备注"]]
        clue_id = "refund-clue-row-%d" % row_num
        if clue_id in plan_items:
            clue_res = res_map.get(clue_id)
            if clue_res is None or clue_res.get("choice") == common.CANCEL_CHOICE:
                raise lc.LedgerIOError("needs_user_confirmation", "refund clue row requires user confirmation")
            if clue_res.get("choice") == REFUND_SKIP_CHOICE:
                excluded.append({"source_unit": "main", "source_row": row_num, "reason": "refund"})
                continue
            if clue_res.get("choice") != REFUND_KEEP_CHOICE:
                raise lc.LedgerIOError("needs_user_confirmation", "refund clue row requires user confirmation")
        out = [""] * len(lc.STANDARD_HEADERS)
        out[0] = type_raw
        out[1] = _normalize_datetime(cells[col["日期"]])
        out[2] = cells[col["大类"]].strip()
        out[3] = cells[col["小类"]].strip()
        if type_raw == "转账":
            out[2] = ""
            out[3] = ""
        out[5] = cells[col["账户"]].strip()
        out[6] = cells[col["账户2"]].strip()
        out[7] = cells[col["报销"]].strip()
        out[12] = remark
        currency_raw = cells[col[currency_key]].strip()
        entry = None
        if currency_raw != "":
            entry = _resolve_currency(currency_raw, ledger_ctx)
            out[13] = entry["code"]
        if version == "v1":
            old_amount = _clean_amount(cells[col["金额"]])
            if entry is None or entry["code"] == base_code:
                out[4] = old_amount
            else:
                item_id = "v1-foreign-row-%d" % row_num
                foreign_res = res_map.get(item_id)
                if foreign_res is None:
                    raise lc.LedgerIOError("needs_user_confirmation", "v1 foreign row requires user confirmation")
                choice = foreign_res.get("choice")
                if choice == V1_SKIP_CHOICE:
                    excluded.append({"source_unit": "main", "source_row": row_num, "reason": "user_excluded"})
                    continue
                if choice != V1_PROVIDE_CHOICE:
                    raise lc.LedgerIOError("needs_user_confirmation", "v1 foreign row requires user confirmation")
                values = foreign_res.get("values")
                if not isinstance(values, dict):
                    raise lc.LedgerIOError("adapter_confirmation_invalid", "v1 foreign values are missing")
                out[4] = _clean_confirmed_amount(values.get("base_amount", ""))
                out[16] = _clean_confirmed_amount(values.get("orig_amount", ""))
                out[17] = lc.normalize_fullwidth_ascii(values.get("rate_x1000", "")).strip()
                if out[4] == "" or out[16] == "" or out[17] == "":
                    raise lc.LedgerIOError("adapter_confirmation_invalid", "v1 foreign values are incomplete")
        elif version in ("v2", "v4"):
            orig_text = _clean_amount(cells[col["原币金额"]])
            base_text = _clean_amount(cells[col["基准金额"]])
            amount_text = _clean_amount(cells[col["金额"]])
            rate_text = lc.normalize_fullwidth_ascii(cells[col["汇率x1000"]]).strip()
            if orig_text != "":
                if amount_text != "" and entry is not None:
                    _ensure_amounts_equal(amount_text, orig_text, entry["decimals"])
                out[4] = base_text
                out[16] = orig_text
                out[17] = rate_text
            else:
                if amount_text != "" and base_text != "":
                    amount_cents, amount_err = lc.parse_decimal_cents(amount_text, ledger_ctx["base_decimals"])
                    base_cents, base_err = lc.parse_decimal_cents(base_text, ledger_ctx["base_decimals"])
                    if amount_err is None and base_err is None and amount_cents != base_cents:
                        raise lc.LedgerIOError("adapter_row_invalid", "legacy base row amount fields disagree")
                    out[4] = amount_text
                elif amount_text != "":
                    out[4] = amount_text
                else:
                    out[4] = base_text
                if rate_text != "" and rate_text != "1000":
                    raise lc.LedgerIOError("adapter_row_invalid", "legacy base row has a non-identity rate")
        elif version == "v3":
            orig_text = _clean_amount(cells[col["原币金额"]])
            base_text = _clean_amount(cells[col["基准金额"]])
            amount_text = _clean_amount(cells[col["金额"]])
            rate_e8_text = lc.normalize_fullwidth_ascii(cells[col["汇率e8"]]).strip()
            if orig_text != "":
                rate_res = res_map.get("v3-rate-e8-half-up")
                if rate_res is None or rate_res.get("choice") != V3_RATE_CONFIRM_CHOICE:
                    raise lc.LedgerIOError("needs_user_confirmation", "v3 rate_e8 conversion requires user confirmation")
                rate_x1000 = _v3_rate_to_x1000(rate_e8_text)
                if amount_text != "" and entry is not None:
                    _ensure_amounts_equal(amount_text, orig_text, entry["decimals"])
                out[4] = base_text
                out[16] = orig_text
                out[17] = rate_x1000
            else:
                if amount_text != "" and base_text != "":
                    amount_cents, amount_err = lc.parse_decimal_cents(amount_text, ledger_ctx["base_decimals"])
                    base_cents, base_err = lc.parse_decimal_cents(base_text, ledger_ctx["base_decimals"])
                    if amount_err is None and base_err is None and amount_cents != base_cents:
                        raise lc.LedgerIOError("adapter_row_invalid", "legacy base row amount fields disagree")
                    out[4] = amount_text
                elif amount_text != "":
                    out[4] = amount_text
                else:
                    out[4] = base_text
                if rate_e8_text != "" and rate_e8_text != "100000000":
                    raise lc.LedgerIOError("adapter_row_invalid", "legacy v3 base row has a non-identity rate_e8")
        output_rows.append(out)
    work_units = [{
        "unit": "main",
        "input_data_rows": len(rows),
        "output_data_rows": len(output_rows),
        "excluded_count": len(excluded),
        "excluded": excluded,
    }]
    return {
        "rows": output_rows,
        "work_units": work_units,
        "dropped_legacy_columns": state["dropped_summary"],
    }


class _Adapter:
    ADAPTER_ID = ADAPTER_ID
    ADAPTER_VERSION = ADAPTER_VERSION
    MAX_SOURCE_BYTES = MAX_SOURCE_BYTES

    @staticmethod
    def load_source(path, source_raw, context_raw, ledger_ctx, version_override):
        return load_source(path, source_raw, context_raw, ledger_ctx, version_override)

    @staticmethod
    def convert(state, ledger_ctx, resolutions):
        return convert(state, ledger_ctx, resolutions)


def main(argv):
    return common.adapter_main(_Adapter, argv)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
