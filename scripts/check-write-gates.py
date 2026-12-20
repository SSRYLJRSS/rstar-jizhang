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


def main() -> int:
    if not API_PATH.is_file():
        print(f"ERROR: missing {API_PATH}", file=sys.stderr)
        return 2
    raw_fns, prod_end = parse_all_production_functions()
    fns = {name: (v[1], v[2], v[3]) for name, v in raw_fns.items()}
    fn_paths = {name: v[0] for name, v in raw_fns.items()}

    assert len(MATRIX_61) == 61, f"expected 61 matrix entries, got {len(MATRIX_61)}"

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
