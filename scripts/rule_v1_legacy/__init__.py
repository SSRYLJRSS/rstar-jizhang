"""Repository-only frozen v1 rule-pack engine for historical gates.

The packaged author skill owns only the current schema; these modules keep the
frozen v1 validation and simulation semantics available to the v1 feed rebuild
and expressiveness audit without importing from it.
"""

from .rule_common import MAX_JSON_BYTES, RuleError, parse_error_detail, parse_raw
from .rule_sim import empty_overrides, parse_fixture_value, simulate_packs
from .rule_validate import compile_pack, lint_warnings

__all__ = [
    "MAX_JSON_BYTES",
    "RuleError",
    "compile_pack",
    "empty_overrides",
    "lint_warnings",
    "parse_error_detail",
    "parse_fixture_value",
    "parse_raw",
    "simulate_packs",
]
