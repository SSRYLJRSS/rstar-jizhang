#!/usr/bin/env python3
# Inspect one CSV/XLSX/ZIP source without echoing local paths or cell values.
# Pure Python 3.8+ standard library, zero network, zero subprocess.
# Exit codes: 0 success, 1 content error, 2 usage/IO/security error.

import json
import os
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import ledger_common as lc  # noqa: E402


def _usage(stream):
    stream.write("usage: inspect_source.py --input <source.csv|source.xlsx|source.zip>\n")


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


def _payload(ok, source_kind=None, encoding=None, columns=None, sample_shape=None, photo_hints=None, error_code=None):
    return {
        "ok": ok,
        "source_kind": source_kind,
        "encoding": encoding,
        "columns": columns if columns is not None else [],
        "sample_shape": sample_shape if sample_shape is not None else {},
        "photo_hints": photo_hints if photo_hints is not None else {},
        "error_code": error_code,
    }


def _emit(payload):
    text = json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n"
    buffer = getattr(sys.stdout, "buffer", None)
    if buffer is None:
        sys.stdout.write(text)
    else:
        buffer.write(text.encode("utf-8"))
        buffer.flush()


def _exit_code(code):
    if code in (
        "source_unreadable",
        "unsupported_extension",
        "package_too_large",
        "invalid_zip",
        "encrypted_zip",
        "unsafe_path",
        "duplicate_entry",
        "too_many_entries",
        "compression_ratio",
        "photo_too_large",
        "too_many_photos",
        "file_too_large",
        "source_header_missing",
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
    try:
        info = lc.load_pkg_source(opts["input"])
    except lc.LedgerIOError as exc:
        _emit(_payload(False, error_code=exc.code))
        return _exit_code(exc.code)
    except (OSError, ValueError):
        _emit(_payload(False, error_code="source_unreadable"))
        return 2
    columns = list(info["header"])
    if len(columns) == 0:
        _emit(_payload(False, error_code="source_header_missing"))
        return 2
    _emit(_payload(
        True,
        source_kind=info["kind"],
        encoding=info["encoding"],
        columns=columns,
        sample_shape={
            "source_records": len(info["records"]),
            "data_rows": len(info["rows"]),
            "columns": len(columns),
        },
        photo_hints=lc.pkg_source_photo_hints(info),
    ))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
