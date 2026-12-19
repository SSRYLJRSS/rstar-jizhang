#!/usr/bin/env python3
# Self-test for the Rstar standard-ledger-v1 conversion skill.
# Supports both repository root and packaged skill root layouts.
# Pure Python 3.8+ standard library. Zero network, zero third-party deps.
# Exit codes: 0 pass, 1 test failure, 2 usage/environment error.

import ast
import io
import json
import os
import shutil
import sys
import tempfile
import zipfile

sys.dont_write_bytecode = True

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, SCRIPT_DIR)

import csv_xlsx_convert  # noqa: E402
import ledger_common  # noqa: E402
import validate_ledger_table  # noqa: E402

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
    return digest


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
    _assert(checked >= 4, "expected at least 4 python scripts")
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
        digest = test_spec_checksum(layout)
        n_scripts = test_ast_purity(layout)
        n_samples = test_templates_and_examples(layout)
        n_vectors = test_vectors(layout)
        n_security = test_xlsx_security_and_legacy()
        n_rt = test_roundtrip_and_desensitization()
    except TestFailure as exc:
        sys.stderr.write("FAIL: " + str(exc) + "\n")
        return 1
    except Exception as exc:
        sys.stderr.write("ERROR: unexpected test exception: %s\n" % type(exc).__name__)
        return 1

    sys.stdout.write("standard-ledger-v1.md sha256: %s\n" % digest)
    sys.stdout.write(
        "self_test (%s): PASS (scripts=%d, samples=%d, vectors=%d, security=%d, roundtrip_privacy=%d)\n"
        % (layout["mode"], n_scripts, n_samples, n_vectors, n_security, n_rt)
    )
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
