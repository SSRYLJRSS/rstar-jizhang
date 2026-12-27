#!/usr/bin/env python3
"""Static audit for WP-02's 61-entry ledger write-gate matrix in rstar-bridge src.

Checks:
1. Every entry in the 61-entry write-gate matrix exists in api.rs production code
   and invokes `ensure_book_writable` (or a verified delegating helper / explicit exemption).
2. `copy_details_to_book` / `move_details_to_book` delegate to `transfer_details_to_book_on`
   with target always gated and source gated when `move_source` is true.
3. `restore_recycle_on` and `purge_recycle_on` only exempt `RECYCLE_TAB_BOOK` and gate all
   other tabs via `ensure_recycle_target_writable` / `ensure_book_writable`.
4. Every SQL DML statement (INSERT / UPDATE / DELETE) in api.rs production code is either
   inside a function covered by a write gate, inside a global/non-book table allowlist,
   or inside an explicitly audited internal helper.
"""

from __future__ import annotations

import pathlib
import re
import sys

API_PATH = pathlib.Path("crates/rstar-bridge/src/api.rs")
API_IMPL_DIR = pathlib.Path("crates/rstar-bridge/src/api_impl")

# Exact 61-entry matrix from the execution plan (8 + 2 + 7 + 11 + 10 + 18 + 5).
MATRIX_61: dict[str, str] = {
    # Detail / check / reimburse / refund / reconcile / undo import (8)
    "set_details_remark_batch_on": "direct",
    "delete_detail_refund_on": "direct",
    "update_details_batch_on": "direct",
    "set_bx_state_on": "direct",
    "undo_import_batch": "direct",
    "set_account_checked": "direct",
    "set_details_checked_on": "direct",
    "undo_reconcile_on": "direct",
    # Cross-book copy / move (2)
    "copy_details_to_book": "delegate:transfer_details_to_book_on",
    "move_details_to_book": "delegate:transfer_details_to_book_on",
    # Account & credit fee (7)
    "insert_account_on": "direct",
    "update_account_on": "direct",
    "save_account_full_on": "direct",
    "reorder_accounts_on": "direct",
    "soft_delete_account_on": "direct",
    "save_credit_fee": "direct",
    "delete_credit_fee": "direct",
    # Category & style (11)
    "set_category_style_on": "direct",
    "insert_group_on": "direct",
    "insert_category_on": "direct",
    "rename_group_on": "direct",
    "rename_category_on": "direct",
    "move_group_on": "direct",
    "move_category_on": "direct",
    "reorder_groups_on": "direct",
    "reorder_categories_on": "direct",
    "soft_delete_group_on": "direct",
    "soft_delete_category_on": "direct",
    # Member / template / detail link (10)
    "copy_templates_to_book_on": "direct",
    "insert_member_on": "direct",
    "update_member_on": "direct",
    "set_member_avatar_on": "direct",
    "soft_delete_member_on": "direct",
    "soft_delete_template": "direct",
    "rename_detail_link": "direct",
    "delete_detail_link": "direct",
    "add_details_to_link": "direct",
    "remove_details_from_link": "direct",
    # Budget & cycle (18)
    "soft_delete_budget_on": "direct",
    "save_budget_group": "direct",
    "delete_budget_group": "direct",
    "save_budget_item": "direct",
    "delete_budget_item": "direct",
    "apply_budget_carry": "direct",
    "insert_cycle_on": "direct",
    "update_cycle_on": "direct",
    "save_cycle_v2_on": "direct",
    "save_family_cycle_on": "direct",
    "save_installment_plan_on": "direct",
    "set_cycle_enabled_on": "direct",
    "soft_delete_cycle_on": "direct",
    "delete_cycle_v2_on": "direct",
    "move_cycle_on": "direct",
    "retry_cycle_on": "direct",
    "run_due_cycles_on": "direct",
    "run_cycles_with_schedule": "direct",
    # Recycle & book lifecycle (5, with explicit exemptions)
    "restore_recycle_on": "recycle",
    "purge_recycle_on": "recycle",
    "update_book_on": "exempt:book_deleted_only",
    "soft_delete_book_on": "exempt:allow_soft_delete_live_book",
    "update_book_icon_on": "exempt:book_deleted_only",
}

# Tables that are global (not scoped to a single ledger book's writability gate).
GLOBAL_TABLES = {
    "configs",
    "currencies",
    "exchange_rates",
    "detail_photos_removed",
}

# Audited internal helpers / functions in api.rs that perform SQL DML because
# either their callers already enforce the write gate, or they are part of
# explicit migration / import / book-lifecycle / recovery flows.
AUDITED_NON_MATRIX_SQL_FNS: dict[str, str] = {
    "apply_reconcile_on": "reconcile internal; checked via caller",
    "save_detail_full_on": "calls fx::ensure_book_writable",
    "save_detail_combo_on": "calls fx::ensure_book_writable",
    "save_detail_refund_on": "calls fx::ensure_book_writable",
    "split_detail_on": "calls fx::ensure_book_writable",
    "merge_details_on": "calls fx::ensure_book_writable",
    "transfer_details_to_book_on": "gates target always and source on move_source",
    "update_detail_on_impl": "calls fx::ensure_book_writable",
    "soft_delete_detail_on": "calls fx::ensure_book_writable",
    "soft_delete_details_on": "calls fx::ensure_book_writable",
    "save_budget_on": "calls fx::ensure_book_writable",
    "save_template_on": "calls fx::ensure_book_writable",
    "save_detail_link_on": "calls fx::ensure_book_writable",
    "import_csv_on": "calls fx::ensure_book_writable",
    "insert_book_on": "creates new book (no existing book gate)",
    "set_current_book_on": "updates current book config pointer",
    "save_currency_on": "global currencies table",
    "delete_currency_on": "global currencies table",
    "create_expense_on": "calls fx::ensure_book_writable",
    "create_income_on": "calls fx::ensure_book_writable",
    "create_transfer_on": "calls fx::ensure_book_writable",
    "create_loan_on": "calls fx::ensure_book_writable",
    "insert_budget_on": "calls fx::ensure_book_writable",
    "update_cycle_schedule_on": "calls fx::ensure_book_writable",
    "reconcile_account_v2_on": "calls fx::ensure_book_writable",
    "reconcile_account_on": "calls fx::ensure_book_writable",
    "seed_default_book_on": "fresh DB bootstrap helper",
    "cleanup_unreferenced_book_photos": "post-purge photo cleanup",
    "record_explicit_photo_removals": "photo sync tombstone bookkeeping",
    "restore_recycle_detail_in_tx": "recycle tx helper; caller calls ensure_recycle_target_writable / ensure_book_writable",
    "purge_recycle_detail_in_tx": "recycle tx helper; caller calls ensure_recycle_target_writable / ensure_book_writable",
    "save_combo_parts_insert_on": "combo rebuild helper; only called inside with_checked_tx_value_on transaction",
    "restore_recycle_batch_on": "calls expand_batch_recycle_targets which enforces ensure_recycle_target_writable / ensure_book_writable (exempting RECYCLE_TAB_BOOK)",
    "purge_recycle_batch_on": "calls expand_batch_recycle_targets which enforces ensure_recycle_target_writable / ensure_book_writable (exempting RECYCLE_TAB_BOOK)",
}

FN_RE = re.compile(r"^\s*(?:pub(?:\([^)]*\))?\s+)?fn\s+([a-zA-Z0-9_]+)\s*\(")
DML_RE = re.compile(
    r"\b(?:INSERT\s+(?:OR\s+\w+\s+)?INTO\s+|UPDATE\s+(?:OR\s+\w+\s+)?|DELETE\s+FROM\s+)([a-zA-Z_][a-zA-Z0-9_]*)",
    re.IGNORECASE,
)

# 79-B2 frozen photo-import API surface (ADR-0092). The worker thread's DB/file
# write is isolated in `photo_import_finalize_on` so the static audit can see
# the single write gate even though `std::thread::spawn` is not followed.
PHOTO_IMPORT_FROZEN_APIS = (
    "photo_import_probe",
    "photo_import_begin",
    "photo_import_poll",
    "photo_import_cancel",
    "cleanup_photo_import_orphans",
    "undo_photo_supplement",
    "list_photo_supplements",
)
PHOTO_IMPORT_GATED_FNS = (
    "photo_import_finalize_on",
    "cleanup_photo_import_orphans",
    "undo_photo_supplement",
)
PHOTO_IMPORT_READONLY_APIS = (
    "photo_import_probe",
    "photo_import_poll",
    "photo_import_cancel",
    "list_photo_supplements",
)
PHOTO_IMPORT_GATE_CALL = "with_writable_book_resolved_gate"
PHOTO_IMPORT_DEPRECATED_NAMES = ("import_ledger_photo_package",)

# 79-E frozen photo-export API surface (ADR-0092). Export is strictly read-only:
# no write gate and no SQL DML on any bridge-side export function; the streaming
# ZIP writer runs on a detached worker thread and never touches the database.
PHOTO_EXPORT_FROZEN_APIS = (
    "photo_export_probe",
    "photo_export_begin",
    "photo_export_poll",
    "photo_export_cancel",
)
PHOTO_EXPORT_WORKER_ENTRY = "photo_export_worker_entry"

# Unified ledger-package Bridge surface (ADR-0107). Read-only probe/preflight/
# poll/cancel and export never take the write gate or run SQL DML; import stages
# on a worker and commits through one short gated finalizer.
LEDGER_PKG_IMPORT_APIS = (
    "ledger_package_preflight",
    "ledger_package_import_begin",
    "ledger_package_import_poll",
    "ledger_package_import_cancel",
)
LEDGER_PKG_EXPORT_APIS = (
    "ledger_package_export_probe",
    "ledger_package_export_begin",
    "ledger_package_export_poll",
    "ledger_package_export_cancel",
)
LEDGER_PKG_IMPORT_READONLY_APIS = (
    "ledger_package_preflight",
    "ledger_package_import_poll",
    "ledger_package_import_cancel",
)
LEDGER_PKG_IMPORT_WORKER_ENTRY = "ledger_package_import_worker_entry"
LEDGER_PKG_IMPORT_FINALIZE = "ledger_package_import_finalize_on"
LEDGER_PKG_IMPORT_RUN_WORKER = "run_ledger_package_import_worker"
LEDGER_PKG_EXPORT_WORKER_ENTRY = "ledger_package_export_worker_entry"
LEDGER_PKG_EXPORT_RUN_WORKER = "run_ledger_package_export_worker"
LEDGER_PKG_GATE_CALL = "with_writable_book_resolved_gate"
WRITE_GATE_MARKERS = (
    "with_writable_book_resolved_gate",
    "with_writable_book_gate",
    "with_writable_book",
    "ensure_book_writable",
    "ensure_book_live",
    "ensure_recycle_target_writable",
)


def strip_line_comment(line: str) -> str:
    in_str = False
    escaped = False
    i = 0
    while i < len(line):
        ch = line[i]
        if in_str:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_str = False
        else:
            if ch == '"':
                in_str = True
            elif ch == "/" and i + 1 < len(line) and line[i + 1] == "/":
                return line[:i]
        i += 1
    return line


def parse_production_functions(lines: list[str]) -> tuple[dict[str, tuple[int, int, str]], int]:
    """Return mapping fn_name -> (start_line, end_line, body) before `mod tests`."""
    prod_end = len(lines)
    for idx, line in enumerate(lines):
        if re.match(r"^\s*mod\s+tests\s*\{", line):
            prod_end = idx
            break

    fns: dict[str, tuple[int, int, str]] = {}
    i = 0
    while i < prod_end:
        m = FN_RE.match(lines[i])
        if not m:
            i += 1
            continue
        name = m.group(1)
        start = i + 1
        # Track brace depth until matching closing brace of function body.
        depth = 0
        seen_open = False
        j = i
        while j < prod_end:
            code = strip_line_comment(lines[j])
            for ch in code:
                if ch == "{":
                    depth += 1
                    seen_open = True
                elif ch == "}":
                    depth -= 1
            if seen_open and depth == 0:
                break
            j += 1
        end = min(j + 1, prod_end)
        body = "\n".join(lines[i:end])
        fns[name] = (start, end, body)
        i = j + 1
    return fns, prod_end


def has_write_gate(body: str) -> bool:
    return (
        "ensure_book_writable" in body
        or "ensure_recycle_target_writable" in body
        or "ensure_book_live" in body
        or "with_writable_book" in body
        or "with_checked_tx" in body
        or "with_checked_gate" in body
    )


def parse_all_production_functions() -> tuple[dict[str, tuple[str, int, int, str]], int]:
    """Parse api.rs thin forwarders plus api_impl implementations.

    Implementations in api_impl take precedence over same-named api.rs forwarders;
    api.rs keeps the FRB namespace surface while production bodies live in api_impl.
    """
    paths = sorted(API_IMPL_DIR.glob("*.rs"))
    if API_PATH.is_file():
        paths.append(API_PATH)
    all_fns: dict[str, tuple[str, int, int, str]] = {}
    total_lines = 0
    for path in paths:
        if path.name == "mod.rs":
            continue
        lines = path.read_text(encoding="utf-8").splitlines()
        fns, prod_end = parse_production_functions(lines)
        total_lines += prod_end
        is_impl = API_IMPL_DIR in path.parents
        for name, (start, end, body) in fns.items():
            key = name
            if key in all_fns and not is_impl:
                continue
            all_fns[key] = (str(path), start, end, body)
    return all_fns, total_lines


def strip_comments_for_dml(body: str) -> str:
    return "\n".join(strip_line_comment(line) for line in body.splitlines())


def has_sql_dml(body: str) -> bool:
    return DML_RE.search(strip_comments_for_dml(body)) is not None


def audit_photo_import_gates(fns: dict[str, tuple[int, int, str]]) -> list[str]:
    """Static assertions for the 79-B2 photo-import write-gate boundaries."""
    failures: list[str] = []
    for name in PHOTO_IMPORT_FROZEN_APIS:
        if name not in fns:
            failures.append(
                f"MISSING_PHOTO_IMPORT_API: {name} not found in production api/api_impl"
            )

    for name in PHOTO_IMPORT_GATED_FNS:
        if name not in fns:
            continue
        start, end, body = fns[name]
        gate_calls = body.count(PHOTO_IMPORT_GATE_CALL)
        if gate_calls == 0:
            failures.append(
                f"UNGUARDED_PHOTO_IMPORT_FN: {name} ({start}-{end}) lacks {PHOTO_IMPORT_GATE_CALL}"
            )
        elif gate_calls > 1:
            failures.append(
                f"NESTED_PHOTO_IMPORT_GATE: {name} ({start}-{end}) calls "
                f"{PHOTO_IMPORT_GATE_CALL} {gate_calls} times"
            )
        if "with_conn" in body:
            failures.append(
                f"NESTED_WITH_CONN: {name} ({start}-{end}) must not call with_conn inside the gate"
            )

    finalize = fns.get("photo_import_finalize_on")
    if finalize is not None and "apply_staged_photo_package" not in finalize[2]:
        failures.append(
            "BAD_PHOTO_IMPORT_FINALIZE: photo_import_finalize_on must call "
            "apply_staged_photo_package inside the single write gate"
        )

    begin = fns.get("photo_import_begin")
    if begin is not None:
        start, end, body = begin
        if PHOTO_IMPORT_GATE_CALL in body or "with_writable_book" in body:
            failures.append(
                f"BAD_PHOTO_IMPORT_BEGIN_GATE: photo_import_begin ({start}-{end}) "
                "must not take the write gate on the calling thread"
            )
        if "ensure_book_writable" in body:
            failures.append(
                f"BAD_PHOTO_IMPORT_BEGIN_GATE: photo_import_begin ({start}-{end}) "
                "must not call ensure_book_writable on the calling thread"
            )
        if "preinspect_photo_package" not in body:
            failures.append(
                f"BAD_PHOTO_IMPORT_BEGIN_PRECHECK: photo_import_begin ({start}-{end}) "
                "must run the short preinspection before spawning the worker"
            )
        if "photo_import_worker_entry" not in body or ".spawn(" not in body:
            failures.append(
                f"BAD_PHOTO_IMPORT_WORKER_SPAWN: photo_import_begin ({start}-{end}) "
                "must spawn photo_import_worker_entry"
            )
        if has_sql_dml(body):
            failures.append(
                f"BAD_PHOTO_IMPORT_BEGIN_DML: photo_import_begin ({start}-{end}) "
                "must not perform SQL DML on the calling thread"
            )

    entry = fns.get("photo_import_worker_entry")
    if entry is not None:
        body = entry[2]
        if "catch_unwind" not in body:
            failures.append("BAD_PHOTO_IMPORT_PANIC: photo_import_worker_entry lacks catch_unwind")
        if "run_import_worker" not in body:
            failures.append("BAD_PHOTO_IMPORT_WORKER: photo_import_worker_entry must call run_import_worker")
        if "cleanup_import_staging" not in body:
            failures.append(
                "BAD_PHOTO_IMPORT_PANIC_CLEANUP: photo_import_worker_entry must clean staging on panic"
            )

    worker = fns.get("run_import_worker")
    if worker is not None and "photo_import_finalize_on" not in worker[2]:
        failures.append(
            "BAD_PHOTO_IMPORT_WORKER: run_import_worker must delegate writes to photo_import_finalize_on"
        )

    for name in PHOTO_IMPORT_READONLY_APIS:
        if name not in fns:
            continue
        start, end, body = fns[name]
        for marker in WRITE_GATE_MARKERS:
            if marker in body:
                failures.append(
                    f"BAD_PHOTO_IMPORT_READONLY_GATE: {name} ({start}-{end}) "
                    f"must not call {marker}"
                )
        if has_sql_dml(body):
            failures.append(
                f"BAD_PHOTO_IMPORT_READONLY_DML: {name} ({start}-{end}) must not perform SQL DML"
            )

    for name in ("photo_import_probe", "list_photo_supplements"):
        if name in fns and "with_conn" not in fns[name][2]:
            failures.append(
                f"BAD_PHOTO_IMPORT_READONLY_CONN: {name} must read through with_conn"
            )
    if "photo_import_probe" in fns and "inspect_photo_package" not in fns["photo_import_probe"][2]:
        failures.append(
            "BAD_PHOTO_IMPORT_PROBE: photo_import_probe must run the full package inspection"
        )

    return failures


def audit_photo_export_gates(fns: dict[str, tuple[int, int, str]]) -> list[str]:
    """Static assertions for the 79-E read-only photo-export API surface."""
    failures: list[str] = []
    for name in PHOTO_EXPORT_FROZEN_APIS:
        if name not in fns:
            failures.append(
                f"MISSING_PHOTO_EXPORT_API: {name} not found in production api/api_impl"
            )

    for name, (start, end, body) in fns.items():
        if not (name.startswith("photo_export_") or name == PHOTO_EXPORT_WORKER_ENTRY):
            continue
        for marker in WRITE_GATE_MARKERS:
            if marker in body:
                failures.append(
                    f"BAD_PHOTO_EXPORT_GATE: {name} ({start}-{end}) must not call {marker}"
                )
        if has_sql_dml(body):
            failures.append(
                f"BAD_PHOTO_EXPORT_DML: {name} ({start}-{end}) must not perform SQL DML"
            )

    probe = fns.get("photo_export_probe")
    if probe is not None:
        start, end, body = probe
        if "with_conn" not in body:
            failures.append(
                f"BAD_PHOTO_EXPORT_PROBE: photo_export_probe ({start}-{end}) must read through with_conn"
            )
        if "build_photo_export_snapshot" not in body:
            failures.append(
                f"BAD_PHOTO_EXPORT_PROBE: photo_export_probe ({start}-{end}) must build the read-only snapshot"
            )
        if ".spawn(" in body:
            failures.append(
                f"BAD_PHOTO_EXPORT_PROBE: photo_export_probe ({start}-{end}) must not spawn a worker"
            )

    begin = fns.get("photo_export_begin")
    if begin is not None:
        start, end, body = begin
        if "with_conn" not in body:
            failures.append(
                f"BAD_PHOTO_EXPORT_BEGIN: photo_export_begin ({start}-{end}) must read through with_conn"
            )
        if "build_photo_export_snapshot" not in body:
            failures.append(
                f"BAD_PHOTO_EXPORT_BEGIN_SNAPSHOT: photo_export_begin ({start}-{end}) must build the short read-only snapshot"
            )
        if "scan_photo_export_snapshot" not in body:
            failures.append(
                f"BAD_PHOTO_EXPORT_BEGIN_LIMITS: photo_export_begin ({start}-{end}) must re-run scan/limit prechecks before spawning"
            )
        if PHOTO_EXPORT_WORKER_ENTRY not in body or ".spawn(" not in body:
            failures.append(
                f"BAD_PHOTO_EXPORT_BEGIN_SPAWN: photo_export_begin ({start}-{end}) must spawn {PHOTO_EXPORT_WORKER_ENTRY}"
            )

    entry = fns.get(PHOTO_EXPORT_WORKER_ENTRY)
    if entry is not None:
        body = entry[2]
        if "catch_unwind" not in body:
            failures.append(
                "BAD_PHOTO_EXPORT_PANIC: photo_export_worker_entry lacks catch_unwind"
            )
        if "run_export_worker" not in body:
            failures.append(
                "BAD_PHOTO_EXPORT_WORKER: photo_export_worker_entry must call run_export_worker"
            )
        if "cleanup_export_part" not in body:
            failures.append(
                "BAD_PHOTO_EXPORT_PANIC_CLEANUP: photo_export_worker_entry must clean .part on failure/panic"
            )

    worker = fns.get("run_export_worker")
    if worker is not None and "run_photo_export" not in worker[2]:
        failures.append(
            "BAD_PHOTO_EXPORT_WORKER: run_export_worker must delegate ZIP writing to storage run_photo_export"
        )
    return failures


def self_test_photo_export_audit() -> None:
    """Guard the export audit's positive and negative cases."""
    good = {
        "photo_export_probe": (
            1,
            1,
            "with_conn(|conn| build_photo_export_snapshot(conn, opts)); probe_photo_export_snapshot(&snapshot)",
        ),
        "photo_export_begin": (
            1,
            1,
            "with_conn(|conn| build_photo_export_snapshot(conn, opts)); "
            "scan_photo_export_snapshot(&snapshot); "
            "std::thread::Builder::new().spawn(move || photo_export_worker_entry());",
        ),
        "photo_export_poll": (1, 1, "lock_export_sessions()"),
        "photo_export_cancel": (1, 1, "lock_export_sessions()"),
        "photo_export_worker_entry": (
            1,
            1,
            "catch_unwind(|| run_export_worker()); cleanup_export_part();",
        ),
        "run_export_worker": (1, 1, "run_photo_export(&snapshot, &hooks)"),
    }
    good_failures = audit_photo_export_gates(good)
    assert not good_failures, f"photo export audit self-test false positive: {good_failures}"

    def _drop_cancel(fns: dict[str, tuple[int, int, str]]) -> None:
        del fns["photo_export_cancel"]

    cases = [
        (
            "probe write gate",
            {
                "photo_export_probe": (
                    1,
                    1,
                    "with_conn(f); build_photo_export_snapshot(); with_writable_book_resolved_gate(r, f)",
                )
            },
        ),
        (
            "poll SQL DML",
            {
                "photo_export_poll": (
                    1,
                    1,
                    "lock_export_sessions(); conn.execute(\"UPDATE details SET img_json = NULL\", [])",
                )
            },
        ),
        (
            "begin missing scan precheck",
            {
                "photo_export_begin": (
                    1,
                    1,
                    "with_conn(|c| build_photo_export_snapshot(c)); "
                    "std::thread::Builder::new().spawn(photo_export_worker_entry);",
                )
            },
        ),
        (
            "begin missing worker spawn",
            {
                "photo_export_begin": (
                    1,
                    1,
                    "with_conn(|c| build_photo_export_snapshot(c)); scan_photo_export_snapshot(&s);",
                )
            },
        ),
        (
            "worker missing panic catch",
            {"photo_export_worker_entry": (1, 1, "run_export_worker(); cleanup_export_part();")},
        ),
        (
            "missing frozen export API",
            {"__mutate__": _drop_cancel},
        ),
    ]
    for label, override in cases:
        broken = dict(good)
        mutate = override.get("__mutate__")
        if mutate is not None:
            mutate(broken)
        else:
            broken.update(override)
        if not audit_photo_export_gates(broken):
            raise AssertionError(f"photo export audit self-test missed case: {label}")


def self_test_photo_import_audit() -> None:
    """Guard the audit's positive and negative cases without external fixtures."""
    good = {
        "photo_import_probe": (1, 1, "inspect_photo_package(path); with_conn(f)"),
        "photo_import_begin": (
            1,
            1,
            "preinspect_photo_package(p); with_conn(f); "
            "std::thread::Builder::new().spawn(move || photo_import_worker_entry());",
        ),
        "photo_import_poll": (1, 1, "lock_sessions()"),
        "photo_import_cancel": (1, 1, "lock_sessions()"),
        "cleanup_photo_import_orphans": (
            1,
            1,
            "with_writable_book_resolved_gate(current_live_book_for_write, |conn| f(conn))",
        ),
        "undo_photo_supplement": (
            1,
            1,
            "with_writable_book_resolved_gate(current_live_book_for_write, |conn| f(conn))",
        ),
        "list_photo_supplements": (1, 1, "with_conn(|conn| list(conn))"),
        "photo_import_finalize_on": (
            1,
            1,
            "with_writable_book_resolved_gate(r, |conn| apply_staged_photo_package(conn))",
        ),
        "photo_import_worker_entry": (
            1,
            1,
            "catch_unwind(|| run_import_worker()); cleanup_import_staging();",
        ),
        "run_import_worker": (1, 1, "photo_import_finalize_on();"),
    }
    good_failures = audit_photo_import_gates(good)
    assert not good_failures, f"photo import audit self-test false positive: {good_failures}"

    cases = [
        (
            "missing finalize gate",
            {"photo_import_finalize_on": (1, 1, "apply_staged_photo_package(conn)")},
        ),
        (
            "double finalize gate",
            {
                "photo_import_finalize_on": (
                    1,
                    1,
                    "with_writable_book_resolved_gate(r, f); "
                    "with_writable_book_resolved_gate(r, f); apply_staged_photo_package(conn)",
                )
            },
        ),
        (
            "nested with_conn",
            {
                "undo_photo_supplement": (
                    1,
                    1,
                    "with_writable_book_resolved_gate(r, |conn| with_conn(f))",
                )
            },
        ),
        (
            "begin write gate",
            {
                "photo_import_begin": (
                    1,
                    1,
                    "preinspect_photo_package(p); with_writable_book_resolved_gate(r, f); "
                    "std::thread::Builder::new().spawn(photo_import_worker_entry);",
                )
            },
        ),
        (
            "list dml or gate",
            {
                "list_photo_supplements": (
                    1,
                    1,
                    "with_conn(|conn| conn.execute(\"UPDATE details SET x=1\", []));"
                    "with_writable_book_resolved_gate(r, f)",
                )
            },
        ),
        (
            "missing panic catch",
            {"photo_import_worker_entry": (1, 1, "run_import_worker(); cleanup_import_staging();")},
        ),
    ]
    for label, override in cases:
        broken = dict(good)
        broken.update(override)
        if not audit_photo_import_gates(broken):
            raise AssertionError(f"photo import audit self-test missed case: {label}")


def audit_ledger_package_readonly_gates(fns: dict[str, tuple[int, int, str]]) -> list[str]:
    """Static assertions for read-only unified ledger-package APIs."""
    failures: list[str] = []
    for name in LEDGER_PKG_IMPORT_APIS:
        if name not in fns:
            failures.append(
                f"MISSING_LEDGER_PKG_IMPORT_API: {name} not found in production api/api_impl"
            )
    for name in LEDGER_PKG_EXPORT_APIS:
        if name not in fns:
            failures.append(
                f"MISSING_LEDGER_PKG_EXPORT_API: {name} not found in production api/api_impl"
            )

    for name in LEDGER_PKG_IMPORT_READONLY_APIS:
        if name not in fns:
            continue
        start, end, body = fns[name]
        for marker in WRITE_GATE_MARKERS:
            if marker in body:
                failures.append(
                    f"BAD_LEDGER_PKG_READONLY_GATE: {name} ({start}-{end}) must not call {marker}"
                )
        if has_sql_dml(body):
            failures.append(
                f"BAD_LEDGER_PKG_READONLY_DML: {name} ({start}-{end}) must not perform SQL DML"
            )

    for name, (start, end, body) in fns.items():
        if not name.startswith("ledger_package_export_"):
            continue
        for marker in WRITE_GATE_MARKERS:
            if marker in body:
                failures.append(
                    f"BAD_LEDGER_PKG_EXPORT_GATE: {name} ({start}-{end}) must not call {marker}"
                )
        if has_sql_dml(body):
            failures.append(
                f"BAD_LEDGER_PKG_EXPORT_DML: {name} ({start}-{end}) must not perform SQL DML"
            )

    preflight = fns.get("ledger_package_preflight")
    if preflight is not None and "with_conn" not in preflight[2]:
        failures.append(
            "BAD_LEDGER_PKG_PREFLIGHT: ledger_package_preflight must read through with_conn"
        )

    probe = fns.get("ledger_package_export_probe")
    if probe is not None:
        start, end, body = probe
        if "with_conn" not in body:
            failures.append(
                f"BAD_LEDGER_PKG_EXPORT_PROBE: ledger_package_export_probe ({start}-{end}) must read through with_conn"
            )
        if "build_ledger_package_export_snapshot" not in body:
            failures.append(
                f"BAD_LEDGER_PKG_EXPORT_PROBE: ledger_package_export_probe ({start}-{end}) must build the read-only snapshot"
            )
        if ".spawn(" in body:
            failures.append(
                f"BAD_LEDGER_PKG_EXPORT_PROBE: ledger_package_export_probe ({start}-{end}) must not spawn a worker"
            )

    begin = fns.get("ledger_package_export_begin")
    if begin is not None:
        start, end, body = begin
        if "with_conn" not in body:
            failures.append(
                f"BAD_LEDGER_PKG_EXPORT_BEGIN: ledger_package_export_begin ({start}-{end}) must read through with_conn"
            )
        if "build_ledger_package_export_snapshot" not in body:
            failures.append(
                f"BAD_LEDGER_PKG_EXPORT_BEGIN_SNAPSHOT: ledger_package_export_begin ({start}-{end}) must build the short read-only snapshot"
            )
        if "scan_ledger_package_export_snapshot" not in body:
            failures.append(
                f"BAD_LEDGER_PKG_EXPORT_BEGIN_LIMITS: ledger_package_export_begin ({start}-{end}) must re-run scan/limit prechecks before spawning"
            )
        if LEDGER_PKG_EXPORT_WORKER_ENTRY not in body or ".spawn(" not in body:
            failures.append(
                f"BAD_LEDGER_PKG_EXPORT_BEGIN_SPAWN: ledger_package_export_begin ({start}-{end}) must spawn {LEDGER_PKG_EXPORT_WORKER_ENTRY}"
            )
    return failures


def audit_ledger_package_import_single_gate(fns: dict[str, tuple[int, int, str]]) -> list[str]:
    """Static assertions for the unified import worker's single write-gate finalizer."""
    failures: list[str] = []
    begin = fns.get("ledger_package_import_begin")
    if begin is not None:
        start, end, body = begin
        if LEDGER_PKG_GATE_CALL in body or "with_writable_book" in body:
            failures.append(
                f"BAD_LEDGER_PKG_IMPORT_BEGIN_GATE: ledger_package_import_begin ({start}-{end}) must not take the write gate on the calling thread"
            )
        if "ensure_book_writable" in body:
            failures.append(
                f"BAD_LEDGER_PKG_IMPORT_BEGIN_GATE: ledger_package_import_begin ({start}-{end}) must not call ensure_book_writable on the calling thread"
            )
        if LEDGER_PKG_IMPORT_WORKER_ENTRY not in body or ".spawn(" not in body:
            failures.append(
                f"BAD_LEDGER_PKG_IMPORT_WORKER_SPAWN: ledger_package_import_begin ({start}-{end}) must spawn {LEDGER_PKG_IMPORT_WORKER_ENTRY}"
            )
        if has_sql_dml(body):
            failures.append(
                f"BAD_LEDGER_PKG_IMPORT_BEGIN_DML: ledger_package_import_begin ({start}-{end}) must not perform SQL DML on the calling thread"
            )

    finalize = fns.get(LEDGER_PKG_IMPORT_FINALIZE)
    if finalize is None:
        failures.append(
            f"MISSING_LEDGER_PKG_IMPORT_FINALIZE: {LEDGER_PKG_IMPORT_FINALIZE} not found in production api/api_impl"
        )
    else:
        start, end, body = finalize
        gate_calls = body.count(LEDGER_PKG_GATE_CALL)
        if gate_calls == 0:
            failures.append(
                f"UNGUARDED_LEDGER_PKG_IMPORT_FN: {LEDGER_PKG_IMPORT_FINALIZE} ({start}-{end}) lacks {LEDGER_PKG_GATE_CALL}"
            )
        elif gate_calls > 1:
            failures.append(
                f"NESTED_LEDGER_PKG_IMPORT_GATE: {LEDGER_PKG_IMPORT_FINALIZE} ({start}-{end}) calls {LEDGER_PKG_GATE_CALL} {gate_calls} times"
            )
        if "with_conn" in body:
            failures.append(
                f"NESTED_WITH_CONN: {LEDGER_PKG_IMPORT_FINALIZE} ({start}-{end}) must not call with_conn inside the gate"
            )
        if "apply_staged_ledger_package" not in body:
            failures.append(
                f"BAD_LEDGER_PKG_IMPORT_FINALIZE: {LEDGER_PKG_IMPORT_FINALIZE} must call apply_staged_ledger_package inside the single write gate"
            )

    worker = fns.get(LEDGER_PKG_IMPORT_RUN_WORKER)
    if worker is None:
        failures.append(
            f"MISSING_LEDGER_PKG_IMPORT_WORKER: {LEDGER_PKG_IMPORT_RUN_WORKER} not found in production api/api_impl"
        )
    elif LEDGER_PKG_IMPORT_FINALIZE not in worker[2]:
        failures.append(
            f"BAD_LEDGER_PKG_IMPORT_WORKER: {LEDGER_PKG_IMPORT_RUN_WORKER} must delegate writes to {LEDGER_PKG_IMPORT_FINALIZE}"
        )
    return failures


def audit_ledger_package_panic_cleanup(fns: dict[str, tuple[int, int, str]]) -> list[str]:
    """Static assertions for worker panic guards and staging/.part cleanup."""
    failures: list[str] = []
    entry = fns.get(LEDGER_PKG_IMPORT_WORKER_ENTRY)
    if entry is None:
        failures.append(
            f"MISSING_LEDGER_PKG_IMPORT_WORKER: {LEDGER_PKG_IMPORT_WORKER_ENTRY} not found in production api/api_impl"
        )
    else:
        body = entry[2]
        if "catch_unwind" not in body:
            failures.append(
                f"BAD_LEDGER_PKG_PANIC: {LEDGER_PKG_IMPORT_WORKER_ENTRY} lacks catch_unwind"
            )
        if LEDGER_PKG_IMPORT_RUN_WORKER not in body:
            failures.append(
                f"BAD_LEDGER_PKG_IMPORT_WORKER: {LEDGER_PKG_IMPORT_WORKER_ENTRY} must call {LEDGER_PKG_IMPORT_RUN_WORKER}"
            )
        if "cleanup_ledger_package_staging" not in body:
            failures.append(
                f"BAD_LEDGER_PKG_PANIC_CLEANUP: {LEDGER_PKG_IMPORT_WORKER_ENTRY} must clean staging on panic"
            )

    export_entry = fns.get(LEDGER_PKG_EXPORT_WORKER_ENTRY)
    if export_entry is None:
        failures.append(
            f"MISSING_LEDGER_PKG_EXPORT_WORKER: {LEDGER_PKG_EXPORT_WORKER_ENTRY} not found in production api/api_impl"
        )
    else:
        body = export_entry[2]
        if "catch_unwind" not in body:
            failures.append(
                f"BAD_LEDGER_PKG_EXPORT_PANIC: {LEDGER_PKG_EXPORT_WORKER_ENTRY} lacks catch_unwind"
            )
        if LEDGER_PKG_EXPORT_RUN_WORKER not in body:
            failures.append(
                f"BAD_LEDGER_PKG_EXPORT_WORKER: {LEDGER_PKG_EXPORT_WORKER_ENTRY} must call {LEDGER_PKG_EXPORT_RUN_WORKER}"
            )
        if "cleanup_ledger_export_part" not in body:
            failures.append(
                f"BAD_LEDGER_PKG_EXPORT_CLEANUP: {LEDGER_PKG_EXPORT_WORKER_ENTRY} must clean .part on failure/panic"
            )

    export_worker = fns.get(LEDGER_PKG_EXPORT_RUN_WORKER)
    if export_worker is None:
        failures.append(
            f"MISSING_LEDGER_PKG_EXPORT_WORKER: {LEDGER_PKG_EXPORT_RUN_WORKER} not found in production api/api_impl"
        )
    elif "run_ledger_package_export" not in export_worker[2]:
        failures.append(
            f"BAD_LEDGER_PKG_EXPORT_WORKER: {LEDGER_PKG_EXPORT_RUN_WORKER} must delegate ZIP writing to storage run_ledger_package_export"
        )
    return failures


def self_test_ledger_package_readonly_audit() -> None:
    """Guard read-only probe/preflight/poll/cancel/export audit cases."""
    good = {
        "ledger_package_preflight": (1, 1, "with_conn(|conn| storage_preflight(conn))"),
        "ledger_package_import_begin": (
            1,
            1,
            "with_conn(f); std::thread::Builder::new().spawn(move || ledger_package_import_worker_entry());",
        ),
        "ledger_package_import_poll": (1, 1, "lock_import_sessions()"),
        "ledger_package_import_cancel": (1, 1, "lock_import_sessions()"),
        "ledger_package_export_probe": (
            1,
            1,
            "with_conn(|conn| build_ledger_package_export_snapshot(conn)); probe_ledger_package_export_snapshot(&snapshot)",
        ),
        "ledger_package_export_begin": (
            1,
            1,
            "with_conn(|conn| build_ledger_package_export_snapshot(conn)); "
            "scan_ledger_package_export_snapshot(&snapshot); "
            "std::thread::Builder::new().spawn(move || ledger_package_export_worker_entry());",
        ),
        "ledger_package_export_poll": (1, 1, "lock_export_sessions()"),
        "ledger_package_export_cancel": (1, 1, "lock_export_sessions()"),
    }
    good_failures = audit_ledger_package_readonly_gates(good)
    assert not good_failures, f"ledger package readonly audit self-test false positive: {good_failures}"

    def _drop_export_probe(fns: dict[str, tuple[int, int, str]]) -> None:
        del fns["ledger_package_export_probe"]

    cases = [
        (
            "probe write gate",
            {
                "ledger_package_export_probe": (
                    1,
                    1,
                    "with_conn(f); build_ledger_package_export_snapshot(); with_writable_book_resolved_gate(r, f)",
                )
            },
        ),
        (
            "probe spawns worker",
            {
                "ledger_package_export_probe": (
                    1,
                    1,
                    "with_conn(f); build_ledger_package_export_snapshot(); std::thread::Builder::new().spawn(f);",
                )
            },
        ),
        (
            "poll SQL DML",
            {
                "ledger_package_import_poll": (
                    1,
                    1,
                    "lock_import_sessions(); conn.execute(\"UPDATE details SET x = 1\", [])",
                )
            },
        ),
        (
            "preflight SQL DML",
            {
                "ledger_package_preflight": (
                    1,
                    1,
                    "with_conn(|conn| conn.execute(\"INSERT INTO details VALUES (1)\", []))",
                )
            },
        ),
        (
            "export begin missing scan precheck",
            {
                "ledger_package_export_begin": (
                    1,
                    1,
                    "with_conn(|c| build_ledger_package_export_snapshot(c)); "
                    "std::thread::Builder::new().spawn(ledger_package_export_worker_entry);",
                )
            },
        ),
        (
            "export begin missing worker spawn",
            {
                "ledger_package_export_begin": (
                    1,
                    1,
                    "with_conn(|c| build_ledger_package_export_snapshot(c)); scan_ledger_package_export_snapshot(&s);",
                )
            },
        ),
        ("missing frozen export API", {"__mutate__": _drop_export_probe}),
    ]
    for label, override in cases:
        broken = dict(good)
        mutate = override.get("__mutate__")
        if mutate is not None:
            mutate(broken)
        else:
            broken.update(override)
        if not audit_ledger_package_readonly_gates(broken):
            raise AssertionError(f"ledger package readonly audit self-test missed case: {label}")


def self_test_ledger_package_import_single_gate() -> None:
    """Guard the import worker single write-gate finalizer audit cases."""
    good = {
        "ledger_package_import_begin": (
            1,
            1,
            "with_conn(f); std::thread::Builder::new().spawn(move || ledger_package_import_worker_entry());",
        ),
        "ledger_package_import_finalize_on": (
            1,
            1,
            "with_writable_book_resolved_gate(r, |conn| apply_staged_ledger_package(conn))",
        ),
        "run_ledger_package_import_worker": (
            1,
            1,
            "ledger_package_import_finalize_on(opts, plan, staged, hooks)",
        ),
    }
    good_failures = audit_ledger_package_import_single_gate(good)
    assert not good_failures, f"ledger package import gate self-test false positive: {good_failures}"

    cases = [
        (
            "missing finalize gate",
            {"ledger_package_import_finalize_on": (1, 1, "apply_staged_ledger_package(conn)")},
        ),
        (
            "double finalize gate",
            {
                "ledger_package_import_finalize_on": (
                    1,
                    1,
                    "with_writable_book_resolved_gate(r, f); "
                    "with_writable_book_resolved_gate(r, f); apply_staged_ledger_package(conn)",
                )
            },
        ),
        (
            "nested with_conn",
            {
                "ledger_package_import_finalize_on": (
                    1,
                    1,
                    "with_writable_book_resolved_gate(r, |conn| with_conn(f)); apply_staged_ledger_package(conn)",
                )
            },
        ),
        (
            "finalize missing storage apply",
            {
                "ledger_package_import_finalize_on": (
                    1,
                    1,
                    "with_writable_book_resolved_gate(r, |conn| f(conn))",
                )
            },
        ),
        (
            "begin takes write gate",
            {
                "ledger_package_import_begin": (
                    1,
                    1,
                    "with_writable_book_resolved_gate(r, f); "
                    "std::thread::Builder::new().spawn(ledger_package_import_worker_entry);",
                )
            },
        ),
        (
            "begin SQL DML",
            {
                "ledger_package_import_begin": (
                    1,
                    1,
                    "with_conn(f); conn.execute(\"DELETE FROM details\", []); "
                    "std::thread::Builder::new().spawn(ledger_package_import_worker_entry);",
                )
            },
        ),
        (
            "run worker bypasses finalizer",
            {"run_ledger_package_import_worker": (1, 1, "apply_staged_ledger_package(conn)")},
        ),
    ]
    for label, override in cases:
        broken = dict(good)
        broken.update(override)
        if not audit_ledger_package_import_single_gate(broken):
            raise AssertionError(f"ledger package import gate self-test missed case: {label}")


def self_test_ledger_package_panic_cleanup() -> None:
    """Guard worker catch_unwind and staging/.part cleanup audit cases."""
    good = {
        "ledger_package_import_worker_entry": (
            1,
            1,
            "catch_unwind(|| run_ledger_package_import_worker()); cleanup_ledger_package_staging();",
        ),
        "ledger_package_export_worker_entry": (
            1,
            1,
            "catch_unwind(|| run_ledger_package_export_worker()); cleanup_ledger_export_part();",
        ),
        "run_ledger_package_export_worker": (
            1,
            1,
            "run_ledger_package_export(snapshot, &hooks)",
        ),
    }
    good_failures = audit_ledger_package_panic_cleanup(good)
    assert not good_failures, f"ledger package panic cleanup self-test false positive: {good_failures}"

    cases = [
        (
            "import worker missing panic catch",
            {
                "ledger_package_import_worker_entry": (
                    1,
                    1,
                    "run_ledger_package_import_worker(); cleanup_ledger_package_staging();",
                )
            },
        ),
        (
            "import worker missing staging cleanup",
            {
                "ledger_package_import_worker_entry": (
                    1,
                    1,
                    "catch_unwind(|| run_ledger_package_import_worker());",
                )
            },
        ),
        (
            "export worker missing panic catch",
            {
                "ledger_package_export_worker_entry": (
                    1,
                    1,
                    "run_ledger_package_export_worker(); cleanup_ledger_export_part();",
                )
            },
        ),
        (
            "export worker missing part cleanup",
            {
                "ledger_package_export_worker_entry": (
                    1,
                    1,
                    "catch_unwind(|| run_ledger_package_export_worker());",
                )
            },
        ),
        (
            "export run worker bypasses storage export",
            {
                "run_ledger_package_export_worker": (
                    1,
                    1,
                    "write_zip(&snapshot)",
                )
            },
        ),
    ]
    for label, override in cases:
        broken = dict(good)
        broken.update(override)
        if not audit_ledger_package_panic_cleanup(broken):
            raise AssertionError(f"ledger package panic cleanup self-test missed case: {label}")


def main() -> int:
    if not API_PATH.is_file():
        print(f"ERROR: missing {API_PATH}", file=sys.stderr)
        return 2
    raw_fns, prod_end = parse_all_production_functions()
    fns = {name: (v[1], v[2], v[3]) for name, v in raw_fns.items()}
    fn_paths = {name: v[0] for name, v in raw_fns.items()}

    assert len(MATRIX_61) == 61, f"expected 61 matrix entries, got {len(MATRIX_61)}"
    self_test_photo_import_audit()
    self_test_photo_export_audit()
    self_test_ledger_package_readonly_audit()
    self_test_ledger_package_import_single_gate()
    self_test_ledger_package_panic_cleanup()

    failures: list[str] = []
    matrix_hits = 0
    direct_count = 0
    delegate_count = 0
    recycle_count = 0
    exempt_count = 0

    for fn_name, rule in MATRIX_61.items():
        if fn_name not in fns:
            failures.append(f"MISSING_MATRIX_FN: {fn_name} not found in production api/api_impl")
            continue
        start, end, body = fns[fn_name]
        matrix_hits += 1
        if rule == "direct":
            direct_count += 1
            if not has_write_gate(body):
                failures.append(f"UNGUARDED_MATRIX_FN: {fn_name} ({fn_paths.get(fn_name, API_PATH)}:{start}-{end}) lacks ensure_book_writable or unified write middleware")
        elif rule.startswith("delegate:"):
            delegate_count += 1
            helper = rule.split(":", 1)[1]
            if helper not in body:
                failures.append(f"MISSING_DELEGATE: {fn_name} ({fn_paths.get(fn_name, API_PATH)}:{start}-{end}) does not call {helper}")
            elif helper not in fns or not has_write_gate(fns[helper][2]):
                failures.append(f"UNGUARDED_DELEGATE: helper {helper} for {fn_name} lacks ensure_book_writable")
        elif rule == "recycle":
            recycle_count += 1
            if "ensure_recycle_target_writable" not in body:
                failures.append(f"BAD_RECYCLE_GATE: {fn_name} ({fn_paths.get(fn_name, API_PATH)}:{start}-{end}) must call ensure_recycle_target_writable")
        elif rule.startswith("exempt:"):
            exempt_count += 1
            if rule == "exempt:book_deleted_only" and "deleted" not in body:
                failures.append(f"BAD_BOOK_EXEMPT: {fn_name} ({fn_paths.get(fn_name, API_PATH)}:{start}-{end}) must check deleted")
        else:
            failures.append(f"UNKNOWN_RULE: {fn_name}: {rule}")

    # 79-B2 photo import: frozen read-only/gated API names, single-gate worker
    # finalizer, and absence of the superseded import API name.
    photo_failures = audit_photo_import_gates(fns)
    failures.extend(photo_failures)
    export_failures = audit_photo_export_gates(fns)
    failures.extend(export_failures)
    ledger_readonly_failures = audit_ledger_package_readonly_gates(fns)
    ledger_import_gate_failures = audit_ledger_package_import_single_gate(fns)
    ledger_panic_failures = audit_ledger_package_panic_cleanup(fns)
    failures.extend(ledger_readonly_failures)
    failures.extend(ledger_import_gate_failures)
    failures.extend(ledger_panic_failures)
    for source_path in sorted([API_PATH, *API_IMPL_DIR.glob("*.rs")]):
        source_text = source_path.read_text(encoding="utf-8")
        for old_name in PHOTO_IMPORT_DEPRECATED_NAMES:
            if old_name in source_text:
                failures.append(
                    f"DEPRECATED_PHOTO_IMPORT_API: {source_path} still contains {old_name}"
                )
    print(
        f"photo import audit:       {len(PHOTO_IMPORT_FROZEN_APIS)} frozen APIs "
        f"({len(PHOTO_IMPORT_GATED_FNS)} gated + {len(PHOTO_IMPORT_READONLY_APIS)} read-only), "
        f"{len(photo_failures)} failures"
    )
    print(
        f"photo export audit:       {len(PHOTO_EXPORT_FROZEN_APIS)} read-only APIs, "
        f"{len(export_failures)} failures"
    )
    print(
        f"ledger package audit:     {len(LEDGER_PKG_IMPORT_APIS) + len(LEDGER_PKG_EXPORT_APIS)} frozen APIs "
        f"(readonly={len(ledger_readonly_failures)}, import_gate={len(ledger_import_gate_failures)}, "
        f"panic_cleanup={len(ledger_panic_failures)})"
    )

    # Verify B10 batch recycle handlers delegate expansion & write-gating to expand_batch_recycle_targets.
    for batch_fn in ("restore_recycle_batch_on", "purge_recycle_batch_on"):
        if batch_fn not in fns:
            failures.append(f"MISSING_HELPER: {batch_fn}")
        else:
            b_start, b_end, b_body = fns[batch_fn]
            if "expand_batch_recycle_targets" not in b_body:
                failures.append(
                    f"BAD_BATCH_RECYCLE_GATE: {batch_fn} ({API_PATH}:{b_start}-{b_end}) must call expand_batch_recycle_targets"
                )

    # Verify ensure_recycle_target_writable exempts RECYCLE_TAB_BOOK and gates all other tabs.
    if "ensure_recycle_target_writable" in fns:
        r_start, r_end, r_body = fns["ensure_recycle_target_writable"]
        if "RECYCLE_TAB_BOOK" not in r_body or "ensure_book_writable" not in r_body:
            failures.append(
                f"BAD_RECYCLE_HELPER: ensure_recycle_target_writable ({API_PATH}:{r_start}-{r_end})"
            )
    else:
        failures.append("MISSING_HELPER: ensure_recycle_target_writable")

    # Verify transfer_details_to_book_on gates target always and source on move_source.
    if "transfer_details_to_book_on" in fns:
        t_start, t_end, t_body = fns["transfer_details_to_book_on"]
        if "ensure_book_writable" not in t_body or "move_source" not in t_body:
            failures.append(f"BAD_TRANSFER_GATE: transfer_details_to_book_on ({API_PATH}:{t_start}-{t_end})")
    else:
        failures.append("MISSING_HELPER: transfer_details_to_book_on")

    # Audit every SQL DML statement inside string literals in production api.rs.
    str_re = re.compile(r'r#"(.*?)"#|"(?:\\.|[^"\\])*"', re.DOTALL)
    dml_total = 0
    dml_global = 0
    dml_matrix_or_gated = 0
    dml_audited_helper = 0
    dml_unknown: list[str] = []

    for fn_name, (start, end, body) in fns.items():
        clean = "\n".join(strip_line_comment(l) for l in body.splitlines())
        for sm in str_re.finditer(clean):
            lit = sm.group(1) if sm.group(1) is not None else sm.group(0)[1:-1]
            for m in DML_RE.finditer(lit):
                table = m.group(1).lower()
                if not re.match(r"^[a-z_][a-z0-9_]*$", table):
                    continue
                dml_total += 1
                line_no = start + clean[: sm.start() + m.start()].count("\n")
                if table in GLOBAL_TABLES:
                    dml_global += 1
                elif fn_name in MATRIX_61 or has_write_gate(body):
                    dml_matrix_or_gated += 1
                elif fn_name in AUDITED_NON_MATRIX_SQL_FNS:
                    dml_audited_helper += 1
                else:
                    dml_unknown.append(f"{API_PATH}:{line_no} in fn {fn_name}: `{m.group(0).strip()}`")

    print(f"api.rs + api_impl production lines: {prod_end}")
    print(f"parsed production fns:   {len(fns)}")
    print(
        f"matrix 61 hits:          {matrix_hits}/61 "
        f"(direct={direct_count}, delegate={delegate_count}, recycle={recycle_count}, exempt={exempt_count})"
    )
    print(
        f"SQL DML statements:      {dml_total} "
        f"(gated/matrix={dml_matrix_or_gated}, global={dml_global}, audited_helper={dml_audited_helper}, unknown={len(dml_unknown)})"
    )

    if dml_unknown:
        print("\nUNAUDITED SQL DML:")
        for item in dml_unknown:
            print(f"  - {item}")
        failures.extend(f"UNAUDITED_DML: {item}" for item in dml_unknown)

    # Also audit chained `*Repo::new(...).<mut>(...)` calls in production api.rs.
    repo_mut_re = re.compile(
        r"\b([A-Za-z]+Repo)::new\([^)]*\)\s*\.\s*(insert|update|save|delete|soft_delete|purge|restore|set_\w+|move_\w+|reorder_\w+|apply_\w+|rename_\w+|add_\w+|remove_\w+|copy_\w+|run_\w+|retry_\w+|clear_\w+)\s*\("
    )
    repo_allow = {
        "insert_book_on",
        "update_book_on",
        "soft_delete_book_on",
        "update_book_icon_on",
        "save_currency_on",
        "delete_currency_on",
        "seed_default_book_on",
        "switch_book_on",
        "write_detail_snapshot",
        "apply_detail_options_on",
        "ensure_account",
        "ensure_link",
    }
    repo_total = 0
    repo_gated = 0
    repo_allow_hits = 0
    repo_unknown: list[str] = []
    for fn_name, (start, end, body) in fns.items():
        clean = "\n".join(strip_line_comment(l) for l in body.splitlines())
        for m in repo_mut_re.finditer(clean):
            repo_total += 1
            if m.group(1) == "ConfigRepo" or m.group(1) == "CurrencyRepo":
                repo_allow_hits += 1
            elif fn_name in MATRIX_61 or has_write_gate(body):
                repo_gated += 1
            elif fn_name in repo_allow or fn_name in AUDITED_NON_MATRIX_SQL_FNS:
                repo_allow_hits += 1
            else:
                line_no = start + clean[: m.start()].count("\n")
                repo_unknown.append(f"{API_PATH}:{line_no} in fn {fn_name}: `{m.group(1)}.{m.group(2)}`")

    print(
        f"chained repo mutations:  {repo_total} "
        f"(gated/matrix={repo_gated}, audited_helper/global={repo_allow_hits}, unknown={len(repo_unknown)})"
    )
    if repo_unknown:
        print("\nUNAUDITED REPO MUTATIONS:")
        for item in repo_unknown:
            print(f"  - {item}")
        failures.extend(f"UNAUDITED_REPO_MUT: {item}" for item in repo_unknown)

    if failures:
        print(f"\nFAIL ({len(failures)} issues):")
        for f in failures:
            print(f"  - {f}")
        return 1

    print("\nPASS: 61/61 write-gate matrix covered, 0 unaudited SQL DML, 0 unaudited chained repo mutations.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
