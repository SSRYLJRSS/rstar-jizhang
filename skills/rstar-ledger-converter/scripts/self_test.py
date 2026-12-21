#!/usr/bin/env python3
# Self-test for the Rstar standard-ledger-v1 conversion skill.
# Supports both repository root and packaged skill root layouts.
# Pure Python 3.8+ standard library. Zero network, zero third-party deps.
# Exit codes: 0 pass, 1 test failure, 2 usage/environment error.

import ast
import base64
import csv
import hashlib
import io
import json
import os
import shutil
import struct
import sys
import tempfile
import warnings
import zipfile
import zlib

sys.dont_write_bytecode = True

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, SCRIPT_DIR)

import csv_xlsx_convert  # noqa: E402
import ledger_common  # noqa: E402
import validate_ledger_table  # noqa: E402
import build_photo_package  # noqa: E402
import export_photo_package  # noqa: E402
import validate_photo_package  # noqa: E402

FORBIDDEN_IMPORTS = frozenset((
    "urllib",
    "http",
    "socket",
    "ssl",
    "ftplib",
    "smtplib",
    "subprocess",
    "requests",
    "httpx",
    "aiohttp",
    "openpyxl",
    "pandas",
    "xlrd",
    "xlwt",
    "xlsxwriter",
    "numpy",
))

MIN_VECTOR_COUNT = 25


class TestFailure(Exception):
    pass


def _assert(cond, msg):
    if not cond:
        raise TestFailure(msg)


def _detect_layout(root):
    repo_spec = os.path.join(root, "docs", "import", "standard-ledger-v1.md")
    skill_dir = os.path.join(root, "skills", "rstar-ledger-converter")
    if os.path.isfile(repo_spec) and os.path.isdir(skill_dir):
        return {
            "mode": "repo",
            "spec_md": repo_spec,
            "spec_sha": os.path.join(root, "docs", "import", "standard-ledger-v1.sha256"),
            "ref_md": os.path.join(skill_dir, "references", "standard-ledger-v1.md"),
            "ref_sha": os.path.join(skill_dir, "references", "standard-ledger-v1.sha256"),
            "photo_spec_md": os.path.join(root, "docs", "import", "photo-package-v1.md"),
            "photo_spec_sha": os.path.join(root, "docs", "import", "photo-package-v1.sha256"),
            "photo_ref_md": os.path.join(skill_dir, "references", "photo-package-v1.md"),
            "photo_ref_sha": os.path.join(skill_dir, "references", "photo-package-v1.sha256"),
            "skill_dir": skill_dir,
        }
    packed_spec = os.path.join(root, "references", "standard-ledger-v1.md")
    if os.path.isfile(packed_spec) and os.path.isdir(os.path.join(root, "scripts")):
        return {
            "mode": "packed",
            "spec_md": packed_spec,
            "spec_sha": os.path.join(root, "references", "standard-ledger-v1.sha256"),
            "ref_md": packed_spec,
            "ref_sha": os.path.join(root, "references", "standard-ledger-v1.sha256"),
            "photo_spec_md": os.path.join(root, "references", "photo-package-v1.md"),
            "photo_spec_sha": os.path.join(root, "references", "photo-package-v1.sha256"),
            "photo_ref_md": os.path.join(root, "references", "photo-package-v1.md"),
            "photo_ref_sha": os.path.join(root, "references", "photo-package-v1.sha256"),
            "skill_dir": root,
        }
    return None


def _run_cli(main_fn, args):
    old_out, old_err = sys.stdout, sys.stderr
    buf_out, buf_err = io.StringIO(), io.StringIO()
    sys.stdout, sys.stderr = buf_out, buf_err
    try:
        rc = main_fn(args)
    finally:
        sys.stdout, sys.stderr = old_out, old_err
    return rc, buf_out.getvalue(), buf_err.getvalue()


def test_spec_checksum(layout):
    with open(layout["spec_md"], "rb") as h:
        md_bytes = h.read()
    with open(layout["spec_sha"], "rb") as h:
        sha_bytes = h.read()
    _assert(b"\r" not in md_bytes, "spec markdown must use LF line endings")
    _assert(b"\r" not in sha_bytes, "spec sha256 file must use LF line endings")
    sha_text = sha_bytes.decode("utf-8")
    digest = ledger_common.verify_spec_sha(md_bytes, sha_text)
    _assert(digest is not None, "spec markdown sha256 mismatch")

    # CRLF negative test must be rejected.
    crlf_bytes = md_bytes.replace(b"\n", b"\r\n")
    _assert(
        ledger_common.verify_spec_sha(crlf_bytes, sha_text) is None,
        "verify_spec_sha must reject CRLF spec markdown",
    )

    if layout["mode"] == "repo":
        with open(layout["ref_md"], "rb") as h:
            ref_md = h.read()
        with open(layout["ref_sha"], "rb") as h:
            ref_sha = h.read()
        _assert(ref_md == md_bytes, "references/standard-ledger-v1.md differs from docs/import")
        _assert(ref_sha == sha_bytes, "references/standard-ledger-v1.sha256 differs from docs/import")

    with open(layout["photo_spec_md"], "rb") as h:
        photo_md = h.read()
    with open(layout["photo_spec_sha"], "rb") as h:
        photo_sha = h.read()
    _assert(b"\r" not in photo_md, "photo spec markdown must use LF line endings")
    _assert(b"\r" not in photo_sha, "photo spec sha256 file must use LF line endings")
    photo_sha_text = photo_sha.decode("utf-8")
    photo_digest = ledger_common.verify_photo_spec_sha(photo_md, photo_sha_text)
    _assert(photo_digest is not None, "photo spec markdown sha256 mismatch")
    photo_crlf = photo_md.replace(b"\n", b"\r\n")
    _assert(
        ledger_common.verify_photo_spec_sha(photo_crlf, photo_sha_text) is None,
        "verify_photo_spec_sha must reject CRLF spec markdown",
    )
    if layout["mode"] == "repo":
        with open(layout["photo_ref_md"], "rb") as h:
            photo_ref_md = h.read()
        with open(layout["photo_ref_sha"], "rb") as h:
            photo_ref_sha = h.read()
        _assert(photo_ref_md == photo_md, "references/photo-package-v1.md differs from docs/import")
        _assert(photo_ref_sha == photo_sha, "references/photo-package-v1.sha256 differs from docs/import")
    return digest, photo_digest


def test_ast_purity(layout):
    scripts_dir = os.path.join(layout["skill_dir"], "scripts")
    checked = 0
    for name in sorted(os.listdir(scripts_dir)):
        if not name.endswith(".py"):
            continue
        path = os.path.join(scripts_dir, name)
        with open(path, "r", encoding="utf-8") as h:
            tree = ast.parse(h.read(), filename=name)
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                for alias in node.names:
                    top = alias.name.split(".", 1)[0]
                    _assert(top not in FORBIDDEN_IMPORTS, "forbidden import in %s: %s" % (name, top))
            elif isinstance(node, ast.ImportFrom) and node.module:
                top = node.module.split(".", 1)[0]
                _assert(top not in FORBIDDEN_IMPORTS, "forbidden import in %s: %s" % (name, top))
            elif isinstance(node, ast.Call) and isinstance(node.func, ast.Name):
                _assert(node.func.id != "float", "forbidden float() call in %s" % name)
                _assert(node.func.id != "__import__", "forbidden __import__() call in %s" % name)
            elif isinstance(node, ast.Div):
                _assert(False, "forbidden true division '/' operator in %s" % name)
        checked += 1
    _assert(checked >= 7, "expected at least 7 python scripts")
    return checked


def test_templates_and_examples(layout):
    skill_dir = layout["skill_dir"]
    ctx_path = os.path.join(skill_dir, "examples", "sample-ledger-context.json")
    _assert(os.path.isfile(ctx_path), "missing examples/sample-ledger-context.json")

    count = 0
    for rel in (
        os.path.join("templates", "standard-ledger-template.csv"),
        os.path.join("examples", "sample-ledger.csv"),
        os.path.join("examples", "sample-ledger.xlsx"),
    ):
        full = os.path.join(skill_dir, rel)
        _assert(os.path.isfile(full), "missing file: " + rel)
        args = [full, "--json"]
        if rel.startswith("examples"):
            args.extend(["--ledger-context", ctx_path])
        rc, out, err = _run_cli(validate_ledger_table.main, args)
        _assert(rc == 0, "validation failed for %s: %s %s" % (rel, out, err))
        payload = json.loads(out)
        _assert(payload["ok"] is True, "expected ok=true for " + rel)
        count += 1

    # Assert sample CSV and sample XLSX contain identical headers and rows.
    csv_path = os.path.join(skill_dir, "examples", "sample-ledger.csv")
    xlsx_path = os.path.join(skill_dir, "examples", "sample-ledger.xlsx")
    _cfmt, chdr, crows, _cleg = ledger_common.read_tabular_file(csv_path)
    _xfmt, xhdr, xrows, _xleg = ledger_common.read_tabular_file(xlsx_path)
    _assert(chdr == xhdr, "sample CSV and XLSX headers differ")
    _assert(
        [cells for _rn, cells in crows] == [cells for _rn, cells in xrows],
        "sample CSV and XLSX row contents differ",
    )
    return count


def test_vectors(layout):
    vec_path = os.path.join(layout["skill_dir"], "test-vectors", "validation-cases.json")
    _assert(os.path.isfile(vec_path), "missing test-vectors/validation-cases.json")
    with open(vec_path, "r", encoding="utf-8") as h:
        data = json.load(h)
    cases = data.get("cases", [])
    _assert(len(cases) >= MIN_VECTOR_COUNT, "expected >= %d vectors, got %d" % (MIN_VECTOR_COUNT, len(cases)))

    seen_ids = set()
    for case in cases:
        cid = case["id"]
        _assert(cid not in seen_ids, "duplicate vector id: " + cid)
        seen_ids.add(cid)

        header = tuple(case["header"])
        rows = [(idx + 2, list(r)) for idx, r in enumerate(case["rows"])]
        ctx = ledger_common.normalize_ledger_context(
            case.get("context"),
            case.get("book_base"),
            case.get("book_decimals"),
        )
        res = ledger_common.validate_table(header, rows, ctx)
        expect_ok = bool(case["expect_ok"])
        _assert(
            res["ok"] == expect_ok,
            "vector %s: expected ok=%s, got ok=%s errors=%s" % (cid, expect_ok, res["ok"], res["errors"]),
        )
        expected_codes = case.get("expect_codes", [])
        expected_errors = case.get("expect_errors")
        if expected_errors is not None:
            actual_tuples = sorted((e["code"], e["row"], e["column"]) for e in res["errors"])
            expect_tuples = sorted((e["code"], e["row"], e["column"]) for e in expected_errors)
            _assert(
                actual_tuples == expect_tuples,
                "vector %s: expected errors %s, got %s" % (cid, expect_tuples, actual_tuples),
            )
        elif expected_codes:
            actual_codes = sorted(e["code"] for e in res["errors"])
            _assert(
                actual_codes == sorted(expected_codes),
                "vector %s: expected exact codes %s, got %s" % (cid, sorted(expected_codes), actual_codes),
            )
    return len(cases)


def _make_xlsx_with_entries(entries):
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for name, body in entries:
            zf.writestr(name, body)
    return buf.getvalue()


def test_xlsx_security_and_legacy():
    minimal_rels = (
        b'<?xml version="1.0" encoding="UTF-8"?>'
        b'<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        b'<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>'
        b'</Relationships>'
    )
    minimal_wb = (
        b'<?xml version="1.0" encoding="UTF-8"?>'
        b'<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
        b'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
        b'<sheets><sheet name="\xe8\xb4\xa6\xe5\x8d\x95" sheetId="1" r:id="rId1"/></sheets>'
        b'</workbook>'
    )

    # 1) External DTD / ENTITY rejected.
    dtd_xml = b'<!DOCTYPE foo [<!ENTITY xxe "boom">]><worksheet/>'
    dtd_xlsx = _make_xlsx_with_entries([
        ("xl/workbook.xml", minimal_wb),
        ("xl/_rels/workbook.xml.rels", minimal_rels),
        ("xl/worksheets/sheet1.xml", dtd_xml),
    ])
    try:
        ledger_common.read_xlsx_bytes(dtd_xlsx)
        raise TestFailure("expected xml_dtd_forbidden")
    except ledger_common.LedgerIOError as exc:
        _assert(exc.code == "xml_dtd_forbidden", "expected xml_dtd_forbidden, got " + exc.code)

    # 2) Unsafe zip path rejected.
    traversal_xlsx = _make_xlsx_with_entries([
        ("../evil.xml", b"<x/>"),
        ("xl/workbook.xml", minimal_wb),
        ("xl/_rels/workbook.xml.rels", minimal_rels),
    ])
    try:
        ledger_common.read_xlsx_bytes(traversal_xlsx)
        raise TestFailure("expected unsafe_zip_path")
    except ledger_common.LedgerIOError as exc:
        _assert(exc.code == "unsafe_zip_path", "expected unsafe_zip_path, got " + exc.code)

    # 3) Oversized XML entry (>16 MiB) rejected.
    big_xml = b"<worksheet>" + (b" " * (ledger_common.MAX_XML_BYTES + 16)) + b"</worksheet>"
    big_xlsx = _make_xlsx_with_entries([
        ("xl/workbook.xml", minimal_wb),
        ("xl/_rels/workbook.xml.rels", minimal_rels),
        ("xl/worksheets/sheet1.xml", big_xml),
    ])
    try:
        ledger_common.read_xlsx_bytes(big_xlsx)
        raise TestFailure("expected xml_entry_too_large")
    except ledger_common.LedgerIOError as exc:
        _assert(exc.code == "xml_entry_too_large", "expected xml_entry_too_large, got " + exc.code)

    # 4) Legacy 6-sheet XLSX detected.
    legacy_wb = (
        b'<?xml version="1.0" encoding="UTF-8"?>'
        b'<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
        b'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
        b'<sheets>'
        b'<sheet name="\xe6\x94\xaf\xe5\x87\xba" sheetId="1" r:id="rId1"/>'
        b'<sheet name="\xe6\x94\xb6\xe5\x85\xa5" sheetId="2" r:id="rId2"/>'
        b'<sheet name="\xe8\xbd\xac\xe8\xb4\xa6" sheetId="3" r:id="rId3"/>'
        b'<sheet name="\xe5\x80\x9f\xe8\xb4\xb7" sheetId="4" r:id="rId4"/>'
        b'<sheet name="\xe5\xba\x94\xe4\xbb\x98" sheetId="5" r:id="rId5"/>'
        b'<sheet name="\xe5\xba\x94\xe6\x94\xb6" sheetId="6" r:id="rId6"/>'
        b'</sheets></workbook>'
    )
    legacy_rels = (
        b'<?xml version="1.0" encoding="UTF-8"?>'
        b'<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        + b"".join(
            ('<Relationship Id="rId%d" Type="x" Target="worksheets/sheet%d.xml"/>' % (i, i)).encode("utf-8")
            for i in range(1, 7)
        )
        + b"</Relationships>"
    )
    legacy_xlsx = _make_xlsx_with_entries([
        ("xl/workbook.xml", legacy_wb),
        ("xl/_rels/workbook.xml.rels", legacy_rels),
    ])
    _name, _hdr, _rows, legacy_flag = ledger_common.read_xlsx_bytes(legacy_xlsx)
    _assert(legacy_flag is True, "expected legacy 6-sheet XLSX flag")

    # 5) >50,000 rows rejected in CSV reader.
    hdr_line = ",".join(ledger_common.STANDARD_HEADERS) + "\n"
    row_line = "支出,2026-01-01 00:00:00,餐饮,,1.00,示例现金,,,,,,,,CNY,,,,\n"
    too_many = (hdr_line + (row_line * (ledger_common.MAX_DATA_ROWS + 1))).encode("utf-8")
    try:
        ledger_common.read_csv_bytes(too_many)
        raise TestFailure("expected too_many_rows")
    except ledger_common.LedgerIOError as exc:
        _assert(exc.code == "too_many_rows", "expected too_many_rows, got " + exc.code)

    # 6) sharedStrings.xml support.
    ss_xml = (
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
        + "".join("<si><t>%s</t></si>" % h for h in ledger_common.STANDARD_HEADERS)
        + "<si><t>支出</t></si>"
        + "<si><t>2026-08-15 10:30:00</t></si>"
        + "<si><t>餐饮</t></si>"
        + "<si><t>示例银行卡</t></si>"
        + "<si><t>CNY</t></si>"
        + "</sst>"
    ).encode("utf-8")
    hdr_cells = "".join(
        '<c r="%s1" t="s"><v>%d</v></c>' % (ledger_common._col_letters(i), i)
        for i in range(18)
    )
    data_cells = (
        '<c r="A2" t="s"><v>18</v></c>'
        '<c r="B2" t="s"><v>19</v></c>'
        '<c r="C2" t="s"><v>20</v></c>'
        '<c r="E2"><v>12.50</v></c>'
        '<c r="F2" t="s"><v>21</v></c>'
        '<c r="N2" t="s"><v>22</v></c>'
    )
    sheet_xml = (
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>'
        '<row r="1">' + hdr_cells + '</row>'
        '<row r="2">' + data_cells + '</row>'
        '</sheetData></worksheet>'
    ).encode("utf-8")
    ss_xlsx = _make_xlsx_with_entries([
        ("xl/workbook.xml", minimal_wb),
        ("xl/_rels/workbook.xml.rels", minimal_rels),
        ("xl/sharedStrings.xml", ss_xml),
        ("xl/worksheets/sheet1.xml", sheet_xml),
    ])
    sname, shdr, srows, slegacy = ledger_common.read_xlsx_bytes(ss_xlsx)
    _assert(sname == "账单" and not slegacy and shdr == ledger_common.STANDARD_HEADERS, "sharedStrings header failed")
    res = ledger_common.validate_table(shdr, srows, ledger_common.normalize_ledger_context(None))
    _assert(res["ok"] is True, "sharedStrings row validation failed: %s" % (res["errors"],))

    return 6


def test_roundtrip_and_desensitization():
    tmp = tempfile.mkdtemp(prefix="rstar-ledger-selftest-")
    try:
        rows = [
            ["支出", "2026-08-15 10:30:00", "餐饮", "咖啡", "71.23", "示例银行卡", "", "", "", "", "", "", '含逗号,引号"与换行\n第二行\r\n第三行', "USD", "", "", "10.00", "7123"],
            ["应付款", "2026-08-16 09:00:00", "居住", "房租", "3000.00", "示例银行卡", "", "", "", "", "未付", "", "合成房租备注", "CNY", "", "", "", ""],
            ["收入", "2026-08-17 12:00:00", "工作", "报销款", "200.00", "示例现金", "", "已报销", "", "", "", "", "历史收入报销", "CNY", "", "", "", ""],
        ]
        src_csv = os.path.join(tmp, "src.csv")
        mid_xlsx = os.path.join(tmp, "mid.xlsx")
        dst_csv = os.path.join(tmp, "dst.csv")
        with open(src_csv, "wb") as h:
            h.write(ledger_common.write_csv_bytes(ledger_common.STANDARD_HEADERS, rows, include_bom=True))

        # CSV -> XLSX
        rc, out, err = _run_cli(csv_xlsx_convert.main, ["--in", src_csv, "--out", mid_xlsx])
        _assert(rc == 0, "csv->xlsx failed: %s %s" % (out, err))

        # Verify sheet name is '账单' and validates cleanly.
        sname, xhdr, xrows, legacy = ledger_common.read_xlsx_bytes(open(mid_xlsx, "rb").read())
        _assert(sname == "账单" and not legacy and xhdr == ledger_common.STANDARD_HEADERS, "xlsx sheet/header mismatch")
        _assert([r for _rn, r in xrows] == rows, "csv->xlsx cells mismatch")

        # XLSX -> CSV
        rc, out, err = _run_cli(csv_xlsx_convert.main, ["--in", mid_xlsx, "--out", dst_csv])
        _assert(rc == 0, "xlsx->csv failed: %s %s" % (out, err))

        _fmt, chdr, crows, _leg = ledger_common.read_tabular_file(dst_csv)
        _assert(chdr == ledger_common.STANDARD_HEADERS, "xlsx->csv header mismatch")
        _assert([r for _rn, r in crows] == rows, "xlsx->csv cells mismatch")

        # Refuse overwriting input.
        rc, _out, _err = _run_cli(csv_xlsx_convert.main, ["--in", src_csv, "--out", src_csv])
        _assert(rc == 2, "overwrite input should return exit code 2")

        # Desensitization checks: bad row with sentinel values and sentinel path.
        secret_dir = os.path.join(tmp, "SECRET_DIR_MARKER")
        os.makedirs(secret_dir)
        bad_csv = os.path.join(secret_dir, "bad.csv")
        sentinel_note = "SECRET_NOTE_987654"
        sentinel_amt = "999988.77"
        sentinel_acct = "SECRET_BANK_XYZ"
        sentinel_group = "SECRET_GROUP_ABC"
        bad_rows = [
            ["支出", "2026-02-30 10:00:00", sentinel_group, "", "-" + sentinel_amt, sentinel_acct, "", "非法报销", "否", "否", "未付", "张三", sentinel_note, "KWD", "bad", "bad", "1.00", "999"],
        ]
        with open(bad_csv, "wb") as h:
            h.write(ledger_common.write_csv_bytes(ledger_common.STANDARD_HEADERS, bad_rows, include_bom=True))

        ctx_file = os.path.join(secret_dir, "ctx.json")
        with open(ctx_file, "w", encoding="utf-8") as h:
            json.dump({"base_currency": "CNY", "accounts": ["正常账户"], "groups": {"支出": {"正常大类": []}}}, h)

        for extra in ([], ["--json"]):
            rc, out, err = _run_cli(validate_ledger_table.main, [bad_csv, "--ledger-context", ctx_file] + extra)
            combined = out + err
            _assert(rc == 1, "expected validation exit code 1")
            for sentinel in ("SECRET_DIR_MARKER", sentinel_note, sentinel_amt, sentinel_acct, sentinel_group, "张三"):
                _assert(sentinel not in combined, "desensitization leak detected: " + sentinel)

        # Missing file must not echo path.
        missing_path = os.path.join(secret_dir, "MISSING_SECRET_FILE.csv")
        for extra in ([], ["--json"]):
            rc, out, err = _run_cli(validate_ledger_table.main, [missing_path] + extra)
            combined = out + err
            _assert(rc == 2, "expected exit code 2 for missing file")
            _assert("SECRET_DIR_MARKER" not in combined, "path leaked on missing file")
            _assert("MISSING_SECRET_FILE" not in combined, "filename leaked on missing file")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return 4


# ---------------------------------------------------------------------------
# photo-package-v1 tests
# ---------------------------------------------------------------------------

PNG_B64 = (
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ"
    "/pLvAAAAAElFTkSuQmCC"
)
JPG_B64 = (
    "/9j/4AAQSkZJRgABAQEAYABgAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRof"
    "Hh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAABAAEBAREA/8QAFAAB"
    "AAAAAAAAAAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AVN//2Q=="
)
WEBP_B64 = "UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEADsD+JaQAA3AAAAAA"
_BIG_PNG = [None]


def _png_chunk(kind, payload):
    return (
        struct.pack(">I", len(payload))
        + kind
        + payload
        + struct.pack(">I", zlib.crc32(kind + payload) & 0xFFFFFFFF)
    )


def _make_png(tag, with_exif=False):
    base = base64.b64decode(PNG_B64)
    # Strip the trailing IEND chunk, insert metadata/text chunks, then re-add IEND.
    end_chunk = base[-12:]
    body = base[:-12]
    body += _png_chunk(b"tEXt", b"Comment\x00" + tag.encode("utf-8"))
    if with_exif:
        body += _png_chunk(b"eXIf", b"II*\x00GPS_SECRET_MARKER")
    return body + end_chunk


def _jpeg_segment(marker, payload):
    return bytes((0xFF, marker)) + struct.pack(">H", len(payload) + 2) + payload


def _make_jpg(tag, with_exif=False):
    base = base64.b64decode(JPG_B64)
    extra = _jpeg_segment(0xFE, b"SYNTH " + tag.encode("utf-8"))
    if with_exif:
        extra += _jpeg_segment(0xE1, b"Exif\x00\x00II*\x00GPS_SECRET_MARKER")
    return base[:2] + extra + base[2:]


def _webp_chunk(fourcc, payload):
    out = fourcc + struct.pack("<I", len(payload)) + payload
    if len(payload) & 1:
        out += b"\x00"
    return out


def _make_webp(tag, with_exif=False):
    base = base64.b64decode(WEBP_B64)
    chunks = []
    index = 12
    while index + 8 <= len(base):
        fourcc = base[index:index + 4]
        size = struct.unpack("<I", base[index + 4:index + 8])[0]
        payload = base[index + 8:index + 8 + size]
        if fourcc != b"VP8X":
            chunks.append((fourcc, payload))
        index += 8 + size + (size & 1)
    flags = 0x0C if with_exif else 0x00
    vp8x = bytes((flags, 0, 0, 0)) + b"\x00\x00\x00\x00\x00\x00"
    body = bytearray(b"WEBP")
    body += _webp_chunk(b"VP8X", vp8x)
    for fourcc, payload in chunks:
        body += _webp_chunk(fourcc, payload)
    body += _webp_chunk(b"JUNK", b"SYNTH " + tag.encode("utf-8"))
    if with_exif:
        body += _webp_chunk(b"EXIF", b"Exif\x00\x00GPS_SECRET_MARKER")
        body += _webp_chunk(b"XMP ", b"http://ns.adobe.com/xap/1.0/\x00<x:xmpmeta/>")
    return b"RIFF" + struct.pack("<I", len(body)) + bytes(body)


def _big_png():
    if _BIG_PNG[0] is None:
        _BIG_PNG[0] = b"\x89PNG\r\n\x1a\n" + (b"\x00" * (ledger_common.PHOTO_MAX_BYTES + 16))
    return _BIG_PNG[0]


def _image_bytes(token, tag):
    if token == "png":
        return _make_png(tag)
    if token == "jpg":
        return _make_jpg(tag)
    if token == "webp":
        return _make_webp(tag)
    if token == "exif_jpg":
        return _make_jpg(tag, with_exif=True)
    if token == "exif_png":
        return _make_png(tag, with_exif=True)
    if token == "exif_webp":
        return _make_webp(tag, with_exif=True)
    if token == "gif":
        return b"GIF89a\x01\x00\x01\x00\x00\x00\x00;"
    if token == "heic":
        return b"\x00\x00\x00\x18ftypheic\x00\x00\x00\x00mif1heic"
    if token == "html_png":
        return b"<html><script>alert(1)</script></html>"
    if token == "svg_png":
        return b"<svg xmlns=\"http://www.w3.org/2000/svg\"></svg>"
    if token == "big":
        return _big_png()
    raise TestFailure("unknown synthetic photo token: " + str(token))


def _materialize_photos(photos_dir, photos):
    for rel, token in sorted(photos.items()):
        full = os.path.join(photos_dir, *rel.split("/"))
        parent = os.path.dirname(full)
        if parent and not os.path.isdir(parent):
            os.makedirs(parent)
        if token == "dir":
            os.makedirs(full, exist_ok=True)
            continue
        with open(full, "wb") as handle:
            handle.write(_image_bytes(token, rel))


def _synthetic_ledger_row(index):
    return [
        "支出",
        "2026-08-15 10:30:00",
        "餐饮",
        "咖啡",
        "12.34",
        "示例银行卡",
        "",
        "",
        "",
        "",
        "",
        "",
        "合成%d" % (index + 1),
        "CNY",
        "",
        "",
        "",
        "",
    ]


def _write_synthetic_ledger(path, count, ledger_format, high_ratio=False):
    rows = [_synthetic_ledger_row(i) for i in range(count)]
    if ledger_format == "xlsx":
        data = ledger_common.write_xlsx_bytes(ledger_common.STANDARD_HEADERS, rows)
        if high_ratio:
            data = _inflate_xlsx_for_outer_ratio(data)
        with open(path, "wb") as handle:
            handle.write(data)
    else:
        with open(path, "wb") as handle:
            handle.write(ledger_common.write_csv_bytes(ledger_common.STANDARD_HEADERS, rows, include_bom=True))


def _inflate_xlsx_for_outer_ratio(xlsx_bytes):
    """Store the sheet XML with a large XML comment so the inner xlsx compresses >100:1."""
    entries = []
    with zipfile.ZipFile(io.BytesIO(xlsx_bytes), "r") as archive:
        for info in archive.infolist():
            data = archive.read(info.filename)
            if info.filename.endswith("sheet1.xml") and b"<sheetData>" in data:
                comment = b"<!--" + (b" " * (128 * 1024)) + b"-->"
                data = data.replace(b"<sheetData>", comment + b"<sheetData>", 1)
            entries.append((info.filename, data))
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_STORED) as archive:
        for name, data in entries:
            info = zipfile.ZipInfo(name, date_time=(2020, 1, 1, 0, 0, 0))
            info.compress_type = zipfile.ZIP_STORED
            info.create_system = 3
            info.external_attr = 0o100644 << 16
            archive.writestr(info, data)
    return buf.getvalue()


def _write_synthetic_mapping(path, rows):
    buf = io.StringIO(newline="")
    writer = csv.writer(buf, lineterminator="\n")
    writer.writerow(ledger_common.PHOTO_BINDING_HEADERS)
    for row in rows:
        writer.writerow(["" if cell is None else str(cell) for cell in row])
    with open(path, "wb") as handle:
        handle.write(buf.getvalue().encode("utf-8"))


def _expand_case_mapping(case):
    def expand_path(path):
        if path == "@missing":
            return "missing.png"
        if path == "@short_missing":
            return "m.png"
        if path == "@long_missing":
            return ("m" * 185) + "0000.png"
        return path

    rows = []
    for row in case.get("mapping", []):
        order = row[2]
        rows.append([row[0], expand_path(row[1]), order])
    repeat = case.get("repeat")
    if repeat:
        count = repeat["count"]
        data_row = repeat.get("row", 1)
        base_path = repeat.get("path", "@short_missing")
        order_null = repeat.get("order_null", False)
        order_start = repeat.get("order_start", 1)
        for i in range(count):
            path = expand_path(base_path)
            order = None if order_null else order_start + i
            rows.append([data_row, path, order])
    for repeat in case.get("repeat_groups", []):
        count = repeat["count"]
        data_row = repeat.get("row", 1)
        base_path = repeat.get("path", "@short_missing")
        order_null = repeat.get("order_null", False)
        order_start = repeat.get("order_start", 1)
        for i in range(count):
            path = expand_path(base_path)
            order = None if order_null else order_start + i
            rows.append([data_row, path, order])
    return rows


def _prepare_inputs(case, work_dir):
    photos_dir = os.path.join(work_dir, "photos")
    os.makedirs(photos_dir)
    _materialize_photos(photos_dir, case.get("photos", {}))
    ledger_format = case.get("ledger_format", "csv")
    ledger_path = os.path.join(work_dir, "ledger." + ledger_format)
    _write_synthetic_ledger(
        ledger_path,
        case.get("ledger_rows", 1),
        ledger_format,
        high_ratio=case.get("high_ratio", False),
    )
    mapping_path = os.path.join(work_dir, "mapping.csv")
    _write_synthetic_mapping(mapping_path, _expand_case_mapping(case))
    return ledger_path, mapping_path, photos_dir


def _read_zip_dict(path):
    entries = {}
    infos = []
    with zipfile.ZipFile(path, "r") as archive:
        for info in archive.infolist():
            data = archive.read(info.filename)
            entries[info.filename] = data
            infos.append((info, data))
    return entries, infos


def _parse_package_photos(entries):
    raw = entries[ledger_common.PHOTO_MANIFEST_FILE].decode("utf-8-sig")
    rows = [row for row in csv.reader(io.StringIO(raw, newline="")) if row]
    _assert(tuple(rows[0]) == ledger_common.PHOTO_PHOTOS_HEADERS, "packaged photos.csv header mismatch")
    return [[int(row[0]), int(row[1]), row[2], row[3]] for row in rows[1:]]


def _project_skip(items, with_index=False):
    out = []
    for item in items:
        if with_index:
            out.append([
                item.get("data_row"),
                item.get("source_order"),
                item.get("source_index"),
                item.get("key"),
                item.get("reason"),
            ])
        else:
            out.append([
                item.get("data_row"),
                item.get("source_order"),
                item.get("key"),
                item.get("reason"),
            ])
    return out


def _assert_no_metadata(entries, label):
    forbidden = (
        b"Exif\x00\x00",
        b"GPS_SECRET_MARKER",
        b"http://ns.adobe.com/xap/1.0/\x00",
        b"eXIf",
    )
    for name, data in entries.items():
        if not name.startswith("photos/"):
            continue
        for marker in forbidden:
            _assert(marker not in data, "metadata marker leaked in %s: %s" % (label, name))


def _exec_build_case(case, work_dir):
    ledger_path, mapping_path, photos_dir = _prepare_inputs(case, work_dir)
    out_path = os.path.join(work_dir, "package.zip")
    args = [
        "--ledger", ledger_path,
        "--mapping", mapping_path,
        "--photos-dir", photos_dir,
        "--out", out_path,
    ]
    if case.get("strip_metadata"):
        args.append("--strip-metadata")
    rc, out, err = _run_cli(build_photo_package.main, args)
    combined = out + err
    if not case.get("expect_ok", True):
        _assert(rc != 0, "vector %s: expected build failure" % case["id"])
        expected = case.get("expect_error", "")
        if expected:
            _assert(expected in combined, "vector %s: expected error %r, got %r" % (case["id"], expected, combined))
        _assert(not os.path.exists(out_path), "vector %s: failed build left a package" % case["id"])
        return 1
    _assert(rc == 0, "vector %s: build failed: %s" % (case["id"], combined))
    result = validate_photo_package.validate_photo_package_file(out_path)
    _assert(result["ok"], "vector %s: built package invalid: %s" % (case["id"], result["errors"]))
    entries, _infos = _read_zip_dict(out_path)
    photo_rows = _parse_package_photos(entries)
    if "expect_photos_orders" in case:
        actual = [[row[0], row[1]] for row in photo_rows]
        _assert(actual == case["expect_photos_orders"], "vector %s: unexpected photo orders %s" % (case["id"], actual))
    if "expect_photo_count" in case:
        _assert(len(photo_rows) == case["expect_photo_count"], "vector %s: wrong photo count" % case["id"])
    if case.get("expect_same_hash"):
        hashes = set(row[3] for row in photo_rows)
        _assert(len(hashes) == 1, "vector %s: expected reused content hashes" % case["id"])
    if case.get("expect_no_metadata"):
        _assert_no_metadata(entries, case["id"])
    return 1


def _exec_export_case(case, work_dir):
    ledger_path, mapping_path, photos_dir = _prepare_inputs(case, work_dir)
    out_path = os.path.join(work_dir, "export.zip")
    exported_at = case.get("exported_at_ms", 0)
    args = [
        "--ledger", ledger_path,
        "--photos-dir", photos_dir,
        "--mapping", mapping_path,
        "--out", out_path,
        "--exported-at-ms", str(exported_at),
    ]
    rc, out, err = _run_cli(export_photo_package.main, args)
    combined = out + err
    if not case.get("expect_ok", True):
        _assert(rc != 0, "vector %s: expected export failure" % case["id"])
        expected = case.get("expect_error", "")
        if expected:
            _assert(expected in combined, "vector %s: expected error %r, got %r" % (case["id"], expected, combined))
        _assert(not os.path.exists(out_path), "vector %s: failed export left a package" % case["id"])
        return 1
    _assert(rc == 0, "vector %s: export failed: %s" % (case["id"], combined))
    result = validate_photo_package.validate_photo_package_file(out_path)
    _assert(result["ok"], "vector %s: exported package invalid: %s" % (case["id"], result["errors"]))
    entries, _infos = _read_zip_dict(out_path)
    photo_rows = _parse_package_photos(entries)
    manifest = json.loads(entries["export-manifest.json"].decode("utf-8"))
    counts = case.get("expect_counts")
    if counts:
        actual_counts = {
            "photos_included": manifest["photos_included"],
            "missing_count": manifest["missing_count"],
            "unsupported_count": manifest["unsupported_count"],
            "invalid_count": len(manifest["invalid_refs"]),
        }
        for key, expected in counts.items():
            _assert(actual_counts.get(key) == expected, "vector %s: count %s=%s expected %s" % (
                case["id"], key, actual_counts.get(key), expected,
            ))
    if "expect_missing" in case:
        _assert(_project_skip(manifest["missing_photos"]) == case["expect_missing"], "vector %s: missing mismatch %s" % (
            case["id"], _project_skip(manifest["missing_photos"]),
        ))
    if "expect_unsupported" in case:
        _assert(_project_skip(manifest["unsupported_photos"]) == case["expect_unsupported"], "vector %s: unsupported mismatch %s" % (
            case["id"], _project_skip(manifest["unsupported_photos"]),
        ))
    if "expect_invalid" in case:
        _assert(_project_skip(manifest["invalid_refs"], with_index=True) == case["expect_invalid"], "vector %s: invalid mismatch %s" % (
            case["id"], _project_skip(manifest["invalid_refs"], with_index=True),
        ))
    if "expect_photos_orders" in case:
        actual = [[row[0], row[1]] for row in photo_rows]
        _assert(actual == case["expect_photos_orders"], "vector %s: unexpected export orders %s" % (case["id"], actual))
    if case.get("expect_deterministic"):
        out2 = os.path.join(work_dir, "export2.zip")
        args2 = list(args)
        args2[args2.index("--out") + 1] = out2
        rc2, out2_text, err2_text = _run_cli(export_photo_package.main, args2)
        _assert(rc2 == 0, "vector %s: second export failed: %s" % (case["id"], out2_text + err2_text))
        with open(out_path, "rb") as h1, open(out2, "rb") as h2:
            _assert(h1.read() == h2.read(), "vector %s: export is not deterministic" % case["id"])
    if case.get("expect_exported_at_changes_bytes"):
        out3 = os.path.join(work_dir, "export3.zip")
        args3 = list(args)
        args3[args3.index("--out") + 1] = out3
        args3[args3.index("--exported-at-ms") + 1] = str(exported_at + 1)
        rc3, out3_text, err3_text = _run_cli(export_photo_package.main, args3)
        _assert(rc3 == 0, "vector %s: alternate exported_at export failed: %s" % (case["id"], out3_text + err3_text))
        with open(out_path, "rb") as h1, open(out3, "rb") as h2:
            _assert(h1.read() != h2.read(), "vector %s: exported_at_ms did not change output" % case["id"])
    if case.get("expect_photo_bytes_sum"):
        actual_sum = sum(len(data) for name, data in entries.items() if name.startswith("photos/"))
        _assert(manifest["photo_bytes"] == actual_sum, "vector %s: photo_bytes mismatch" % case["id"])
    if case.get("expect_duplicate_photo_bytes"):
        per = len(_image_bytes(case["expect_duplicate_photo_bytes"], "same.png"))
        _assert(
            manifest["photo_bytes"] == per * manifest["photos_included"],
            "vector %s: duplicate photo entries not counted per entry" % case["id"],
        )
    if case.get("expect_no_photos_entries"):
        _assert(not any(name.startswith("photos/") and not name.endswith("/") for name in entries),
                "vector %s: zero-photo package contains photo files" % case["id"])
    if case.get("expect_no_leak"):
        for sentinel in case["expect_no_leak"]:
            raw = sentinel.encode("utf-8")
            for name, data in entries.items():
                _assert(raw not in data, "vector %s: leaked sentinel in %s" % (case["id"], name))
            _assert(sentinel not in combined, "vector %s: leaked sentinel in output" % case["id"])
    return 1


def _zip_entries_raw(path):
    entries = []
    with zipfile.ZipFile(path, "r") as archive:
        for info in archive.infolist():
            entries.append({
                "name": info.filename,
                "data": archive.read(info.filename),
                "compress_type": info.compress_type,
                "external_attr": info.external_attr,
            })
    return entries


def _write_zip_entries_raw(path, entries):
    with zipfile.ZipFile(path, "w") as archive:
        with warnings.catch_warnings():
            warnings.simplefilter("ignore")
            for entry in entries:
                info = zipfile.ZipInfo(entry["name"], date_time=(2020, 1, 1, 0, 0, 0))
                info.compress_type = entry.get("compress_type", zipfile.ZIP_DEFLATED)
                info.create_system = 3
                info.external_attr = entry.get("external_attr", 0o100644 << 16)
                archive.writestr(info, entry["data"])


def _replace_photos_csv_entries(entries, mutate):
    for entry in entries:
        if entry["name"] == ledger_common.PHOTO_MANIFEST_FILE:
            text = entry["data"].decode("utf-8-sig")
            rows = [row for row in csv.reader(io.StringIO(text, newline="")) if row]
            header, body = rows[0], rows[1:]
            body = mutate(body)
            buf = io.StringIO(newline="")
            writer = csv.writer(buf, lineterminator="\n")
            writer.writerow(header)
            for row in body:
                writer.writerow(row)
            entry["data"] = buf.getvalue().encode("utf-8")
            return
    raise TestFailure("photos.csv missing during mutation")


def _mutate_manifest(entries, mutate, raw_override=None):
    for entry in entries:
        if entry["name"] == "export-manifest.json":
            if raw_override is not None:
                entry["data"] = raw_override(entry["data"])
                return
            obj = json.loads(entry["data"].decode("utf-8"))
            mutate(obj)
            entry["data"] = json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
            return
    raise TestFailure("manifest missing during mutation")


def _set_zip_encrypted_flag(path):
    with open(path, "rb") as handle:
        data = bytearray(handle.read())
    for signature, flag_offset in ((b"PK\x03\x04", 6), (b"PK\x01\x02", 8)):
        start = 0
        while True:
            pos = data.find(signature, start)
            if pos < 0:
                break
            flag = data[pos + flag_offset] | 1
            data[pos + flag_offset] = flag
            data[pos + flag_offset + 1] |= 0
            start = pos + 4
    with open(path, "wb") as handle:
        handle.write(bytes(data))


def _corrupt_deflate_member(path, member_name):
    with open(path, "rb") as handle:
        data = bytearray(handle.read())
    target = member_name.encode("utf-8")
    start = 0
    while True:
        pos = data.find(b"PK\x03\x04", start)
        if pos < 0:
            raise TestFailure("deflate target member missing: " + member_name)
        name_len = struct.unpack_from("<H", data, pos + 26)[0]
        extra_len = struct.unpack_from("<H", data, pos + 28)[0]
        method = struct.unpack_from("<H", data, pos + 8)[0]
        name_start = pos + 30
        stored_name = bytes(data[name_start:name_start + name_len])
        if stored_name == target:
            if method != zipfile.ZIP_DEFLATED:
                raise TestFailure("target member is not deflated: " + member_name)
            data_start = name_start + name_len + extra_len
            data[data_start] = 0x07
            with open(path, "wb") as handle:
                handle.write(bytes(data))
            return
        start = pos + 4


def _apply_mutation(base_zip, mutation, work_dir):
    out = os.path.join(work_dir, "mutated.zip")
    entries = _zip_entries_raw(base_zip)
    if mutation == "none":
        shutil.copyfile(base_zip, out)
        return out
    if mutation == "zero-photo-empty-dir-entry":
        entries.append({
            "name": "photos/",
            "data": b"",
            "compress_type": zipfile.ZIP_STORED,
            "external_attr": (0o040755 << 16) | 0x10,
        })
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "orphan-photo":
        entries.append({
            "name": "photos/r1/orphan.png",
            "data": _make_png("orphan"),
            "compress_type": zipfile.ZIP_STORED,
        })
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "duplicate-entry":
        entries.append(dict(entries[0]))
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "case-conflict":
        entries.append({
            "name": "LEDGER.CSV",
            "data": entries[0]["data"],
            "compress_type": zipfile.ZIP_DEFLATED,
        })
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "path-traversal":
        for entry in entries:
            if entry["name"].startswith("photos/") and not entry["name"].endswith("/"):
                entry["name"] = entry["name"].replace("photos/", "photos/../", 1)
                break
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "missing-ledger":
        entries = [e for e in entries if e["name"] not in ("ledger.csv", "ledger.xlsx")]
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "multiple-ledgers":
        entries.append({
            "name": "ledger.xlsx",
            "data": b"not-a-real-xlsx",
            "compress_type": zipfile.ZIP_DEFLATED,
        })
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "missing-photos-csv":
        entries = [e for e in entries if e["name"] != "photos.csv"]
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "ledger-invalid":
        for entry in entries:
            if entry["name"] == "ledger.csv":
                text = entry["data"].decode("utf-8-sig")
                entry["data"] = (b"\xef\xbb\xbf" + text.replace("2026-08-15", "2026-13-40", 1).encode("utf-8"))
                break
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "order-gap":
        def mutate_orders(body):
            if len(body) >= 2 and body[0][0] == body[1][0]:
                body[1][1] = str(int(body[1][1]) + 1)
            else:
                raise TestFailure("order-gap mutation needs two photos on one row")
            return body
        _replace_photos_csv_entries(entries, mutate_orders)
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "row-out-of-range":
        def mutate_row(body):
            body[0][0] = "99"
            return body
        _replace_photos_csv_entries(entries, mutate_row)
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "missing-photo":
        for index, entry in enumerate(entries):
            if entry["name"].startswith("photos/") and not entry["name"].endswith("/"):
                del entries[index]
                break
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "hash-mismatch":
        for entry in entries:
            if entry["name"].startswith("photos/") and not entry["name"].endswith("/"):
                data = bytearray(entry["data"])
                data[-1] = (data[-1] ^ 0xFF) & 0xFF
                entry["data"] = bytes(data)
                break
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "disguised-html":
        html = b"<html><script>alert(1)</script></html>"
        target = None
        for entry in entries:
            if entry["name"].startswith("photos/") and not entry["name"].endswith("/"):
                entry["data"] = html
                target = entry["name"]
                break
        def update_sha(body):
            for row in body:
                if row[2] == target:
                    row[3] = hashlib.sha256(html).hexdigest()
            return body
        _replace_photos_csv_entries(entries, update_sha)
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "compression-bomb":
        bomb = b"\x89PNG\r\n\x1a\n" + (b"\x00" * (200 * 1024))
        target = None
        for entry in entries:
            if entry["name"].startswith("photos/") and not entry["name"].endswith("/"):
                entry["data"] = bomb
                entry["compress_type"] = zipfile.ZIP_DEFLATED
                target = entry["name"]
                break
        def update_sha(body):
            for row in body:
                if row[2] == target:
                    row[3] = hashlib.sha256(bomb).hexdigest()
            return body
        _replace_photos_csv_entries(entries, update_sha)
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "encrypted-entry":
        _write_zip_entries_raw(out, entries)
        _set_zip_encrypted_flag(out)
        return out
    if mutation == "ledger-zero-rows":
        for entry in entries:
            if entry["name"] == ledger_common.PHOTO_MANIFEST_FILE:
                entry["data"] = ledger_common.write_csv_bytes(
                    ledger_common.PHOTO_PHOTOS_HEADERS,
                    [],
                    include_bom=False,
                )
            elif entry["name"] == "ledger.csv":
                entry["data"] = ledger_common.write_csv_bytes(
                    ledger_common.STANDARD_HEADERS,
                    [],
                    include_bom=True,
                    lineterminator="\r\n",
                )
        entries = [
            entry for entry in entries
            if not (entry["name"].startswith("photos/") and not entry["name"].endswith("/"))
        ]
        _write_zip_entries_raw(out, entries)
        return out
    if mutation == "ledger-bad-deflate":
        for entry in entries:
            if entry["name"] == "ledger.csv":
                entry["compress_type"] = zipfile.ZIP_DEFLATED
                break
        _write_zip_entries_raw(out, entries)
        _corrupt_deflate_member(out, "ledger.csv")
        return out
    manifest_mutations = (
        "manifest-5001",
        "manifest-bad-position",
        "manifest-source-order-over-i64",
        "manifest-source-index-over-i64",
        "manifest-missing-field",
        "manifest-extra-field",
        "manifest-nonstrict",
        "manifest-deep-nesting",
        "manifest-over-1mib",
        "manifest-kind-wrong",
        "manifest-key-absolute",
        "manifest-invalid-whole-row",
        "manifest-counts-mismatch",
    )
    if mutation in manifest_mutations:
        if mutation == "manifest-5001":
            def mutate(obj):
                template = dict(obj["missing_photos"][0])
                obj["missing_photos"] = [dict(template) for _ in range(5001)]
                obj["missing_count"] = len(obj["missing_photos"])
            _mutate_manifest(entries, mutate)
        elif mutation == "manifest-bad-position":
            def mutate(obj):
                obj["missing_photos"][0]["source_order"] = "1"
            _mutate_manifest(entries, mutate)
        elif mutation == "manifest-source-order-over-i64":
            def mutate(obj):
                obj["missing_photos"][0]["source_order"] = ledger_common.I64_MAX + 1
            _mutate_manifest(entries, mutate)
        elif mutation == "manifest-source-index-over-i64":
            def mutate(obj):
                obj["missing_photos"][0]["source_index"] = ledger_common.I64_MAX + 1
            _mutate_manifest(entries, mutate)
        elif mutation == "manifest-missing-field":
            _mutate_manifest(entries, lambda obj: obj.pop("photo_bytes"))
        elif mutation == "manifest-extra-field":
            _mutate_manifest(entries, lambda obj: obj.update({"extra": 1}))
        elif mutation == "manifest-nonstrict":
            def raw_dup(data):
                text = data.decode("utf-8")
                return text.replace(
                    "\"format\":\"photo-package-v1\"",
                    "\"format\":\"photo-package-v1\",\"format\":\"photo-package-v1\"",
                    1,
                ).encode("utf-8")
            _mutate_manifest(entries, None, raw_override=raw_dup)
        elif mutation == "manifest-deep-nesting":
            def raw_deep(_data):
                return (
                    b'{"format":"photo-package-v1","x":'
                    + (b"[" * 1100)
                    + b"0"
                    + (b"]" * 1100)
                    + b"}"
                )
            _mutate_manifest(entries, None, raw_override=raw_deep)
        elif mutation == "manifest-over-1mib":
            _mutate_manifest(
                entries,
                None,
                raw_override=lambda data: data + (b" " * (ledger_common.PHOTO_MAX_MANIFEST_BYTES + 10)),
            )
        elif mutation == "manifest-kind-wrong":
            _mutate_manifest(entries, lambda obj: obj.update({"kind": "import"}))
        elif mutation == "manifest-key-absolute":
            def mutate(obj):
                obj["missing_photos"][0]["key"] = "/abs/secret.png"
            _mutate_manifest(entries, mutate)
        elif mutation == "manifest-invalid-whole-row":
            def mutate(obj):
                obj["invalid_refs"].append(dict(obj["invalid_refs"][0]))
            _mutate_manifest(entries, mutate)
        elif mutation == "manifest-counts-mismatch":
            def mutate(obj):
                obj["photos_included"] = obj["photos_included"] + 1
            _mutate_manifest(entries, mutate)
        _write_zip_entries_raw(out, entries)
        return out
    raise TestFailure("unknown validate mutation: " + mutation)


def _make_base_package(case, work_dir):
    ledger_path, mapping_path, photos_dir = _prepare_inputs(case, work_dir)
    out_path = os.path.join(work_dir, "base.zip")
    if case.get("base_kind", "export") == "build":
        args = [
            "--ledger", ledger_path,
            "--mapping", mapping_path,
            "--photos-dir", photos_dir,
            "--out", out_path,
        ]
        if case.get("strip_metadata"):
            args.append("--strip-metadata")
        rc, out, err = _run_cli(build_photo_package.main, args)
    elif case.get("base_kind") == "xlsx-high-ratio":
        args = [
            "--ledger", ledger_path,
            "--mapping", mapping_path,
            "--photos-dir", photos_dir,
            "--out", out_path,
        ]
        rc, out, err = _run_cli(build_photo_package.main, args)
    else:
        args = [
            "--ledger", ledger_path,
            "--photos-dir", photos_dir,
            "--mapping", mapping_path,
            "--out", out_path,
            "--exported-at-ms", str(case.get("exported_at_ms", 0)),
        ]
        rc, out, err = _run_cli(export_photo_package.main, args)
    _assert(rc == 0, "validate base build failed: %s" % (out + err))
    return out_path


def _exec_validate_case(case, work_dir):
    base_dir = os.path.join(work_dir, "base")
    os.makedirs(base_dir)
    base_zip = _make_base_package(case.get("base", {}), base_dir)
    mutated = _apply_mutation(base_zip, case.get("mutation", "none"), work_dir)
    rc, out, err = _run_cli(validate_photo_package.main, [mutated])
    _assert(out.strip() != "", "vector %s: validator produced no JSON" % case["id"])
    result = json.loads(out)
    if case.get("expect_ok"):
        _assert(rc == 0 and result.get("ok") is True, "vector %s: expected valid, got %s" % (case["id"], out))
    else:
        _assert(rc == 1 and result.get("ok") is False, "vector %s: expected invalid, got %s" % (case["id"], out))
        codes = [item.get("code") for item in result.get("errors", [])]
        expected_code = case.get("expect_error_code")
        if expected_code:
            _assert(expected_code in codes, "vector %s: expected code %s, got %s" % (case["id"], expected_code, codes))
        expected_text = case.get("expect_error_contains")
        if expected_text:
            _assert(expected_text in out, "vector %s: expected text %r in %s" % (case["id"], expected_text, out))
    return 1


def _exec_supplement_case(case, _work_dir):
    conflict_rows = 0
    invalid_rows = 0
    for index, raw in enumerate(case["rows"]):
        info = ledger_common.classify_img_json(raw)
        if info["has_valid"]:
            conflict_rows += 1
        if info["has_invalid"]:
            invalid_rows += 1
        if "expect_empty" in case:
            _assert(
                info["empty"] is case["expect_empty"][index],
                "vector %s: row %d empty=%s expected %s" % (
                    case["id"],
                    index,
                    info["empty"],
                    case["expect_empty"][index],
                ),
            )
    _assert(conflict_rows == case["expect_conflict_rows"], "vector %s: conflict_rows %s" % (case["id"], conflict_rows))
    _assert(invalid_rows == case["expect_invalid_img_rows"], "vector %s: invalid_img_rows %s" % (case["id"], invalid_rows))
    return 1


def _exec_display_case(case, _work_dir):
    sentence = case["zh_template"].format(
        n=case["n"],
        position=case["position_zh"],
        filename=case["filename"],
        reason=case["reason_label"],
    )
    _assert(sentence == case["expect_zh"], "vector %s: unexpected frozen sentence %r" % (case["id"], sentence))
    _assert(case.get("forbid_zh", "") not in sentence, "vector %s: forbidden fragment present" % case["id"])
    _assert(case["position_en"] == "Position unknown (photo record damaged)", "vector %s: frozen English position changed" % case["id"])
    return 1


def _exec_fixture_case(case, layout, _work_dir):
    path = os.path.join(layout["skill_dir"], *case["path"].split("/"))
    _assert(os.path.isfile(path), "vector %s: missing fixture %s" % (case["id"], case["path"]))
    result = validate_photo_package.validate_photo_package_file(path)
    _assert(result["ok"], "vector %s: fixture invalid: %s" % (case["id"], result["errors"]))
    entries, _infos = _read_zip_dict(path)
    manifest = json.loads(entries["export-manifest.json"].decode("utf-8"))
    if "exported_at_ms" in case:
        _assert(
            manifest["exported_at_ms"] == case["exported_at_ms"],
            "vector %s: fixture exported_at_ms mismatch" % case["id"],
        )
    counts = case.get("expect_counts")
    if counts:
        actual_counts = {
            "photos_included": manifest["photos_included"],
            "missing_count": manifest["missing_count"],
            "unsupported_count": manifest["unsupported_count"],
            "invalid_count": len(manifest["invalid_refs"]),
        }
        for key, expected in counts.items():
            _assert(
                actual_counts.get(key) == expected,
                "vector %s: count %s=%s expected %s" % (
                    case["id"], key, actual_counts.get(key), expected,
                ),
            )
    return 1


def test_photo_vectors(layout):
    vec_path = os.path.join(layout["skill_dir"], "test-vectors", "photo-cases.json")
    _assert(os.path.isfile(vec_path), "missing test-vectors/photo-cases.json")
    with open(vec_path, "r", encoding="utf-8") as handle:
        data = json.load(handle)
    cases = data.get("cases", [])
    empty_info = ledger_common.classify_img_json('{"s":[]}')
    _assert(empty_info["empty"] is True, 'classify_img_json must treat {"s":[]} as empty')
    _assert(len(cases) >= 45, "expected >= 45 photo vectors, got %d" % len(cases))
    tmp = tempfile.mkdtemp(prefix="rstar-photo-selftest-")
    try:
        for index, case in enumerate(cases):
            work_dir = os.path.join(tmp, "case-%03d" % index)
            os.makedirs(work_dir)
            kind = case["kind"]
            if kind == "build":
                _exec_build_case(case, work_dir)
            elif kind == "export":
                _exec_export_case(case, work_dir)
            elif kind == "validate":
                _exec_validate_case(case, work_dir)
            elif kind == "supplement":
                _exec_supplement_case(case, work_dir)
            elif kind == "display":
                _exec_display_case(case, work_dir)
            elif kind == "fixture":
                _exec_fixture_case(case, layout, work_dir)
            else:
                raise TestFailure("unknown vector kind: " + str(kind))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return len(cases)


def test_photo_examples(layout):
    skill_dir = layout["skill_dir"]
    template = os.path.join(skill_dir, "templates", "photo-mapping-template.csv")
    mapping = os.path.join(skill_dir, "examples", "photo-mapping-sample.csv")
    photos_dir = os.path.join(skill_dir, "examples", "photos-sample")
    ledger = os.path.join(skill_dir, "examples", "sample-ledger.csv")
    sample_zip = os.path.join(skill_dir, "examples", "photo-package-sample.zip")
    export_sample_zip = os.path.join(skill_dir, "examples", "photo-package-export-sample.zip")
    for path in (template, mapping, sample_zip, export_sample_zip):
        _assert(os.path.isfile(path), "missing photo example file: " + os.path.basename(path))
    for name in ("receipt-1.png", "receipt-2.jpg", "receipt-3.webp"):
        _assert(os.path.isfile(os.path.join(photos_dir, name)), "missing synthetic example image: " + name)
    with open(template, "rb") as handle:
        rows = ledger_common.read_photo_mapping_bytes(handle.read())
    _assert(len(rows) >= 1, "photo mapping template should contain a synthetic row")
    with open(mapping, "rb") as handle:
        rows = ledger_common.read_photo_mapping_bytes(handle.read())
    _assert(len(rows) >= 1, "photo mapping sample should contain rows")
    result = validate_photo_package.validate_photo_package_file(sample_zip)
    _assert(result["ok"], "examples/photo-package-sample.zip invalid: %s" % (result["errors"],))
    tmp = tempfile.mkdtemp(prefix="rstar-photo-example-")
    try:
        rebuilt = os.path.join(tmp, "rebuilt.zip")
        rc, out, err = _run_cli(build_photo_package.main, [
            "--ledger", ledger,
            "--mapping", mapping,
            "--photos-dir", photos_dir,
            "--out", rebuilt,
        ])
        _assert(rc == 0, "sample rebuild failed: %s" % (out + err))
        with open(sample_zip, "rb") as h1, open(rebuilt, "rb") as h2:
            _assert(h1.read() == h2.read(), "examples/photo-package-sample.zip is not reproducible from sources")
        exported = os.path.join(tmp, "export.zip")
        rc, out, err = _run_cli(export_photo_package.main, [
            "--ledger", ledger,
            "--photos-dir", photos_dir,
            "--mapping", mapping,
            "--out", exported,
            "--exported-at-ms", "1766300000000",
        ])
        _assert(rc == 0, "sample export failed: %s" % (out + err))
        result = validate_photo_package.validate_photo_package_file(exported)
        _assert(result["ok"], "sample export invalid: %s" % (result["errors"],))
        with open(export_sample_zip, "rb") as expected_handle, open(exported, "rb") as actual_handle:
            _assert(
                expected_handle.read() == actual_handle.read(),
                "examples/photo-package-export-sample.zip is not reproducible from sources",
            )
        entries, _infos = _read_zip_dict(exported)
        manifest = json.loads(entries["export-manifest.json"].decode("utf-8"))
        _assert(manifest["kind"] == "export" and manifest["exported_at_ms"] == 1766300000000, "sample export manifest fields wrong")
        _assert(manifest["photos_included"] == 4, "sample export should include four photo entries")
        _assert(manifest["photo_bytes"] == 69 + 69 + 160 + 42, "sample export photo_bytes should count repeated entries")

        interop_dir = os.path.join(tmp, "interop-fixture")
        os.makedirs(interop_dir)
        built_interop = _build_interop_fixture(interop_dir)
        interop_result = validate_photo_package.validate_photo_package_file(built_interop)
        _assert(interop_result["ok"], "interop fixture invalid: %s" % (interop_result["errors"],))
        if layout["mode"] == "repo":
            repo_root = os.path.dirname(os.path.dirname(skill_dir))
            committed_fixture = os.path.join(
                repo_root,
                "crates",
                "rstar-storage",
                "tests",
                "fixtures",
                "photo-package-skill-export-v1.zip",
            )
            _assert(
                os.path.isfile(committed_fixture),
                "missing committed interop fixture: crates/rstar-storage/tests/fixtures/photo-package-skill-export-v1.zip",
            )
            with open(committed_fixture, "rb") as expected_handle, open(built_interop, "rb") as actual_handle:
                _assert(
                    expected_handle.read() == actual_handle.read(),
                    "committed interop fixture differs from deterministic Skill export",
                )
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return 5


def _build_interop_fixture(work_dir):
    photos_dir = os.path.join(work_dir, "photos")
    os.makedirs(photos_dir)
    for rel, token in (("second.png", "png"), ("third.webp", "webp")):
        with open(os.path.join(photos_dir, rel), "wb") as handle:
            handle.write(_image_bytes(token, rel))
    rows = [
        [
            "支出", "2026-08-15 10:30:00", "餐饮", "午餐", "12.34", "现金",
            "", "", "", "", "", "", "合成互导一", "CNY", "", "", "", "",
        ],
        [
            "支出", "2026-08-15 11:00:00", "餐饮", "早餐", "5.67", "现金",
            "", "", "", "", "", "", "合成互导二", "CNY", "", "", "", "",
        ],
    ]
    ledger_path = os.path.join(work_dir, "ledger.csv")
    with open(ledger_path, "wb") as handle:
        handle.write(
            ledger_common.write_csv_bytes(
                ledger_common.STANDARD_HEADERS,
                rows,
                include_bom=True,
            )
        )
    mapping_path = os.path.join(work_dir, "mapping.csv")
    _write_synthetic_mapping(mapping_path, [
        [1, "missing.png", 1],
        [1, "second.png", 2],
        [1, "third.webp", 3],
        [2, "", 1],
    ])
    out_path = os.path.join(work_dir, "photo-package-skill-export-v1.zip")
    rc, out, err = _run_cli(export_photo_package.main, [
        "--ledger", ledger_path,
        "--photos-dir", photos_dir,
        "--mapping", mapping_path,
        "--out", out_path,
        "--exported-at-ms", "1766300000000",
    ])
    _assert(rc == 0, "interop fixture export failed: %s" % (out + err))
    entries, _infos = _read_zip_dict(out_path)
    manifest = json.loads(entries["export-manifest.json"].decode("utf-8"))
    _assert(manifest["photos_included"] == 2, "interop fixture photo count mismatch")
    _assert(manifest["missing_count"] == 1, "interop fixture missing count mismatch")
    _assert(manifest["unsupported_count"] == 0, "interop fixture unsupported count mismatch")
    _assert(len(manifest["invalid_refs"]) == 1, "interop fixture invalid count mismatch")
    _assert(
        manifest["missing_photos"][0]["data_row"] == 1
        and manifest["missing_photos"][0]["source_order"] == 1,
        "interop fixture missing source_order mismatch",
    )
    invalid = manifest["invalid_refs"][0]
    _assert(
        invalid["data_row"] == 2
        and invalid["source_order"] is None
        and invalid["source_index"] is None
        and invalid["key"] == ""
        and invalid["reason"] == "invalid_img_json",
        "interop fixture whole-row invalid vector mismatch",
    )
    return out_path


def main(argv):
    root = os.getcwd()
    idx = 0
    while idx < len(argv):
        if argv[idx] == "--root":
            if idx + 1 >= len(argv):
                sys.stderr.write("error: missing value for --root\n")
                return 2
            root = argv[idx + 1]
            idx += 2
        elif argv[idx] in ("-h", "--help"):
            sys.stdout.write("usage: self_test.py [--root <repo-or-skill-root>]\n")
            return 0
        else:
            sys.stderr.write("error: unknown option\n")
            return 2

    layout = _detect_layout(root)
    if layout is None:
        sys.stderr.write("error: cannot detect repo root or packaged skill root\n")
        return 2

    try:
        digest, photo_digest = test_spec_checksum(layout)
        n_scripts = test_ast_purity(layout)
        n_samples = test_templates_and_examples(layout)
        n_vectors = test_vectors(layout)
        n_security = test_xlsx_security_and_legacy()
        n_rt = test_roundtrip_and_desensitization()
        n_photo_examples = test_photo_examples(layout)
        n_photo_vectors = test_photo_vectors(layout)
    except TestFailure as exc:
        sys.stderr.write("FAIL: " + str(exc) + "\n")
        return 1
    except Exception as exc:
        sys.stderr.write("ERROR: unexpected test exception: %s\n" % type(exc).__name__)
        return 1

    sys.stdout.write("standard-ledger-v1.md sha256: %s\n" % digest)
    sys.stdout.write("photo-package-v1.md sha256: %s\n" % photo_digest)
    sys.stdout.write(
        "self_test (%s): PASS (scripts=%d, samples=%d, vectors=%d, security=%d, roundtrip_privacy=%d, photo_examples=%d, photo_vectors=%d)\n"
        % (
            layout["mode"],
            n_scripts,
            n_samples,
            n_vectors,
            n_security,
            n_rt,
            n_photo_examples,
            n_photo_vectors,
        )
    )
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
