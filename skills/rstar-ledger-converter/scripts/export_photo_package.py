#!/usr/bin/env python3
# Export a Rstar photo-package-v1/v2 package from a standard ledger, a 3-column
# source mapping, a strict rstar-book-context.v1 JSON file, and a local photo
# directory (pure Python 3.8+ standard library, zero network, read-only inputs).
# Exit codes: 0 success, 1 content/validation error, 2 usage/context/IO error.

import hashlib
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
        "usage: export_photo_package.py --ledger <standard.csv|standard.xlsx> "
        "--photos-dir <dir> --mapping <mapping.csv> --ledger-context <ctx.json> "
        "--out <package.zip> [--exported-at-ms <i64>] [--receipt-dir <dir>]\n"
    )


def _parse_args(argv):
    opts = {
        "ledger": None,
        "photos_dir": None,
        "mapping": None,
        "ledger_context": None,
        "out": None,
        "receipt_dir": None,
        "exported_at_ms": 0,
        "exported_at_set": False,
    }
    index = 0
    while index < len(argv):
        arg = argv[index]
        if arg in ("-h", "--help"):
            return "HELP", None
        elif arg in (
            "--ledger",
            "--photos-dir",
            "--mapping",
            "--ledger-context",
            "--out",
            "--receipt-dir",
            "--exported-at-ms",
        ):
            if index + 1 >= len(argv):
                return None, "missing value for " + arg
            if arg == "--exported-at-ms":
                raw = argv[index + 1]
                if not re.match(r"^-?[0-9]+$", raw, re.ASCII):
                    return None, "--exported-at-ms must be an integer"
                value = int(raw, 10)
                if value < lc.I64_MIN or value > lc.I64_MAX:
                    return None, "--exported-at-ms is outside i64 range"
                opts["exported_at_ms"] = value
                opts["exported_at_set"] = True
            else:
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


def _load_ledger(path, ledger_ctx):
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
    return [cells for _row_num, cells in rows], version, ordinary_rows


def _skip_item(data_row, source_order, detail_id, source_batch_id, key, reason):
    return {
        "data_row": data_row,
        "source_order": source_order,
        "source_index": None,
        "detail_id": detail_id,
        "source_batch_id": source_batch_id,
        "key": key,
        "reason": reason,
    }


def _parse_mapping(mapping_rows, ledger_rows, ordinary_rows):
    parsed = []
    seen_pairs = set()
    for index, cells in enumerate(mapping_rows):
        row_text = cells[0].strip()
        path = cells[1]
        order_text = cells[2].strip()
        if not UINT_RE.match(row_text):
            raise lc.LedgerIOError("invalid_mapping", "mapping data row must be an ASCII integer")
        data_row = int(row_text, 10)
        if data_row < 1 or data_row > ledger_rows:
            raise lc.LedgerIOError("row_out_of_range", "mapping data row is outside ledger range")
        if data_row not in ordinary_rows:
            raise lc.LedgerIOError(
                "photo_row_not_allowed",
                "mapping data row must reference an ordinary row",
            )
        source_order = None
        if order_text != "":
            if not UINT_RE.match(order_text):
                raise lc.LedgerIOError("invalid_mapping", "mapping order must be an integer or empty")
            source_order = int(order_text, 10)
            if source_order < 1:
                raise lc.LedgerIOError("invalid_mapping", "mapping order must be positive")
            pair = (data_row, source_order)
            if pair in seen_pairs:
                raise lc.LedgerIOError("invalid_mapping", "duplicate mapping data row and order")
            seen_pairs.add(pair)
        parsed.append({
            "data_row": data_row,
            "path": path,
            "source_order": source_order,
            "index": index,
        })
    return parsed


def _resolve_photo(photos_dir, rel_path):
    base_real = os.path.realpath(photos_dir)
    candidate = os.path.abspath(os.path.join(photos_dir, *rel_path.split("/")))
    if not os.path.exists(candidate):
        return None, "missing_file"
    if not os.path.isfile(candidate):
        return None, "read_error"
    real = os.path.realpath(candidate)
    base_prefix = base_real if base_real.endswith(os.sep) else base_real + os.sep
    if real != base_real and not real.startswith(base_prefix):
        return None, "read_error"
    return candidate, None


def _read_bounded(path):
    try:
        with open(path, "rb") as handle:
            data = handle.read(lc.PHOTO_MAX_BYTES + 1)
    except OSError:
        return None, "read_error"
    if len(data) > lc.PHOTO_MAX_BYTES:
        return None, "photo_too_large"
    return data, None


def _process_photos(parsed, ledger_rows, photos_dir):
    grouped = {}
    for item in parsed:
        grouped.setdefault(item["data_row"], []).append(item)

    photos = []
    missing = []
    unsupported = []
    invalid = []
    photo_bytes = 0
    per_row_order = {}

    for data_row in sorted(grouped.keys()):
        items = grouped[data_row]
        if any(item["path"] == "" for item in items):
            invalid.append(_skip_item(data_row, None, None, None, "", "invalid_img_json"))
            continue
        items.sort(key=lambda item: (
            item["source_order"] is None,
            item["source_order"] if item["source_order"] is not None else 0,
            item["index"],
        ))
        for item in items:
            raw_path = item["path"]
            source_order = item["source_order"]
            ok, _detail = lc.validate_photo_relpath(raw_path, require_photos_prefix=False)
            if not ok:
                invalid.append(_skip_item(
                    data_row, source_order, None, None, "", "invalid_img_json",
                ))
                continue
            source_path, reason = _resolve_photo(photos_dir, raw_path)
            if reason == "missing_file":
                missing.append(_skip_item(
                    data_row, source_order, None, None, raw_path, "missing_file",
                ))
                continue
            if reason is not None:
                unsupported.append(_skip_item(
                    data_row, source_order, None, None, raw_path, reason,
                ))
                continue
            data, reason = _read_bounded(source_path)
            if reason is not None:
                unsupported.append(_skip_item(
                    data_row, source_order, None, None, raw_path, reason,
                ))
                continue
            fmt = lc.match_photo_format(raw_path, data)
            if fmt is None:
                unsupported.append(_skip_item(
                    data_row, source_order, None, None, raw_path, "unsupported_format",
                ))
                continue
            digest = hashlib.sha256(data).hexdigest()
            new_order = per_row_order.get(data_row, 0) + 1
            per_row_order[data_row] = new_order
            package_path = "photos/r%d/%d_%s.%s" % (data_row, new_order, digest, fmt)
            ok, _detail = lc.validate_photo_relpath(package_path, require_photos_prefix=True)
            if not ok:
                raise lc.LedgerIOError("unsafe_path", "generated package path violates path rules")
            photos.append({
                "data_row": data_row,
                "order": new_order,
                "path": package_path,
                "sha256": digest,
                "bytes": data,
            })
            photo_bytes += len(data)
            if len(photos) > lc.PHOTO_MAX_COUNT:
                raise lc.LedgerIOError("export_limit_exceeded", "included photo count exceeds 2000")
            if photo_bytes > lc.PHOTO_MAX_UNCOMPRESSED_BYTES:
                raise lc.LedgerIOError("export_limit_exceeded", "included photo bytes exceed 128 MiB")

    total_skipped = len(missing) + len(unsupported) + len(invalid)
    if total_skipped > lc.PHOTO_MAX_SKIPPED:
        raise lc.LedgerIOError("export_limit_exceeded", "skipped photo entries exceed 5000")
    return photos, missing, unsupported, invalid, photo_bytes


def _manifest_bytes(manifest):
    raw = json.dumps(manifest, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    if len(raw) > lc.PHOTO_MAX_MANIFEST_BYTES:
        raise lc.LedgerIOError("export_limit_exceeded", "manifest exceeds 1 MiB")
    return raw


def build_export_package(
    ledger_path,
    photos_dir,
    mapping_path,
    out_path,
    ledger_ctx,
    exported_at_ms=0,
):
    """Build and atomically write a photo-package-v1/v2 export ZIP."""
    if not os.path.isdir(photos_dir):
        raise lc.LedgerIOError("photos_dir_missing", "photo directory does not exist")
    rows, version, ordinary_rows = _load_ledger(ledger_path, ledger_ctx)
    if len(rows) == 0:
        raise lc.LedgerIOError("no_ledger_rows", "没有可转换的账目")
    mapping_rows = lc.read_photo_mapping_file(mapping_path)
    parsed = _parse_mapping(mapping_rows, len(rows), ordinary_rows)
    photos, missing, unsupported, invalid, photo_bytes = _process_photos(
        parsed, len(rows), photos_dir,
    )
    manifest = {
        "format": lc.photo_package_format(version),
        "kind": "export",
        "exported_at_ms": exported_at_ms,
        "ledger_file": "ledger.csv",
        "ledger_rows": len(rows),
        "photos_included": len(photos),
        "photo_bytes": photo_bytes,
        "missing_count": len(missing),
        "unsupported_count": len(unsupported),
        "missing_photos": missing,
        "unsupported_photos": unsupported,
        "invalid_refs": invalid,
    }
    manifest_raw = _manifest_bytes(manifest)
    if version == "v2":
        ledger_csv = lc.write_csv_bytes(
            lc.STANDARD_HEADERS_V2,
            rows,
            include_bom=True,
            lineterminator="\r\n",
            leading_rows=[[lc.STANDARD_LEDGER_V2_MARKER]],
        )
    else:
        ledger_csv = lc.write_csv_bytes(
            lc.STANDARD_HEADERS,
            rows,
            include_bom=True,
            lineterminator="\r\n",
        )
    photo_rows = [[str(p["data_row"]), str(p["order"]), p["path"], p["sha256"]] for p in photos]
    photos_csv = lc.write_csv_bytes(lc.PHOTO_PHOTOS_HEADERS, photo_rows, include_bom=False)
    entries = [
        ("ledger.csv", ledger_csv, False),
        (lc.PHOTO_MANIFEST_FILE, photos_csv, False),
    ]
    for photo in photos:
        entries.append((photo["path"], photo["bytes"], True))
    entries.append((lc.PHOTO_EXPORT_MANIFEST_FILE, manifest_raw, False))
    if len(entries) > lc.PHOTO_MAX_ZIP_ENTRIES:
        raise lc.LedgerIOError("export_limit_exceeded", "ZIP entry count exceeds limit")

    out_dir = os.path.dirname(os.path.abspath(out_path)) or "."
    if not os.path.isdir(out_dir):
        raise lc.LedgerIOError("output_dir_missing", "output directory does not exist")
    tmp_fd, tmp_path = tempfile.mkstemp(prefix=".photo-export-", suffix=".part", dir=out_dir)
    os.close(tmp_fd)
    try:
        lc.write_photo_zip_entries(tmp_path, entries)
        if os.path.getsize(tmp_path) > lc.PHOTO_MAX_PACKAGE_ZIP_BYTES:
            raise lc.LedgerIOError("export_limit_exceeded", "ZIP file exceeds 64 MiB")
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
    return {
        "photos_included": len(photos),
        "missing": len(missing),
        "unsupported": len(unsupported),
        "invalid": len(invalid),
    }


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
        summary = build_export_package(
            opts["ledger"],
            opts["photos_dir"],
            opts["mapping"],
            opts["out"],
            ledger_ctx,
            exported_at_ms=opts["exported_at_ms"],
        )
        if opts["receipt_dir"]:
            lc.write_sidecar_receipt(
                opts["receipt_dir"],
                "export",
                opts["out"],
                extra_fields=(
                    ("included", summary["photos_included"]),
                    ("missing", summary["missing"]),
                    ("unsupported", summary["unsupported"]),
                    ("invalid", summary["invalid"]),
                ),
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
            "code": "export_write_error",
            "detail": "cannot write output package",
        }]))
        return 2
    _json_line({
        "ok": True,
        "mode": "strict_context",
        "deliverable": True,
        "command": "export",
        "included": summary["photos_included"],
        "missing": summary["missing"],
        "unsupported": summary["unsupported"],
        "invalid": summary["invalid"],
    })
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
