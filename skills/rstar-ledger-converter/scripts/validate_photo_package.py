#!/usr/bin/env python3
# Offline validator for Rstar photo-package-v1/v2 import and export packages.
# Pure Python 3.8+ standard library, zero network, strictly read-only.
# Requires a strict rstar-book-context.v1 JSON via --ledger-context.
# Output: compact strict-context JSON with ok/mode/deliverable/errors.
# Exit codes: 0 valid, 1 data/content error, 2 usage/context/unreadable input.

import csv
import hashlib
import io
import json
import os
import re
import sys
import zipfile
import zlib

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import ledger_common  # noqa: E402

SHA256_RE = re.compile(r"^[0-9a-f]{64}$", re.ASCII)
UINT_RE = re.compile(r"^[0-9]+$", re.ASCII)
TOP_ALLOWED_FILES = frozenset((
    "ledger.csv",
    "ledger.xlsx",
    "photos.csv",
    "export-manifest.json",
))


def _pkg_error(code, detail):
    return {"code": "PHOTO_PKG_ERR:" + code, "detail": detail}


def _add(errors, code, detail):
    item = _pkg_error(code, detail)
    if item not in errors:
        errors.append(item)


def _has_forbidden_ctrl(text):
    for ch in text:
        code = ord(ch)
        if code < 32 or code == 127:
            return True
    return False


def _is_encrypted(info):
    return bool(info.flag_bits & 0x1)


def _is_symlink(info):
    mode = (info.external_attr >> 16) & 0o170000
    return mode == 0o120000


def _normalized_key(name):
    trimmed = name[:-1] if name.endswith("/") else name
    return trimmed.lower()


def _read_member(archive, info, cap):
    """Stream one member, enforce declared size and cap, return bytes or None."""
    if info.file_size > cap:
        return None
    digest = hashlib.sha256()
    chunks = []
    total = 0
    try:
        with archive.open(info, "r") as handle:
            while True:
                chunk = handle.read(64 * 1024)
                if not chunk:
                    break
                total += len(chunk)
                if total > cap:
                    return None
                digest.update(chunk)
                chunks.append(chunk)
    except (zipfile.BadZipFile, zlib.error, RuntimeError, OSError, EOFError):
        return None
    if total != info.file_size:
        return None
    return b"".join(chunks)


def _check_zip_entries(infos, errors):
    if len(infos) > ledger_common.PHOTO_MAX_ZIP_ENTRIES:
        _add(errors, "too_many_entries", "ZIP entry count exceeds limit")
        return None, None, None

    file_entries = {}
    dir_entries = []
    seen_case = {}
    fatal = False
    for info in infos:
        name = info.filename
        if _is_encrypted(info):
            _add(errors, "encrypted_zip", "encrypted ZIP entries are not allowed")
            fatal = True
            continue
        if _is_symlink(info):
            _add(errors, "unsafe_path", "symbolic link entry is not allowed")
            fatal = True
            continue
        is_dir = name.endswith("/")
        raw = name[:-1] if is_dir else name
        if raw == "" or "\\" in raw or raw.startswith("/"):
            _add(errors, "unsafe_path", "entry path is not a safe relative path")
            fatal = True
            continue
        if _has_forbidden_ctrl(raw):
            _add(errors, "unsafe_path", "entry path contains control characters")
            fatal = True
            continue
        if len(raw) >= 2 and raw[1] == ":" and (("a" <= raw[0].lower() <= "z")):
            _add(errors, "unsafe_path", "entry path contains a drive prefix")
            fatal = True
            continue
        parts = raw.split("/")
        if any(part == "" or part == "." or part == ".." for part in parts):
            _add(errors, "unsafe_path", "entry path contains an empty or dot segment")
            fatal = True
            continue
        key = _normalized_key(name)
        if key in seen_case:
            _add(errors, "duplicate_entry", "duplicate or case-conflicting ZIP entry")
            fatal = True
            continue
        seen_case[key] = name
        if is_dir:
            if parts[0] != "photos":
                _add(errors, "unsafe_path", "directory entry outside photos/ is not allowed")
                fatal = True
                continue
            dir_entries.append(name)
            continue
        top = parts[0]
        if top == "photos":
            ok, _detail = ledger_common.validate_photo_relpath(name, require_photos_prefix=True)
            if not ok:
                _add(errors, "unsafe_path", "photos entry path violates package path rules")
                fatal = True
                continue
        elif top in TOP_ALLOWED_FILES:
            if len(parts) != 1:
                _add(errors, "unsafe_path", "top-level file must not be nested")
                fatal = True
                continue
        else:
            _add(errors, "unsafe_path", "unexpected top-level entry")
            fatal = True
            continue
        file_entries[name] = info

    lower_files = set(key for key in seen_case if not seen_case[key].endswith("/"))
    for info in infos:
        name = info.filename
        if name.endswith("/"):
            continue
        parts = name.split("/")
        for cut in range(1, len(parts)):
            ancestor = "/".join(parts[:cut]).lower()
            if ancestor in lower_files:
                _add(errors, "duplicate_entry", "file and directory path conflict")
                fatal = True
                break
    if fatal:
        return None, None, None
    return file_entries, dir_entries, seen_case


def _parse_photos_csv(raw, ledger_rows, ordinary_rows, version, errors):
    if len(raw) > ledger_common.PHOTO_MAX_PACKAGE_ZIP_BYTES:
        _add(errors, "file_too_large", "photos.csv exceeds size limit")
        return []
    try:
        text = raw.decode("utf-8-sig")
    except UnicodeDecodeError:
        _add(errors, "invalid_manifest_header", "photos.csv is not valid UTF-8")
        return []
    reader = csv.reader(io.StringIO(text, newline=""), delimiter=",", quotechar='"', strict=True)
    header = None
    entries = []
    seen_pairs = set()
    seen_paths = set()
    orders_by_row = {}
    try:
        for cells in reader:
            if not cells or all(cell == "" for cell in cells):
                continue
            if header is None:
                header = tuple(cells)
                if header != ledger_common.PHOTO_PHOTOS_HEADERS:
                    _add(errors, "invalid_manifest_header", "photos.csv header does not match the 4 required columns")
                    return []
                continue
            if len(cells) != 4:
                _add(errors, "invalid_manifest_row", "photos.csv row must have exactly 4 columns")
                continue
            row_text, order_text, path, sha = cells
            if not UINT_RE.match(row_text) or not UINT_RE.match(order_text):
                _add(errors, "invalid_manifest_row", "data row and photo order must be ASCII integers")
                continue
            data_row = int(row_text, 10)
            order = int(order_text, 10)
            if data_row < 1 or data_row > ledger_rows:
                _add(errors, "row_out_of_range", "photos.csv data row is outside ledger range")
                continue
            if order < 1:
                _add(errors, "invalid_order", "photo order must start at 1")
                continue
            ok, _detail = ledger_common.validate_photo_relpath(path, require_photos_prefix=True)
            if not ok:
                _add(errors, "unsafe_path", "photos.csv image path violates package path rules")
                continue
            if version == "v2" and data_row not in ordinary_rows:
                _add(errors, "photo_row_not_allowed", "photos.csv data row must be an ordinary row")
                continue
            if not SHA256_RE.match(sha):
                _add(errors, "hash_mismatch", "photos.csv SHA256 must be 64 lowercase hex characters")
                continue
            pair = (data_row, order)
            if pair in seen_pairs:
                _add(errors, "duplicate_mapping", "duplicate (data_row, photo_order) mapping")
                continue
            if path.lower() in seen_paths:
                _add(errors, "duplicate_mapping", "same photo path is referenced more than once")
                continue
            seen_pairs.add(pair)
            seen_paths.add(path.lower())
            orders_by_row.setdefault(data_row, []).append(order)
            entries.append({"data_row": data_row, "order": order, "path": path, "sha256": sha})
    except csv.Error:
        _add(errors, "invalid_manifest_row", "photos.csv has malformed CSV quoting or structure")
    if header is None:
        _add(errors, "invalid_manifest_header", "photos.csv has no header row")
    for orders in orders_by_row.values():
        orders.sort()
        if orders != list(range(1, len(orders) + 1)):
            _add(errors, "invalid_order", "photo orders for a data row must be 1..K without gaps")
    if len(entries) > ledger_common.PHOTO_MAX_COUNT:
        _add(errors, "too_many_photos", "photo count exceeds 2000")
    return entries


def _validate_skip_item(item, ledger_rows, ordinary_rows, version, list_name, errors):
    if not isinstance(item, dict):
        errors.append("skip item must be an object")
        return False
    if tuple(sorted(item.keys())) != tuple(sorted(ledger_common.PHOTO_SKIP_ITEM_KEYS)):
        errors.append("skip item fields do not match the fixed schema")
        return False
    data_row = item.get("data_row")
    if not ledger_common.is_strict_int(data_row) or data_row < 1 or data_row > ledger_rows:
        errors.append("skip item data_row out of range")
    elif version == "v2" and data_row not in ordinary_rows:
        return True
    source_order = item.get("source_order")
    if source_order is not None:
        if (
            not ledger_common.is_strict_int(source_order)
            or source_order < 1
            or source_order > ledger_common.I64_MAX
        ):
            errors.append("skip item source_order must be a positive i64 integer or null")
    source_index = item.get("source_index")
    if source_index is not None:
        if (
            not ledger_common.is_strict_int(source_index)
            or source_index < 0
            or source_index > ledger_common.I64_MAX
        ):
            errors.append("skip item source_index must be a non-negative i64 integer or null")
    for key in ("detail_id", "source_batch_id"):
        value = item.get(key)
        if value is not None:
            if not ledger_common.is_strict_int(value) or value < ledger_common.I64_MIN or value > ledger_common.I64_MAX:
                errors.append("skip item " + key + " must be an integer or null")
            elif key == "source_batch_id" and value < 0:
                errors.append("skip item source_batch_id must be non-negative or null")
    key = item.get("key")
    if not isinstance(key, str):
        errors.append("skip item key must be a string")
        key = ""
    elif list_name == "invalid_refs" and key != "":
        errors.append("invalid_refs key must be an empty string")
    elif key != "":
        ok, _detail = ledger_common.validate_photo_relpath(key, require_photos_prefix=False)
        if not ok:
            errors.append("skip item key must be a safe relative key or an empty string")
    reason = item.get("reason")
    if list_name == "missing_photos":
        if reason != "missing_file":
            errors.append("missing_photos reason must be missing_file")
    elif list_name == "unsupported_photos":
        if reason not in ("unsupported_format", "photo_too_large", "read_error"):
            errors.append("unsupported_photos reason is not allowed")
    elif list_name == "invalid_refs":
        if reason not in ("invalid_img_json", "read_error", "unsupported_format"):
            errors.append("invalid_refs reason is not allowed")
        if reason == "invalid_img_json" and key != "":
            errors.append("invalid_img_json entry must have an empty key")
    return False


def _validate_export_manifest(
    obj,
    ledger_name,
    ledger_rows,
    photos_rows_count,
    total_photo_bytes,
    ordinary_rows,
    version,
):
    problems = []
    row_not_allowed = False
    if not isinstance(obj, dict):
        problems.append("manifest must be a JSON object")
        return problems, row_not_allowed
    if tuple(sorted(obj.keys())) != tuple(sorted(ledger_common.PHOTO_EXPORT_MANIFEST_KEYS)):
        problems.append("manifest fields do not match the fixed schema")
        return problems, row_not_allowed
    if obj.get("format") != ledger_common.photo_package_format(version):
        problems.append("format must match the embedded ledger version")
    if obj.get("kind") != "export":
        problems.append("kind must be export")
    if obj.get("ledger_file") != "ledger.csv" or ledger_name != "ledger.csv":
        problems.append("ledger_file must be ledger.csv")
    exported_at = obj.get("exported_at_ms")
    if not ledger_common.is_strict_int(exported_at) or exported_at < ledger_common.I64_MIN or exported_at > ledger_common.I64_MAX:
        problems.append("exported_at_ms must be an i64 integer")
    for field, expected in (
        ("ledger_rows", ledger_rows),
        ("photos_included", photos_rows_count),
        ("photo_bytes", total_photo_bytes),
    ):
        value = obj.get(field)
        if not ledger_common.is_strict_int(value) or value < 0:
            problems.append(field + " must be a non-negative integer")
        elif value != expected:
            problems.append(field + " does not match package contents")
    for field in ("missing_count", "unsupported_count"):
        value = obj.get(field)
        if not ledger_common.is_strict_int(value) or value < 0:
            problems.append(field + " must be a non-negative integer")
    for list_name, count_field in (
        ("missing_photos", "missing_count"),
        ("unsupported_photos", "unsupported_count"),
        ("invalid_refs", None),
    ):
        items = obj.get(list_name)
        if not isinstance(items, list):
            problems.append(list_name + " must be an array")
            continue
        if count_field is not None and ledger_common.is_strict_int(obj.get(count_field)):
            if obj.get(count_field) != len(items):
                problems.append(count_field + " does not match " + list_name + " length")
        for item in items:
            if _validate_skip_item(item, ledger_rows, ordinary_rows, version, list_name, problems):
                row_not_allowed = True
    if (
        ledger_common.is_strict_int(obj.get("missing_count"))
        and ledger_common.is_strict_int(obj.get("unsupported_count"))
        and isinstance(obj.get("invalid_refs"), list)
    ):
        total_skipped = obj["missing_count"] + obj["unsupported_count"] + len(obj["invalid_refs"])
        if total_skipped > ledger_common.PHOTO_MAX_SKIPPED:
            problems.append("skipped photo entries exceed 5000")

    # Whole-row corrupt records are fixed to exactly one invalid_refs item and
    # must not be combined with other skip entries for the same data row.
    all_items = []
    for list_name in ("missing_photos", "unsupported_photos", "invalid_refs"):
        items = obj.get(list_name)
        if isinstance(items, list):
            for item in items:
                if isinstance(item, dict):
                    all_items.append((list_name, item))
    whole_rows = {}
    row_counts = {}
    for list_name, item in all_items:
        data_row = item.get("data_row")
        if not ledger_common.is_strict_int(data_row):
            continue
        row_counts[data_row] = row_counts.get(data_row, 0) + 1
        if (
            list_name == "invalid_refs"
            and item.get("reason") == "invalid_img_json"
            and item.get("source_order") is None
            and item.get("source_index") is None
            and item.get("key") == ""
        ):
            whole_rows[data_row] = whole_rows.get(data_row, 0) + 1
    for data_row, count in whole_rows.items():
        if count != 1 or row_counts.get(data_row, 0) != 1:
            problems.append("whole-row invalid_img_json must be exactly one invalid_refs entry for its data row")
    return problems, row_not_allowed


def validate_photo_package_file(path, ledger_ctx):
    """Validate one photo-package-v1/v2 ZIP file against a strict context; returns {ok, errors}."""
    errors = []
    try:
        size = os.path.getsize(path)
    except OSError:
        return {"ok": False, "errors": [_pkg_error("invalid_zip", "package file is unreadable")]}
    if size > ledger_common.PHOTO_MAX_PACKAGE_ZIP_BYTES:
        return {"ok": False, "errors": [_pkg_error("package_too_large", "ZIP file exceeds 64 MiB")]}
    try:
        archive = zipfile.ZipFile(path, "r")
    except (zipfile.BadZipFile, OSError):
        return {"ok": False, "errors": [_pkg_error("invalid_zip", "file is not a readable ZIP archive")]}

    with archive:
        infos = archive.infolist()
        file_entries, _dir_entries, _seen = _check_zip_entries(infos, errors)
        if file_entries is None:
            return {"ok": False, "errors": errors}

        csv_present = "ledger.csv" in file_entries
        xlsx_present = "ledger.xlsx" in file_entries
        if not csv_present and not xlsx_present:
            _add(errors, "missing_ledger", "package must contain ledger.csv or ledger.xlsx")
            return {"ok": False, "errors": errors}
        if csv_present and xlsx_present:
            _add(errors, "multiple_ledgers", "package must contain exactly one ledger file")
            return {"ok": False, "errors": errors}
        ledger_name = "ledger.csv" if csv_present else "ledger.xlsx"
        ledger_cap = ledger_common.MAX_CSV_BYTES if csv_present else ledger_common.MAX_XLSX_ZIP_BYTES
        ledger_info = file_entries[ledger_name]
        ledger_bytes = _read_member(archive, ledger_info, ledger_cap)
        if ledger_bytes is None:
            if ledger_info.file_size > ledger_cap:
                _add(errors, "file_too_large", "ledger entry exceeds limit")
            else:
                _add(errors, "invalid_zip", "ledger entry is unreadable or size does not match ZIP directory")
            return {"ok": False, "errors": errors}
        if xlsx_present:
            try:
                with zipfile.ZipFile(io.BytesIO(ledger_bytes), "r") as xlsx_zip:
                    xlsx_infos = xlsx_zip.infolist()
                    if len(xlsx_infos) > ledger_common.PHOTO_LEDGER_XLSX_MAX_ENTRIES:
                        _add(errors, "too_many_entries", "ledger.xlsx entry count exceeds 256")
                    xml_total = 0
                    for xinfo in xlsx_infos:
                        lowered = xinfo.filename.lower()
                        if lowered.endswith(".xml") or lowered.endswith(".rels"):
                            xml_total += xinfo.file_size
                    if xml_total > ledger_common.PHOTO_LEDGER_XLSX_MAX_XML_BYTES:
                        _add(errors, "file_too_large", "ledger.xlsx cumulative XML exceeds 48 MiB")
            except (zipfile.BadZipFile, OSError):
                errors.append({"code": "XLSX_ERR:invalid_xlsx", "detail": "ledger.xlsx is not a readable ZIP archive"})
                return {"ok": False, "errors": errors}

        prefix = "CSV_ERR:" if csv_present else "XLSX_ERR:"
        try:
            if csv_present:
                version, header, rows = ledger_common.read_csv_bytes_ex(ledger_bytes)
                legacy_flag = False
            else:
                _sheet, version, header, rows, legacy_flag = ledger_common.read_xlsx_bytes_ex(ledger_bytes)
        except ledger_common.LedgerIOError as exc:
            errors.append({"code": prefix + exc.code, "detail": exc.detail})
            return {"ok": False, "errors": errors}
        ordinary_rows = ledger_common.photo_ordinary_data_rows(version, rows)
        if legacy_flag:
            errors.append({"code": prefix + "legacy_xlsx_six_sheets", "detail": "legacy 6-sheet XLSX is not accepted"})
        expected_header = (
            ledger_common.STANDARD_HEADERS_V2 if version == "v2" else ledger_common.STANDARD_HEADERS
        )
        if header != expected_header:
            columns = "29" if version == "v2" else "18"
            errors.append({
                "code": prefix + "invalid_header",
                "detail": "ledger header must match the %s standard columns" % columns,
            })
        else:
            ledger_common.ensure_strict_context_members(ledger_ctx, header, rows)
            result = ledger_common.validate_table(header, rows, ledger_ctx)
            if not result.get("ok"):
                first = result.get("errors", [{}])[0]
                errors.append({
                    "code": prefix + str(first.get("code", "invalid_row")),
                    "detail": "ledger row validation failed (row %s)" % (first.get("row"),),
                })
        ledger_rows = len(rows)
        if ledger_rows == 0:
            _add(errors, "no_ledger_rows", "ledger must contain at least one data row")
            return {"ok": False, "errors": errors}

        if ledger_common.PHOTO_MANIFEST_FILE not in file_entries:
            _add(errors, "missing_manifest", "package must contain photos.csv")
            return {"ok": not errors, "errors": errors}
        manifest_cap = ledger_common.PHOTO_MAX_PACKAGE_ZIP_BYTES
        photos_csv_info = file_entries[ledger_common.PHOTO_MANIFEST_FILE]
        photos_csv_bytes = _read_member(archive, photos_csv_info, manifest_cap)
        if photos_csv_bytes is None:
            if photos_csv_info.file_size > manifest_cap:
                _add(errors, "file_too_large", "photos.csv exceeds size limit")
            else:
                _add(errors, "invalid_zip", "photos.csv is unreadable or size does not match ZIP directory")
            return {"ok": False, "errors": errors}
        photo_rows = _parse_photos_csv(photos_csv_bytes, ledger_rows, ordinary_rows, version, errors)

        referenced = set(row["path"] for row in photo_rows)
        photo_file_names = sorted(name for name in file_entries if name.startswith("photos/"))
        for name in photo_file_names:
            if name not in referenced:
                _add(errors, "orphan_photo", "photo file is not referenced by photos.csv")

        total_photo_bytes = 0
        sha_by_path = {}
        for row in photo_rows:
            sha_by_path[row["path"]] = row["sha256"]
        for name in photo_file_names:
            info = file_entries[name]
            uncompressed = info.file_size
            compressed = info.compress_size
            if uncompressed > ledger_common.PHOTO_RATIO_MIN_UNCOMPRESSED:
                if compressed == 0 or uncompressed > compressed * ledger_common.PHOTO_MAX_COMPRESSION_RATIO:
                    _add(errors, "compression_ratio", "photos entry exceeds 100:1 compression ratio")
            if uncompressed > ledger_common.PHOTO_MAX_BYTES:
                _add(errors, "photo_too_large", "a photo exceeds 8 MiB")
                continue
            data = _read_member(archive, info, ledger_common.PHOTO_MAX_BYTES)
            if data is None:
                _add(errors, "invalid_zip", "photo entry is unreadable or size does not match ZIP directory")
                continue
            total_photo_bytes += len(data)
            if total_photo_bytes > ledger_common.PHOTO_MAX_UNCOMPRESSED_BYTES:
                _add(errors, "package_too_large", "uncompressed photo bytes exceed 128 MiB")
            if ledger_common.match_photo_format(name, data) is None:
                _add(errors, "unsupported_photo_format", "photo extension and magic must be JPEG/PNG/WebP")
            expected_sha = sha_by_path.get(name)
            if expected_sha is not None and hashlib.sha256(data).hexdigest() != expected_sha:
                _add(errors, "hash_mismatch", "photo bytes SHA256 does not match photos.csv")

        for row in photo_rows:
            if row["path"] not in file_entries:
                _add(errors, "missing_photo", "photos.csv references a missing ZIP entry")

        if ledger_common.PHOTO_EXPORT_MANIFEST_FILE in file_entries:
            manifest_info = file_entries[ledger_common.PHOTO_EXPORT_MANIFEST_FILE]
            if manifest_info.file_size > ledger_common.PHOTO_MAX_MANIFEST_BYTES:
                errors.append(_pkg_error("invalid_export_manifest", "manifest exceeds 1 MiB"))
            else:
                manifest_bytes = _read_member(
                    archive,
                    manifest_info,
                    ledger_common.PHOTO_MAX_MANIFEST_BYTES,
                )
                if manifest_bytes is None:
                    errors.append(_pkg_error("invalid_export_manifest", "manifest is unreadable or oversized"))
                else:
                    try:
                        manifest_obj = ledger_common.strict_json_loads_bytes(manifest_bytes)
                    except ValueError:
                        manifest_obj = None
                    if manifest_obj is None:
                        errors.append(_pkg_error("invalid_export_manifest", "manifest is not strict JSON"))
                    else:
                        problems, row_not_allowed = _validate_export_manifest(
                            manifest_obj,
                            ledger_name,
                            ledger_rows,
                            len(photo_rows),
                            total_photo_bytes,
                            ordinary_rows,
                            version,
                        )
                        if row_not_allowed:
                            errors.append(_pkg_error(
                                "photo_row_not_allowed",
                                "manifest skip item data_row must reference an ordinary row",
                            ))
                        if problems:
                            errors.append(_pkg_error(
                                "invalid_export_manifest",
                                problems[0],
                            ))

    return {"ok": len(errors) == 0, "errors": errors}


def _print_usage(stream):
    stream.write("usage: validate_photo_package.py <package.zip> --ledger-context <ctx.json>\n")


def _json_line(payload):
    sys.stdout.write(json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n")


def _failure(errors):
    return {
        "ok": False,
        "mode": "strict_context",
        "deliverable": False,
        "errors": errors,
    }


def _parse_args(argv):
    opts = {"package": None, "ledger_context": None}
    index = 0
    while index < len(argv):
        arg = argv[index]
        if arg in ("-h", "--help"):
            return "HELP", None
        if arg == "--ledger-context":
            if index + 1 >= len(argv):
                return None, "missing value for --ledger-context"
            if opts["ledger_context"] is not None:
                return None, "duplicate option --ledger-context"
            opts["ledger_context"] = argv[index + 1]
            index += 2
        elif arg.startswith("-"):
            return None, "unknown option"
        else:
            if opts["package"] is not None:
                return None, "unexpected extra positional argument"
            opts["package"] = arg
            index += 1
    return opts, None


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
        _json_line(_failure([{
            "code": "context_required",
            "detail": "missing required --ledger-context",
        }]))
        return 2
    if opts["package"] is None:
        sys.stderr.write("error: missing package file path\n")
        _print_usage(sys.stderr)
        return 2
    path = opts["package"]
    try:
        ledger_ctx = ledger_common.load_strict_context(opts["ledger_context"])
    except ledger_common.LedgerIOError as exc:
        _json_line(_failure([{"code": exc.code, "detail": exc.detail}]))
        return 2
    if not os.path.isfile(path):
        _json_line(_failure([{
            "code": "PHOTO_PKG_ERR:invalid_zip",
            "detail": "package file not found or unreadable",
        }]))
        return 2
    try:
        result = validate_photo_package_file(path, ledger_ctx)
    except ledger_common.LedgerIOError as exc:
        _json_line(_failure([{"code": exc.code, "detail": exc.detail}]))
        return 2
    payload = {
        "ok": bool(result["ok"]),
        "mode": "strict_context",
        "deliverable": bool(result["ok"]),
        "errors": result["errors"],
    }
    _json_line(payload)
    return 0 if result["ok"] else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
