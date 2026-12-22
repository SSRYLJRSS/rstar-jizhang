#!/usr/bin/env python3
# Deterministic collector for the synthetic Rstar Skill Lab evidence loop.
# Reads only local files exported in advance (never adb, network or subprocess),
# validates package/version/page/notification/OCR bytes against the read-only
# scenarios manifest, and derives minimal evidence, fixtures and expectations.
# Exit codes: 0 ok, 1 content mismatch/invalid, 2 usage/IO error.

import json
import os
import sys

sys.dont_write_bytecode = True

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import evidence_lab as lab  # noqa: E402

USAGE = (
    "usage: collect_evidence.py --input <dir> --out <evidence.json> "
    "--fixtures-dir <dir> --scenario <pay_success|notice_success|ocr_demo>"
)


def write_stdout(text):
    data = (text + "\n").encode("utf-8")
    if hasattr(sys.stdout, "buffer"):
        sys.stdout.buffer.write(data)
        sys.stdout.buffer.flush()
    else:
        sys.stdout.write(text + "\n")


def write_stderr(text):
    data = (text + "\n").encode("utf-8")
    if hasattr(sys.stderr, "buffer"):
        sys.stderr.buffer.write(data)
        sys.stderr.buffer.flush()
    else:
        sys.stderr.write(text + "\n")


def display_path(path):
    absolute = os.path.abspath(path)
    try:
        rel = os.path.relpath(absolute, os.getcwd())
    except ValueError:
        return os.path.basename(path)
    if rel.startswith(".."):
        return os.path.basename(path)
    return rel.replace(os.sep, "/")


def parse_args(argv):
    options = {
        "--input": None,
        "--out": None,
        "--fixtures-dir": None,
        "--scenario": None,
    }
    index = 0
    while index < len(argv):
        arg = argv[index]
        if arg in options:
            if options[arg] is not None:
                return None, "duplicate option " + arg
            if index + 1 >= len(argv):
                return None, "missing value for " + arg
            options[arg] = argv[index + 1]
            index += 2
        else:
            return None, "unknown argument"
    for key in options:
        if options[key] is None:
            return None, "missing " + key
    return options, None


def write_files_atomically(entries):
    """entries: list of (path, bytes). Stage all .part files before replacing."""
    part_paths = []
    try:
        for path, _data in entries:
            parent = os.path.dirname(os.path.abspath(path))
            if parent and not os.path.isdir(parent):
                os.makedirs(parent)
        for path, data in entries:
            part = path + ".part"
            part_paths.append(part)
            with open(part, "wb") as handle:
                handle.write(data)
        for path, _data in entries:
            os.replace(path + ".part", path)
    except OSError:
        for part in part_paths:
            try:
                if os.path.exists(part):
                    os.remove(part)
            except OSError:
                pass
        raise


def main(argv):
    options, usage_error = parse_args(argv)
    if usage_error is not None:
        write_stderr("error: " + usage_error)
        write_stderr(USAGE)
        return 2
    try:
        manifest, _manifest_raw, scenarios_sha256 = lab.load_manifest()
        scenario = lab.scenario_by_id(manifest, options["--scenario"])
        if scenario is None:
            raise lab.LabError("unknown_scenario", "scenario is not in the manifest", 2)
        input_dir = options["--input"]
        evidence = lab.validate_raw_and_build_evidence(
            manifest, scenario, input_dir, scenarios_sha256
        )
        evidence_bytes = lab.dump_pretty_bytes(evidence)
        evidence_sha256 = lab.sha256_hex(evidence_bytes)

        fixture_records = lab.expected_fixture_records(
            manifest, scenario, evidence, evidence_sha256
        )
        expectations = lab.build_expectations(
            manifest, scenario, evidence_sha256, scenarios_sha256
        )
        expectations_bytes = lab.dump_pretty_bytes(expectations)
        expectations_sha256 = lab.sha256_hex(expectations_bytes)

        out_path = options["--out"]
        out_dir = os.path.dirname(os.path.abspath(out_path))
        expectations_path = os.path.join(
            out_dir, scenario["scenario_id"] + ".expectations.json"
        )
        fixtures_dir = options["--fixtures-dir"]
        entries = []
        fixture_paths = []
        for name, record in fixture_records:
            path = os.path.join(fixtures_dir, name)
            entries.append((path, lab.dump_pretty_bytes(record)))
            fixture_paths.append(path)
        entries.append((expectations_path, expectations_bytes))
        entries.append((out_path, evidence_bytes))
        write_files_atomically(entries)
    except lab.LabError as exc:
        write_stderr("error: " + exc.code + ": " + exc.detail)
        return exc.exit_code
    except OSError:
        write_stderr("error: io_error: cannot write collector outputs")
        return 2

    report = {
        "ok": True,
        "scenario_id": scenario["scenario_id"],
        "mode": evidence["mode"],
        "package": evidence["package"],
        "versionName": evidence["versionName"],
        "versionCode": evidence["versionCode"],
        "activity": evidence["activity"],
        "raw_files": evidence["raw_files"],
        "evidence_sha256": evidence_sha256,
        "expectations_sha256": expectations_sha256,
        "evidence": display_path(out_path),
        "expectations": display_path(expectations_path),
        "fixtures": [display_path(path) for path in fixture_paths],
        "cleanup_required": list(scenario["raw_files"]),
        "retained": [display_path(out_path), display_path(expectations_path)]
        + [display_path(path) for path in fixture_paths],
    }
    write_stdout(json.dumps(report, ensure_ascii=False, separators=(",", ":")))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
