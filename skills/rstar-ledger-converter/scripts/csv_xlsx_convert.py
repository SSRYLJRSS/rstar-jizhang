#!/usr/bin/env python3
# Lossless converter between Rstar standard-ledger-v1 or v2 CSV and XLSX (pure stdlib).
# Read-only input: never modifies the source file and refuses to overwrite input.
# v2 input keeps the version marker row, exact 29-column header, and import keys.
# Exit codes: 0 success, 1 invalid input format/content, 2 usage/IO error.

import os
import sys
import tempfile

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from ledger_common import (  # noqa: E402
    STANDARD_HEADERS,
    STANDARD_HEADERS_V2,
    STANDARD_LEDGER_V2_MARKER,
    STANDARD_SHEET_NAME,
    LedgerIOError,
    detect_format,
    read_tabular_file_ex,
    write_csv_bytes,
    write_xlsx_bytes,
)


def _parse_args(argv):
    opts = {
        "input": None,
        "output": None,
        "no_bom": False,
    }
    idx = 0
    while idx < len(argv):
        arg = argv[idx]
        if arg == "--in":
            if idx + 1 >= len(argv):
                return None, "missing value for --in"
            opts["input"] = argv[idx + 1]
            idx += 2
        elif arg == "--out":
            if idx + 1 >= len(argv):
                return None, "missing value for --out"
            opts["output"] = argv[idx + 1]
            idx += 2
        elif arg == "--no-bom":
            opts["no_bom"] = True
            idx += 1
        elif arg in ("-h", "--help"):
            return "HELP", None
        else:
            return None, "unknown option"
    if not opts["input"] or not opts["output"]:
        return None, "both --in and --out are required"
    return opts, None


def _print_usage(stream):
    stream.write(
        "usage: csv_xlsx_convert.py --in <src.csv|src.xlsx> --out <dst.xlsx|dst.csv> "
        "[--no-bom]\n"
    )


def main(argv):
    opts, err = _parse_args(argv)
    if opts == "HELP":
        _print_usage(sys.stdout)
        return 0
    if err is not None:
        sys.stderr.write("error: " + err + "\n")
        _print_usage(sys.stderr)
        return 2

    in_path = opts["input"]
    out_path = opts["output"]
    in_fmt = detect_format(in_path)
    out_fmt = detect_format(out_path)
    if in_fmt is None or out_fmt is None:
        sys.stderr.write("error: unsupported_extension: input and output must be .csv or .xlsx\n")
        return 2
    same_target = False
    if os.path.exists(in_path) and os.path.exists(out_path):
        try:
            same_target = os.path.samefile(in_path, out_path)
        except OSError:
            same_target = False
    if not same_target:
        same_target = os.path.normcase(os.path.realpath(in_path)) == os.path.normcase(os.path.realpath(out_path))
    if same_target:
        sys.stderr.write("error: refuse_overwrite_input: output path must differ from input path\n")
        return 2

    try:
        _fmt, version, header, rows, legacy_flag = read_tabular_file_ex(in_path)
    except LedgerIOError as exc:
        code = 2 if exc.code in ("unsupported_extension", "file_not_found", "file_unreadable") else 1
        sys.stderr.write("error: %s: %s\n" % (exc.code, exc.detail))
        return code

    if legacy_flag:
        sys.stderr.write("error: legacy_xlsx_six_sheets: cannot convert legacy 6-sheet XLSX directly\n")
        return 1

    if version == "v2":
        if header != STANDARD_HEADERS_V2:
            sys.stderr.write("error: invalid_header: input header must match the exact 29 standard-v2 columns\n")
            return 1
        leading_rows = (("#rstar-standard-ledger-v2",),)
    else:
        if header != STANDARD_HEADERS:
            sys.stderr.write("error: invalid_header: input header must match the 18 standard columns\n")
            return 1
        leading_rows = ()

    normalized_rows = []
    width = len(header)
    for _row_num, cells in rows:
        if len(cells) != width:
            sys.stderr.write("error: column_count_mismatch: row column count does not match header\n")
            return 1
        normalized_rows.append(cells)

    tmp_path = None
    try:
        if out_fmt == "xlsx":
            payload = write_xlsx_bytes(
                header,
                normalized_rows,
                sheet_name=STANDARD_SHEET_NAME,
                leading_rows=leading_rows,
            )
        else:
            payload = write_csv_bytes(
                header,
                normalized_rows,
                include_bom=not opts["no_bom"],
                leading_rows=leading_rows,
            )
        parent = os.path.dirname(os.path.abspath(out_path)) or "."
        if parent and not os.path.isdir(parent):
            os.makedirs(parent)
        tmp_fd, tmp_path = tempfile.mkstemp(prefix=".csv-xlsx-", suffix=".part", dir=parent)
        os.close(tmp_fd)
        with open(tmp_path, "wb") as handle:
            handle.write(payload)
        os.replace(tmp_path, out_path)
        tmp_path = None
    except LedgerIOError as exc:
        sys.stderr.write("error: %s: %s\n" % (exc.code, exc.detail))
        return 1
    except OSError:
        sys.stderr.write("error: write_failed: cannot write output file\n")
        return 2
    finally:
        if tmp_path is not None and os.path.exists(tmp_path):
            try:
                os.remove(tmp_path)
            except OSError:
                pass

    sys.stdout.write("OK %s->%s (%d rows)\n" % (in_fmt, out_fmt, len(normalized_rows)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
