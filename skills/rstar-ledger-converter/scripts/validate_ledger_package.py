#!/usr/bin/env python3
# Offline structural validator for unified ledger-package-v1 and legacy photo packages.
# Pure Python 3.8+ standard library, zero network, zero subprocess.
# Exit codes: 0 valid, 1 content error, 2 usage/IO/security error.

import json
import os
import sys
import zipfile

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import ledger_common as lc  # noqa: E402
import validate_photo_package  # noqa: E402


def _usage(stream):
    stream.write("usage: validate_ledger_package.py --input <package.zip>\n")


def _parse_args(argv):
    input_path = None
    index = 0
    while index < len(argv):
        arg = argv[index]
        if arg in ("-h", "--help"):
            return "HELP", None
        if arg != "--input":
            return None, "unknown option"
        if index + 1 >= len(argv):
            return None, "missing value for --input"
        if input_path is not None:
            return None, "duplicate option --input"
        input_path = argv[index + 1]
        index += 2
    if input_path is None:
        return None, "missing required --input"
    return {"input": input_path}, None


def _payload(ok, package_format=None, stats=None, errors=None, warnings=None):
    return {
        "ok": ok,
        "format": package_format,
        "stats": stats if stats is not None else {
            "account_rows": 0,
            "ledger_rows": 0,
            "photos_included": 0,
            "photo_bytes": 0,
        },
        "errors": errors if errors is not None else [],
        "warnings": warnings if warnings is not None else [],
    }


def _emit(payload):
    text = json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n"
    buffer = getattr(sys.stdout, "buffer", None)
    if buffer is None:
        sys.stdout.write(text)
    else:
        buffer.write(text.encode("utf-8"))
        buffer.flush()


def _legacy_stats(files):
    stats = {
        "account_rows": 0,
        "ledger_rows": 0,
        "photos_included": 0,
        "photo_bytes": 0,
    }
    ledger_name = "ledger.csv" if "ledger.csv" in files else "ledger.xlsx"
    version = "v1"
    try:
        if ledger_name == "ledger.csv":
            version, _header, rows = lc.read_csv_bytes_ex(files[ledger_name])
        else:
            _sheet, version, _header, rows, _legacy = lc.read_xlsx_bytes_ex(files[ledger_name])
        stats["ledger_rows"] = len(rows)
    except lc.LedgerIOError:
        pass
    photo_names = sorted(name for name in files if name.startswith("photos/"))
    stats["photo_bytes"] = sum(len(files[name]) for name in photo_names)
    if "photos.csv" in files:
        try:
            stats["photos_included"] = len(lc.read_pkg_photos_csv(files["photos.csv"]))
        except lc.LedgerIOError:
            pass
    package_format = lc.PHOTO_PACKAGE_FORMAT_V2 if version == "v2" else lc.PHOTO_PACKAGE_FORMAT
    return package_format, stats


def main(argv):
    opts, error = _parse_args(argv)
    if opts == "HELP":
        _usage(sys.stdout)
        return 0
    if error is not None:
        sys.stderr.write("error: " + error + "\n")
        _usage(sys.stderr)
        return 2
    path = opts["input"]
    if not os.path.isfile(path):
        _emit(_payload(False, errors=[{"code": "LEDGER_PKG_ERR:invalid_zip", "detail": "package file is missing or unreadable"}]))
        return 2
    try:
        with open(path, "rb") as handle:
            raw = handle.read(lc.PHOTO_MAX_PACKAGE_ZIP_BYTES + 1)
    except OSError:
        _emit(_payload(False, errors=[{"code": "LEDGER_PKG_ERR:invalid_zip", "detail": "package file cannot be read"}]))
        return 2
    if len(raw) > lc.PHOTO_MAX_PACKAGE_ZIP_BYTES:
        _emit(_payload(False, errors=[{"code": "LEDGER_PKG_ERR:package_too_large", "detail": "ZIP exceeds 64 MiB"}]))
        return 2
    try:
        container = lc.inspect_zip_bytes(raw)
    except lc.LedgerIOError as exc:
        _emit(_payload(False, errors=[{"code": "LEDGER_PKG_ERR:" + exc.code, "detail": exc.detail}]))
        return 2
    files = container["files"]
    if "manifest.json" in files:
        result = lc.pkg_validate_ledger_package_files(files, container["dirs"])
        _emit(_payload(
            bool(result["ok"]) if "ok" in result else len(result["errors"]) == 0,
            result["format"],
            result["stats"],
            result["errors"],
            result["warnings"],
        ))
        return 0 if len(result["errors"]) == 0 else 1
    if ("ledger.csv" in files or "ledger.xlsx" in files) and "photos.csv" in files:
        package_format, stats = _legacy_stats(files)
        legacy_result = validate_photo_package.validate_photo_package_file(
            path,
            lc.pkg_permissive_context(),
        )
        _emit(_payload(
            bool(legacy_result["ok"]),
            package_format,
            stats,
            legacy_result["errors"],
            [],
        ))
        return 0 if legacy_result["ok"] else 1
    _emit(_payload(
        False,
        errors=[{"code": "LEDGER_PKG_ERR:missing_manifest", "detail": "manifest.json is required"}],
    ))
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
