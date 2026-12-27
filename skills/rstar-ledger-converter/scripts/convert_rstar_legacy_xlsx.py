#!/usr/bin/env python3
# Fixed adapter for legacy Rstar six-sheet XLSX exports (sheets: 支出, 收入,
# 转账, 借贷, 应付, 应收; fixed 10-column header on every sheet) to the
# frozen standard-ledger-v1 18-column table.
#
# Evidence in this repository: ADR-0081 §12 and the synthetic fixtures under
# examples/legacy-fixtures/. The current baseline standard XLSX writer only
# emits the single-sheet 账单 table; this adapter reads the legacy six-sheet
# shape strictly from source bytes. Formulas, DTD/ENTITY, unsafe ZIP paths,
# encrypted/oversized archives, missing/extra/duplicate sheets and wrong or
# resized headers are rejected. Output is deterministic 18-column CSV/XLSX.

import io
import os
import re
import sys
import zipfile

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import ledger_common as lc  # noqa: E402
import convert_legacy_common as common  # noqa: E402
import zlib  # noqa: E402

ADAPTER_ID = "legacy-rstar-6sheet-xlsx"
ADAPTER_VERSION = "1.0.0"
MAX_SOURCE_BYTES = lc.MAX_XLSX_ZIP_BYTES
MAX_ZIP_ENTRIES = lc.MAX_XLSX_ZIP_ENTRIES

SHEET_ORDER = ("支出", "收入", "转账", "借贷", "应付", "应收")
SHEET_TYPES = {
    "支出": "支出",
    "收入": "收入",
    "转账": "转账",
    "借贷": "借贷",
    "应付": "应付款",
    "应收": "应收款",
}
SHEET_SLUGS = {
    "支出": "expense",
    "收入": "income",
    "转账": "transfer",
    "借贷": "loan",
    "应付": "payable",
    "应收": "receivable",
}
SHEET_HEADER = (
    "日期",
    "金额",
    "一级分类",
    "二级分类",
    "账户",
    "对方账户",
    "备注",
    "报销",
    "不计收支",
    "收付",
)
SHEET_HEADER_FINGERPRINT = (
    "8785a2faf1d2bc5ec0c7da55951493689d313a57e978bb17d82b1f975ccec2ad"
)
SHEET_HEADER_INDEX = {}
for _index, _name in enumerate(SHEET_HEADER):
    SHEET_HEADER_INDEX[_name] = _index

REFUND_CLUE_KEYWORDS = ("退款", "退回", "退单", "差额", "冲销", "refund")
REFUND_SKIP_CHOICE = "排除该行（reason=refund）"
REFUND_KEEP_CHOICE = "按普通收支导入（用户已核对不是退款/差额）"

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


def _is_refund_clue(remark):
    folded = remark.casefold()
    for keyword in REFUND_CLUE_KEYWORDS:
        if keyword.casefold() in folded:
            return True
    return False


def _header_error(header):
    expected_len = len(SHEET_HEADER)
    if len(header) < expected_len:
        return "adapter_missing_header", "legacy six-sheet XLSX header has fewer than 10 columns"
    if len(header) > expected_len:
        return "adapter_unexpected_header", "legacy six-sheet XLSX header has more than 10 columns"
    return "adapter_header_mismatch", "legacy six-sheet XLSX header does not match the fixed 10 columns"


def _parse_sheet(archive, target, budget, shared_strings, sheet_name, remaining_budget, date_styles, date1904):
    try:
        sheet_root = lc._read_zip_xml_bounded(archive, target, budget)
    except lc.LedgerIOError:
        raise
    except (zipfile.BadZipFile, RuntimeError, NotImplementedError, KeyError, ValueError, zlib.error, EOFError):
        raise lc.LedgerIOError("invalid_xlsx", "worksheet XML entry cannot be read")
    if sheet_root is None:
        raise lc.LedgerIOError("invalid_xlsx", "worksheet XML entry is missing")

    for elem in sheet_root.iter():
        if lc._local_tag(elem.tag) == "f":
            raise lc.LedgerIOError(
                "adapter_formula_not_allowed",
                "legacy six-sheet XLSX worksheet contains a formula cell",
            )

    header = None
    rows = []
    last_row_num = 0
    for elem in sheet_root.iter():
        if lc._local_tag(elem.tag) != "row":
            continue
        r_attr = elem.attrib.get("r", "")
        if r_attr and lc._UINT_RE.match(r_attr):
            row_num = int(r_attr, 10)
        else:
            row_num = last_row_num + 1
        if row_num <= 0 or row_num > lc.MAX_ROW_NUM:
            raise lc.LedgerIOError("invalid_xlsx", "worksheet row number out of bounds")
        last_row_num = row_num

        row_map = {}
        max_col = -1
        next_col = 0
        row_bytes = 0
        for cell_elem in elem:
            if lc._local_tag(cell_elem.tag) != "c":
                continue
            ref = cell_elem.attrib.get("r", "")
            if ref:
                match = lc._CELL_REF_RE.match(ref)
                if not match:
                    raise lc.LedgerIOError("invalid_xlsx", "invalid cell reference")
                col_idx = lc._col_index_from_letters(match.group(1))
            else:
                col_idx = next_col
            if col_idx < 0 or col_idx >= lc.MAX_COLS_SCAN:
                raise lc.LedgerIOError("invalid_xlsx", "worksheet column index out of bounds")
            next_col = col_idx + 1
            try:
                text = lc._extract_cell_text(cell_elem, shared_strings, date_styles, date1904)
            except lc.LedgerIOError:
                raise
            except (ValueError, TypeError, IndexError):
                raise lc.LedgerIOError("invalid_xlsx", "worksheet cell value cannot be read")
            if "\x00" in text:
                raise lc.LedgerIOError("invalid_char", "XLSX cell contains forbidden NUL byte")
            cell_bytes = len(text.encode("utf-8"))
            if cell_bytes > lc.MAX_FIELD_BYTES:
                raise lc.LedgerIOError("field_too_large", "XLSX cell exceeds 1 MiB UTF-8 byte limit")
            row_bytes += cell_bytes
            if row_bytes > lc.MAX_ROW_BYTES:
                raise lc.LedgerIOError("row_too_large", "XLSX row exceeds 4 MiB UTF-8 byte limit")
            row_map[col_idx] = text
            if col_idx > max_col:
                max_col = col_idx

        if max_col < 0:
            continue
        row_width = max_col + 1
        if header is None:
            header = tuple(row_map.get(i, "").strip() for i in range(row_width))
            if header != SHEET_HEADER:
                code, detail = _header_error(header)
                raise lc.LedgerIOError(code, detail + " (" + sheet_name + ")")
            if lc.canonical_header_sha256(header) != SHEET_HEADER_FINGERPRINT:
                raise lc.LedgerIOError(
                    "adapter_header_mismatch",
                    "legacy six-sheet XLSX header fingerprint mismatch",
                )
            continue

        if row_width > len(header):
            raise lc.LedgerIOError(
                "column_count_mismatch",
                "worksheet row has more than 10 columns (" + sheet_name + ")",
            )
        cells = [row_map.get(i, "") for i in range(len(header))]
        if all(cell == "" for cell in cells):
            continue
        rows.append((row_num, cells))
        if len(rows) > remaining_budget:
            raise lc.LedgerIOError("too_many_rows", "legacy six-sheet XLSX exceeds 50000 data row limit")

    if header is None:
        raise lc.LedgerIOError(
            "adapter_missing_header",
            "worksheet has no header row (" + sheet_name + ")",
        )
    return rows


def _read_legacy_workbook(source_raw):
    if len(source_raw) > lc.MAX_XLSX_ZIP_BYTES:
        raise lc.LedgerIOError("file_too_large", "XLSX file exceeds maximum size limit")
    if source_raw.startswith(b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1"):
        raise lc.LedgerIOError(
            "encrypted_file",
            "encrypted or legacy binary workbook is not supported; export plaintext XLSX/CSV locally",
        )
    try:
        archive = zipfile.ZipFile(io.BytesIO(source_raw), "r")
    except (zipfile.BadZipFile, zipfile.LargeZipFile, OSError, ValueError, EOFError):
        raise lc.LedgerIOError("invalid_xlsx", "input is not a valid XLSX zip archive")
    try:
        with archive:
            infos = archive.infolist()
            if len(infos) > MAX_ZIP_ENTRIES:
                raise lc.LedgerIOError(
                    "adapter_xlsx_too_many_entries",
                    "XLSX archive contains too many entries",
                )
            seen_names = set()
            for info in infos:
                lc._check_safe_zip_name(info.filename)
                if info.filename in seen_names:
                    raise lc.LedgerIOError(
                        "adapter_xlsx_duplicate_entry",
                        "XLSX archive contains duplicate entry names",
                    )
                seen_names.add(info.filename)
                if info.flag_bits & 0x1:
                    raise lc.LedgerIOError(
                        "adapter_xlsx_encrypted",
                        "XLSX archive contains encrypted entries",
                    )
                if info.compress_type not in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED):
                    raise lc.LedgerIOError(
                        "adapter_xlsx_unsupported_compression",
                        "XLSX archive uses an unsupported compression method",
                    )
                unix_mode = (info.external_attr >> 16) & 0o170000
                if unix_mode == 0o120000:
                    raise lc.LedgerIOError(
                        "unsafe_zip_entry",
                        "XLSX archive contains a symbolic link entry",
                    )
                if "externallinks/" in info.filename.lower():
                    raise lc.LedgerIOError(
                        "external_link_forbidden",
                        "XLSX external link part is not allowed",
                    )
            budget = [0]
            try:
                lc._scan_all_relationships(archive, budget)
                sheets, date1904 = lc._parse_workbook_sheets_and_meta(archive, budget)
            except lc.LedgerIOError:
                raise
            except (zipfile.BadZipFile, RuntimeError, NotImplementedError, KeyError, ValueError, zlib.error, EOFError):
                raise lc.LedgerIOError("invalid_xlsx", "workbook metadata cannot be read")
            if not sheets:
                raise lc.LedgerIOError("invalid_xlsx", "workbook contains no worksheets")
            names = [item[0] for item in sheets]
            if len(set(names)) != len(names):
                raise lc.LedgerIOError(
                    "adapter_duplicate_sheet",
                    "legacy six-sheet XLSX workbook contains duplicate sheet names",
                )
            name_set = set(names)
            required_set = set(SHEET_ORDER)
            missing = [name for name in SHEET_ORDER if name not in name_set]
            if missing:
                raise lc.LedgerIOError(
                    "adapter_missing_sheet",
                    "legacy six-sheet XLSX workbook is missing required sheet: " + missing[0],
                )
            extra = [name for name in names if name not in required_set]
            if extra:
                raise lc.LedgerIOError(
                    "adapter_unexpected_sheet",
                    "legacy six-sheet XLSX workbook has unexpected sheet: " + extra[0],
                )
            targets = {}
            for name, target in sheets:
                targets[name] = target
            try:
                shared_strings = lc._load_shared_strings(archive, budget)
                styles_root = lc._read_zip_xml_bounded(archive, "xl/styles.xml", budget)
                date_styles = lc._parse_styles_root(styles_root) if styles_root is not None else None
            except lc.LedgerIOError:
                raise
            except (zipfile.BadZipFile, RuntimeError, NotImplementedError, KeyError, ValueError, zlib.error, EOFError):
                raise lc.LedgerIOError("invalid_xlsx", "shared strings cannot be read")
            parsed = {}
            remaining = lc.MAX_DATA_ROWS
            for name in SHEET_ORDER:
                rows = _parse_sheet(
                    archive,
                    targets[name],
                    budget,
                    shared_strings,
                    name,
                    remaining,
                    date_styles,
                    date1904,
                )
                parsed[name] = rows
                remaining -= len(rows)
                if remaining < 0:
                    raise lc.LedgerIOError(
                        "too_many_rows",
                        "legacy six-sheet XLSX exceeds 50000 data row limit",
                    )
            return parsed
    except lc.LedgerIOError:
        raise
    except (zipfile.BadZipFile, zipfile.LargeZipFile, OSError, RuntimeError, NotImplementedError, ValueError, zlib.error, EOFError):
        raise lc.LedgerIOError("invalid_xlsx", "XLSX archive cannot be read safely")


def load_source(path, source_raw, context_raw, ledger_ctx, version_override):
    if not isinstance(path, str):
        raise lc.LedgerIOError("unsupported_extension", "legacy six-sheet XLSX adapter requires a .xlsx source file")
    lower = path.lower()
    if lower.endswith(".xls"):
        raise lc.LedgerIOError(
            "adapter_unsupported_xls",
            "binary .xls files are not supported; export .xlsx first",
        )
    if not lower.endswith(".xlsx"):
        raise lc.LedgerIOError(
            "unsupported_extension",
            "legacy six-sheet XLSX adapter requires a .xlsx source file",
        )
    if version_override is not None and version_override not in ("v1", "6sheet"):
        raise lc.LedgerIOError(
            "adapter_unknown_version",
            "unknown legacy six-sheet XLSX adapter version",
        )
    parsed = _read_legacy_workbook(source_raw)

    confirmations = []
    preview_rows = []
    total_rows = 0
    for sheet_name in SHEET_ORDER:
        rows = parsed[sheet_name]
        total_rows += len(rows)
        for row_num, cells in rows:
            preview_rows.append(("%s 行%d" % (sheet_name, row_num), list(cells)))
            remark = cells[SHEET_HEADER_INDEX["备注"]]
            if _is_refund_clue(remark):
                slug = SHEET_SLUGS[sheet_name]
                confirmations.append({
                    "id": "refund-clue-%s-row-%d" % (slug, row_num),
                    "topic": "refund_or_adjustment_clue",
                    "question": (
                        "旧 6 表 XLSX 工作表 %s 第 %d 行备注疑似含退款/差额/冲销线索；"
                        "仅凭备注不能当作普通收支导入，请选择处理方式："
                        % (sheet_name, row_num)
                    ),
                    "candidates": [REFUND_SKIP_CHOICE, REFUND_KEEP_CHOICE, common.CANCEL_CHOICE],
                    "draft_choice": REFUND_SKIP_CHOICE,
                })

    plan_fields = {
        "source_version": "6sheet",
        "header_sha256": SHEET_HEADER_FINGERPRINT,
        "input_data_rows": total_rows,
        "legacy_columns": [],
        "confirmations": confirmations,
    }
    plan, plan_sha = common.finalize_plan(
        sys.modules[__name__], plan_fields, source_raw, context_raw, ledger_ctx
    )
    return {
        "parsed": parsed,
        "plan": plan,
        "plan_sha": plan_sha,
        "preview_lines": [
            "format: legacy Rstar 6-sheet XLSX (支出/收入/转账/借贷/应付/应收)",
            "target: standard-ledger-v1 18 columns (no v2 import key)",
        ],
        "preview_rows": preview_rows,
    }


def convert(state, ledger_ctx, resolutions):
    plan = state["plan"]
    plan_items = dict((item["id"], item) for item in plan["confirmations"])
    res_map = dict((res["id"], res) for res in resolutions)
    output_rows = []
    work_units = []
    for sheet_name in SHEET_ORDER:
        rows = state["parsed"][sheet_name]
        sheet_output = []
        excluded = []
        for row_num, cells in rows:
            clue_id = "refund-clue-%s-row-%d" % (SHEET_SLUGS[sheet_name], row_num)
            if clue_id in plan_items:
                clue_res = res_map.get(clue_id)
                if clue_res is None:
                    raise lc.LedgerIOError(
                        "needs_user_confirmation",
                        "refund clue row requires user confirmation",
                    )
                choice = clue_res.get("choice")
                if choice == REFUND_SKIP_CHOICE:
                    excluded.append({
                        "source_unit": sheet_name,
                        "source_row": row_num,
                        "reason": "refund",
                    })
                    continue
                if choice != REFUND_KEEP_CHOICE:
                    raise lc.LedgerIOError(
                        "needs_user_confirmation",
                        "refund clue row requires user confirmation",
                    )
            out = [""] * len(lc.STANDARD_HEADERS)
            type_token = SHEET_TYPES[sheet_name]
            out[0] = type_token
            out[1] = _normalize_datetime(cells[SHEET_HEADER_INDEX["日期"]])
            out[2] = cells[SHEET_HEADER_INDEX["一级分类"]].strip()
            out[3] = cells[SHEET_HEADER_INDEX["二级分类"]].strip()
            if sheet_name == "转账":
                out[2] = ""
                out[3] = ""
            out[4] = _clean_amount(cells[SHEET_HEADER_INDEX["金额"]])
            out[5] = cells[SHEET_HEADER_INDEX["账户"]].strip()
            out[6] = cells[SHEET_HEADER_INDEX["对方账户"]].strip()
            out[7] = cells[SHEET_HEADER_INDEX["报销"]].strip()
            out[8] = cells[SHEET_HEADER_INDEX["不计收支"]].strip()
            if sheet_name in ("应付", "应收"):
                out[10] = cells[SHEET_HEADER_INDEX["收付"]].strip()
            out[12] = cells[SHEET_HEADER_INDEX["备注"]]
            sheet_output.append(out)
            output_rows.append(out)
        work_units.append({
            "unit": sheet_name,
            "input_data_rows": len(rows),
            "output_data_rows": len(sheet_output),
            "excluded_count": len(excluded),
            "excluded": excluded,
        })
    return {
        "rows": output_rows,
        "work_units": work_units,
        "dropped_legacy_columns": [],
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
