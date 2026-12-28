#!/usr/bin/env python3
# Build a deterministic unified ledger-package-v1 ZIP from a confirmed mapping.
# Pure Python 3.8+ standard library, zero network, zero subprocess.
# Exit codes: 0 success, 1 validation/reconciliation error, 2 usage/IO/security.

import json
import os
import sys
import tempfile

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import ledger_common as lc  # noqa: E402


def _usage(stream):
    stream.write(
        "usage: build_ledger_package.py --source <src> --mapping <confirmed.json> "
        "--context <book-context.json> [--accounts <confirmed.json>] "
        "[--photos-dir <dir>] --out <package.zip> --receipt <receipt.json>\n"
    )


def _parse_args(argv):
    opts = {
        "source": None,
        "mapping": None,
        "context": None,
        "accounts": None,
        "photos_dir": None,
        "out": None,
        "receipt": None,
    }
    value_keys = {
        "--source": "source",
        "--mapping": "mapping",
        "--context": "context",
        "--accounts": "accounts",
        "--photos-dir": "photos_dir",
        "--out": "out",
        "--receipt": "receipt",
    }
    index = 0
    while index < len(argv):
        arg = argv[index]
        if arg in ("-h", "--help"):
            return "HELP", None
        key = value_keys.get(arg)
        if key is None:
            return None, "unknown or unexpected argument"
        if index + 1 >= len(argv):
            return None, "missing value for " + arg
        if opts[key] is not None:
            return None, "duplicate option " + arg
        opts[key] = argv[index + 1]
        index += 2
    for key in ("source", "mapping", "context", "out", "receipt"):
        if opts[key] is None:
            return None, "missing required option --" + key.replace("_", "-")
    return opts, None


def _emit(payload):
    text = json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n"
    buffer = getattr(sys.stdout, "buffer", None)
    if buffer is None:
        sys.stdout.write(text)
    else:
        buffer.write(text.encode("utf-8"))
        buffer.flush()


def _failure(code, message):
    _emit({
        "ok": False,
        "command": "build-ledger-package",
        "error_code": code,
        "message": message,
    })


def _same_file(left, right):
    try:
        if os.path.exists(left) and os.path.exists(right) and os.path.samefile(left, right):
            return True
    except OSError:
        pass
    return os.path.normcase(os.path.realpath(left)) == os.path.normcase(os.path.realpath(right))


def _read_context(path):
    try:
        with open(path, "rb") as handle:
            raw = handle.read(lc.BOOK_CONTEXT_MAX_BYTES + 1)
    except OSError:
        raise lc.LedgerIOError("context_unreadable", "context file cannot be read")
    if len(raw) > lc.BOOK_CONTEXT_MAX_BYTES:
        raise lc.LedgerIOError("context_unreadable", "context file exceeds size limit")
    try:
        return lc.parse_strict_context_bytes(raw), raw
    except ValueError:
        raise lc.LedgerIOError("context_invalid_json", "context must be strict UTF-8 JSON")


def _write_pair(package_path, package_bytes, receipt_path, receipt_bytes):
    for path in (package_path, receipt_path):
        parent = os.path.dirname(os.path.abspath(path)) or "."
        if not os.path.isdir(parent):
            raise lc.LedgerIOError("output_dir_missing", "output directory does not exist")
    package_tmp = None
    receipt_tmp = None
    try:
        fd, package_tmp = tempfile.mkstemp(
            prefix=".ledger-package-", suffix=".part",
            dir=os.path.dirname(os.path.abspath(package_path)) or ".",
        )
        os.close(fd)
        with open(package_tmp, "wb") as handle:
            handle.write(package_bytes)
        fd, receipt_tmp = tempfile.mkstemp(
            prefix=".ledger-receipt-", suffix=".part",
            dir=os.path.dirname(os.path.abspath(receipt_path)) or ".",
        )
        os.close(fd)
        with open(receipt_tmp, "wb") as handle:
            handle.write(receipt_bytes)
        os.replace(package_tmp, package_path)
        package_tmp = None
        os.replace(receipt_tmp, receipt_path)
        receipt_tmp = None
    finally:
        for temp_path in (package_tmp, receipt_tmp):
            if temp_path is not None and os.path.exists(temp_path):
                try:
                    os.remove(temp_path)
                except OSError:
                    pass


def _exit_code(code):
    if code in (
        "conflicting_photo_sources",
        "source_unreadable",
        "photos_dir_missing",
        "output_dir_missing",
        "context_unreadable",
        "context_invalid_json",
        "json_unreadable",
        "json_invalid",
        "json_too_large",
        "unsafe_path",
        "invalid_zip",
        "package_too_large",
        "photo_too_large",
        "read_error",
    ):
        return 2
    return 1


def main(argv):
    opts, error = _parse_args(argv)
    if opts == "HELP":
        _usage(sys.stdout)
        return 0
    if error is not None:
        sys.stderr.write("error: " + error + "\n")
        _usage(sys.stderr)
        return 2
    inputs = [opts["source"], opts["mapping"], opts["context"]]
    if opts["accounts"] is not None:
        inputs.append(opts["accounts"])
    for output in (opts["out"], opts["receipt"]):
        if any(_same_file(output, item) for item in inputs):
            _failure("output_conflicts_input", "output path must differ from all inputs")
            return 2
    if _same_file(opts["out"], opts["receipt"]):
        _failure("output_conflicts_input", "package and receipt paths must differ")
        return 2
    try:
        context, context_raw = _read_context(opts["context"])
        source_info = lc.load_pkg_source(opts["source"])
        mapping, _mapping_raw = lc.pkg_read_json_file(opts["mapping"])
        lc.pkg_validate_mapping(mapping, source_info, context_raw, True)
        accounts_doc = None
        accounts_rows = None
        if opts["accounts"] is not None:
            accounts_doc, _accounts_raw = lc.pkg_read_json_file(opts["accounts"])
            accounts_rows = lc.pkg_validate_accounts_doc(
                accounts_doc, context_raw, source_info, True
            )
        photos = lc.extract_pkg_photo_sources(source_info, opts["photos_dir"])
        result = lc.pkg_build_artifacts(
            source_info,
            mapping,
            context,
            context_raw,
            accounts_doc,
            accounts_rows,
            photos,
        )
        receipt_bytes = lc.pkg_json_bytes(result["receipt"])
        _write_pair(opts["out"], result["package_bytes"], opts["receipt"], receipt_bytes)
    except lc.LedgerIOError as exc:
        _failure(exc.code, exc.detail)
        return _exit_code(exc.code)
    except OSError:
        _failure("io_error", "cannot write package or receipt")
        return 2
    _emit({
        "ok": True,
        "command": "build-ledger-package",
        "package_path": opts["out"],
        "receipt_path": opts["receipt"],
        "stats": result["stats"],
        "type_totals_cents": result["type_totals_cents"],
        "error_code": None,
    })
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
