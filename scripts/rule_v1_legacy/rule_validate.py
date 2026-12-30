# Frozen v1 rule-pack implementation, repository-only.
#
# Verbatim slice of the frozen v1 validator/simulator so the historical
# v1 gates (feed rebuild, v1 expressiveness audit) stay decoupled from the
# packaged author skill while keeping byte-identical results.

import hashlib

from .rule_common import (
    ENGINE_V1,
    MAX_APPS_PER_PACK,
    MAX_RULES_PER_PACK,
    MAX_STRING_CHARS,
    RuleError,
    U32_MAX,
    ascii_trim,
    check_no_controls,
    check_original_string,
    check_trimmed_string,
    check_unknown_keys,
    check_url_string,
    has_control_char,
    jbool,
    ji64,
    join_path,
    jstr,
    optional_trimmed,
    parse_unique_i64_array,
    parse_unique_trimmed_strings,
    require_i64,
    require_nonneg_i64,
    require_object,
)

TOP_KEYS = (
    "schema",
    "id",
    "name",
    "version",
    "minEngine",
    "apps",
    "updateUrl",
    "checkUpdateUrl",
    "author",
    "supportUri",
)
APP_KEYS = ("packageNames", "scenes", "rules", "name")
SCENE_KEYS = ("id", "name", "nameEn", "aliases")
RULE_KEYS = ("id", "name", "mode", "scene", "version", "when", "extract", "emit", "examples")
VERSION_KEYS = ("names", "codes", "excludeCodes")
NAMES_KEYS = ("prefix", "any")
CODES_KEYS = ("min", "max", "any")
WHEN_KEYS = ("activityIds", "excludeActivityIds", "all", "any", "none", "pageKind")
PAIR_KEYS = ("label", "value")
EXTRACT_ORDER = ("amount", "merchant", "orderId", "time", "account", "accountTo", "note")
EXTRACT_FIELD_PROPS = ("from", "type", "label", "take", "optional")
EMIT_KEYS = (
    "type",
    "amount",
    "currency",
    "time",
    "merchant",
    "note",
    "accountFrom",
    "accountTo",
    "orderId",
    "categoryHint",
)
EMIT_OPTIONAL_KEYS = (
    "currency",
    "time",
    "merchant",
    "note",
    "accountFrom",
    "accountTo",
    "orderId",
    "categoryHint",
)
EXAMPLE_KEYS = ("name", "texts")
PAGE_KINDS = ("PaySuccess", "ReceiveSuccess", "TransferSuccess", "BillDetail", "Unknown")
EXTRACT_FROMS = ("label", "lineAfter.label", "notice.title", "notice.text", "now")
EXTRACT_TYPES = ("string", "decimal", "int", "epochMs")
TAKE_VALUES = ("nextLine", "sameLine", "nextText")

_ALNUM = set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
_ID_EXTRA = set("._-")
_PKG_CHARS = set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.-")
_SCENE_CHARS = set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.:-")


def _valid_id(text, max_len):
    if not isinstance(text, str) or len(text) == 0 or len(text) > max_len:
        return False
    if text[0] not in _ALNUM:
        return False
    for ch in text:
        if ch not in _ALNUM and ch not in _ID_EXTRA:
            return False
    return True


def valid_pack_id(text):
    return _valid_id(text, 64)


def valid_rule_id(text):
    return _valid_id(text, 128)


def valid_pkg_spec(spec):
    if not isinstance(spec, str) or len(spec) == 0 or len(spec) > 128:
        return False
    for ch in spec:
        if ch not in _PKG_CHARS:
            return False
    if spec.startswith(".") or ".." in spec:
        return False
    if spec.endswith("."):
        body = spec[:-1]
        return len(spec) > 1 and not body.endswith(".")
    return True


def valid_scene_id(text):
    if not isinstance(text, str) or len(text) == 0 or len(text) > 128:
        return False
    for ch in text:
        if ch not in _SCENE_CHARS:
            return False
    return True


def _empty_constraint():
    return {
        "prefix": None,
        "names_any": [],
        "codes_min": None,
        "codes_max": None,
        "codes_any": [],
        "exclude_codes": [],
    }


def constraint_is_any(constraint):
    return (
        constraint["prefix"] is None
        and not constraint["names_any"]
        and constraint["codes_min"] is None
        and constraint["codes_max"] is None
        and not constraint["codes_any"]
        and not constraint["exclude_codes"]
    )


def constraint_needs_name(constraint):
    return bool(constraint["names_any"]) or constraint["prefix"] is not None


def constraint_needs_code(constraint):
    return (
        constraint["codes_min"] is not None
        or constraint["codes_max"] is not None
        or bool(constraint["codes_any"])
        or bool(constraint["exclude_codes"])
    )


def _json_escape_minimal(text):
    out = []
    for ch in text:
        if ch == '"':
            out.append('\\"')
        elif ch == "\\":
            out.append("\\\\")
        else:
            out.append(ch)
    return "".join(out)


def canonical_version_constraint(constraint):
    codes_any = sorted(constraint["codes_any"])
    exclude = sorted(constraint["exclude_codes"])
    names = sorted(constraint["names_any"], key=lambda s: s.encode("utf-8"))
    codes_any_text = ",".join(str(n) for n in codes_any)
    exclude_text = ",".join(str(n) for n in exclude)
    names_text = ",".join('"%s"' % _json_escape_minimal(s) for s in names)
    codes_max = "null" if constraint["codes_max"] is None else str(constraint["codes_max"])
    codes_min = "null" if constraint["codes_min"] is None else str(constraint["codes_min"])
    prefix = (
        "null"
        if constraint["prefix"] is None
        else '"%s"' % _json_escape_minimal(constraint["prefix"])
    )
    return (
        '{"codesAny":[%s],"codesMax":%s,"codesMin":%s,"excludeCodes":[%s],'
        '"namesAny":[%s],"prefix":%s}'
        % (codes_any_text, codes_max, codes_min, exclude_text, names_text, prefix)
    )


def version_constraint_id(constraint):
    canonical = canonical_version_constraint(constraint)
    return hashlib.sha256(canonical.encode("utf-8")).hexdigest()


def compile_pack(root):
    check_no_controls(root, "")
    root_entries = require_object(root, "", "root must be object")
    check_unknown_keys(root_entries, TOP_KEYS, "")

    if "schema" not in root_entries:
        raise RuleError("invalid_json", "schema", "missing schema")
    schema_value = ji64(root_entries["schema"])
    if schema_value is None:
        raise RuleError("invalid_json", "schema", "schema must be integer")
    if schema_value != 1:
        raise RuleError("unsupported_schema", "schema", "schema must be 1")

    if "id" not in root_entries:
        raise RuleError("invalid_json", "id", "missing id")
    id_str = jstr(root_entries["id"])
    if id_str is None:
        raise RuleError("invalid_json", "id", "id must be string")
    if not valid_pack_id(id_str):
        raise RuleError("invalid_json", "id", "invalid pack id")

    if "name" not in root_entries:
        raise RuleError("invalid_json", "name", "missing name")
    name = check_trimmed_string(root_entries["name"], "name", 200)

    if "version" not in root_entries:
        raise RuleError("invalid_json", "version", "missing version")
    version_i64 = require_i64(root_entries["version"], "version")
    if version_i64 < 0 or version_i64 > U32_MAX:
        raise RuleError("invalid_json", "version", "version out of range")

    if "minEngine" not in root_entries:
        raise RuleError("invalid_json", "minEngine", "missing minEngine")
    min_engine_i64 = require_i64(root_entries["minEngine"], "minEngine")
    if min_engine_i64 < 0:
        raise RuleError("invalid_json", "minEngine", "minEngine must be non-negative")
    if min_engine_i64 > ENGINE_V1:
        raise RuleError("min_engine_too_new", "minEngine", "minEngine too new")

    if "apps" not in root_entries:
        raise RuleError("invalid_json", "apps", "missing apps")
    apps_value = root_entries["apps"]
    if not isinstance(apps_value, list):
        raise RuleError("invalid_json", "apps", "apps must be array")
    if len(apps_value) == 0:
        raise RuleError("invalid_json", "apps", "apps empty")

    declared_scene_ids = []
    rule_ids = []
    apps = []
    total_rules = [0]
    for app_index, app_value in enumerate(apps_value):
        if app_index >= MAX_APPS_PER_PACK:
            raise RuleError("too_many_rules", "apps[%d]" % app_index, "too many apps")
        apps.append(parse_app(app_value, app_index, declared_scene_ids, rule_ids, total_rules))

    if "updateUrl" in root_entries:
        check_url_string(root_entries["updateUrl"], "updateUrl")
    if "checkUpdateUrl" in root_entries:
        check_url_string(root_entries["checkUpdateUrl"], "checkUpdateUrl")
    if "author" in root_entries:
        check_trimmed_string(root_entries["author"], "author", 100)
    if "supportUri" in root_entries:
        check_url_string(root_entries["supportUri"], "supportUri")

    return {
        "schema": 1,
        "id": id_str,
        "name": name,
        "version": version_i64,
        "min_engine": min_engine_i64,
        "apps": apps,
    }


def parse_app(value, app_index, declared_scene_ids, rule_ids, total_rules):
    base = "apps[%d]" % app_index
    entries = require_object(value, base, "app must be object")
    check_unknown_keys(entries, APP_KEYS, base)

    pkg_field = base + ".packageNames"
    if "packageNames" not in entries:
        raise RuleError("invalid_json", pkg_field, "missing packageNames")
    pkg_value = entries["packageNames"]
    if not isinstance(pkg_value, list):
        raise RuleError("invalid_json", pkg_field, "packageNames must be array")
    if len(pkg_value) == 0 or len(pkg_value) > 20:
        raise RuleError("invalid_json", pkg_field, "packageNames length out of range")
    package_names = []
    for item in pkg_value:
        spec = jstr(item)
        if spec is None:
            raise RuleError("invalid_json", pkg_field, "packageNames must be strings")
        if not valid_pkg_spec(spec):
            raise RuleError("invalid_json", pkg_field, "invalid package spec")
        if spec in package_names:
            raise RuleError("invalid_json", pkg_field, "duplicate package spec")
        package_names.append(spec)

    scenes_field = base + ".scenes"
    if "scenes" not in entries:
        raise RuleError("invalid_scene", scenes_field, "missing scenes")
    scenes_value = entries["scenes"]
    if not isinstance(scenes_value, list):
        raise RuleError("invalid_scene", scenes_field, "scenes must be array")
    if len(scenes_value) == 0 or len(scenes_value) > 100:
        raise RuleError("invalid_scene", scenes_field, "scenes length out of range")
    scenes = []
    app_scene_ids = []
    for scene_index, scene_value in enumerate(scenes_value):
        scene_base = "%s[%d]" % (scenes_field, scene_index)
        scene = parse_scene(scene_value, scene_base, declared_scene_ids)
        app_scene_ids.append(scene["id"])
        scenes.append(scene)

    rules_field = base + ".rules"
    if "rules" not in entries:
        raise RuleError("invalid_json", rules_field, "missing rules")
    rules_value = entries["rules"]
    if not isinstance(rules_value, list):
        raise RuleError("invalid_json", rules_field, "rules must be array")
    if len(rules_value) == 0:
        raise RuleError("invalid_json", rules_field, "rules must not be empty")
    rules = []
    for rule_index, rule_value in enumerate(rules_value):
        total_rules[0] += 1
        rule_base = "%s[%d]" % (rules_field, rule_index)
        if total_rules[0] > MAX_RULES_PER_PACK:
            raise RuleError("too_many_rules", rule_base, "too many rules")
        rules.append(parse_rule(rule_value, rule_base, app_scene_ids, rule_ids))

    app_name = optional_trimmed(entries, "name", base + ".name", 200)
    return {
        "package_names": package_names,
        "name": app_name,
        "scenes": scenes,
        "rules": rules,
    }


def parse_scene(value, base, declared_scene_ids):
    if not isinstance(value, dict):
        raise RuleError("invalid_scene", base, "scene must be object")
    entries = value
    check_unknown_keys(entries, SCENE_KEYS, base)

    id_field = base + ".id"
    scene_id = jstr(entries["id"]) if "id" in entries else None
    if scene_id is None:
        raise RuleError("invalid_scene", id_field, "scene id missing")
    if not valid_scene_id(scene_id):
        raise RuleError("invalid_scene", id_field, "invalid scene id")
    if scene_id in declared_scene_ids:
        raise RuleError("invalid_scene", id_field, "duplicate scene id")
    declared_scene_ids.append(scene_id)

    name = optional_trimmed(entries, "name", base + ".name", 100)
    name_en = optional_trimmed(entries, "nameEn", base + ".nameEn", 100)
    aliases = parse_aliases(entries, base + ".aliases")
    return {"id": scene_id, "name": name, "nameEn": name_en, "aliases": aliases}


def parse_aliases(entries, field):
    if "aliases" not in entries:
        return []
    value = entries["aliases"]
    if not isinstance(value, list):
        raise RuleError("invalid_scene", field, "aliases must be array")
    if len(value) > 10:
        raise RuleError("invalid_scene", field, "too many aliases")
    out = []
    for item in value:
        raw = jstr(item)
        if raw is None:
            raise RuleError("invalid_scene", field, "alias must be string")
        if has_control_char(raw):
            raise RuleError("invalid_json", field, "string contains control character")
        trimmed = ascii_trim(raw)
        length = len(trimmed)
        if length == 0 or length > 50:
            raise RuleError("invalid_scene", field, "alias length out of range")
        if trimmed in out:
            raise RuleError("invalid_scene", field, "duplicate alias")
        out.append(trimmed)
    return out


def parse_rule(value, base, app_scene_ids, rule_ids):
    entries = require_object(value, base, "rule must be object")
    check_unknown_keys(entries, RULE_KEYS, base)

    id_field = base + ".id"
    id_value = entries.get("id")
    rule_id = id_value if isinstance(id_value, str) else None
    if rule_id is None:
        raise RuleError("invalid_json", id_field, "invalid rule id")
    if not valid_rule_id(rule_id):
        raise RuleError("invalid_json", id_field, "invalid rule id")
    if rule_id in rule_ids:
        raise RuleError("invalid_json", id_field, "duplicate rule id")
    rule_ids.append(rule_id)

    name = optional_trimmed(entries, "name", base + ".name", 200)

    mode_field = base + ".mode"
    mode_value = entries.get("mode")
    mode_text = mode_value if isinstance(mode_value, str) else None
    if mode_text not in ("a11y", "notice", "ocr"):
        raise RuleError("invalid_json", mode_field, "invalid mode")

    scene_field = base + ".scene"
    scene_value = entries.get("scene")
    scene = scene_value if isinstance(scene_value, str) else None
    if scene is None:
        raise RuleError("invalid_scene", scene_field, "rule.scene missing")
    if not valid_scene_id(scene):
        raise RuleError("invalid_scene", scene_field, "rule.scene invalid")
    if scene not in app_scene_ids:
        raise RuleError("invalid_scene", scene_field, "rule.scene unresolved")

    if "version" in entries:
        version = parse_version_constraint(entries["version"], base + ".version")
    else:
        version = _empty_constraint()

    when_field = base + ".when"
    if "when" not in entries:
        raise RuleError("invalid_json", when_field, "missing when")
    when = parse_when(entries["when"], when_field)

    if "extract" in entries:
        extract = parse_extract(entries["extract"], base + ".extract")
    else:
        extract = _empty_extract()

    emit_field = base + ".emit"
    if "emit" not in entries:
        raise RuleError("invalid_json", emit_field, "missing emit")
    emit = parse_emit(entries["emit"], emit_field, extract)

    examples_count = 0
    if "examples" in entries:
        examples_count = parse_examples(entries["examples"], base + ".examples")

    return {
        "id": rule_id,
        "name": name,
        "mode": mode_text,
        "scene": scene,
        "version": version,
        "version_group_id": version_constraint_id(version),
        "when": when,
        "extract": extract,
        "emit": emit,
        "examples_count": examples_count,
    }


def parse_version_constraint(value, base):
    entries = require_object(value, base, "version must be object")
    check_unknown_keys(entries, VERSION_KEYS, base)
    if len(entries) == 0:
        raise RuleError("invalid_json", base, "version must not be empty")
    out = _empty_constraint()
    if "names" in entries:
        parse_names(entries["names"], base + ".names", out)
    if "codes" in entries:
        parse_codes(entries["codes"], base + ".codes", out)
    if "excludeCodes" in entries:
        out["exclude_codes"] = parse_unique_i64_array(
            entries["excludeCodes"], base + ".excludeCodes", 1, 50, True
        )
    if constraint_is_any(out):
        raise RuleError("invalid_json", base, "version constraint must be non-empty")
    return out


def parse_names(value, base, out):
    entries = require_object(value, base, "names must be object")
    check_unknown_keys(entries, NAMES_KEYS, base)
    if len(entries) == 0:
        raise RuleError("invalid_json", base, "names must not be empty")
    if "prefix" in entries:
        out["prefix"] = check_trimmed_string(entries["prefix"], base + ".prefix", 64)
    if "any" in entries:
        out["names_any"] = parse_unique_trimmed_strings(
            entries["any"], base + ".any", 1, 50, 64
        )
    if out["prefix"] is None and not out["names_any"]:
        raise RuleError("invalid_json", base, "names must declare prefix or any")


def parse_codes(value, base, out):
    entries = require_object(value, base, "codes must be object")
    check_unknown_keys(entries, CODES_KEYS, base)
    if len(entries) == 0:
        raise RuleError("invalid_json", base, "codes must not be empty")
    if "min" in entries:
        out["codes_min"] = require_nonneg_i64(entries["min"], base + ".min")
    if "max" in entries:
        out["codes_max"] = require_nonneg_i64(entries["max"], base + ".max")
    if "any" in entries:
        out["codes_any"] = parse_unique_i64_array(entries["any"], base + ".any", 1, 50, True)
    if out["codes_min"] is None and out["codes_max"] is None and not out["codes_any"]:
        raise RuleError("invalid_json", base, "codes must declare min, max or any")
    if (
        out["codes_min"] is not None
        and out["codes_max"] is not None
        and out["codes_min"] > out["codes_max"]
    ):
        raise RuleError("invalid_json", base + ".max", "codes min must be <= max")


def parse_when(value, base):
    entries = require_object(value, base, "when must be object")
    check_unknown_keys(entries, WHEN_KEYS, base)
    out = {
        "activity_ids": [],
        "exclude_activity_ids": [],
        "all": [],
        "any": [],
        "none": [],
        "page_kind": None,
    }
    if "activityIds" in entries:
        out["activity_ids"] = parse_activity_ids(entries["activityIds"], base + ".activityIds")
    if "excludeActivityIds" in entries:
        out["exclude_activity_ids"] = parse_activity_ids(
            entries["excludeActivityIds"], base + ".excludeActivityIds"
        )
    if "all" in entries:
        out["all"] = parse_conditions(entries["all"], base + ".all")
    if "any" in entries:
        out["any"] = parse_conditions(entries["any"], base + ".any")
    if "none" in entries:
        out["none"] = parse_conditions(entries["none"], base + ".none")
    if "pageKind" in entries:
        field = base + ".pageKind"
        text = entries["pageKind"] if isinstance(entries["pageKind"], str) else None
        if text not in PAGE_KINDS:
            raise RuleError("invalid_json", field, "invalid pageKind")
        out["page_kind"] = text
    return out


def parse_activity_ids(value, field):
    if not isinstance(value, list):
        raise RuleError("invalid_json", field, "activityIds must be array")
    if len(value) == 0 or len(value) > 50:
        raise RuleError("invalid_json", field, "activityIds length out of range")
    out = []
    for item in value:
        activity = check_original_string(item, field, 256)
        if activity in out:
            raise RuleError("invalid_json", field, "duplicate activity id")
        out.append(activity)
    return out


def parse_conditions(value, base):
    if not isinstance(value, list):
        raise RuleError("invalid_json", base, "conditions must be array")
    if len(value) == 0 or len(value) > 50:
        raise RuleError("invalid_json", base, "conditions length out of range")
    out = []
    for index, item in enumerate(value):
        out.append(parse_condition(item, "%s[%d]" % (base, index)))
    return out


def parse_condition(value, base):
    entries = require_object(value, base, "condition must be object")
    for key in entries:
        if key != "text" and key != "pair":
            raise RuleError(
                "unsupported_rule_feature", join_path(base, key), "unknown condition field"
            )
    if len(entries) == 0:
        raise RuleError("invalid_json", base, "condition must not be empty")
    if len(entries) > 1:
        raise RuleError("invalid_json", base, "condition must have a single key")
    if "text" in entries:
        field = base + ".text"
        text = check_original_string(entries["text"], field, 512)
        return {"kind": "text", "text": text}
    if "pair" in entries:
        field = base + ".pair"
        pair_value = entries["pair"]
        pair_entries = require_object(pair_value, field, "pair must be object")
        check_unknown_keys(pair_entries, PAIR_KEYS, field)
        label_field = field + ".label"
        if "label" not in pair_entries:
            raise RuleError("invalid_json", label_field, "pair.label missing")
        label = check_trimmed_string(pair_entries["label"], label_field, 200)
        value_mode = "nextLine"
        if "value" in pair_entries:
            mode_field = field + ".value"
            text = pair_entries["value"] if isinstance(pair_entries["value"], str) else None
            if text is None or text not in TAKE_VALUES:
                raise RuleError("invalid_json", mode_field, "invalid pair value")
            value_mode = text
        return {"kind": "pair", "label": label, "value": value_mode}
    raise RuleError("invalid_json", base, "condition must have text or pair")


def _empty_extract():
    return dict((name, None) for name in EXTRACT_ORDER)


def parse_extract(value, base):
    entries = require_object(value, base, "extract must be object")
    check_unknown_keys(entries, EXTRACT_ORDER, base)
    out = _empty_extract()
    for name in EXTRACT_ORDER:
        if name in entries:
            out[name] = parse_extract_field(entries[name], base + "." + name)
    return out


def parse_extract_field(value, base):
    entries = require_object(value, base, "extract field must be object")
    check_unknown_keys(entries, EXTRACT_FIELD_PROPS, base)

    from_field = base + ".from"
    if "from" not in entries:
        raise RuleError("invalid_json", from_field, "extract from missing")
    from_text = entries["from"] if isinstance(entries["from"], str) else None
    if from_text is None:
        raise RuleError("invalid_json", from_field, "from must be string")
    if from_text not in EXTRACT_FROMS:
        raise RuleError("invalid_json", from_field, "invalid extract from")

    type_field = base + ".type"
    if "type" in entries:
        type_text = entries["type"] if isinstance(entries["type"], str) else None
        if type_text is None:
            raise RuleError("invalid_json", type_field, "type must be string")
        if type_text not in EXTRACT_TYPES:
            raise RuleError("invalid_json", type_field, "invalid extract type")
        value_type = type_text
    else:
        value_type = "string"

    is_label_source = from_text in ("label", "lineAfter.label")
    label_field = base + ".label"
    if is_label_source:
        if "label" not in entries:
            raise RuleError("invalid_json", label_field, "extract label missing")
        label = check_trimmed_string(entries["label"], label_field, 200)
    else:
        if "label" in entries:
            raise RuleError(
                "invalid_json", label_field, "label is only allowed for label sources"
            )
        label = None

    take_field = base + ".take"
    if is_label_source:
        if "take" in entries:
            take_text = entries["take"] if isinstance(entries["take"], str) else None
            if take_text is None:
                raise RuleError("invalid_json", take_field, "take must be string")
            if take_text not in TAKE_VALUES:
                raise RuleError("invalid_json", take_field, "invalid take")
            take = take_text
        else:
            take = None
    else:
        if "take" in entries:
            raise RuleError(
                "invalid_json", take_field, "take is only allowed for label sources"
            )
        take = None

    if from_text == "now" and value_type != "string":
        raise RuleError("invalid_json", type_field, "now source only supports string type")

    optional_field = base + ".optional"
    if "optional" in entries:
        optional = jbool(entries["optional"])
        if optional is None:
            raise RuleError("invalid_json", optional_field, "optional must be bool")
    else:
        optional = False

    return {
        "from": from_text,
        "value_type": value_type,
        "label": label,
        "take": take,
        "optional": optional,
    }


def declared_names(extract):
    return [name for name in EXTRACT_ORDER if extract.get(name) is not None]


def parse_emit(value, base, extract):
    entries = require_object(value, base, "emit must be object")
    check_unknown_keys(entries, EMIT_KEYS, base)
    declared = declared_names(extract)

    type_field = base + ".type"
    if "type" not in entries:
        raise RuleError("invalid_json", type_field, "missing emit type")
    kind = entries["type"] if isinstance(entries["type"], str) else None
    if kind is None:
        raise RuleError("invalid_json", type_field, "emit type must be string")
    if kind not in ("expense", "income", "transfer"):
        raise RuleError("invalid_json", type_field, "emit type must be literal kind")

    amount_field = base + ".amount"
    if "amount" not in entries:
        raise RuleError("invalid_json", amount_field, "missing emit amount")
    amount = parse_template_string(entries["amount"], amount_field, declared)

    emit = {
        "kind": kind,
        "amount": amount,
        "currency": None,
        "time": None,
        "merchant": None,
        "note": None,
        "accountFrom": None,
        "accountTo": None,
        "orderId": None,
        "categoryHint": None,
    }
    for key in EMIT_OPTIONAL_KEYS:
        if key in entries:
            emit[key] = parse_template_string(entries[key], base + "." + key, declared)
    return emit


def parse_template_string(value, field, declared):
    template = check_original_string(value, field, MAX_STRING_CHARS)
    validate_template(template, declared, field)
    return template


def validate_template(template, declared, field):
    pos = 0
    length = len(template)
    while True:
        open_index = template.find("{", pos)
        if open_index < 0:
            break
        after = template[open_index + 1 :]
        close_rel = after.find("}")
        if close_rel < 0:
            raise RuleError("invalid_json", field, "unclosed template placeholder")
        content = after[:close_rel]
        if content == "" or "{" in content:
            raise RuleError("invalid_json", field, "invalid template placeholder")
        if content.endswith("?"):
            name = content[:-1]
            optional = True
        else:
            name = content
            optional = False
        if name == "now":
            if optional:
                raise RuleError("invalid_json", field, "now placeholder cannot be optional")
        elif name not in declared:
            raise RuleError(
                "invalid_json", field, "template variable not declared in extract"
            )
        pos = open_index + 1 + close_rel + 1
    close_index = 0
    while True:
        close_index = template.find("}", close_index)
        if close_index < 0:
            break
        if not _is_placeholder_close(template, close_index):
            raise RuleError("invalid_json", field, "unmatched template brace")
        close_index += 1


def _is_placeholder_close(template, close_index):
    before = template[:close_index]
    open_index = before.rfind("{")
    if open_index < 0:
        return False
    return "}" not in before[open_index + 1 :]


def parse_examples(value, base):
    if not isinstance(value, list):
        raise RuleError("invalid_json", base, "examples must be array")
    if len(value) > 5:
        raise RuleError("invalid_json", base, "too many examples")
    for index, item in enumerate(value):
        item_base = "%s[%d]" % (base, index)
        entries = require_object(item, item_base, "example must be object")
        check_unknown_keys(entries, EXAMPLE_KEYS, item_base)
        if "name" in entries:
            check_trimmed_string(entries["name"], item_base + ".name", 100)
        texts_field = item_base + ".texts"
        if "texts" not in entries:
            raise RuleError("invalid_json", texts_field, "missing example texts")
        texts_value = entries["texts"]
        if not isinstance(texts_value, list):
            raise RuleError("invalid_json", texts_field, "texts must be array")
        if len(texts_value) == 0 or len(texts_value) > 50:
            raise RuleError("invalid_json", texts_field, "texts length out of range")
        for text_index, text_value in enumerate(texts_value):
            field = "%s[%d]" % (texts_field, text_index)
            check_original_string(text_value, field, MAX_STRING_CHARS)
    return len(value)


# ---------------------------------------------------------------------------
# Lint warnings (Python --lint only; rule-pack-v1 §4.9)
# ---------------------------------------------------------------------------


def lint_warnings(pack):
    warnings = []
    for app_index, app in enumerate(pack["apps"]):
        referenced = set(rule["scene"] for rule in app["rules"])
        for scene_index, scene in enumerate(app["scenes"]):
            if scene["id"] not in referenced:
                warnings.append(
                    {
                        "code": "unused_scene",
                        "path": "apps[%d].scenes[%d]" % (app_index, scene_index),
                        "detail": "scene is not referenced by any rule",
                    }
                )
        for rule_index, rule in enumerate(app["rules"]):
            base = "apps[%d].rules[%d]" % (app_index, rule_index)
            when = rule["when"]
            if (
                not when["activity_ids"]
                and not when["all"]
                and not when["any"]
            ):
                warnings.append(
                    {
                        "code": "no_positive_when",
                        "path": base + ".when",
                        "detail": "rule has no positive when condition",
                    }
                )
            if rule["examples_count"] == 0:
                warnings.append(
                    {
                        "code": "missing_examples",
                        "path": base + ".examples",
                        "detail": "rule has no examples",
                    }
                )
            if rule["mode"] != "ocr" and rule["emit"].get("currency") is not None:
                warnings.append(
                    {
                        "code": "currency_ignored",
                        "path": base + ".emit.currency",
                        "detail": "currency is ignored outside ocr mode",
                    }
                )
    return warnings
