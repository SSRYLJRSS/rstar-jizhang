#!/usr/bin/env python3
# Build a Rstar photo-package-v1/v2 import package from a standard ledger, a
# 3-column mapping CSV, a strict rstar-book-context.v1 JSON file, and a local
# photo directory (pure Python 3.8+ standard library, zero network, read-only inputs).
# Exit codes: 0 success, 1 content/validation error, 2 usage/context/IO error.

import csv
import hashlib
import io
import json
import os
import re
import sys
import tempfile

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import ledger_common as lc  # noqa: E402
import validate_photo_package  # noqa: E402

UINT_RE = re.compile(r"^[0-9]+$", re.ASCII)


def _print_usage(stream):
    stream.write(
        "usage: build_photo_package.py --ledger <standard.csv|standard.xlsx> "
        "--mapping <mapping.csv> --photos-dir <dir> --ledger-context <ctx.json> "
        "--out <package.zip> [--strip-metadata] [--receipt-dir <dir>]\n"
    )


def _parse_args(argv):
    opts = {
        "ledger": None,
        "mapping": None,
        "photos_dir": None,
        "ledger_context": None,
        "out": None,
        "receipt_dir": None,
        "strip_metadata": False,
    }
    index = 0
    while index < len(argv):
        arg = argv[index]
        if arg == "--strip-metadata":
            opts["strip_metadata"] = True
            index += 1
        elif arg in ("-h", "--help"):
            return "HELP", None
        elif arg in (
            "--ledger",
            "--mapping",
            "--photos-dir",
            "--ledger-context",
            "--out",
            "--receipt-dir",
        ):
            if index + 1 >= len(argv):
                return None, "missing value for " + arg
            key = arg[2:].replace("-", "_")
            if opts[key] is not None:
                return None, "duplicate option " + arg
            opts[key] = argv[index + 1]
            index += 2
        else:
            return None, "unknown or unexpected argument"
    return opts, None


def _json_line(payload):
    sys.stdout.write(json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n")


def _failure_errors(errors):
    return {
        "ok": False,
        "mode": "strict_context",
        "deliverable": False,
        "errors": errors,
    }


def _same_file(left, right):
    try:
        if os.path.exists(left) and os.path.exists(right) and os.path.samefile(left, right):
            return True
    except OSError:
        pass
    return os.path.normcase(os.path.realpath(left)) == os.path.normcase(os.path.realpath(right))


def _load_standard_ledger(path, ledger_ctx):
    fmt = lc.detect_format(path)
    if fmt is None:
        raise lc.LedgerIOError("unsupported_extension", "ledger must be .csv or .xlsx")
    _fmt, version, header, rows, legacy_flag = lc.read_tabular_file_ex(path)
    if legacy_flag:
        raise lc.LedgerIOError("legacy_xlsx_six_sheets", "legacy 6-sheet XLSX is not accepted")
    expected_header = lc.STANDARD_HEADERS_V2 if version == "v2" else lc.STANDARD_HEADERS
    if header != expected_header:
        columns = "29" if version == "v2" else "18"
        raise lc.LedgerIOError(
            "invalid_header",
            "ledger header must match the %s standard columns" % columns,
        )
    lc.ensure_strict_context_members(ledger_ctx, header, rows)
    result = lc.validate_table(header, rows, ledger_ctx)
    if not result.get("ok"):
        first = result.get("errors", [{}])[0]
        raise lc.LedgerIOError(str(first.get("code", "invalid_row")), "ledger row validation failed")
    ordinary_rows = lc.photo_ordinary_data_rows(version, rows)
    return fmt, len(rows), ordinary_rows


def _resolve_photo(photos_dir, rel_path):
    """Return absolute path inside photos_dir or raise a sanitized error."""
    base_real = os.path.realpath(photos_dir)
    candidate = os.path.abspath(os.path.join(photos_dir, *rel_path.split("/")))
    if not os.path.exists(candidate):
        raise lc.LedgerIOError("missing_photo", "referenced photo file does not exist")
    if not os.path.isfile(candidate):
        raise lc.LedgerIOError("read_error", "referenced photo path is not a regular file")
    real = os.path.realpath(candidate)
    base_prefix = base_real
    if not base_prefix.endswith(os.sep):
        base_prefix = base_prefix + os.sep
    if real != base_real and not real.startswith(base_prefix):
        raise lc.LedgerIOError("read_error", "referenced photo path escapes the photo directory")
    return candidate


def _read_photo(path):
    try:
        with open(path, "rb") as handle:
            data = handle.read(lc.PHOTO_MAX_BYTES + 1)
    except OSError:
        raise lc.LedgerIOError("read_error", "referenced photo file cannot be read")
    if len(data) > lc.PHOTO_MAX_BYTES:
        raise lc.LedgerIOError("photo_too_large", "a photo exceeds 8 MiB")
    return data


def _collect_photos(mapping_rows, ledger_rows, ordinary_rows, photos_dir, strip_metadata):
    parsed = []
    seen_pairs = set()
    by_row = {}
    for cells in mapping_rows:
        row_text = cells[0].strip()
        path = cells[1]
        order_text = cells[2].strip()
        if not UINT_RE.match(row_text) or not UINT_RE.match(order_text):
            raise lc.LedgerIOError("invalid_mapping", "data row and order must be ASCII integers")
        data_row = int(row_text, 10)
        order = int(order_text, 10)
        if data_row < 1 or data_row > ledger_rows:
            raise lc.LedgerIOError("row_out_of_range", "mapping data row is outside ledger range")
        if order < 1:
            raise lc.LedgerIOError("invalid_order", "mapping order must start at 1")
        ok, _detail = lc.validate_photo_relpath(path, require_photos_prefix=False)
        if not ok:
            raise lc.LedgerIOError("unsafe_path", "mapping image path violates path rules")
        if data_row not in ordinary_rows:
            raise lc.LedgerIOError(
                "photo_row_not_allowed",
                "mapping data row must reference an ordinary row",
            )
        pair = (data_row, order)
        if pair in seen_pairs:
            raise lc.LedgerIOError("duplicate_mapping", "duplicate mapping for the same data row and order")
        seen_pairs.add(pair)
        by_row.setdefault(data_row, []).append(order)
        parsed.append((data_row, order, path))

    for orders in by_row.values():
        orders.sort()
        if orders != list(range(1, len(orders) + 1)):
            raise lc.LedgerIOError("invalid_order", "each data row's photo order must be continuous 1..K")

    photos = []
    used_package_paths = set()
    total_bytes = 0
    if len(parsed) > lc.PHOTO_MAX_COUNT:
        raise lc.LedgerIOError("too_many_photos", "photo count exceeds 2000")
    for data_row, order, rel_path in sorted(parsed, key=lambda item: (item[0], item[1])):
        source_path = _resolve_photo(photos_dir, rel_path)
        data = _read_photo(source_path)
        fmt = lc.match_photo_format(rel_path, data)
        if fmt is None:
            raise lc.LedgerIOError("unsupported_photo_format", "photo extension and magic must be JPEG/PNG/WebP")
        if strip_metadata:
            data = lc.strip_photo_metadata(data, fmt)
            if lc.match_photo_format(rel_path, data) is None:
                raise lc.LedgerIOError("strip_metadata_failed", "stripped photo is no longer a valid format")
        basename = rel_path.rsplit("/", 1)[-1]
        package_path = "photos/" + ("%04d" % data_row) + "/" + basename
        ok, _detail = lc.validate_photo_relpath(package_path, require_photos_prefix=True)
        if not ok:
            raise lc.LedgerIOError("unsafe_path", "packaged photo path violates path rules")
        lowered = package_path.lower()
        if lowered in used_package_paths:
            raise lc.LedgerIOError("duplicate_mapping", "duplicate photo filename in the package")
        used_package_paths.add(lowered)
        digest = hashlib.sha256(data).hexdigest()
        total_bytes += len(data)
        if total_bytes > lc.PHOTO_MAX_UNCOMPRESSED_BYTES:
            raise lc.LedgerIOError("package_too_large", "uncompressed photo bytes exceed 128 MiB")
        photos.append({
            "data_row": data_row,
            "order": order,
            "path": package_path,
            "sha256": digest,
            "bytes": data,
        })
    return photos


def _read_exact_bytes(path, cap):
    try:
        with open(path, "rb") as handle:
            data = handle.read(cap + 1)
    except OSError:
        raise lc.LedgerIOError("file_unreadable", "input file cannot be read")
    if len(data) > cap:
        raise lc.LedgerIOError("file_too_large", "input file exceeds size limit")
    return data


def _build_zip_bytes(ledger_name, ledger_bytes, photos):
    rows = [[str(p["data_row"]), str(p["order"]), p["path"], p["sha256"]] for p in photos]
    photos_csv = lc.write_csv_bytes(lc.PHOTO_PHOTOS_HEADERS, rows, include_bom=False)
    entries = [
        (ledger_name, ledger_bytes, False),
        (lc.PHOTO_MANIFEST_FILE, photos_csv, False),
    ]
    for photo in photos:
        entries.append((photo["path"], photo["bytes"], True))
    return entries


def build_package(ledger_path, mapping_path, photos_dir, out_path, ledger_ctx, strip_metadata=False):
    """Build and atomically write a photo-package-v1/v2 import ZIP."""
    if not os.path.isdir(photos_dir):
        raise lc.LedgerIOError("photos_dir_missing", "photo directory does not exist")
    fmt, ledger_rows, ordinary_rows = _load_standard_ledger(ledger_path, ledger_ctx)
    if ledger_rows == 0:
        raise lc.LedgerIOError("no_ledger_rows", "没有可转换的账目")
    mapping_rows = lc.read_photo_mapping_file(mapping_path)
    photos = _collect_photos(mapping_rows, ledger_rows, ordinary_rows, photos_dir, strip_metadata)
    ledger_name = "ledger.csv" if fmt == "csv" else "ledger.xlsx"
    ledger_cap = lc.MAX_CSV_BYTES if fmt == "csv" else lc.MAX_XLSX_ZIP_BYTES
    ledger_bytes = _read_exact_bytes(ledger_path, ledger_cap)
    entries = _build_zip_bytes(ledger_name, ledger_bytes, photos)
    if len(entries) > lc.PHOTO_MAX_ZIP_ENTRIES:
        raise lc.LedgerIOError("too_many_entries", "ZIP entry count exceeds limit")

    out_dir = os.path.dirname(os.path.abspath(out_path)) or "."
    if not os.path.isdir(out_dir):
        raise lc.LedgerIOError("output_dir_missing", "output directory does not exist")
    tmp_fd, tmp_path = tempfile.mkstemp(prefix=".photo-package-", suffix=".part", dir=out_dir)
    os.close(tmp_fd)
    try:
        lc.write_photo_zip_entries(tmp_path, entries)
        if os.path.getsize(tmp_path) > lc.PHOTO_MAX_PACKAGE_ZIP_BYTES:
            raise lc.LedgerIOError("package_too_large", "ZIP file exceeds 64 MiB")
        result = validate_photo_package.validate_photo_package_file(tmp_path, ledger_ctx)
        if not result.get("ok"):
            first = result.get("errors", [{}])[0]
            raise lc.LedgerIOError(
                "self_check_failed",
                str(first.get("code", "unknown")) + ": " + str(first.get("detail", "")),
            )
        os.replace(tmp_path, out_path)
        tmp_path = None
    finally:
        if tmp_path is not None and os.path.exists(tmp_path):
            try:
                os.remove(tmp_path)
            except OSError:
                pass
    return len(photos)


def main(argv):
    opts, error = _parse_args(argv)
    if opts == "HELP":
        _print_usage(sys.stdout)
        return 0
    if error is not None:
        sys.stderr.write("error: " + error + "\n")
        _print_usage(sys.stderr)
        return 2
    if not opts["ledger_context"]:
        _json_line(_failure_errors([{
            "code": "context_required",
            "detail": "missing required --ledger-context",
        }]))
        return 2
    for key in ("ledger", "mapping", "photos_dir", "out"):
        if not opts[key]:
            sys.stderr.write("error: missing required option --" + key.replace("_", "-") + "\n")
            _print_usage(sys.stderr)
            return 2
    try:
        ledger_ctx = lc.load_strict_context(opts["ledger_context"])
    except lc.LedgerIOError as exc:
        _json_line(_failure_errors([{"code": exc.code, "detail": exc.detail}]))
        return 2
    for input_path in (opts["ledger"], opts["mapping"]):
        if not os.path.isfile(input_path):
            _json_line(_failure_errors([{
                "code": "input_not_found",
                "detail": "input file not found or unreadable",
            }]))
            return 2
    if _same_file(opts["out"], opts["ledger"]) or _same_file(opts["out"], opts["mapping"]):
        _json_line(_failure_errors([{
            "code": "output_path_conflict",
            "detail": "output path must differ from input paths",
        }]))
        return 2
    try:
        count = build_package(
            opts["ledger"],
            opts["mapping"],
            opts["photos_dir"],
            opts["out"],
            ledger_ctx,
            strip_metadata=opts["strip_metadata"],
        )
        if opts["receipt_dir"]:
            lc.write_sidecar_receipt(
                opts["receipt_dir"],
                "build",
                opts["out"],
                extra_fields=(("photos", count),),
            )
    except lc.LedgerIOError as exc:
        detail = "没有可转换的账目" if exc.code == "no_ledger_rows" else exc.detail
        _json_line(_failure_errors([{"code": exc.code, "detail": detail}]))
        exit_code = 2 if (
            exc.code in ("file_unreadable", "output_dir_missing")
            or exc.code.startswith("context_")
        ) else 1
        return exit_code
    except OSError:
        _json_line(_failure_errors([{
            "code": "io_error",
            "detail": "cannot write output package",
        }]))
        return 2
    _json_line({
        "ok": True,
        "mode": "strict_context",
        "deliverable": True,
        "command": "build",
        "photos": count,
    })
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
