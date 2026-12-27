#!/usr/bin/env python3
# Replay rule pack v1 against collected synthetic evidence fixtures.
# Never accepts a command-line expectations path: it reads the collector's
# <scenario>.expectations.json from the --evidence directory, verifies the
# evidence/scenarios hashes, compares expectations with the read-only manifest,
# verifies every fixture derives from the evidence, and replays all branches
# through rule_sim.py in-process.
# Exit codes: 0 ok, 1 verification/content failure, 2 usage/IO error.

import json
import os
import sys

sys.dont_write_bytecode = True

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import evidence_lab as lab  # noqa: E402
from rule_common import MAX_FIXTURE_BYTES, MAX_JSON_BYTES, RuleError, parse_raw  # noqa: E402
from rule_sim import (  # noqa: E402
    empty_overrides,
    parse_fixture_value,
    parse_overrides_value,
    simulate_packs,
)
from rule_validate import compile_pack  # noqa: E402

USAGE = (
    "usage: verify_rule_evidence.py --pack <pack.json> --evidence <dir> "
    "--fixtures <dir> --receipt-dir <dir>"
)
RECEIPT_NAME = "rule-evidence.v1.json"
RECEIPT_SCHEMA = "rstar-rule-evidence-receipt.v1"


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
        "--pack": None,
        "--evidence": None,
        "--fixtures": None,
        "--receipt-dir": None,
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
        elif arg.startswith("-"):
            return None, "unknown option"
        else:
            return None, "unexpected positional argument"
    for key in options:
        if options[key] is None:
            return None, "missing " + key
    return options, None


def strict_equal(left, right):
    if type(left) is not type(right):
        return False
    if isinstance(left, dict):
        if set(left.keys()) != set(right.keys()):
            return False
        for key in left:
            if not strict_equal(left[key], right[key]):
                return False
        return True
    if isinstance(left, list):
        if len(left) != len(right):
            return False
        for index in range(len(left)):
            if not strict_equal(left[index], right[index]):
                return False
        return True
    return left == right


def validate_expectations_shape(value, scenario):
    if not isinstance(value, dict):
        raise lab.LabError("expectations_invalid", "expectations root must be object")
    expected_keys = {
        "schema",
        "scenario_id",
        "evidence_sha256",
        "scenarios_sha256",
        "expected",
        "branches",
    }
    if set(value.keys()) != expected_keys:
        raise lab.LabError("expectations_invalid", "expectations keys differ from schema")
    if value["schema"] != lab.EXPECTATIONS_SCHEMA:
        raise lab.LabError("expectations_invalid", "expectations schema")
    if value["scenario_id"] != scenario["scenario_id"]:
        raise lab.LabError("expectations_invalid", "expectations scenario_id")
    if not lab.is_hex64(value["evidence_sha256"]):
        raise lab.LabError("expectations_invalid", "expectations evidence_sha256")
    if not lab.is_hex64(value["scenarios_sha256"]):
        raise lab.LabError("expectations_invalid", "expectations scenarios_sha256")
    if not isinstance(value["branches"], dict):
        raise lab.LabError("expectations_invalid", "expectations branches")
    lab._check_expected(value["expected"], "expectations")
    for branch_id, expected in value["branches"].items():
        if not isinstance(branch_id, str) or branch_id == "":
            raise lab.LabError("expectations_invalid", "expectations branch id")
        lab._check_expected(expected, "expectations " + branch_id)


def read_evidence_dir(evidence_dir, manifest):
    if not os.path.isdir(evidence_dir):
        raise lab.LabError("evidence_dir_missing", "evidence directory not readable", 2)
    try:
        names = sorted(os.listdir(evidence_dir))
    except OSError:
        raise lab.LabError("evidence_dir_missing", "evidence directory not readable", 2)
    known_ids = set(scenario["scenario_id"] for scenario in manifest["scenarios"])
    evidence = {}
    for name in names:
        if not name.endswith(".json") or name.endswith(".expectations.json"):
            continue
        path = os.path.join(evidence_dir, name)
        if not os.path.isfile(path):
            continue
        raw = lab.read_bytes_limited(
            path,
            lab.MAX_JSON_BYTES,
            "evidence_missing",
            "evidence_too_large",
        )
        value = lab.parse_json_bytes(raw, "evidence_invalid")
        if not isinstance(value, dict) or value.get("schema") != lab.EVIDENCE_SCHEMA:
            raise lab.LabError("evidence_invalid", "file is not rstar-evidence.v1")
        scenario_id = value.get("scenario_id")
        if scenario_id not in known_ids:
            raise lab.LabError("evidence_invalid", "evidence scenario_id not in manifest")
        if scenario_id in evidence:
            raise lab.LabError("evidence_invalid", "duplicate evidence for scenario")
        evidence[scenario_id] = {
            "file": name,
            "raw": raw,
            "sha256": lab.sha256_hex(raw),
            "value": value,
        }
    missing = sorted(known_ids - set(evidence.keys()))
    if missing:
        raise lab.LabError("evidence_missing", "missing evidence for scenario: " + missing[0])
    return evidence, names


def read_expectations(evidence_dir, scenario):
    filename = scenario["scenario_id"] + ".expectations.json"
    path = os.path.join(evidence_dir, filename)
    if not os.path.isfile(path):
        raise lab.LabError(
            "expectations_missing", "missing " + filename + " in evidence directory"
        )
    raw = lab.read_bytes_limited(
        path,
        lab.MAX_JSON_BYTES,
        "expectations_missing",
        "expectations_too_large",
    )
    value = lab.parse_json_bytes(raw, "expectations_invalid")
    validate_expectations_shape(value, scenario)
    return filename, raw, lab.sha256_hex(raw), value


def verify_expectations(value, scenario, manifest, evidence_sha256, scenarios_sha256):
    if value["evidence_sha256"] != evidence_sha256:
        raise lab.LabError("evidence_hash_mismatch", "expectations evidence_sha256 mismatch")
    if value["scenarios_sha256"] != scenarios_sha256:
        raise lab.LabError("scenarios_hash_mismatch", "expectations scenarios_sha256 mismatch")
    if not strict_equal(value["expected"], scenario["expected"]):
        raise lab.LabError("expectation_mismatch", "expectations expected differs from manifest")
    manifest_branches = {}
    for branch in lab.branches_for_scenario(manifest, scenario["scenario_id"]):
        manifest_branches[branch["branch_id"]] = branch["expected"]
    if set(value["branches"].keys()) != set(manifest_branches.keys()):
        raise lab.LabError("expectation_mismatch", "expectations branch set differs from manifest")
    for branch_id in sorted(manifest_branches.keys()):
        if not strict_equal(value["branches"][branch_id], manifest_branches[branch_id]):
            raise lab.LabError(
                "expectation_mismatch",
                "expectations branch " + branch_id + " differs from manifest",
            )


def main(argv):
    options, usage_error = parse_args(argv)
    if usage_error is not None:
        write_stderr("error: " + usage_error)
        write_stderr(USAGE)
        return 2
    receipt_path = os.path.join(options["--receipt-dir"], RECEIPT_NAME)
    try:
        if os.path.isfile(receipt_path):
            os.remove(receipt_path)
    except OSError:
        write_stderr("error: io_error: cannot reset receipt")
        return 2
    try:
        manifest, _manifest_raw, scenarios_sha256 = lab.load_manifest()

        pack_path = options["--pack"]
        pack_raw = lab.read_bytes_limited(
            pack_path,
            MAX_JSON_BYTES,
            "pack_missing",
            "pack_too_large",
        )
        try:
            pack_value = parse_raw(pack_raw, MAX_JSON_BYTES)
            compiled = compile_pack(pack_value)
        except RuleError as exc:
            raise lab.LabError("pack_invalid", exc.code)
        pack_sha256 = lab.sha256_hex(pack_raw)
        if compiled["id"] != manifest["rulePackId"]:
            raise lab.LabError("pack_mismatch", "pack id differs from scenario manifest")

        evidence_dir = options["--evidence"]
        fixtures_dir = options["--fixtures"]
        if not os.path.isdir(fixtures_dir):
            raise lab.LabError("fixtures_dir_missing", "fixtures directory not readable", 2)
        evidence, _evidence_names = read_evidence_dir(evidence_dir, manifest)

        for scenario in manifest["scenarios"]:
            scenario_id = scenario["scenario_id"]
            lab.validate_evidence(
                manifest,
                scenario,
                evidence[scenario_id]["value"],
                scenarios_sha256,
            )

        def derive_fixture_records(scenario, evidence_value, evidence_sha256):
            try:
                return lab.expected_fixture_records(
                    manifest, scenario, evidence_value, evidence_sha256
                )
            except (KeyError, TypeError, IndexError, AttributeError):
                raise lab.LabError("evidence_invalid", "malformed evidence fixture data")

        expected_fixture_names = set()
        for scenario in manifest["scenarios"]:
            for name, _record in derive_fixture_records(
                scenario,
                evidence[scenario["scenario_id"]]["value"],
                evidence[scenario["scenario_id"]]["sha256"],
            ):
                expected_fixture_names.add(name)
        try:
            actual_fixture_names = set(
                name
                for name in os.listdir(fixtures_dir)
                if name.endswith(".fixture.json")
                and os.path.isfile(os.path.join(fixtures_dir, name))
            )
        except OSError:
            raise lab.LabError("fixtures_dir_missing", "fixtures directory not readable", 2)
        if actual_fixture_names != expected_fixture_names:
            missing_fixtures = sorted(expected_fixture_names - actual_fixture_names)
            extra_fixtures = sorted(actual_fixture_names - expected_fixture_names)
            if missing_fixtures:
                raise lab.LabError("fixture_missing", "missing fixture " + missing_fixtures[0])
            raise lab.LabError("fixture_unexpected", "unexpected fixture " + extra_fixtures[0])

        evidence_receipt = []
        expectations_receipt = []
        fixture_receipt = []
        matrix = []
        branch_count = 0

        for scenario in manifest["scenarios"]:
            scenario_id = scenario["scenario_id"]
            evidence_entry = evidence[scenario_id]
            evidence_value = evidence_entry["value"]
            evidence_sha256 = evidence_entry["sha256"]
            lab.validate_evidence(manifest, scenario, evidence_value, scenarios_sha256)

            exp_name, _exp_raw, exp_sha256, exp_value = read_expectations(
                evidence_dir, scenario
            )
            verify_expectations(
                exp_value, scenario, manifest, evidence_sha256, scenarios_sha256
            )
            evidence_receipt.append(
                {
                    "scenario_id": scenario_id,
                    "evidence_file": evidence_entry["file"],
                    "evidence_sha256": evidence_sha256,
                    "expectations_file": exp_name,
                    "expectations_sha256": exp_sha256,
                }
            )
            expectations_receipt.append(
                {
                    "scenario_id": scenario_id,
                    "file": exp_name,
                    "sha256": exp_sha256,
                }
            )

            expected_records = derive_fixture_records(
                scenario, evidence_value, evidence_sha256
            )
            for filename, expected_record in expected_records:
                fixture_path = os.path.join(fixtures_dir, filename)
                raw = lab.read_bytes_limited(
                    fixture_path,
                    lab.MAX_JSON_BYTES,
                    "fixture_missing",
                    "fixture_too_large",
                )
                parsed_record = lab.parse_json_bytes(raw, "fixture_invalid")
                if not strict_equal(parsed_record, expected_record):
                    raise lab.LabError(
                        "fixture_mismatch",
                        "fixture " + filename + " is not derived from evidence",
                    )
                try:
                    fixture_value = parse_raw(raw, MAX_FIXTURE_BYTES)
                    fixture = parse_fixture_value(fixture_value["fixture"])
                    overrides_raw = fixture_value.get("overrides", {})
                    overrides = parse_overrides_value(overrides_raw)
                except RuleError as exc:
                    raise lab.LabError("fixture_invalid", exc.code)
                except (KeyError, TypeError):
                    raise lab.LabError("fixture_invalid", "fixture shape")
                result = simulate_packs([(0, compiled)], fixture, overrides)
                actual = lab.expected_from_sim(result)
                branch_id = parsed_record["branch_id"]
                if branch_id == "positive":
                    expected = scenario["expected"]
                else:
                    expected = None
                    for branch in lab.branches_for_scenario(manifest, scenario_id):
                        if branch["branch_id"] == branch_id:
                            expected = branch["expected"]
                            break
                    if expected is None:
                        raise lab.LabError(
                            "expectation_mismatch", "no manifest expectation for branch"
                        )
                lab.compare_expected(scenario_id + "/" + branch_id, expected, actual)
                fixture_receipt.append(
                    {
                        "scenario_id": scenario_id,
                        "branch_id": branch_id,
                        "file": filename,
                        "sha256": lab.sha256_hex(raw),
                    }
                )
                draft = actual["draft"]
                matrix.append(
                    {
                        "scenario_id": scenario_id,
                        "branch_id": branch_id,
                        "matchedRuleId": actual["matchedRuleId"],
                        "matchedScene": actual["matchedScene"],
                        "amountCents": None if draft is None else draft["amountCents"],
                        "occurredAtMs": None if draft is None else draft["occurredAtMs"],
                        "orderId": None if draft is None else draft["orderId"],
                        "currency": None if draft is None else draft["currency"],
                        "blocked": actual["blocked"],
                        "reason": actual["reason"],
                    }
                )
                branch_count += 1

        receipt = {
            "schema": RECEIPT_SCHEMA,
            "verdict": "ok",
            "tool_version": lab.COLLECTOR_VERSION,
            "pack_id": compiled["id"],
            "pack_sha256": pack_sha256,
            "scenarios_sha256": scenarios_sha256,
            "evidence": evidence_receipt,
            "expectations": expectations_receipt,
            "fixtures": fixture_receipt,
            "matrix": matrix,
        }
        receipt_bytes = lab.dump_pretty_bytes(receipt)
        receipt_sha256 = lab.sha256_hex(receipt_bytes)
        receipt_dir = options["--receipt-dir"]
        try:
            if not os.path.isdir(receipt_dir):
                os.makedirs(receipt_dir)
            part = receipt_path + ".part"
            with open(part, "wb") as handle:
                handle.write(receipt_bytes)
            os.replace(part, receipt_path)
        except OSError:
            raise lab.LabError("io_error", "cannot write receipt", 2)
    except lab.LabError as exc:
        write_stderr("error: " + exc.code + ": " + exc.detail)
        return exc.exit_code
    except (KeyError, TypeError, IndexError, AttributeError):
        write_stderr("error: evidence_invalid: malformed evidence or fixture data")
        return 1
    except OSError:
        write_stderr("error: io_error: verification IO failure")
        return 2

    report = {
        "ok": True,
        "verdict": "ok",
        "pack_id": compiled["id"],
        "pack_sha256": pack_sha256,
        "scenarios_sha256": scenarios_sha256,
        "scenarios": len(manifest["scenarios"]),
        "branches": branch_count,
        "receipt": display_path(receipt_path),
        "receipt_sha256": receipt_sha256,
    }
    write_stdout(json.dumps(report, ensure_ascii=False, separators=(",", ":")))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
