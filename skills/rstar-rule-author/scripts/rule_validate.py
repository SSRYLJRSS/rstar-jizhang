# Pack compilation / static validation (rule-pack-v1 §3) and lint warnings (§4.9).

import hashlib

from rule_common import (
    ENGINE_V1,
    MAX_APPS_PER_PACK,
    MAX_RULES_PER_PACK,
    MAX_STRING_CHARS,
    MAX_UNIQUE_PKGS_PER_PACK,
    U32_MAX,
    RuleError,
    ascii_trim,
    check_no_controls,
    check_original_string,
    check_original_string_range,
    check_trimmed_string,
    check_unknown_keys,
    check_url_string,
    fold_ascii_lower,
    has_control_char,
    ji64,
    jbool,
    jstr,
    join_path,
    optional_trimmed,
    parse_unique_i64_array,
    parse_unique_trimmed_strings,
    require_bool,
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


def _v2_when_has_positive(when):
    if not isinstance(when, dict) or len(when) == 0:
        return False
    activity_ids = when.get("activityIds")
    if isinstance(activity_ids, list) and len(activity_ids) > 0:
        return True
    for key in ("all", "any"):
        value = when.get(key)
        if isinstance(value, list) and len(value) > 0:
            return True
    for key in V2_WHEN_ATOMIC_KEYS:
        if key in when:
            return True
    return False


def lint_v2_warnings(root):
    """Low-false-positive lint for a validated schema-2 pack document."""
    warnings = []
    apps = root.get("apps") if isinstance(root, dict) else None
    if not isinstance(apps, list):
        return warnings
    for app_index, app in enumerate(apps):
        if not isinstance(app, dict):
            continue
        base = "apps[%d]" % app_index
        if "name" not in app:
            warnings.append(
                {
                    "code": "missing_app_name",
                    "path": base + ".name",
                    "detail": "应用缺少展示名称（name），建议填写便于识别的名称",
                }
            )
        rules = app.get("rules")
        if not isinstance(rules, list):
            continue
        groups = {}
        for rule_index, rule in enumerate(rules):
            if not isinstance(rule, dict):
                continue
            scene = rule.get("scene")
            mode = rule.get("mode")
            if not isinstance(scene, str) or not isinstance(mode, str):
                continue
            key = (scene, mode)
            info = groups.get(key)
            if info is None:
                info = {"constrained": False, "generic": False, "first": rule_index}
                groups[key] = info
            if "version" in rule:
                info["constrained"] = True
            else:
                info["generic"] = True
        for rule_index, rule in enumerate(rules):
            if not isinstance(rule, dict):
                continue
            rule_base = "%s.rules[%d]" % (base, rule_index)
            if not _v2_when_has_positive(rule.get("when")):
                warnings.append(
                    {
                        "code": "no_positive_when",
                        "path": rule_base + ".when",
                        "detail": "规则缺少正向触发条件，请至少添加一个正向匹配条件",
                    }
                )
            examples = rule.get("examples")
            if not isinstance(examples, list) or len(examples) == 0:
                warnings.append(
                    {
                        "code": "missing_examples",
                        "path": rule_base + ".examples",
                        "detail": "规则缺少示例，建议添加至少一条合成示例",
                    }
                )
            key = (rule.get("scene"), rule.get("mode"))
            info = groups.get(key)
            if (
                info is not None
                and info["constrained"]
                and not info["generic"]
                and info["first"] == rule_index
            ):
                warnings.append(
                    {
                        "code": "missing_generic_version",
                        "path": rule_base + ".version",
                        "detail": "该场景与方式下只有带版本限制的规则，缺少不带 version 的通用兜底规则，应用升级后可能不再命中",
                    }
                )
    return warnings


# ---------------------------------------------------------------------------
# Rule pack v2 independent static validator (docs/rules/v2/rule-pack-v2.md)
# ---------------------------------------------------------------------------

V2_ENGINE = 2
V2_I32_MIN = -(1 << 31)
V2_I32_MAX = (1 << 31) - 1
V2_OFFICIAL_PACK_ID = "rstar.official"

V2_MAX_DEFS_PER_CAT = 200
V2_MAX_DEFS_TOTAL = 400
V2_MAX_TABLE_ENTRIES = 256
V2_MAX_TABLE_SCALARS = 128
V2_MAX_DEFS_DAG_DEPTH = 8
V2_MAX_STEPS = 192
V2_MAX_BRANCH_DEPTH = 4
V2_MAX_BRANCH_NODES = 16
V2_MAX_SELECTORS = 64
V2_MAX_TRANSFORM_OPS = 16
V2_MAX_REPLACE_PAIRS = 32
V2_MAX_VALIDATE_CHECKS = 32
V2_MAX_WHEN_ARRAY = 32
V2_MAX_WHEN_DEPTH = 4
V2_MAX_OCCURRENCE = 64
V2_MAX_EXACT_REQ = 256
V2_MAX_ANCHOR_AT = 1023
V2_MAX_DIR_SKIP = 64
V2_MAX_TEMPLATE_SCALARS = 512
V2_MAX_DEF_VAL_ARRAY = 256
V2_MAX_BY_HOUR = 24
V2_MAX_CONTINUATION = 8

V2_TOP_KEYS = (
    "schema",
    "id",
    "name",
    "version",
    "minEngine",
    "defs",
    "apps",
    "updateUrl",
    "checkUpdateUrl",
    "author",
    "supportUri",
)
V2_DEFS_KEYS = ("tables", "values", "selectors", "templates")
V2_TABLE_KEYS = ("match", "asciiCaseInsensitive", "entries", "fallback")
V2_SELECTOR_KEYS = (
    "source",
    "where",
    "anchor",
    "offset",
    "afterIndex",
    "afterIndexMissing",
    "take",
    "occurrence",
    "require",
    "sort",
    "onMissing",
)
V2_RULE_KEYS = (
    "id",
    "name",
    "mode",
    "scene",
    "version",
    "when",
    "steps",
    "emit",
    "examples",
)
V2_WHEN_COMB_KEYS = ("all", "any", "none", "not")
V2_WHEN_ATOMIC_KEYS = (
    "source",
    "op",
    "text",
    "asciiCaseInsensitive",
    "guard",
    "values",
    "where",
    "cmp",
    "value",
    "cond",
    "index",
    "left",
    "right",
)
V2_SELECT_STEP_KEYS = (
    "op",
    "as",
    "source",
    "where",
    "anchor",
    "offset",
    "afterIndex",
    "afterIndexMissing",
    "matchedIndex",
    "take",
    "occurrence",
    "require",
    "sort",
    "onMissing",
    "required",
)
V2_TRANSFORM_STEP_KEYS = (
    "op",
    "as",
    "source",
    "value",
    "ops",
    "matchedIndex",
    "onMissing",
    "required",
)
V2_EXTRACT_STEP_KEYS = (
    "op",
    "as",
    "source",
    "kind",
    "params",
    "onMultiple",
    "onMissing",
    "required",
)
V2_MAP_STEP_KEYS = (
    "op",
    "as",
    "source",
    "value",
    "table",
    "byHour",
    "byHourMode",
    "trim",
    "onMissing",
    "required",
)
V2_BY_HOUR_KEYS = ("from", "to", "value")
V2_DIRECTION_STEP_KEYS = (
    "op",
    "as",
    "strategy",
    "target",
    "source",
    "tokens",
    "skipLabels",
    "skipValuesOfLabels",
    "skipNodes",
    "conflict",
    "onMissing",
    "default",
)
V2_DIRECTION_TOKEN_KEYS = ("expense", "income", "transfer")
V2_TIME_STEP_KEYS = (
    "op",
    "as",
    "source",
    "kind",
    "labels",
    "fallback",
    "stale",
    "onMissing",
    "required",
)
V2_TIME_STALE_KEYS = ("maxAgeMs", "onStale", "onlyIfTimePresent")
V2_OCR_STEP_KEYS = ("op", "as", "action", "template", "lines", "pairs", "ref", "terminal")
V2_OCR_PAIR_KEYS = ("field", "labelLine", "valueLines")
V2_STANDALONE_AMOUNT_PARAM_KEYS = ("excludePairs", "contextAnchors")
V2_IN_VALUES_OBJECT_KEYS = ("valueRef", "source")
V2_MAX_STANDALONE_EXCLUDE_PAIRS = 64
V2_MAX_STANDALONE_CONTEXT_ANCHORS = 256
V2_MAX_STANDALONE_ANCHOR_SCALARS = 128
V2_VALIDATE_STEP_KEYS = ("op", "checks", "onFail", "reason")
V2_STEP_ALL_KEYS = (
    "op", "as", "source", "where", "anchor", "offset", "afterIndex", "afterIndexMissing",
    "matchedIndex", "take", "occurrence", "require", "sort", "onMissing", "required",
    "value", "ops", "kind", "params", "onMultiple", "table", "byHour", "byHourMode", "trim",
    "strategy", "target", "tokens", "skipLabels", "skipValuesOfLabels", "skipNodes",
    "conflict", "default", "labels", "fallback", "stale", "action", "template", "lines",
    "pairs", "ref", "terminal", "checks", "onFail", "reason", "when", "then", "else", "emit",
)
V2_VALIDATE_CHECK_ALL_KEYS = (
    "kind", "ref", "left", "right", "field", "requireNonEmpty", "value", "cond", "values",
)
V2_TRANSFORM_OP_ALL_KEYS = (
    "op", "text", "require", "chars", "pairs", "sep", "take", "trim", "start", "end",
    "titles", "minIndex", "fallback", "keys", "stripColon", "suffixes",
)
V2_BRANCH_STEP_KEYS = ("op", "when", "then", "else")
V2_EMIT_STEP_KEYS = ("op", "emit")
V2_EMIT_KEYS = (
    "type",
    "amount",
    "currency",
    "time",
    "timeFallback",
    "merchant",
    "note",
    "accountFrom",
    "accountTo",
    "orderId",
    "categoryHint",
    "pageKind",
    "sourcePolicy",
    "empty",
    "fallbacks",
)
V2_FALLBACKS_KEYS = (
    "merchant",
    "note",
    "accountFrom",
    "accountTo",
    "orderId",
    "categoryHint",
)
V2_RESERVED_CAT_TABLES = frozenset(
    ("categoryTransfer", "categoryBorrow", "categoryIncome", "categoryExpense")
)
V2_CANONICAL_PKGS = frozenset(
    (
        "com.eg.android.AlipayGphone",
        "com.tencent.mm",
        "com.jingdong.app.mall",
        "com.jd.jrapp",
        "com.jd.waimai",
        "com.taobao.taobao",
        "com.tmall.wireless",
        "com.sankuai.",
        "com.dianping.v1",
        "com.xunmeng.pinduoduo",
        "cn.gov.pbc.dcep",
        "com.unionpay",
        "com.ss.android.ugc.",
        "com.mybank.android.phone",
    )
)


def is_valid_pkg_spec(spec):
    """Return whether spec is a syntactically valid exact package or prefix."""
    if not isinstance(spec, str) or not spec or len(spec) > 128 or not spec.isascii():
        return False
    if any(ch not in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.-" for ch in spec):
        return False
    if spec.startswith(".") or ".." in spec:
        return False
    if spec.endswith("."):
        body = spec[:-1]
        return len(spec) > 1 and not body.endswith(".")
    return True


def package_spec_contains(outer, inner):
    """Return whether outer exactly equals inner or is a terminating prefix."""
    return outer == inner or (outer.endswith(".") and inner.startswith(outer))


def package_specs_overlap(first, second):
    """Return whether either package spec covers the other."""
    return package_spec_contains(first, second) or package_spec_contains(second, first)


def is_canonical_pkg_spec(spec):
    return spec in V2_CANONICAL_PKGS


def is_allowed_v2_pkg_spec(spec):
    """Apply the mode-independent P1 package safety guard."""
    if not is_valid_pkg_spec(spec) or "." not in spec:
        return False
    if spec.endswith("."):
        body = spec[:-1]
        if len([part for part in body.split(".") if part]) < 2:
            return False
    own_pkg = "com.cxincx.rstar"
    if package_specs_overlap(spec, own_pkg) or spec.startswith(own_pkg + "."):
        return False
    lower = spec.lower()
    if "systemui" in lower or "inputmethod" in lower:
        return False
    if spec.endswith(".") and "com.android.systemui".startswith(spec):
        return False
    if (
        not is_canonical_pkg_spec(spec)
        and spec.endswith(".")
        and any(package_spec_contains(spec, canonical) for canonical in V2_CANONICAL_PKGS)
    ):
        return False
    return True


def is_allowed_v2_pkg_spec_for_mode(spec, mode):
    """Apply P1: non-canonical prefixes are limited to a11y."""
    if not is_allowed_v2_pkg_spec(spec):
        return False
    if mode in ("notice", "ocr") and spec.endswith(".") and not is_canonical_pkg_spec(spec):
        return False
    return True
V2_ISO_4217_ACTIVE = frozenset(
    (
        "AED", "AFN", "ALL", "AMD", "ANG", "AOA", "ARS", "AUD", "AWG", "AZN", "BAM", "BBD",
        "BDT", "BGN", "BHD", "BIF", "BMD", "BND", "BOB", "BOV", "BRL", "BSD", "BTN", "BWP",
        "BYN", "BZD", "CAD", "CDF", "CHE", "CHF", "CHW", "CLP", "CNY", "COP", "COU", "CRC",
        "CUP", "CVE", "CZK", "DJF", "DKK", "DOP", "DZD", "EGP", "ERN", "ETB", "EUR", "FJD",
        "FKP", "GBP", "GEL", "GHS", "GIP", "GMD", "GNF", "GTQ", "GYD", "HKD", "HNL", "HTG",
        "HUF", "IDR", "ILS", "INR", "IQD", "IRR", "ISK", "JMD", "JOD", "JPY", "KES", "KGS",
        "KHR", "KMF", "KPW", "KRW", "KWD", "KYD", "KZT", "LAK", "LBP", "LKR", "LRD", "LSL",
        "LYD", "MAD", "MDL", "MGA", "MKD", "MMK", "MNT", "MOP", "MRU", "MUR", "MVR", "MWK",
        "MXN", "MXV", "MYR", "MZN", "NAD", "NGN", "NIO", "NOK", "NPR", "NZD", "OMR", "PAB",
        "PEN", "PGK", "PHP", "PKR", "PLN", "PYG", "QAR", "RON", "RSD", "RUB", "RWF", "SAR",
        "SBD", "SCR", "SDG", "SEK", "SGD", "SHP", "SLE", "SOS", "SRD", "SSP", "STN", "SVC",
        "SYP", "SZL", "THB", "TJS", "TMT", "TND", "TOP", "TRY", "TTD", "TWD", "TZS", "UAH",
        "UGX", "USD", "USN", "UYU", "UZS", "VED", "VES", "VND", "VUV", "WST", "XAF", "XCD",
        "XCG", "XOF", "XPF", "YER", "ZAR", "ZMW", "ZWG",
    )
)
V2_RECORD_FIELDS = {
    "ocrLine": {
        "text": ("string", False),
        "left": ("int", False),
        "top": ("int", False),
        "right": ("int", False),
        "bottom": ("int", False),
        "confPermille": ("int", False),
    },
    "orderedLines": {
        "lines": (("array", ("record", "ocrLine")), False),
        "rows": (("array", ("array", "int")), False),
        "order": (("array", "int"), False),
        "rowOf": (("array", "int"), False),
    },
    "ocrSignedAmount": {
        "cents": ("amountCents", False),
        "sign": ("string", False),
    },
    "groupTotal": {
        "count": ("int", False),
        "amountCents": ("amountCents", False),
    },
    "timeValue": {
        "epochMs": ("int", False),
        "hour": ("int", False),
    },
    "unionpayState": {
        "kind": ("string", False),
        "account": ("string", True),
        "account2": ("string", True),
        "remark": ("string", True),
        "shop": ("string", True),
        "amount": ("amountCents", True),
        "found": ("bool", False),
    },
    "pddSplitPay": {
        "multi": ("bool", False),
        "account": ("string", True),
    },
}
V2_RESERVED_VARS = frozenset(("now", "true", "false", "null"))
_LOWER = set("abcdefghijklmnopqrstuvwxyz")
_IDENT_REST = set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_")
_DIGITS = set("0123456789")
_WS_CHARS = set(" \t\n\r\x0b\x0c")


def _v2_valid_ident(text):
    if not isinstance(text, str) or len(text) == 0 or len(text) > 64:
        return False
    if text[0] not in _LOWER:
        return False
    for ch in text:
        if ch not in _IDENT_REST:
            return False
    return True


def _v2_valid_var_name(text):
    return _v2_valid_ident(text) and text not in V2_RESERVED_VARS


def _v2_is_array(base):
    return isinstance(base, tuple) and base[0] == "array"


def _v2_is_record(base):
    return isinstance(base, tuple) and base[0] == "record"


def _v2_can_interp(base):
    return base in ("string", "int", "amountCents")


def _v2_valid_select_require(text):
    if text in ("one", "some"):
        return True
    if not text.startswith("exact:"):
        return False
    digits = text[6:]
    if not digits or any(ch not in _DIGITS for ch in digits):
        return False
    if len(digits) > 1 and digits[0] == "0":
        return False
    val = int(digits, 10)
    return 0 <= val <= V2_MAX_EXACT_REQ


def _v2_parse_var_path(raw):
    if not isinstance(raw, str) or not raw:
        return None
    n = len(raw)
    if raw[0] not in _LOWER:
        return None
    i = 1
    while i < n and raw[i] in _IDENT_REST:
        i += 1
    root = raw[:i]
    if len(root) > 64:
        return None
    segs = []
    while i < n:
        ch = raw[i]
        if ch == ".":
            i += 1
            if i >= n or raw[i] not in _LOWER:
                return None
            start = i
            i += 1
            while i < n and raw[i] in _IDENT_REST:
                i += 1
            fld = raw[start:i]
            if len(fld) > 64:
                return None
            segs.append(("field", fld))
        elif ch == "[":
            i += 1
            start = i
            while i < n and raw[i] in _DIGITS:
                i += 1
            if i == start or i >= n or raw[i] != "]":
                return None
            idx_str = raw[start:i]
            if len(idx_str) > 1 and idx_str[0] == "0":
                return None
            idx = int(idx_str, 10)
            if idx > 255:
                return None
            i += 1
            segs.append(("index", idx))
        else:
            return None
    return (root, segs)


def _v2_parse_template(raw, field):
    if not isinstance(raw, str):
        raise RuleError("invalid_json", field, "template must be string")
    if has_control_char(raw):
        raise RuleError("invalid_json", field, "string contains control character")
    if len(raw) == 0 or len(raw) > V2_MAX_TEMPLATE_SCALARS:
        raise RuleError("invalid_json", field, "template length out of range")
    placeholders = []
    has_lit = False
    pos = 0
    n = len(raw)
    while pos < n:
        ch = raw[pos]
        if ch == "{":
            close = raw.find("}", pos + 1)
            if close < 0:
                raise RuleError("invalid_json", field, "unclosed template placeholder")
            content = raw[pos + 1 : close]
            if not content or "{" in content or any(c.isspace() for c in content):
                raise RuleError("invalid_json", field, "invalid template placeholder")
            optional = False
            if content.endswith("?"):
                optional = True
                content = content[:-1]
            parsed = _v2_parse_var_path(content)
            if parsed is None:
                raise RuleError("invalid_json", field, "invalid template path")
            root, segs = parsed
            if root == "now" and (segs or optional):
                raise RuleError("invalid_json", field, "invalid now placeholder")
            placeholders.append((parsed, optional))
            pos = close + 1
        elif ch == "}":
            raise RuleError("invalid_json", field, "unmatched template brace")
        else:
            has_lit = True
            next_o = raw.find("{", pos)
            next_c = raw.find("}", pos)
            if next_o >= 0 and next_c >= 0:
                pos = min(next_o, next_c)
            elif next_o >= 0:
                pos = next_o
            elif next_c >= 0:
                pos = next_c
            else:
                pos = n
    return placeholders, (not has_lit and len(placeholders) == 1)


def _v2_resolve_path(parsed, frame, field):
    root, segs = parsed
    if root == "now":
        if segs:
            raise RuleError("invalid_json", field, "now has no fields or indices")
        return ("int", False)
    if root not in frame:
        raise RuleError("invalid_json", field, "undeclared variable")
    base, nullable = frame[root]
    for kind, val in segs:
        if kind == "field":
            if not _v2_is_record(base):
                raise RuleError("invalid_json", field, "field access on non-record")
            fmap = V2_RECORD_FIELDS[base[1]]
            if val not in fmap:
                raise RuleError("invalid_json", field, "unknown record field")
            base, fn = fmap[val]
            nullable = nullable or fn
        else:
            if not _v2_is_array(base):
                raise RuleError("invalid_json", field, "index access on non-array")
            base = base[1]
            nullable = True
    return (base, nullable)


def _v2_resolve_path_str(raw, frame, field):
    parsed = _v2_parse_var_path(raw)
    if parsed is None:
        raise RuleError("invalid_json", field, "invalid variable path")
    return _v2_resolve_path(parsed, frame, field)


def _v2_resolve_value_src(value, frame, field):
    text = jstr(value)
    if text is None or not text.startswith("value:"):
        raise RuleError("invalid_json", field, "expected value:<path>")
    return _v2_resolve_path_str(text[6:], frame, field)


def _v2_source_type(value, field, defs, frame, allow_literal=False, mode=None):
    text = jstr(value)
    if text is None:
        raise RuleError("invalid_json", field, "source must be string")
    if text in ("a11y.texts", "notice.texts"):
        return (("array", "string"), False)
    if text == "a11y.extraActivities":
        if mode != "a11y":
            raise RuleError(
                "invalid_json", field, "a11y.extraActivities is only allowed in a11y mode"
            )
        return (("array", "string"), False)
    if text in ("a11y.activity", "notice.title", "notice.body"):
        return ("string", True)
    if text == "a11y.package":
        return ("string", False)
    if text == "ocr.lines":
        return (("array", ("record", "ocrLine")), False)
    if text == "ocr.rows":
        return (("array", ("array", "int")), False)
    if text in ("now", "event.utcOffsetMs"):
        return ("int", False)
    if text == "event.hour":
        return ("int", True)
    if allow_literal and text == "literal":
        return ("string", False)
    if text.startswith("value:"):
        return _v2_resolve_path_str(text[6:], frame, field)
    if text.startswith("defValues:"):
        key = text[10:]
        if key not in defs["values"]:
            raise RuleError("invalid_json", field, "undefined defs.values key")
        vk = defs["values"][key]
        if vk == "string":
            return ("string", False)
        if vk == "int":
            return ("int", False)
        if vk == "stringArray":
            return (("array", "string"), False)
        return (("array", "int"), False)
    raise RuleError("invalid_json", field, "invalid source")


def _v2_check_on_missing(entries, base):
    on_m = None
    if "onMissing" in entries:
        f = base + ".onMissing"
        s = jstr(entries["onMissing"])
        if s not in ("empty", "keep", "reject"):
            raise RuleError("invalid_json", f, "invalid onMissing")
        on_m = s
    req = None
    if "required" in entries:
        req = require_bool(entries["required"], base + ".required")
    if req is True and on_m in ("empty", "keep"):
        raise RuleError(
            "invalid_json", base + ".onMissing", "required=true conflicts with onMissing"
        )
    return req, on_m


def _v2_check_trim(entries, field):
    if "trim" in entries:
        s = jstr(entries["trim"])
        if s not in ("ascii", "unicode", "none"):
            raise RuleError("invalid_json", field, "invalid trim mode")


def _v2_single_key_str(value, key):
    if isinstance(value, dict) and len(value) == 1 and key in value:
        return jstr(value[key])
    return None


def _v2_parse_in_values(value, field, mode, defs):
    if isinstance(value, dict):
        check_unknown_keys(value, V2_IN_VALUES_OBJECT_KEYS, field)
        if len(value) != 1:
            raise RuleError(
                "invalid_json",
                field,
                "values object must have exactly one of valueRef or source",
            )
        if "valueRef" in value:
            key = jstr(value.get("valueRef"))
            if key is None or defs["values"].get(key) != "stringArray":
                raise RuleError(
                    "invalid_json",
                    field + ".valueRef",
                    "valueRef must refer to string array in defs.values",
                )
            return
        sf = field + ".source"
        src = jstr(value.get("source"))
        if src != "a11y.extraActivities":
            raise RuleError(
                "invalid_json",
                sf,
                "in/notIn values.source only supports a11y.extraActivities",
            )
        if mode != "a11y":
            raise RuleError(
                "invalid_json",
                sf,
                "a11y.extraActivities is only allowed in a11y mode",
            )
        return
    _v2_parse_string_list_or_ref(value, field, defs, 1, 2000)


def _v2_parse_string_list_or_ref(value, field, defs, min_len, max_len):
    if isinstance(value, dict):
        check_unknown_keys(value, ("valueRef",), field)
        key = jstr(value.get("valueRef"))
        if key is None or defs["values"].get(key) != "stringArray":
            raise RuleError(
                "invalid_json", field + ".valueRef", "valueRef must refer to string array"
            )
        return
    if not isinstance(value, list):
        raise RuleError("invalid_json", field, "expected string array or valueRef")
    if len(value) < min_len or len(value) > max_len:
        raise RuleError("invalid_json", field, "array length out of range")
    for i, item in enumerate(value):
        check_original_string_range(item, "%s[%d]" % (field, i), 1, 4096)


def _v2_parse_index_or_var_syntax(value, field):
    n = ji64(value)
    if n is not None:
        if n < 0:
            raise RuleError("invalid_json", field, "index must be non-negative")
        return
    s = jstr(value)
    if s is not None and s.startswith("value:") and _v2_parse_var_path(s[6:]) is not None:
        return
    raise RuleError("invalid_json", field, "expected non-negative int or value:<intPath>")


def _v2_parse_index_or_var(value, field, frame):
    n = ji64(value)
    if n is not None:
        if n < 0:
            raise RuleError("invalid_json", field, "index must be non-negative")
        return
    base, _ = _v2_resolve_value_src(value, frame, field)
    if base != "int":
        raise RuleError("invalid_json", field, "expected int variable")


def _v2_parse_ocr_ref(value, field, frame):
    n = ji64(value)
    if n is not None:
        if n < 0:
            raise RuleError("invalid_json", field, "ref must be non-negative")
        return
    base, _ = _v2_resolve_value_src(value, frame, field)
    if base != "int" and base != ("record", "ocrLine"):
        raise RuleError("invalid_json", field, "ocr ref must be int or ocrLine")


def _v2_parse_table(value, base, require_contains):
    entries = require_object(value, base, "table must be object")
    check_unknown_keys(entries, V2_TABLE_KEYS, base)
    mf = base + ".match"
    if "match" not in entries:
        raise RuleError("invalid_json", mf, "missing table match")
    ms = jstr(entries["match"])
    if ms not in ("exact", "contains", "prefix", "suffix", "token"):
        raise RuleError("invalid_json", mf, "invalid table match")
    if require_contains and ms != "contains":
        raise RuleError("invalid_json", mf, "reserved category table must use contains")
    ci = False
    if "asciiCaseInsensitive" in entries:
        ci = require_bool(entries["asciiCaseInsensitive"], base + ".asciiCaseInsensitive")
    ef = base + ".entries"
    if "entries" not in entries:
        raise RuleError("invalid_json", ef, "missing table entries")
    arr = entries["entries"]
    if not isinstance(arr, list):
        raise RuleError("invalid_json", ef, "entries must be array")
    if len(arr) > V2_MAX_TABLE_ENTRIES:
        raise RuleError("invalid_json", ef, "too many table entries")
    seen_exact = set()
    for i, item in enumerate(arr):
        itf = "%s[%d]" % (ef, i)
        if not isinstance(item, list) or len(item) != 2:
            raise RuleError("invalid_json", itf, "table entry must be [k, v]")
        ks = check_original_string_range(item[0], itf + "[0]", 1, V2_MAX_TABLE_SCALARS)
        check_original_string_range(item[1], itf + "[1]", 0, V2_MAX_TABLE_SCALARS)
        if ms == "exact":
            norm = fold_ascii_lower(ks) if ci else ks
            if norm in seen_exact:
                raise RuleError("invalid_json", itf + "[0]", "duplicate exact table key")
            seen_exact.add(norm)
    if "fallback" in entries:
        check_original_string_range(
            entries["fallback"], base + ".fallback", 1, V2_MAX_TABLE_SCALARS
        )


def _v2_parse_def_value(value, field):
    if isinstance(value, str):
        check_original_string_range(value, field, 0, 4096)
        return "string"
    if ji64(value) is not None:
        return "int"
    if isinstance(value, list):
        if len(value) > 2000:
            raise RuleError("invalid_json", field, "def value array too long")
        if len(value) == 0:
            return "stringArray"
        if isinstance(value[0], str):
            for i, item in enumerate(value):
                check_original_string_range(item, "%s[%d]" % (field, i), 0, 4096)
            return "stringArray"
        if ji64(value[0]) is not None:
            for i, item in enumerate(value):
                require_i64(item, "%s[%d]" % (field, i))
            return "intArray"
        raise RuleError("invalid_json", field, "def value array must be strings or ints")
    raise RuleError("invalid_json", field, "invalid def value type")


def _v2_parse_defs(value, base):
    entries = require_object(value, base, "defs must be object")
    check_unknown_keys(entries, V2_DEFS_KEYS, base)
    defs = {"tables": {}, "values": {}, "value_raw": {}, "selectors": {}, "templates": {}}
    total = 0

    if "tables" in entries:
        f = base + ".tables"
        te = require_object(entries["tables"], f, "defs.tables must be object")
        if len(te) > V2_MAX_DEFS_PER_CAT:
            raise RuleError("invalid_json", f, "too many defs.tables")
        for k, v in te.items():
            kf = join_path(f, k)
            if not _v2_valid_ident(k):
                raise RuleError("invalid_json", kf, "invalid def table key")
            total += 1
            if total > V2_MAX_DEFS_TOTAL:
                raise RuleError("invalid_json", kf, "too many total defs")
            _v2_parse_table(v, kf, k in V2_RESERVED_CAT_TABLES)
            defs["tables"][k] = v

    if "values" in entries:
        f = base + ".values"
        ve = require_object(entries["values"], f, "defs.values must be object")
        if len(ve) > V2_MAX_DEFS_PER_CAT:
            raise RuleError("invalid_json", f, "too many defs.values")
        for k, v in ve.items():
            kf = join_path(f, k)
            if not _v2_valid_ident(k):
                raise RuleError("invalid_json", kf, "invalid def value key")
            total += 1
            if total > V2_MAX_DEFS_TOTAL:
                raise RuleError("invalid_json", kf, "too many total defs")
            defs["values"][k] = _v2_parse_def_value(v, kf)
            defs["value_raw"][k] = v

    if "selectors" in entries:
        f = base + ".selectors"
        se = require_object(entries["selectors"], f, "defs.selectors must be object")
        if len(se) > V2_MAX_DEFS_PER_CAT:
            raise RuleError("invalid_json", f, "too many defs.selectors")
        for k, v in se.items():
            kf = join_path(f, k)
            if not _v2_valid_ident(k):
                raise RuleError("invalid_json", kf, "invalid def selector key")
            total += 1
            if total > V2_MAX_DEFS_TOTAL:
                raise RuleError("invalid_json", kf, "too many total defs")
            defs["selectors"][k] = v
        for k, v in se.items():
            _v2_parse_def_selector_shape(v, join_path(f, k), defs)
        for k in se:
            _v2_check_selector_dag(k, defs, set(), 0, join_path(f, k))

    if "templates" in entries:
        f = base + ".templates"
        tple = require_object(entries["templates"], f, "defs.templates must be object")
        if len(tple) > V2_MAX_DEFS_PER_CAT:
            raise RuleError("invalid_json", f, "too many defs.templates")
        for k, v in tple.items():
            kf = join_path(f, k)
            if not _v2_valid_ident(k):
                raise RuleError("invalid_json", kf, "invalid def template key")
            total += 1
            if total > V2_MAX_DEFS_TOTAL:
                raise RuleError("invalid_json", kf, "too many total defs")
            _v2_parse_template(v, kf)
            defs["templates"][k] = v

    return defs


def _v2_parse_def_selector_shape(value, base, defs):
    entries = require_object(value, base, "selector def must be object")
    check_unknown_keys(entries, V2_SELECTOR_KEYS, base)
    if "where" not in entries and "anchor" not in entries:
        raise RuleError("invalid_json", base, "selector def must contain where or anchor")
    is_ocr = False
    if "source" in entries:
        sf = base + ".source"
        src = jstr(entries["source"])
        if src in ("a11y.texts", "a11y.extraActivities", "notice.texts", "ocr.rows"):
            pass
        elif src == "ocr.lines":
            is_ocr = True
        elif src is not None and src.startswith("value:") and _v2_parse_var_path(src[6:]) is not None:
            pass
        else:
            raise RuleError("invalid_json", sf, "selector source must be array source")
    if "where" in entries:
        _v2_parse_select_where(
            entries["where"], base + ".where", defs, {}, _v2_new_stats(), True, mode=None
        )
    has_anchor_offset = False
    if "anchor" in entries:
        has_anchor_offset = _v2_parse_anchor(
            entries["anchor"], base + ".anchor", is_ocr, {}, _v2_new_stats(), True
        )
    if "offset" in entries:
        of = base + ".offset"
        n = require_i64(entries["offset"], of)
        if n < V2_I32_MIN or n > V2_I32_MAX:
            raise RuleError("invalid_json", of, "offset out of i32 range")
    if "afterIndex" in entries:
        _v2_parse_index_or_var_syntax(entries["afterIndex"], base + ".afterIndex")
    if "afterIndexMissing" in entries:
        f = base + ".afterIndexMissing"
        if jstr(entries["afterIndexMissing"]) not in ("start", "reject"):
            raise RuleError("invalid_json", f, "invalid afterIndexMissing")
    has_take = "take" in entries
    if has_take:
        if jstr(entries["take"]) not in ("first", "last", "all"):
            raise RuleError("invalid_json", base + ".take", "invalid take")
    if "occurrence" in entries:
        f = base + ".occurrence"
        n = require_i64(entries["occurrence"], f)
        if n < 1 or n > V2_MAX_OCCURRENCE:
            raise RuleError("invalid_json", f, "occurrence out of range")
    if "require" in entries:
        f = base + ".require"
        s = jstr(entries["require"])
        if s is None or not _v2_valid_select_require(s):
            raise RuleError("invalid_json", f, "invalid select require")
    if "sort" in entries:
        if jstr(entries["sort"]) not in ("input", "ocrRows"):
            raise RuleError("invalid_json", base + ".sort", "invalid sort")
    _v2_check_on_missing({"onMissing": entries["onMissing"]} if "onMissing" in entries else {}, base)
    # Cross-field mutual-exclusion checks run after all fields validate in order
    if has_anchor_offset and "offset" in entries:
        raise RuleError("invalid_json", base + ".offset", "offset conflicts with anchor.offset")
    if has_take and "occurrence" in entries:
        raise RuleError("invalid_json", base + ".occurrence", "occurrence conflicts with take")


def _v2_check_selector_dag(key, defs, visiting, depth, field):
    if depth > V2_MAX_DEFS_DAG_DEPTH:
        raise RuleError("invalid_json", field, "defs.selectors DAG depth exceeds limit")
    if key in visiting:
        raise RuleError("invalid_json", field, "defs.selectors cycle detected")
    visiting.add(key)
    obj = defs["selectors"].get(key)
    if isinstance(obj, dict) and "where" in obj:
        nxt = _v2_single_key_str(obj["where"], "def")
        if nxt is not None:
            if nxt not in defs["selectors"]:
                raise RuleError("invalid_json", field + ".where.def", "undefined selector def")
            _v2_check_selector_dag(nxt, defs, visiting, depth + 1, field)
    visiting.remove(key)


def _v2_expand_selector_info(def_key, defs, depth, field):
    if depth > V2_MAX_DEFS_DAG_DEPTH:
        raise RuleError("invalid_json", field, "selector def depth exceeded")
    obj = defs["selectors"].get(def_key)
    if obj is None:
        raise RuleError("invalid_json", field, "undefined selector def")
    source_val = None
    has_anchor = False
    has_anchor_ocr = False
    has_anchor_offset = False
    has_top_offset = False
    take_val = None
    has_occurrence = False
    sort_val = None
    after_index_var = None
    anchor_ocr_ref_var = None
    anchor_at_var = None
    if "where" in obj:
        nxt = _v2_single_key_str(obj["where"], "def")
        if nxt is not None:
            (
                source_val,
                has_anchor,
                has_anchor_ocr,
                has_anchor_offset,
                has_top_offset,
                take_val,
                has_occurrence,
                sort_val,
                after_index_var,
                anchor_ocr_ref_var,
                anchor_at_var,
            ) = _v2_expand_selector_info(nxt, defs, depth + 1, field)
    if "source" in obj:
        source_val = jstr(obj.get("source"))
    if "anchor" in obj:
        has_anchor = True
        anc = obj["anchor"]
        has_anchor_ocr = isinstance(anc, dict) and "ocr" in anc
        has_anchor_offset = isinstance(anc, dict) and "offset" in anc
        anchor_ocr_ref_var = jstr(anc.get("ref")) if has_anchor_ocr else None
        anchor_at_var = jstr(anc.get("at")) if isinstance(anc, dict) else None
    if "afterIndex" in obj:
        after_index_var = jstr(obj.get("afterIndex"))
    if "offset" in obj:
        has_top_offset = True
    if "take" in obj:
        take_val = jstr(obj.get("take"))
    if "occurrence" in obj:
        has_occurrence = True
    if "sort" in obj:
        sort_val = jstr(obj.get("sort"))
    return (
        source_val,
        has_anchor,
        has_anchor_ocr,
        has_anchor_offset,
        has_top_offset,
        take_val,
        has_occurrence,
        sort_val,
        after_index_var,
        anchor_ocr_ref_var,
        anchor_at_var,
    )


def _v2_new_stats():
    return {"steps": 0, "branches": 0, "selectors": 0, "checks": 0, "classify_vars": []}


def _v2_count_selector(stats, field):
    stats["selectors"] += 1
    if stats["selectors"] > V2_MAX_SELECTORS:
        raise RuleError("invalid_json", field, "selector limit exceeded")


def _v2_detect_when_signals(value):
    if not isinstance(value, dict):
        return False, False
    has_v1 = False
    has_v2 = False
    for k, v in value.items():
        if k in ("activityIds", "excludeActivityIds", "pageKind"):
            has_v1 = True
        if k in ("source", "op", "left", "right", "not"):
            has_v2 = True
        if k in ("all", "any", "none") and isinstance(v, list):
            for item in v:
                if isinstance(item, dict):
                    if len(item) == 1 and ("text" in item or "pair" in item):
                        has_v1 = True
                    else:
                        c1, c2 = _v2_detect_when_signals(item)
                        has_v1 = has_v1 or c1
                        has_v2 = has_v2 or c2
    return has_v1, has_v2


def _v2_parse_when_root(value, base, defs, frame, stats, mode=None):
    entries = require_object(value, base, "when must be object")
    if len(entries) == 0:
        return
    has_v1, has_v2 = _v2_detect_when_signals(entries)
    if has_v1 and has_v2:
        allowed_union = set(WHEN_KEYS) | set(V2_WHEN_COMB_KEYS) | set(V2_WHEN_ATOMIC_KEYS)
        check_unknown_keys(entries, allowed_union, base)
        raise RuleError("invalid_json", base, "when mixes v1 and v2 condition syntax")
    if has_v1:
        _v2_parse_when_v1(entries, base, stats)
        return
    _v2_parse_when_v2(entries, base, defs, frame, stats, 1, False, False, mode=mode)


def _v2_parse_when_v1(entries, base, stats):
    check_unknown_keys(entries, WHEN_KEYS, base)
    for key in ("activityIds", "excludeActivityIds"):
        if key in entries:
            parse_activity_ids(entries[key], base + "." + key)
    for key in ("all", "any", "none"):
        if key in entries:
            arr = entries[key]
            f = base + "." + key
            if not isinstance(arr, list) or len(arr) == 0 or len(arr) > 50:
                raise RuleError("invalid_json", f, "conditions length out of range")
            for i, item in enumerate(arr):
                _v2_count_selector(stats, "%s[%d]" % (f, i))
                parse_condition(item, "%s[%d]" % (f, i))
    if "pageKind" in entries:
        if jstr(entries["pageKind"]) not in PAGE_KINDS:
            raise RuleError("invalid_json", base + ".pageKind", "invalid pageKind")


def _v2_is_text_or_line(base):
    if base == "string":
        return True
    if _v2_is_array(base):
        return base[1] == "string" or base[1] == ("record", "ocrLine")
    return False


def _v2_parse_cmp(entries, field):
    if "cmp" not in entries or jstr(entries["cmp"]) not in ("eq", "ne", "lt", "le", "gt", "ge"):
        raise RuleError("invalid_json", field, "invalid cmp")


def _v2_parse_when_v2(value, base, defs, frame, stats, depth, elem_only, term_only, mode=None):
    entries = require_object(value, base, "when must be object")
    if len(entries) == 0:
        if elem_only:
            raise RuleError("invalid_json", base, "element condition cannot be empty")
        return
    has_comb = any(k in V2_WHEN_COMB_KEYS for k in entries)
    has_atomic = any(k in V2_WHEN_ATOMIC_KEYS for k in entries)
    if has_comb:
        check_unknown_keys(entries, set(V2_WHEN_COMB_KEYS) | set(V2_WHEN_ATOMIC_KEYS), base)
        if has_atomic:
            raise RuleError("invalid_json", base, "cannot mix combinator and atomic keys")
        if depth > V2_MAX_WHEN_DEPTH:
            raise RuleError("invalid_json", base, "when nesting depth exceeded")
        if "not" in entries and len(entries) > 1:
            raise RuleError("invalid_json", base + ".not", "not cannot coexist with all/any/none")
        for key in ("all", "any", "none"):
            if key in entries:
                f = base + "." + key
                arr = entries[key]
                if not isinstance(arr, list) or len(arr) == 0 or len(arr) > V2_MAX_WHEN_ARRAY:
                    raise RuleError("invalid_json", f, "when array length out of range")
                for i, item in enumerate(arr):
                    _v2_parse_when_v2(
                        item, "%s[%d]" % (f, i), defs, frame, stats, depth + 1, elem_only, term_only, mode=mode
                    )
        if "not" in entries:
            _v2_parse_when_v2(
                entries["not"], base + ".not", defs, frame, stats, depth + 1, elem_only, term_only, mode=mode
            )
        return
    _v2_parse_when_atomic(entries, base, defs, frame, stats, elem_only, term_only, mode=mode)


def _v2_parse_when_atomic(value, base, defs, frame, stats, elem_only, term_only, mode=None):
    entries = require_object(value, base, "condition must be object")
    op = jstr(entries.get("op"))
    if op in (
        "exact", "contains", "prefix", "suffix",
        "absentExact", "absentContains", "absentPrefix",
        "notPrefix", "notContains",
    ):
        allowed = ("source", "op", "text", "asciiCaseInsensitive")
    elif op in ("token", "tokenGuarded"):
        allowed = ("source", "op", "text", "asciiCaseInsensitive", "guard")
    elif op in ("in", "notIn"):
        allowed = ("source", "op", "values")
    elif op == "count":
        allowed = ("source", "op", "where", "cmp", "value")
    elif op == "first":
        allowed = ("source", "op", "cond")
    elif op == "nth":
        allowed = ("source", "op", "index", "cond")
    elif op == "unique":
        allowed = ("source", "op", "where")
    elif op == "intCmp":
        allowed = ("op", "left", "cmp", "right")
    elif op == "valueEq":
        allowed = ("op", "left", "right")
    else:
        allowed = V2_WHEN_ATOMIC_KEYS
    check_unknown_keys(entries, allowed, base)
    if elem_only and "source" in entries:
        raise RuleError("invalid_json", base + ".source", "element condition must omit source")
    if op is None:
        raise RuleError("invalid_json", base + ".op", "missing op")
    _v2_count_selector(stats, base)
    if term_only and op not in (
        "exact", "contains", "prefix", "suffix",
        "absentExact", "absentContains", "absentPrefix",
        "token", "tokenGuarded",
    ):
        raise RuleError("invalid_json", base + ".op", "op not allowed in terminal")
    if elem_only and not term_only and op not in (
        "exact", "contains", "prefix", "suffix",
        "absentExact", "absentContains", "absentPrefix",
        "token", "tokenGuarded", "valueEq",
    ):
        raise RuleError("invalid_json", base + ".op", "op not allowed in element condition")

    if op in (
        "exact", "contains", "prefix", "suffix",
        "absentExact", "absentContains", "absentPrefix",
        "notPrefix", "notContains", "token", "tokenGuarded",
    ):
        if "source" in entries:
            sb, _ = _v2_source_type(entries["source"], base + ".source", defs, frame, False, mode=mode)
            if not _v2_is_text_or_line(sb):
                raise RuleError("invalid_json", base + ".source", "incompatible source type")
        if "text" not in entries:
            raise RuleError("invalid_json", base + ".text", "missing text")
        check_original_string_range(entries["text"], base + ".text", 1, 4096)
        if "asciiCaseInsensitive" in entries:
            require_bool(entries["asciiCaseInsensitive"], base + ".asciiCaseInsensitive")
        if op in ("token", "tokenGuarded") and "guard" in entries:
            if jstr(entries["guard"]) != "ocrNegation":
                raise RuleError("invalid_json", base + ".guard", "invalid guard")
    elif op in ("in", "notIn"):
        sf = base + ".source"
        if "source" not in entries:
            raise RuleError("invalid_json", sf, "missing source")
        sb, _ = _v2_source_type(entries["source"], sf, defs, frame, False, mode=mode)
        if sb != "string":
            raise RuleError("invalid_json", sf, "in/notIn requires string source")
        if "values" not in entries:
            raise RuleError("invalid_json", base + ".values", "missing values")
        _v2_parse_in_values(entries["values"], base + ".values", mode, defs)
    elif op == "count":
        sf = base + ".source"
        if "source" not in entries:
            raise RuleError("invalid_json", sf, "missing source")
        sb, _ = _v2_source_type(entries["source"], sf, defs, frame, False, mode=mode)
        if not _v2_is_array(sb):
            raise RuleError("invalid_json", sf, "count requires array source")
        if "where" in entries:
            _v2_parse_when_atomic(
                entries["where"], base + ".where", defs, frame, stats, True, False, mode=mode
            )
        _v2_parse_cmp(entries, base + ".cmp")
        vf = base + ".value"
        if "value" not in entries:
            raise RuleError("invalid_json", vf, "missing value")
        n = require_i64(entries["value"], vf)
        if n < 0 or n > 256:
            raise RuleError("invalid_json", vf, "count value out of range")
    elif op == "first":
        sf = base + ".source"
        if "source" not in entries:
            raise RuleError("invalid_json", sf, "missing source")
        sb, _ = _v2_source_type(entries["source"], sf, defs, frame, False, mode=mode)
        if not _v2_is_array(sb):
            raise RuleError("invalid_json", sf, "first requires array source")
        if "cond" not in entries:
            raise RuleError("invalid_json", base + ".cond", "missing cond")
        _v2_parse_when_v2(
            entries["cond"], base + ".cond", defs, frame, stats, 1, True, False, mode=mode
        )
    elif op == "nth":
        sf = base + ".source"
        if "source" not in entries:
            raise RuleError("invalid_json", sf, "missing source")
        sb, _ = _v2_source_type(entries["source"], sf, defs, frame, False, mode=mode)
        if not _v2_is_array(sb):
            raise RuleError("invalid_json", sf, "nth requires array source")
        idxf = base + ".index"
        if "index" not in entries:
            raise RuleError("invalid_json", idxf, "missing index")
        idx = require_i64(entries["index"], idxf)
        if idx < 0 or idx > 255:
            raise RuleError("invalid_json", idxf, "nth index out of range")
        if "cond" not in entries:
            raise RuleError("invalid_json", base + ".cond", "missing cond")
        _v2_parse_when_v2(
            entries["cond"], base + ".cond", defs, frame, stats, 1, True, False, mode=mode
        )
    elif op == "unique":
        sf = base + ".source"
        if "source" not in entries:
            raise RuleError("invalid_json", sf, "missing source")
        sb, _ = _v2_source_type(entries["source"], sf, defs, frame, False, mode=mode)
        if not _v2_is_array(sb):
            raise RuleError("invalid_json", sf, "unique requires array source")
        if "where" not in entries:
            raise RuleError("invalid_json", base + ".where", "missing where")
        _v2_parse_when_atomic(
            entries["where"], base + ".where", defs, frame, stats, True, False, mode=mode
        )
    elif op == "intCmp":
        lf = base + ".left"
        if "left" not in entries:
            raise RuleError("invalid_json", lf, "missing left")
        lb, _ = _v2_resolve_value_src(entries["left"], frame, lf)
        if lb not in ("int", "amountCents"):
            raise RuleError("invalid_json", lf, "intCmp left must be int or amountCents")
        _v2_parse_cmp(entries, base + ".cmp")
        rf = base + ".right"
        if "right" not in entries:
            raise RuleError("invalid_json", rf, "missing right")
        if ji64(entries["right"]) is None:
            rb, _ = _v2_resolve_value_src(entries["right"], frame, rf)
            if rb not in ("int", "amountCents") or rb != lb:
                raise RuleError("invalid_json", rf, "intCmp right must match left type")
    elif op == "valueEq":
        lf = base + ".left"
        if "left" not in entries:
            raise RuleError("invalid_json", lf, "missing left")
        lb, _ = _v2_resolve_value_src(entries["left"], frame, lf)
        if lb != "string":
            raise RuleError("invalid_json", lf, "valueEq left must be string")
        rf = base + ".right"
        if "right" not in entries:
            raise RuleError("invalid_json", rf, "missing right")
        rs = jstr(entries["right"])
        if rs is None:
            raise RuleError("invalid_json", rf, "valueEq right must be string")
        if rs.startswith("value:"):
            rb, _ = _v2_resolve_path_str(rs[6:], frame, rf)
            if rb != "string":
                raise RuleError("invalid_json", rf, "valueEq right must be string")
        else:
            check_original_string_range(rs, rf, 0, 4096)
    else:
        raise RuleError("invalid_json", base + ".op", "unknown when op")


def _v2_parse_select_where(value, field, defs, frame, stats, in_def, mode=None):
    entries = require_object(value, field, "select.where must be object")
    if len(entries) == 1 and "def" in entries:
        key = jstr(entries["def"])
        if key is None or key not in defs["selectors"]:
            raise RuleError("invalid_json", field + ".def", "undefined selector def")
        return key
    if len(entries) == 1 and "kind" in entries:
        kind = jstr(entries["kind"])
        if kind not in ("dotTwo", "bareCents", "unionpayMixedNode"):
            raise RuleError("invalid_json", field + ".kind", "unknown select.where kind")
        return None
    target_stats = _v2_new_stats() if in_def else stats
    _v2_parse_when_atomic(entries, field, defs, frame, target_stats, True, False, mode=mode)
    return None


def _v2_parse_anchor(value, field, is_ocr, frame, stats, in_def):
    entries = require_object(value, field, "anchor must be object")
    if "at" in entries:
        check_unknown_keys(entries, ("at",), field)
        af = field + ".at"
        av = entries["at"]
        n = ji64(av)
        if n is not None:
            if n < 0 or n > V2_MAX_ANCHOR_AT:
                raise RuleError("invalid_json", af, "anchor.at out of range")
        elif av == "last":
            pass
        elif jstr(av) is not None and jstr(av).startswith("value:"):
            if in_def:
                _v2_parse_index_or_var_syntax(av, af)
            else:
                base, _ = _v2_resolve_value_src(av, frame, af)
                if base != "int":
                    raise RuleError("invalid_json", af, "anchor.at must be int")
        else:
            raise RuleError("invalid_json", af, "invalid anchor.at")
        return False
    if "ocr" in entries:
        check_unknown_keys(entries, ("ocr", "ref", "terminal"), field)
        of = field + ".ocr"
        if not in_def and not is_ocr:
            raise RuleError("invalid_json", of, "ocr anchor only allowed in ocr mode")
        okind = jstr(entries["ocr"])
        if okind not in ("sameRowRight", "nextLineBelow", "continuation"):
            raise RuleError("invalid_json", of, "invalid anchor.ocr")
        rf = field + ".ref"
        if "ref" not in entries:
            raise RuleError("invalid_json", rf, "missing anchor.ref")
        if in_def:
            _v2_parse_index_or_var_syntax(entries["ref"], rf)
        else:
            _v2_parse_ocr_ref(entries["ref"], rf, frame)
        if "terminal" in entries:
            tf = field + ".terminal"
            if okind != "continuation":
                raise RuleError("invalid_json", tf, "terminal only allowed for continuation")
            _v2_parse_when_v2(
                entries["terminal"], tf, {"values": {}}, frame, stats, 1, True, True, mode="ocr"
            )
        return False
    check_unknown_keys(entries, ("label", "dir", "offset"), field)
    lf = field + ".label"
    if "label" not in entries:
        raise RuleError("invalid_json", lf, "missing anchor.label")
    check_original_string_range(entries["label"], lf, 1, 4096)
    df = field + ".dir"
    if "dir" not in entries or jstr(entries["dir"]) not in ("next", "prev", "nextNonEmpty"):
        raise RuleError("invalid_json", df, "invalid anchor.dir")
    if "offset" in entries:
        offf = field + ".offset"
        n = require_i64(entries["offset"], offf)
        if n < V2_I32_MIN or n > V2_I32_MAX:
            raise RuleError("invalid_json", offf, "anchor.offset out of i32 range")
        return True
    return False


def _v2_merge_branch_frames(then_frame, else_frame, field):
    out = {}
    for k, v in then_frame.items():
        if k in else_frame:
            ev = else_frame[k]
            if v[0] != ev[0]:
                raise RuleError("invalid_json", field, "branch variable type mismatch on merge")
            out[k] = (v[0], v[1] or ev[1])
        else:
            out[k] = (v[0], True)
    for k, ev in else_frame.items():
        if k not in then_frame:
            out[k] = (ev[0], True)
    return out


def _v2_parse_steps(value, base, mode, pack_id, pkg_names, scene, rule_id, defs, frame, stats, in_branch, bdepth):
    if not isinstance(value, list):
        raise RuleError("invalid_json", base, "steps must be array")
    for i, step in enumerate(value):
        sb = "%s[%d]" % (base, i)
        stats["steps"] += 1
        if stats["steps"] > V2_MAX_STEPS:
            raise RuleError("invalid_json", sb, "step limit exceeded")
        entries = require_object(step, sb, "step must be object")
        check_unknown_keys(entries, V2_STEP_ALL_KEYS, sb)
        op = jstr(entries.get("op"))
        if op == "select":
            _v2_step_select(entries, sb, mode, defs, frame, stats)
        elif op == "transform":
            _v2_step_transform(entries, sb, defs, frame, mode=mode)
        elif op == "extract":
            _v2_step_extract(entries, sb, defs, frame, stats, mode=mode)
        elif op == "map":
            _v2_step_map(entries, sb, defs, frame, mode=mode)
        elif op == "direction":
            _v2_step_direction(entries, sb, mode, defs, frame)
        elif op == "time":
            _v2_step_time(entries, sb, mode, defs, frame)
        elif op == "ocr":
            _v2_step_ocr(entries, sb, mode, defs, frame, stats)
        elif op == "validate":
            _v2_step_validate(entries, sb, defs, frame, stats, mode=mode)
        elif op == "branch":
            check_unknown_keys(entries, V2_BRANCH_STEP_KEYS, sb)
            stats["branches"] += 1
            nd = bdepth + 1
            if nd > V2_MAX_BRANCH_DEPTH:
                raise RuleError("invalid_json", sb, "branch nesting depth exceeded")
            if stats["branches"] > V2_MAX_BRANCH_NODES:
                raise RuleError("invalid_json", sb, "too many branch nodes")
            if "when" not in entries:
                raise RuleError("invalid_json", sb + ".when", "missing branch when")
            _v2_parse_when_root(entries["when"], sb + ".when", defs, frame, stats, mode=mode)
            tf = sb + ".then"
            if "then" not in entries or not isinstance(entries["then"], list) or len(entries["then"]) == 0:
                raise RuleError("invalid_json", tf, "branch then must be non-empty array")
            then_frame = dict(frame)
            _v2_parse_steps(
                entries["then"], tf, mode, pack_id, pkg_names, scene, rule_id, defs, then_frame, stats, True, nd
            )
            else_frame = dict(frame)
            if "else" in entries:
                ef = sb + ".else"
                if not isinstance(entries["else"], list) or len(entries["else"]) == 0:
                    raise RuleError("invalid_json", ef, "branch else must be non-empty array")
                _v2_parse_steps(
                    entries["else"], ef, mode, pack_id, pkg_names, scene, rule_id, defs, else_frame, stats, True, nd
                )
            merged = _v2_merge_branch_frames(then_frame, else_frame, sb)
            frame.clear()
            frame.update(merged)
        elif op == "emit":
            check_unknown_keys(entries, V2_EMIT_STEP_KEYS, sb)
            if not in_branch:
                raise RuleError("invalid_json", sb + ".op", "emit step only allowed inside branch")
            if "emit" not in entries:
                raise RuleError("invalid_json", sb + ".emit", "missing emit")
            _v2_parse_emit(
                entries["emit"], sb + ".emit", mode, pack_id, pkg_names, scene, rule_id, defs, frame, stats
            )
        else:
            if "op" not in entries:
                raise RuleError("invalid_json", sb + ".op", "missing step op")
            raise RuleError("invalid_json", sb + ".op", "unknown step op")


def _v2_require_var(entries, key, field):
    if key not in entries:
        raise RuleError("invalid_json", field, "missing variable name")
    name = jstr(entries[key])
    if name is None or not _v2_valid_var_name(name):
        raise RuleError("invalid_json", field, "invalid or reserved variable name")
    return name


def _v2_step_select(entries, base, mode, defs, frame, stats):
    check_unknown_keys(entries, V2_SELECT_STEP_KEYS, base)
    _v2_count_selector(stats, base)
    as_name = _v2_require_var(entries, "as", base + ".as")
    sf = base + ".source"
    def_source_val = None
    def_has_anchor = False
    def_has_anchor_ocr = False
    def_has_anchor_offset = False
    def_has_top_offset = False
    def_take = None
    def_has_occ = False
    def_sort = None
    def_after_index_var = None
    def_anchor_ocr_ref_var = None
    def_anchor_at_var = None
    if "source" in entries:
        src_val = entries["source"]
    else:
        src_val = None
        if "where" in entries:
            peek_dk = _v2_single_key_str(entries["where"], "def")
            if peek_dk is not None and peek_dk in defs["selectors"]:
                (
                    def_source_val,
                    def_has_anchor,
                    def_has_anchor_ocr,
                    def_has_anchor_offset,
                    def_has_top_offset,
                    def_take,
                    def_has_occ,
                    def_sort,
                    def_after_index_var,
                    def_anchor_ocr_ref_var,
                    def_anchor_at_var,
                ) = _v2_expand_selector_info(peek_dk, defs, 0, base + ".where.def")
                src_val = def_source_val
        if src_val is None:
            raise RuleError("invalid_json", sf, "missing select source")
    sb, _ = _v2_source_type(src_val, sf, defs, frame, False, mode=mode)
    if not _v2_is_array(sb):
        raise RuleError("invalid_json", sf, "select requires array source")
    elem = sb[1]

    if "where" in entries:
        dk = _v2_parse_select_where(
            entries["where"], base + ".where", defs, frame, stats, False, mode=mode
        )
        if dk is not None:
            (
                def_source_val,
                def_has_anchor,
                def_has_anchor_ocr,
                def_has_anchor_offset,
                def_has_top_offset,
                def_take,
                def_has_occ,
                def_sort,
                def_after_index_var,
                def_anchor_ocr_ref_var,
                def_anchor_at_var,
            ) = _v2_expand_selector_info(dk, defs, 0, base + ".where.def")
    has_anchor = def_has_anchor
    has_anchor_ocr = def_has_anchor_ocr
    has_anchor_offset = def_has_anchor_offset
    if "anchor" in entries:
        has_anchor = True
        anc = entries["anchor"]
        has_anchor_offset = _v2_parse_anchor(
            anc, base + ".anchor", mode == "ocr", frame, stats, False
        )
    else:
        if has_anchor_ocr:
            if mode != "ocr":
                raise RuleError("invalid_json", base + ".where.def", "ocr anchor only allowed in ocr mode")
            if def_anchor_ocr_ref_var is not None:
                _v2_parse_ocr_ref(def_anchor_ocr_ref_var, base + ".anchor.ref", frame)
        if def_anchor_at_var is not None and def_anchor_at_var.startswith("value:"):
            _v2_parse_index_or_var(def_anchor_at_var, base + ".anchor.at", frame)
    if "offset" in entries:
        offf = base + ".offset"
        n = require_i64(entries["offset"], offf)
        if n < V2_I32_MIN or n > V2_I32_MAX:
            raise RuleError("invalid_json", offf, "offset out of i32 range")
    has_top_offset = "offset" in entries or def_has_top_offset
    if "afterIndex" in entries:
        _v2_parse_index_or_var(entries["afterIndex"], base + ".afterIndex", frame)
    elif def_after_index_var is not None:
        _v2_parse_index_or_var(def_after_index_var, base + ".afterIndex", frame)
    if "afterIndexMissing" in entries:
        if jstr(entries["afterIndexMissing"]) not in ("start", "reject"):
            raise RuleError("invalid_json", base + ".afterIndexMissing", "invalid afterIndexMissing")
    matched_idx = None
    if "matchedIndex" in entries:
        matched_idx = _v2_require_var(entries, "matchedIndex", base + ".matchedIndex")
    explicit_take = None
    if "take" in entries:
        tk = jstr(entries["take"])
        if tk not in ("first", "last", "all"):
            raise RuleError("invalid_json", base + ".take", "invalid take")
        explicit_take = tk
    if "occurrence" in entries:
        f = base + ".occurrence"
        n = require_i64(entries["occurrence"], f)
        if n < 1 or n > V2_MAX_OCCURRENCE:
            raise RuleError("invalid_json", f, "occurrence out of range")
    if "require" in entries:
        s = jstr(entries["require"])
        if s is None or not _v2_valid_select_require(s):
            raise RuleError("invalid_json", base + ".require", "invalid select require")
    explicit_sort = None
    if "sort" in entries:
        s = jstr(entries["sort"])
        if s not in ("input", "ocrRows"):
            raise RuleError("invalid_json", base + ".sort", "invalid sort")
        explicit_sort = s
    req, on_m = _v2_check_on_missing(entries, base)

    # Cross-field and post-expansion checks (def anchor/afterIndex already checked at field position)
    if has_anchor_offset and has_top_offset:
        raise RuleError("invalid_json", base + ".offset", "offset conflicts with anchor.offset")
    eff_take = explicit_take if explicit_take is not None else def_take
    has_any_occ = "occurrence" in entries or def_has_occ
    if eff_take is not None and has_any_occ:
        raise RuleError("invalid_json", base + ".occurrence", "occurrence conflicts with take")
    if eff_take == "all" and matched_idx is not None:
        raise RuleError("invalid_json", base + ".matchedIndex", "matchedIndex conflicts with take=all")
    eff_sort = explicit_sort if explicit_sort is not None else def_sort
    if eff_sort == "ocrRows" and mode != "ocr":
        raise RuleError("invalid_json", base + ".sort", "sort=ocrRows only valid in ocr mode")
    non_null = req is True or on_m == "reject"
    if eff_take == "all":
        frame[as_name] = (("array", elem), False)
    elif elem == ("record", "ocrLine") and has_anchor:
        frame[as_name] = ("string", not non_null)
    else:
        frame[as_name] = (elem, not non_null)
    if matched_idx is not None:
        frame[matched_idx] = ("int", True)


def _v2_step_transform(entries, base, defs, frame, mode=None):
    check_unknown_keys(entries, V2_TRANSFORM_STEP_KEYS, base)
    as_name = _v2_require_var(entries, "as", base + ".as")
    sf = base + ".source"
    if "source" not in entries:
        raise RuleError("invalid_json", sf, "missing transform source")
    is_lit = jstr(entries["source"]) == "literal"
    cur_base, cur_null = _v2_source_type(entries["source"], sf, defs, frame, True, mode=mode)
    if is_lit:
        if "value" not in entries:
            raise RuleError("invalid_json", base + ".value", "missing value for literal source")
        check_original_string_range(entries["value"], base + ".value", 0, 4096)
        cur_base, cur_null = "string", False
    elif "value" in entries:
        raise RuleError("invalid_json", base + ".value", "value only allowed for literal source")
    ops_f = base + ".ops"
    ops = entries.get("ops")
    if not isinstance(ops, list) or len(ops) == 0 or len(ops) > V2_MAX_TRANSFORM_OPS:
        raise RuleError("invalid_json", ops_f, "transform ops length out of range")
    saw_slice = False
    for i, op_val in enumerate(ops):
        ob = "%s[%d]" % (ops_f, i)
        oe = require_object(op_val, ob, "transform op must be object")
        check_unknown_keys(oe, V2_TRANSFORM_OP_ALL_KEYS, ob)
        oname = jstr(oe.get("op"))
        if oname in ("trim", "trimAscii", "normalizeWidth", "asciiLower", "asciiUpper"):
            check_unknown_keys(oe, ("op",), ob)
            if cur_base != "string":
                raise RuleError("invalid_json", ob, "expected string input")
        elif oname in ("stripPrefix", "stripSuffix"):
            check_unknown_keys(oe, ("op", "text", "require"), ob)
            if cur_base != "string":
                raise RuleError("invalid_json", ob, "expected string input")
            if "text" not in oe:
                raise RuleError("invalid_json", ob + ".text", "missing text")
            check_original_string_range(oe["text"], ob + ".text", 1, 4096)
            if "require" in oe:
                require_bool(oe["require"], ob + ".require")
        elif oname in ("removeLiteral", "truncateBefore"):
            check_unknown_keys(oe, ("op", "text"), ob)
            if cur_base != "string":
                raise RuleError("invalid_json", ob, "expected string input")
            if "text" not in oe:
                raise RuleError("invalid_json", ob + ".text", "missing text")
            check_original_string_range(oe["text"], ob + ".text", 1, 4096)
        elif oname == "removeChars":
            check_unknown_keys(oe, ("op", "chars"), ob)
            if cur_base != "string":
                raise RuleError("invalid_json", ob, "expected string input")
            if "chars" not in oe:
                raise RuleError("invalid_json", ob + ".chars", "missing chars")
            check_original_string_range(oe["chars"], ob + ".chars", 1, 4096)
        elif oname == "replace":
            check_unknown_keys(oe, ("op", "pairs"), ob)
            if cur_base != "string":
                raise RuleError("invalid_json", ob, "expected string input")
            pf = ob + ".pairs"
            pv = oe.get("pairs")
            if isinstance(pv, dict):
                check_unknown_keys(pv, ("valueRef",), pf)
                k = jstr(pv.get("valueRef"))
                if k is None or k not in defs["values"]:
                    raise RuleError("invalid_json", pf + ".valueRef", "undefined defs.values key")
            elif isinstance(pv, list) and 1 <= len(pv) <= V2_MAX_REPLACE_PAIRS:
                for pi, pair in enumerate(pv):
                    pif = "%s[%d]" % (pf, pi)
                    if not isinstance(pair, list) or len(pair) != 2:
                        raise RuleError("invalid_json", pif, "pair must be [from, to]")
                    check_original_string_range(pair[0], pif + "[0]", 1, 4096)
                    check_original_string_range(pair[1], pif + "[1]", 0, 4096)
            else:
                raise RuleError("invalid_json", pf, "invalid replace pairs")
        elif oname == "split":
            check_unknown_keys(oe, ("op", "sep", "take", "trim"), ob)
            if cur_base != "string":
                raise RuleError("invalid_json", ob, "expected string input")
            if "sep" not in oe:
                raise RuleError("invalid_json", ob + ".sep", "missing sep")
            check_original_string_range(oe["sep"], ob + ".sep", 1, 4096)
            has_take = False
            if "take" in oe:
                has_take = True
                tk = oe["take"]
                if isinstance(tk, str):
                    if tk not in ("first", "last"):
                        raise RuleError("invalid_json", ob + ".take", "invalid split take")
                else:
                    n = ji64(tk)
                    if n is None or n < 0:
                        raise RuleError("invalid_json", ob + ".take", "invalid split take")
            _v2_check_trim(oe, ob + ".trim")
            if has_take:
                cur_base, cur_null = "string", True
            else:
                cur_base, cur_null = ("array", "string"), False
        elif oname == "slice":
            check_unknown_keys(oe, ("op", "start", "end"), ob)
            if cur_base != "string":
                raise RuleError("invalid_json", ob, "expected string input")
            if "start" not in oe:
                raise RuleError("invalid_json", ob + ".start", "missing start")
            require_i64(oe["start"], ob + ".start")
            if "end" in oe:
                require_i64(oe["end"], ob + ".end")
        elif oname == "sliceFromNode":
            check_unknown_keys(oe, ("op", "titles", "minIndex", "fallback"), ob)
            if cur_base != ("array", "string"):
                raise RuleError("invalid_json", ob, "sliceFromNode requires array<string>")
            if "titles" not in oe:
                raise RuleError("invalid_json", ob + ".titles", "missing titles")
            _v2_parse_string_list_or_ref(oe["titles"], ob + ".titles", defs, 1, 2000)
            if "minIndex" in oe:
                n = require_i64(oe["minIndex"], ob + ".minIndex")
                if n < 0 or n > 255:
                    raise RuleError("invalid_json", ob + ".minIndex", "minIndex out of range")
            if "fallback" in oe:
                if jstr(oe["fallback"]) not in ("all", "empty"):
                    raise RuleError("invalid_json", ob + ".fallback", "invalid fallback")
            saw_slice = True
        elif oname == "afterAnyKey":
            check_unknown_keys(oe, ("op", "keys", "stripColon"), ob)
            if cur_base != "string":
                raise RuleError("invalid_json", ob, "expected string input")
            if "keys" not in oe:
                raise RuleError("invalid_json", ob + ".keys", "missing keys")
            _v2_parse_string_list_or_ref(oe["keys"], ob + ".keys", defs, 1, 2000)
            if "stripColon" in oe:
                require_bool(oe["stripColon"], ob + ".stripColon")
            cur_base, cur_null = "string", True
        elif oname == "join":
            check_unknown_keys(oe, ("op", "sep"), ob)
            if cur_base != ("array", "string"):
                raise RuleError("invalid_json", ob, "join requires array<string>")
            if "sep" not in oe:
                raise RuleError("invalid_json", ob + ".sep", "missing sep")
            check_original_string_range(oe["sep"], ob + ".sep", 0, 4096)
            cur_base, cur_null = "string", False
        elif oname == "dropTrailing":
            check_unknown_keys(oe, ("op", "suffixes"), ob)
            if cur_base != "string":
                raise RuleError("invalid_json", ob, "expected string input")
            if "suffixes" not in oe:
                raise RuleError("invalid_json", ob + ".suffixes", "missing suffixes")
            _v2_parse_string_list_or_ref(oe["suffixes"], ob + ".suffixes", defs, 1, 2000)
        else:
            raise RuleError("invalid_json", ob + ".op", "invalid or missing transform op")
    matched_idx = None
    if "matchedIndex" in entries:
        if not saw_slice:
            raise RuleError(
                "invalid_json", base + ".matchedIndex", "matchedIndex requires sliceFromNode"
            )
        matched_idx = _v2_require_var(entries, "matchedIndex", base + ".matchedIndex")
    req, on_m = _v2_check_on_missing(entries, base)
    if req is True or on_m == "reject":
        cur_null = False
    elif on_m is not None:
        cur_null = True
    frame[as_name] = (cur_base, cur_null)
    if matched_idx is not None:
        frame[matched_idx] = ("int", True)


def _v2_check_empty_params(entries, pf):
    if "params" in entries:
        pe = require_object(entries["params"], pf, "params must be object")
        for k in pe:
            raise RuleError("unsupported_rule_feature", join_path(pf, k), "unexpected param")


def _v2_step_extract(entries, base, defs, frame, stats, mode=None):
    check_unknown_keys(entries, V2_EXTRACT_STEP_KEYS, base)
    as_name = _v2_require_var(entries, "as", base + ".as")
    sf = base + ".source"
    if "source" not in entries:
        raise RuleError("invalid_json", sf, "missing extract source")
    sb, _ = _v2_source_type(entries["source"], sf, defs, frame, False, mode=mode)
    kf = base + ".kind"
    kind = jstr(entries.get("kind"))
    pf = base + ".params"
    pv = entries.get("params")

    if kind == "int":
        if sb != "string":
            raise RuleError("invalid_json", sf, "int requires string source")
        if pv is not None:
            pe = require_object(pv, pf, "params must be object")
            check_unknown_keys(pe, ("min", "max", "excludeMin", "excludeMax"), pf)
            mn = require_i64(pe["min"], pf + ".min") if "min" in pe else None
            mx = require_i64(pe["max"], pf + ".max") if "max" in pe else None
            if "excludeMin" in pe:
                require_i64(pe["excludeMin"], pf + ".excludeMin")
            if "excludeMax" in pe:
                require_i64(pe["excludeMax"], pf + ".excludeMax")
            if mn is not None and mx is not None and mn > mx:
                raise RuleError("invalid_json", pf + ".max", "min must be <= max")
        out_base = "int"
    elif kind in ("decimal", "bareCents", "toCents"):
        if sb != "string":
            raise RuleError("invalid_json", sf, "extract requires string source")
        _v2_check_empty_params(entries, pf)
        out_base = "amountCents"
    elif kind == "digits":
        if sb != "string":
            raise RuleError("invalid_json", sf, "digits requires string source")
        if pv is not None:
            pe = require_object(pv, pf, "params must be object")
            check_unknown_keys(pe, ("minLen", "maxLen"), pf)
            mn = require_nonneg_i64(pe["minLen"], pf + ".minLen") if "minLen" in pe else None
            mx = require_nonneg_i64(pe["maxLen"], pf + ".maxLen") if "maxLen" in pe else None
            if mn is not None and mx is not None and mn > mx:
                raise RuleError("invalid_json", pf + ".maxLen", "minLen must be <= maxLen")
        out_base = "string"
    elif kind == "between":
        if sb != "string":
            raise RuleError("invalid_json", sf, "between requires string source")
        if pv is not None:
            pe = require_object(pv, pf, "params must be object")
            check_unknown_keys(pe, ("startsAfter", "endsBefore", "trim"), pf)
            if "startsAfter" in pe:
                check_original_string_range(pe["startsAfter"], pf + ".startsAfter", 1, 4096)
            if "endsBefore" in pe:
                check_original_string_range(pe["endsBefore"], pf + ".endsBefore", 1, 4096)
            _v2_check_trim(pe, pf + ".trim")
        out_base = "string"
    elif kind in ("orderId", "extractNumber"):
        if sb != "string":
            raise RuleError("invalid_json", sf, "extract requires string source")
        _v2_check_empty_params(entries, pf)
        out_base = "string"
    elif kind == "ocrOrderId":
        if sb != "string" and sb != ("array", ("record", "ocrLine")):
            raise RuleError("invalid_json", sf, "ocrOrderId requires string or array<ocrLine>")
        if pv is not None:
            pe = require_object(pv, pf, "params must be object")
            check_unknown_keys(pe, ("labels",), pf)
            if "labels" in pe:
                _v2_parse_string_list_or_ref(pe["labels"], pf + ".labels", defs, 1, 2000)
        out_base = "string"
    elif kind == "ocrContinuation":
        if sb != ("record", "orderedLines"):
            raise RuleError("invalid_json", sf, "ocrContinuation requires orderedLines")
        pe = require_object(pv, pf, "params must be object")
        check_unknown_keys(pe, ("ref", "terminal", "maxLines"), pf)
        if "ref" not in pe:
            raise RuleError("invalid_json", pf + ".ref", "missing ref")
        _v2_parse_index_or_var(pe["ref"], pf + ".ref", frame)
        if "terminal" in pe:
            _v2_parse_when_v2(
                pe["terminal"], pf + ".terminal", defs, frame, stats, 1, True, True, mode=mode
            )
        if "maxLines" in pe:
            n = require_i64(pe["maxLines"], pf + ".maxLines")
            if n < 1 or n > V2_MAX_CONTINUATION:
                raise RuleError("invalid_json", pf + ".maxLines", "maxLines must be 1..8")
        out_base = "string"
    elif kind == "dotTwo":
        if sb != "string":
            raise RuleError("invalid_json", sf, "dotTwo requires string source")
        if pv is not None:
            pe = require_object(pv, pf, "params must be object")
            check_unknown_keys(pe, ("signed",), pf)
            if "signed" in pe:
                require_bool(pe["signed"], pf + ".signed")
        out_base = "amountCents"
    elif kind == "builtinMoney":
        if sb != ("array", "string"):
            raise RuleError("invalid_json", sf, "builtinMoney requires array<string>")
        if pv is not None:
            pe = require_object(pv, pf, "params must be object")
            check_unknown_keys(
                pe,
                ("priorityLabels", "amountLabels", "orderHints", "payContext", "maxAbsCents"),
                pf,
            )
            for key in ("priorityLabels", "amountLabels", "orderHints", "payContext"):
                if key in pe:
                    _v2_parse_string_list_or_ref(pe[key], pf + "." + key, defs, 1, 2000)
            if "maxAbsCents" in pe:
                require_i64(pe["maxAbsCents"], pf + ".maxAbsCents")
        out_base = "amountCents"
    elif kind == "notificationAmount":
        if sb != ("array", "string"):
            raise RuleError("invalid_json", sf, "notificationAmount requires array<string>")
        _v2_check_empty_params(entries, pf)
        out_base = "amountCents"
    elif kind == "ocrSignedAmount":
        if sb != "string":
            raise RuleError("invalid_json", sf, "ocrSignedAmount requires string source")
        _v2_check_empty_params(entries, pf)
        out_base = ("record", "ocrSignedAmount")
    elif kind == "standaloneAmount":
        if mode != "ocr":
            raise RuleError("invalid_json", kf, "standaloneAmount is only allowed in ocr mode")
        if sb != ("array", ("record", "ocrLine")) and sb != ("record", "orderedLines"):
            raise RuleError(
                "invalid_json", sf, "standaloneAmount requires ocr.lines or orderedLines source"
            )
        if pv is not None:
            pe = require_object(pv, pf, "params must be object")
            check_unknown_keys(pe, V2_STANDALONE_AMOUNT_PARAM_KEYS, pf)
            if "excludePairs" in pe:
                _v2_parse_ocr_pairs(
                    pe["excludePairs"],
                    pf + ".excludePairs",
                    frame,
                    max_items=V2_MAX_STANDALONE_EXCLUDE_PAIRS,
                )
            if "contextAnchors" in pe:
                _v2_parse_standalone_context_anchors(
                    pe["contextAnchors"], pf + ".contextAnchors", defs
                )
        out_base = ("record", "ocrSignedAmount")
    elif kind == "groupTotal":
        if sb != "string":
            raise RuleError("invalid_json", sf, "groupTotal requires string source")
        pe = require_object(pv, pf, "params must be object")
        check_unknown_keys(pe, ("marker",), pf)
        if "marker" not in pe:
            raise RuleError("invalid_json", pf + ".marker", "missing marker")
        check_original_string_range(pe["marker"], pf + ".marker", 1, 4096)
        out_base = ("record", "groupTotal")
    elif kind == "merchantGuess":
        if sb != ("array", "string"):
            raise RuleError("invalid_json", sf, "merchantGuess requires array<string>")
        if pv is not None:
            pe = require_object(pv, pf, "params must be object")
            check_unknown_keys(pe, ("accountName",), pf)
            if "accountName" in pe:
                ab, _ = _v2_resolve_value_src(pe["accountName"], frame, pf + ".accountName")
                if ab != "string":
                    raise RuleError("invalid_json", pf + ".accountName", "must be string")
        out_base = "string"
    elif kind == "packetSender":
        if sb != ("array", "string"):
            raise RuleError("invalid_json", sf, "packetSender requires array<string>")
        _v2_check_empty_params(entries, pf)
        out_base = "string"
    elif kind == "unionpaySplitNode":
        if sb != "string":
            raise RuleError("invalid_json", sf, "unionpaySplitNode requires string source")
        if pv is not None:
            pe = require_object(pv, pf, "params must be object")
            check_unknown_keys(pe, ("state",), pf)
            if "state" in pe:
                stb, _ = _v2_resolve_value_src(pe["state"], frame, pf + ".state")
                if stb != ("record", "unionpayState"):
                    raise RuleError("invalid_json", pf + ".state", "must be unionpayState")
        out_base = ("record", "unionpayState")
    elif kind == "pddSplitPay":
        if sb != ("array", "string"):
            raise RuleError("invalid_json", sf, "pddSplitPay requires array<string>")
        pe = require_object(pv, pf, "params must be object")
        check_unknown_keys(pe, ("labelIndex",), pf)
        if "labelIndex" not in pe:
            raise RuleError("invalid_json", pf + ".labelIndex", "missing labelIndex")
        _v2_parse_index_or_var(pe["labelIndex"], pf + ".labelIndex", frame)
        out_base = ("record", "pddSplitPay")
    elif kind == "categoryFor":
        if sb != "string":
            raise RuleError("invalid_json", sf, "categoryFor requires string source")
        pe = require_object(pv, pf, "params must be object")
        check_unknown_keys(pe, ("kind", "hour", "incoming"), pf)
        if "kind" not in pe or jstr(pe["kind"]) not in ("expense", "income", "transfer", "borrow"):
            raise RuleError("invalid_json", pf + ".kind", "invalid categoryFor kind")
        if "hour" in pe:
            hs = jstr(pe["hour"])
            if hs != "event.hour":
                hb, _ = _v2_resolve_value_src(pe["hour"], frame, pf + ".hour")
                if hb != "int":
                    raise RuleError("invalid_json", pf + ".hour", "hour must be int")
        if "incoming" in pe:
            require_bool(pe["incoming"], pf + ".incoming")
        out_base = "string"
    else:
        raise RuleError("invalid_json", kf, "unknown or missing extract kind")

    if "onMultiple" in entries:
        om = jstr(entries["onMultiple"])
        if kind == "standaloneAmount":
            if om != "reject":
                raise RuleError(
                    "invalid_json",
                    base + ".onMultiple",
                    "standaloneAmount only allows onMultiple=reject",
                )
        elif om not in ("first", "last", "allSame", "reject"):
            raise RuleError("invalid_json", base + ".onMultiple", "invalid onMultiple")
    req, on_m = _v2_check_on_missing(entries, base)
    frame[as_name] = (out_base, not (req is True or on_m == "reject"))


def _v2_step_map(entries, base, defs, frame, mode=None):
    check_unknown_keys(entries, V2_MAP_STEP_KEYS, base)
    as_name = _v2_require_var(entries, "as", base + ".as")
    has_table = "table" in entries
    has_by_hour = "byHour" in entries
    sf = base + ".source"
    is_lit = jstr(entries.get("source")) == "literal"
    if has_table and "source" not in entries:
        raise RuleError("invalid_json", sf, "map with table requires source")
    if "source" in entries:
        if is_lit:
            if "value" not in entries:
                raise RuleError("invalid_json", base + ".value", "missing value")
            if has_table:
                check_original_string_range(entries["value"], base + ".value", 0, 4096)
            else:
                require_i64(entries["value"], base + ".value")
        else:
            sb, _ = _v2_source_type(entries["source"], sf, defs, frame, False, mode=mode)
            if has_table:
                if sb != "string":
                    raise RuleError("invalid_json", sf, "map table requires string source")
            elif has_by_hour and sb != "int":
                raise RuleError("invalid_json", sf, "map byHour requires int source")
            if "value" in entries:
                raise RuleError("invalid_json", base + ".value", "value only allowed for literal")
    elif "value" in entries:
        raise RuleError("invalid_json", base + ".value", "value only allowed for literal")

    if has_table:
        tv = entries["table"]
        if isinstance(tv, str):
            if tv not in defs["tables"]:
                raise RuleError("invalid_json", base + ".table", "undefined defs.tables key")
        else:
            _v2_parse_table(tv, base + ".table", False)

    if has_by_hour:
        bf = base + ".byHour"
        arr = entries["byHour"]
        if not isinstance(arr, list) or len(arr) == 0 or len(arr) > V2_MAX_BY_HOUR:
            raise RuleError("invalid_json", bf, "byHour length out of range")
        covered = [False] * 24
        for i, item in enumerate(arr):
            ib = "%s[%d]" % (bf, i)
            ie = require_object(item, ib, "byHour entry must be object")
            check_unknown_keys(ie, V2_BY_HOUR_KEYS, ib)
            if "from" not in ie:
                raise RuleError("invalid_json", ib + ".from", "missing from")
            fr = require_i64(ie["from"], ib + ".from")
            if "to" not in ie:
                raise RuleError("invalid_json", ib + ".to", "missing to")
            to = require_i64(ie["to"], ib + ".to")
            if fr < 0 or fr > 23 or to < 0 or to > 23 or fr > to:
                raise RuleError("invalid_json", ib, "invalid byHour range")
            for h in range(fr, to + 1):
                if covered[h]:
                    raise RuleError("invalid_json", ib, "overlapping byHour range")
                covered[h] = True
            if "value" not in ie:
                raise RuleError("invalid_json", ib + ".value", "missing value")
            check_original_string_range(ie["value"], ib + ".value", 0, 4096)

    if "byHourMode" in entries:
        if jstr(entries["byHourMode"]) not in ("fallback", "override"):
            raise RuleError("invalid_json", base + ".byHourMode", "invalid byHourMode")
    _v2_check_trim(entries, base + ".trim")
    req, on_m = _v2_check_on_missing(entries, base)
    if not has_table and not has_by_hour:
        raise RuleError("invalid_json", base, "map requires table or byHour")
    frame[as_name] = ("string", not (req is True or on_m == "reject"))


def _v2_step_direction(entries, base, mode, defs, frame):
    check_unknown_keys(entries, V2_DIRECTION_STEP_KEYS, base)
    as_name = _v2_require_var(entries, "as", base + ".as")
    stf = base + ".strategy"
    strategy = jstr(entries.get("strategy"))
    if strategy not in ("sign", "tokenScan", "fixed", "page", "ocr"):
        raise RuleError("invalid_json", stf, "invalid or missing direction strategy")
    if strategy == "ocr" and mode != "ocr":
        raise RuleError("invalid_json", stf, "ocr strategy only allowed in ocr mode")

    def forbid_field(k):
        if k in entries:
            raise RuleError("invalid_json", base + "." + k, "field not allowed for strategy")

    # Strict fixed field order with per-strategy required/forbid short-circuit:
    # target -> source -> tokens -> skipLabels -> skipValuesOfLabels -> skipNodes -> conflict -> onMissing -> default
    if strategy == "fixed":
        tf = base + ".target"
        if "target" not in entries:
            raise RuleError("invalid_json", tf, "fixed requires target")
        if jstr(entries["target"]) not in ("expense", "income", "transfer"):
            raise RuleError("invalid_json", tf, "invalid target")
    else:
        forbid_field("target")

    if strategy == "sign":
        sf = base + ".source"
        if "source" not in entries:
            raise RuleError("invalid_json", sf, "sign requires source")
        src_base, _ = _v2_source_type(entries["source"], sf, defs, frame, False, mode=mode)
        if src_base != "string":
            raise RuleError("invalid_json", sf, "sign requires string source")
    elif strategy == "tokenScan":
        sf = base + ".source"
        if "source" not in entries:
            raise RuleError("invalid_json", sf, "tokenScan requires source")
        src_base, _ = _v2_source_type(entries["source"], sf, defs, frame, False, mode=mode)
        if src_base != ("array", "string"):
            raise RuleError("invalid_json", sf, "tokenScan requires array<string>")
    elif strategy in ("fixed", "page"):
        forbid_field("source")
    elif strategy == "ocr":
        if "source" in entries:
            sf = base + ".source"
            src_base, _ = _v2_source_type(entries["source"], sf, defs, frame, False, mode=mode)
            if src_base != "string":
                raise RuleError("invalid_json", sf, "ocr direction source must be string")

    if strategy == "tokenScan":
        tkf = base + ".tokens"
        if "tokens" not in entries:
            raise RuleError("invalid_json", tkf, "tokenScan requires tokens")
        tke = require_object(entries["tokens"], tkf, "tokens must be object")
        check_unknown_keys(tke, V2_DIRECTION_TOKEN_KEYS, tkf)
        any_non_empty = False
        for key in V2_DIRECTION_TOKEN_KEYS:
            if key in tke:
                kf = tkf + "." + key
                val = tke[key]
                if isinstance(val, str):
                    if val not in defs["tables"]:
                        raise RuleError("invalid_json", kf, "undefined defs.tables key")
                    any_non_empty = True
                elif isinstance(val, list):
                    if len(val) > V2_MAX_TABLE_ENTRIES:
                        raise RuleError("invalid_json", kf, "tokens array too long")
                    for i, item in enumerate(val):
                        check_original_string_range(item, "%s[%d]" % (kf, i), 1, 4096)
                    if len(val) > 0:
                        any_non_empty = True
                else:
                    raise RuleError("invalid_json", kf, "expected array or table ref")
        if not any_non_empty:
            raise RuleError("invalid_json", tkf, "tokens must have at least one non-empty list")
    else:
        forbid_field("tokens")

    if strategy == "tokenScan":
        if "skipLabels" in entries:
            _v2_parse_string_list_or_ref(entries["skipLabels"], base + ".skipLabels", defs, 0, V2_MAX_DIR_SKIP)
        if "skipValuesOfLabels" in entries:
            require_bool(entries["skipValuesOfLabels"], base + ".skipValuesOfLabels")
        if "skipNodes" in entries:
            _v2_parse_string_list_or_ref(entries["skipNodes"], base + ".skipNodes", defs, 0, V2_MAX_DIR_SKIP)
        if "conflict" in entries:
            if jstr(entries["conflict"]) not in ("reject", "first", "last"):
                raise RuleError("invalid_json", base + ".conflict", "invalid conflict")
    else:
        forbid_field("skipLabels")
        forbid_field("skipValuesOfLabels")
        forbid_field("skipNodes")
        forbid_field("conflict")

    on_m = None
    if "onMissing" in entries:
        s = jstr(entries["onMissing"])
        if s not in ("reject", "default"):
            raise RuleError("invalid_json", base + ".onMissing", "invalid direction onMissing")
        on_m = s
    if "default" in entries:
        if jstr(entries["default"]) not in ("expense", "income", "transfer"):
            raise RuleError("invalid_json", base + ".default", "invalid direction default")
    if on_m == "default" and "default" not in entries:
        raise RuleError("invalid_json", base + ".default", "default required when onMissing=default")
    frame[as_name] = ("string", False)


def _v2_step_time(entries, base, mode, defs, frame):
    check_unknown_keys(entries, V2_TIME_STEP_KEYS, base)
    as_name = _v2_require_var(entries, "as", base + ".as")
    sf = base + ".source"
    if "source" not in entries:
        raise RuleError("invalid_json", sf, "missing time source")
    sb, _ = _v2_source_type(entries["source"], sf, defs, frame, False, mode=mode)
    if sb not in ("string", "int", ("array", "string"), ("array", ("record", "ocrLine"))):
        raise RuleError("invalid_json", sf, "incompatible time source type")
    kf = base + ".kind"
    if jstr(entries.get("kind")) not in ("epochMs", "v1DateTime", "builtinPage", "englishOcrTime", "now"):
        raise RuleError("invalid_json", kf, "invalid or missing time kind")
    if "labels" in entries:
        _v2_parse_string_list_or_ref(entries["labels"], base + ".labels", defs, 1, 2000)
    if "fallback" in entries:
        fb = jstr(entries["fallback"])
        if fb not in ("now", "none", "reject"):
            raise RuleError("invalid_json", base + ".fallback", "invalid time fallback")
        if mode == "ocr" and fb != "reject":
            raise RuleError("invalid_json", base + ".fallback", "ocr time fallback must be reject")
    if "stale" in entries:
        stf = base + ".stale"
        ste = require_object(entries["stale"], stf, "stale must be object")
        check_unknown_keys(ste, V2_TIME_STALE_KEYS, stf)
        if "maxAgeMs" not in ste:
            raise RuleError("invalid_json", stf + ".maxAgeMs", "missing maxAgeMs")
        require_nonneg_i64(ste["maxAgeMs"], stf + ".maxAgeMs")
        if "onStale" in ste and jstr(ste["onStale"]) not in ("reject", "clear"):
            raise RuleError("invalid_json", stf + ".onStale", "invalid onStale")
        if "onlyIfTimePresent" in ste:
            require_bool(ste["onlyIfTimePresent"], stf + ".onlyIfTimePresent")
    req, on_m = _v2_check_on_missing(entries, base)
    frame[as_name] = (("record", "timeValue"), not (req is True or on_m == "reject"))


def _v2_step_ocr(entries, base, mode, defs, frame, stats):
    check_unknown_keys(entries, V2_OCR_STEP_KEYS, base)
    if mode != "ocr":
        raise RuleError("invalid_json", base, "ocr step only allowed in ocr mode")
    as_name = _v2_require_var(entries, "as", base + ".as")
    af = base + ".action"
    action = jstr(entries.get("action"))
    if action == "orderLines":
        for k in ("template", "pairs", "terminal"):
            if k in entries:
                raise RuleError("invalid_json", base + "." + k, "field not allowed for orderLines")
        frame[as_name] = (("record", "orderedLines"), False)
    elif action == "classifyCurrency":
        tf = base + ".template"
        if "template" not in entries:
            raise RuleError("invalid_json", tf, "classifyCurrency requires explicit template")
        tv = entries["template"]
        if tv is not None and not (isinstance(tv, str) and tv in V2_ISO_4217_ACTIVE):
            raise RuleError("invalid_json", tf, "template must be active ISO-4217 code or null")
        if "lines" in entries:
            lb, _ = _v2_source_type(entries["lines"], base + ".lines", defs, frame, False, mode=mode)
            if lb != ("array", ("record", "ocrLine")) and lb != ("record", "orderedLines"):
                raise RuleError("invalid_json", base + ".lines", "invalid ocr lines source")
        if "pairs" in entries:
            _v2_parse_ocr_pairs(entries["pairs"], base + ".pairs", frame, max_items=None)
        if "terminal" in entries:
            raise RuleError("invalid_json", base + ".terminal", "terminal only for continuation")
        stats["classify_vars"].append(as_name)
        frame[as_name] = ("string", False)
    elif action in ("sameRowRight", "nextLineBelow"):
        for k in ("template", "pairs"):
            if k in entries:
                raise RuleError("invalid_json", base + "." + k, "field not allowed for action")
        if "ref" not in entries:
            raise RuleError("invalid_json", base + ".ref", "missing ref")
        _v2_parse_ocr_ref(entries["ref"], base + ".ref", frame)
        if "terminal" in entries:
            raise RuleError("invalid_json", base + ".terminal", "terminal only for continuation")
        frame[as_name] = ("string", True)
    elif action == "continuation":
        for k in ("template", "pairs"):
            if k in entries:
                raise RuleError("invalid_json", base + "." + k, "field not allowed for continuation")
        if "ref" not in entries:
            raise RuleError("invalid_json", base + ".ref", "missing ref")
        _v2_parse_ocr_ref(entries["ref"], base + ".ref", frame)
        if "terminal" in entries:
            _v2_parse_when_v2(
                entries["terminal"], base + ".terminal", defs, frame, stats, 1, True, True, mode=mode
            )
        frame[as_name] = ("string", True)
    else:
        raise RuleError("invalid_json", af, "invalid or missing ocr action")


def _v2_parse_ocr_pairs(arr, pf, frame, max_items=None):
    if not isinstance(arr, list):
        raise RuleError("invalid_json", pf, "pairs must be array")
    if max_items is not None and len(arr) > max_items:
        raise RuleError("invalid_json", pf, "too many excludePairs")
    for i, item in enumerate(arr):
        ib = "%s[%d]" % (pf, i)
        ie = require_object(item, ib, "ocr pair must be object")
        check_unknown_keys(ie, V2_OCR_PAIR_KEYS, ib)
        if "field" not in ie or jstr(ie["field"]) not in (
            "amount", "merchant", "remark", "status", "account", "time", "orderId"
        ):
            raise RuleError("invalid_json", ib + ".field", "invalid ocr pair field")
        if "labelLine" not in ie:
            raise RuleError("invalid_json", ib + ".labelLine", "missing labelLine")
        _v2_parse_index_or_var(ie["labelLine"], ib + ".labelLine", frame)
        vlf = ib + ".valueLines"
        if "valueLines" not in ie:
            raise RuleError("invalid_json", vlf, "missing valueLines")
        vlv = ie["valueLines"]
        if isinstance(vlv, list):
            for vi, x in enumerate(vlv):
                require_nonneg_i64(x, "%s[%d]" % (vlf, vi))
        else:
            vb, _ = _v2_resolve_value_src(vlv, frame, vlf)
            if vb != "int" and vb != ("array", "int"):
                raise RuleError("invalid_json", vlf, "invalid valueLines type")


def _v2_parse_standalone_context_anchors(value, field, defs):
    if isinstance(value, dict):
        check_unknown_keys(value, ("valueRef",), field)
        key = jstr(value.get("valueRef"))
        if key is None or defs["values"].get(key) != "stringArray":
            raise RuleError(
                "invalid_json",
                field + ".valueRef",
                "valueRef must refer to string array in defs.values",
            )
        arr = defs["value_raw"].get(key)
        if not isinstance(arr, list):
            raise RuleError(
                "invalid_json",
                field + ".valueRef",
                "valueRef must refer to string array in defs.values",
            )
    elif isinstance(value, list):
        arr = value
    else:
        raise RuleError("invalid_json", field, "expected string array or valueRef")
    if len(arr) > V2_MAX_STANDALONE_CONTEXT_ANCHORS:
        raise RuleError("invalid_json", field, "too many contextAnchors")
    for i, item in enumerate(arr):
        check_original_string_range(
            item, "%s[%d]" % (field, i), 1, V2_MAX_STANDALONE_ANCHOR_SCALARS
        )


def _v2_step_validate(entries, base, defs, frame, stats, mode=None):
    check_unknown_keys(entries, V2_VALIDATE_STEP_KEYS, base)
    cf = base + ".checks"
    checks = entries.get("checks")
    if not isinstance(checks, list) or len(checks) == 0 or len(checks) > V2_MAX_VALIDATE_CHECKS:
        raise RuleError("invalid_json", cf, "checks length out of range")
    for i, chk in enumerate(checks):
        cb = "%s[%d]" % (cf, i)
        stats["checks"] += 1
        if stats["checks"] > V2_MAX_VALIDATE_CHECKS:
            raise RuleError("invalid_json", cb, "too many validate checks in rule")
        ce = require_object(chk, cb, "check must be object")
        check_unknown_keys(ce, V2_VALIDATE_CHECK_ALL_KEYS, cb)
        kind = jstr(ce.get("kind"))
        if kind == "required":
            check_unknown_keys(ce, ("kind", "ref"), cb)
            if "ref" not in ce or not isinstance(ce["ref"], str):
                raise RuleError("invalid_json", cb + ".ref", "invalid ref")
            _v2_resolve_path_str(ce["ref"], frame, cb + ".ref")
        elif kind == "equals":
            check_unknown_keys(ce, ("kind", "left", "right"), cb)
            if "left" not in ce or not isinstance(ce["left"], str):
                raise RuleError("invalid_json", cb + ".left", "invalid left")
            lb, _ = _v2_resolve_path_str(ce["left"], frame, cb + ".left")
            rf = cb + ".right"
            if "right" not in ce:
                raise RuleError("invalid_json", rf, "missing right")
            rv = ce["right"]
            if isinstance(rv, dict):
                check_unknown_keys(rv, ("ref",), rf)
                rs = jstr(rv.get("ref"))
                if rs is None:
                    raise RuleError("invalid_json", rf, "expected ref")
                rb, _ = _v2_resolve_path_str(rs, frame, rf + ".ref")
                if lb != rb:
                    raise RuleError("invalid_json", rf + ".ref", "equals operand types incompatible")
            elif isinstance(rv, str):
                check_original_string_range(rv, rf, 0, 4096)
                if lb != "string":
                    raise RuleError("invalid_json", rf, "equals string literal requires string left")
            elif isinstance(rv, bool):
                if lb != "bool":
                    raise RuleError("invalid_json", rf, "equals bool literal requires bool left")
            elif ji64(rv) is not None:
                if lb not in ("int", "amountCents"):
                    raise RuleError("invalid_json", rf, "equals int literal requires int or amountCents left")
            else:
                raise RuleError("invalid_json", rf, "invalid equals.right")
        elif kind == "allSame":
            check_unknown_keys(ce, ("kind", "ref", "field", "requireNonEmpty"), cb)
            if "ref" not in ce or not isinstance(ce["ref"], str):
                raise RuleError("invalid_json", cb + ".ref", "invalid ref")
            rb, _ = _v2_resolve_path_str(ce["ref"], frame, cb + ".ref")
            if not _v2_is_array(rb):
                raise RuleError("invalid_json", cb + ".ref", "allSame requires array")
            if "field" in ce:
                ff = cb + ".field"
                fs = jstr(ce["field"])
                if fs is None or not _v2_is_record(rb[1]) or fs not in V2_RECORD_FIELDS[rb[1][1]]:
                    raise RuleError("invalid_json", ff, "invalid or unknown record field")
            if "requireNonEmpty" in ce:
                require_bool(ce["requireNonEmpty"], cb + ".requireNonEmpty")
        elif kind == "unique":
            check_unknown_keys(ce, ("kind", "ref"), cb)
            if "ref" not in ce or not isinstance(ce["ref"], str):
                raise RuleError("invalid_json", cb + ".ref", "invalid ref")
            rb, _ = _v2_resolve_path_str(ce["ref"], frame, cb + ".ref")
            if not _v2_is_array(rb):
                raise RuleError("invalid_json", cb + ".ref", "unique requires array")
        elif kind == "countEq":
            check_unknown_keys(ce, ("kind", "ref", "value"), cb)
            if "ref" not in ce or not isinstance(ce["ref"], str):
                raise RuleError("invalid_json", cb + ".ref", "invalid ref")
            rb, _ = _v2_resolve_path_str(ce["ref"], frame, cb + ".ref")
            if not _v2_is_array(rb):
                raise RuleError("invalid_json", cb + ".ref", "countEq requires array")
            if "value" not in ce:
                raise RuleError("invalid_json", cb + ".value", "missing value")
            require_nonneg_i64(ce["value"], cb + ".value")
        elif kind in ("min", "max"):
            check_unknown_keys(ce, ("kind", "ref", "value"), cb)
            if "ref" not in ce or not isinstance(ce["ref"], str):
                raise RuleError("invalid_json", cb + ".ref", "invalid ref")
            rb, _ = _v2_resolve_path_str(ce["ref"], frame, cb + ".ref")
            if rb not in ("int", "amountCents"):
                raise RuleError("invalid_json", cb + ".ref", "min/max requires int or amountCents")
            if "value" not in ce:
                raise RuleError("invalid_json", cb + ".value", "missing value")
            require_i64(ce["value"], cb + ".value")
        elif kind in ("present", "absent"):
            check_unknown_keys(ce, ("kind", "cond"), cb)
            if "cond" not in ce:
                raise RuleError("invalid_json", cb + ".cond", "missing cond")
            _v2_parse_when_root(ce["cond"], cb + ".cond", defs, frame, stats, mode=mode)
        elif kind == "match":
            check_unknown_keys(ce, ("kind", "ref", "values"), cb)
            if "ref" not in ce or not isinstance(ce["ref"], str):
                raise RuleError("invalid_json", cb + ".ref", "invalid ref")
            rb, _ = _v2_resolve_path_str(ce["ref"], frame, cb + ".ref")
            vf = cb + ".values"
            if "values" not in ce:
                raise RuleError("invalid_json", vf, "missing values")
            vv = ce["values"]
            if isinstance(vv, dict):
                check_unknown_keys(vv, ("valueRef",), vf)
                k = jstr(vv.get("valueRef"))
                vk = defs["values"].get(k) if k is not None else None
                if vk == "stringArray":
                    if rb != "string":
                        raise RuleError("invalid_json", vf + ".valueRef", "match string valueRef requires string ref")
                elif vk == "intArray":
                    if rb not in ("int", "amountCents"):
                        raise RuleError("invalid_json", vf + ".valueRef", "match int valueRef requires int or amountCents ref")
                else:
                    raise RuleError("invalid_json", vf + ".valueRef", "must refer to array")
            elif isinstance(vv, list) and 1 <= len(vv) <= 2000:
                for vi, item in enumerate(vv):
                    if isinstance(item, str):
                        check_original_string_range(item, "%s[%d]" % (vf, vi), 0, 4096)
                        if rb != "string":
                            raise RuleError("invalid_json", "%s[%d]" % (vf, vi), "match string value requires string ref")
                    elif ji64(item) is not None:
                        if rb not in ("int", "amountCents"):
                            raise RuleError("invalid_json", "%s[%d]" % (vf, vi), "match int value requires int or amountCents ref")
                    else:
                        raise RuleError("invalid_json", "%s[%d]" % (vf, vi), "must be string or int")
            else:
                raise RuleError("invalid_json", vf, "invalid match values")
        else:
            raise RuleError("invalid_json", cb + ".kind", "invalid or missing check kind")
    if "onFail" in entries and jstr(entries["onFail"]) not in ("continue", "stop"):
        raise RuleError("invalid_json", base + ".onFail", "invalid onFail")
    if "reason" in entries:
        check_original_string_range(entries["reason"], base + ".reason", 0, 4096)


def _v2_parse_emit_template_or_ref(value, field, defs, frame):
    if isinstance(value, dict):
        check_unknown_keys(value, ("templateRef",), field)
        key = jstr(value.get("templateRef"))
        if key is None or key not in defs["templates"]:
            raise RuleError("invalid_json", field + ".templateRef", "undefined defs.templates key")
        raw = defs["templates"][key]
    elif isinstance(value, str):
        raw = value
    else:
        raise RuleError("invalid_json", field, "expected template string or {templateRef}")
    phs, _ = _v2_parse_template(raw, field)
    for parsed, _opt in phs:
        base, _ = _v2_resolve_path(parsed, frame, field)
        if not _v2_can_interp(base):
            raise RuleError("invalid_json", field, "cannot interpolate bool/array/record")


def _v2_parse_emit(value, base, mode, pack_id, pkg_names, scene, rule_id, defs, frame, stats):
    entries = require_object(value, base, "emit must be object")
    check_unknown_keys(entries, V2_EMIT_KEYS, base)
    tf = base + ".type"
    if "type" not in entries or jstr(entries["type"]) not in ("expense", "income", "transfer"):
        raise RuleError("invalid_json", tf, "emit type must be literal kind")
    # Fixed field order: type -> amount -> currency -> time -> timeFallback -> merchant -> note -> accountFrom -> accountTo -> orderId -> categoryHint -> pageKind -> sourcePolicy -> empty -> fallbacks
    empty_is_true = entries.get("empty") is True
    af = base + ".amount"
    if "amount" in entries:
        phs, is_single = _v2_parse_template(entries["amount"], af)
        if not is_single:
            raise RuleError("invalid_json", af, "emit.amount must be single amountCents placeholder")
        ab, _ = _v2_resolve_path(phs[0][0], frame, af)
        if ab != "amountCents":
            raise RuleError("invalid_json", af, "emit.amount must have type amountCents")
    elif not empty_is_true:
        raise RuleError("invalid_json", af, "missing emit amount")
    if "currency" in entries:
        cf = base + ".currency"
        raw = jstr(entries["currency"])
        if raw is None:
            raise RuleError("invalid_json", cf, "currency must be string")
        phs, is_single = _v2_parse_template(raw, cf)
        if not phs:
            if mode == "ocr" and raw not in V2_ISO_4217_ACTIVE:
                raise RuleError("invalid_json", cf, "currency literal must be active ISO-4217 code")
        else:
            if not is_single:
                raise RuleError("invalid_json", cf, "currency template must be single placeholder")
            cb, _ = _v2_resolve_path(phs[0][0], frame, cf)
            if cb != "string":
                raise RuleError("invalid_json", cf, "currency placeholder must be string")
    if "time" in entries:
        tmf = base + ".time"
        phs, is_single = _v2_parse_template(entries["time"], tmf)
        if not is_single:
            raise RuleError("invalid_json", tmf, "emit.time must be single placeholder")
        tb, _ = _v2_resolve_path(phs[0][0], frame, tmf)
        if tb not in ("int", "string"):
            raise RuleError("invalid_json", tmf, "emit.time placeholder must be int or string")
    if "timeFallback" in entries:
        tff = base + ".timeFallback"
        s = jstr(entries["timeFallback"])
        if s not in ("now", "reject"):
            raise RuleError("invalid_json", tff, "invalid timeFallback")
        if mode == "ocr" and s != "reject":
            raise RuleError("invalid_json", tff, "ocr emit.timeFallback must be reject")
    for key in ("merchant", "note", "accountFrom", "accountTo", "orderId", "categoryHint"):
        if key in entries:
            _v2_parse_emit_template_or_ref(entries[key], base + "." + key, defs, frame)
    if "pageKind" in entries:
        if jstr(entries["pageKind"]) not in PAGE_KINDS:
            raise RuleError("invalid_json", base + ".pageKind", "invalid pageKind")
    if "sourcePolicy" in entries:
        spf = base + ".sourcePolicy"
        sp = jstr(entries["sourcePolicy"])
        if sp == "default":
            pass
        elif sp == "redPacketIn":
            ok = (
                pack_id == V2_OFFICIAL_PACK_ID
                and mode == "a11y"
                and pkg_names == ["com.tencent.mm"]
                and scene == "wechat.red_packet_receive"
                and rule_id == "wechat.a11y.red_packet_receive"
            )
            if not ok:
                raise RuleError("invalid_json", spf, "redPacketIn restricted to official wechat rule")
        elif sp == "redPacketOut":
            ok = (
                pack_id == V2_OFFICIAL_PACK_ID
                and mode == "a11y"
                and pkg_names == ["com.tencent.mm"]
                and scene == "wechat.red_packet_send"
                and rule_id == "wechat.a11y.red_packet_send"
            )
            if not ok:
                raise RuleError("invalid_json", spf, "redPacketOut restricted to official wechat rule")
        else:
            raise RuleError("invalid_json", spf, "invalid sourcePolicy")
    is_empty = False
    if "empty" in entries:
        is_empty = require_bool(entries["empty"], base + ".empty")
    if "fallbacks" in entries:
        fbf = base + ".fallbacks"
        fbe = require_object(entries["fallbacks"], fbf, "fallbacks must be object")
        check_unknown_keys(fbe, V2_FALLBACKS_KEYS, fbf)
        for key in V2_FALLBACKS_KEYS:
            if key in fbe:
                af2 = fbf + "." + key
                arr = fbe[key]
                if not isinstance(arr, list) or len(arr) == 0:
                    raise RuleError("invalid_json", af2, "fallback list must be non-empty array")
                for i, item in enumerate(arr):
                    iff = "%s[%d]" % (af2, i)
                    ps = jstr(item)
                    if ps is None:
                        raise RuleError("invalid_json", iff, "fallback path must be string")
                    fb_base, _ = _v2_resolve_path_str(ps, frame, iff)
                    if fb_base != "string":
                        raise RuleError("invalid_json", iff, "fallback path must resolve to string")

    # Cross-field checks: empty vs amount; OCR currency binding and timeFallback are not waived by empty
    if is_empty:
        if "amount" in entries:
            raise RuleError("invalid_json", af, "emit.amount forbidden when empty=true")
    elif "amount" not in entries:
        raise RuleError("invalid_json", af, "missing emit amount")
    if mode == "ocr" and "currency" not in entries and len(stats["classify_vars"]) != 1:
        raise RuleError(
            "invalid_json",
            base + ".currency",
            "ocr rule omitting currency requires exactly one classifyCurrency step",
        )
    if mode == "ocr" and "timeFallback" not in entries:
        raise RuleError("invalid_json", base + ".timeFallback", "ocr rule must set timeFallback=reject")


def compile_v2_pack(root):
    """Validate and compile a strict JSON AST under rule-pack-v2 rules."""
    check_no_controls(root, "")
    root_entries = require_object(root, "", "root must be object")

    if "schema" not in root_entries:
        raise RuleError("invalid_json", "schema", "missing schema")
    schema_val = ji64(root_entries["schema"])
    if schema_val is None:
        raise RuleError("invalid_json", "schema", "schema must be integer")
    if schema_val != 2:
        raise RuleError("unsupported_schema", "schema", "schema must be 2")
    check_unknown_keys(root_entries, V2_TOP_KEYS, "")

    if "id" not in root_entries:
        raise RuleError("invalid_json", "id", "missing id")
    pack_id = jstr(root_entries["id"])
    if pack_id is None or not valid_pack_id(pack_id):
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
        raise RuleError("min_engine_required", "minEngine", "missing minEngine")
    min_engine_i64 = require_i64(root_entries["minEngine"], "minEngine")
    if min_engine_i64 < 0:
        raise RuleError("invalid_json", "minEngine", "minEngine must be non-negative")
    if min_engine_i64 < V2_ENGINE:
        raise RuleError("min_engine_required", "minEngine", "minEngine must be >= 2")
    if min_engine_i64 > V2_ENGINE:
        raise RuleError("min_engine_too_new", "minEngine", "minEngine too new")

    if "defs" in root_entries:
        defs = _v2_parse_defs(root_entries["defs"], "defs")
    else:
        defs = {"tables": {}, "values": {}, "value_raw": {}, "selectors": {}, "templates": {}}

    if "apps" not in root_entries:
        raise RuleError("invalid_json", "apps", "missing apps")
    apps_val = root_entries["apps"]
    if not isinstance(apps_val, list):
        raise RuleError("invalid_json", "apps", "apps must be array")
    if len(apps_val) == 0:
        raise RuleError("invalid_json", "apps", "apps empty")

    declared_scenes = set()
    rule_ids = set()
    total_rules = 0
    unique_packages = set()
    apps_out = []
    for app_index, app_val in enumerate(apps_val):
        if app_index >= MAX_APPS_PER_PACK:
            raise RuleError("too_many_rules", "apps[%d]" % app_index, "too many apps")
        base = "apps[%d]" % app_index
        entries = require_object(app_val, base, "app must be object")
        check_unknown_keys(entries, APP_KEYS, base)
        pkg_f = base + ".packageNames"
        if "packageNames" not in entries:
            raise RuleError("invalid_json", pkg_f, "missing packageNames")
        pkgs = entries["packageNames"]
        if not isinstance(pkgs, list) or len(pkgs) == 0 or len(pkgs) > 20:
            raise RuleError("invalid_json", pkg_f, "packageNames length out of range")
        pkg_names = []
        for item in pkgs:
            spec = jstr(item)
            if spec is None:
                raise RuleError("invalid_json", pkg_f, "packageNames must be strings")
            if not is_allowed_v2_pkg_spec(spec):
                raise RuleError("invalid_json", pkg_f, "packageName not allowed")
            if spec in pkg_names:
                raise RuleError("invalid_json", pkg_f, "duplicate package spec")
            pkg_names.append(spec)
            unique_packages.add(spec)
        sc_f = base + ".scenes"
        if "scenes" not in entries:
            raise RuleError("invalid_scene", sc_f, "missing scenes")
        scenes_val = entries["scenes"]
        if not isinstance(scenes_val, list) or len(scenes_val) == 0 or len(scenes_val) > 100:
            raise RuleError("invalid_scene", sc_f, "scenes length out of range")
        app_scene_ids = set()
        scenes_out = []
        for si, sv in enumerate(scenes_val):
            scene = parse_scene(sv, "%s[%d]" % (sc_f, si), list(declared_scenes))
            if scene["id"] in declared_scenes:
                raise RuleError("invalid_scene", "%s[%d].id" % (sc_f, si), "duplicate scene id")
            declared_scenes.add(scene["id"])
            app_scene_ids.add(scene["id"])
            scenes_out.append(scene)
        rl_f = base + ".rules"
        if "rules" not in entries:
            raise RuleError("invalid_json", rl_f, "missing rules")
        rules_val = entries["rules"]
        if not isinstance(rules_val, list):
            raise RuleError("invalid_json", rl_f, "rules must be array")
        if len(rules_val) == 0:
            raise RuleError("invalid_json", rl_f, "rules must not be empty")
        rules_out = []
        declared_modes = []
        for ri, rv in enumerate(rules_val):
            total_rules += 1
            rb = "%s[%d]" % (rl_f, ri)
            if total_rules > MAX_RULES_PER_PACK:
                raise RuleError("too_many_rules", rb, "too many rules")
            re = require_object(rv, rb, "rule must be object")
            check_unknown_keys(re, V2_RULE_KEYS, rb)
            rid = jstr(re.get("id"))
            if rid is None or not valid_rule_id(rid):
                raise RuleError("invalid_json", rb + ".id", "invalid rule id")
            if rid in rule_ids:
                raise RuleError("invalid_json", rb + ".id", "duplicate rule id")
            rule_ids.add(rid)
            rname = optional_trimmed(re, "name", rb + ".name", 200)
            rmode = jstr(re.get("mode"))
            if rmode not in ("a11y", "notice", "ocr"):
                raise RuleError("invalid_json", rb + ".mode", "invalid mode")
            if rmode not in declared_modes:
                declared_modes.append(rmode)
            rscene = jstr(re.get("scene"))
            if rscene is None or not valid_scene_id(rscene) or rscene not in app_scene_ids:
                raise RuleError("invalid_scene", rb + ".scene", "rule.scene invalid or unresolved")
            if "version" in re:
                parse_version_constraint(re["version"], rb + ".version")
            if "when" not in re:
                raise RuleError("invalid_json", rb + ".when", "missing when")
            frame = {}
            stats = _v2_new_stats()
            _v2_parse_when_root(re["when"], rb + ".when", defs, frame, stats, mode=rmode)
            if "steps" in re:
                _v2_parse_steps(
                    re["steps"], rb + ".steps", rmode, pack_id, pkg_names, rscene, rid, defs, frame, stats, False, 0
                )
            if "emit" not in re:
                raise RuleError("invalid_json", rb + ".emit", "missing emit")
            _v2_parse_emit(
                re["emit"], rb + ".emit", rmode, pack_id, pkg_names, rscene, rid, defs, frame, stats
            )
            if "examples" in re:
                parse_examples(re["examples"], rb + ".examples")
            rules_out.append({"id": rid, "name": rname, "mode": rmode, "scene": rscene})
        for spec in pkg_names:
            for mode in declared_modes:
                if not is_allowed_v2_pkg_spec_for_mode(spec, mode):
                    raise RuleError("invalid_json", pkg_f, "packageName not allowed for mode")
        app_name = optional_trimmed(entries, "name", base + ".name", 200)
        apps_out.append(
            {"package_names": pkg_names, "name": app_name, "scenes": scenes_out, "rules": rules_out}
        )

    if len(unique_packages) > MAX_UNIQUE_PKGS_PER_PACK:
        raise RuleError("invalid_json", "apps", "too many unique package specs")

    if "updateUrl" in root_entries:
        check_url_string(root_entries["updateUrl"], "updateUrl")
    if "checkUpdateUrl" in root_entries:
        check_url_string(root_entries["checkUpdateUrl"], "checkUpdateUrl")
    if "author" in root_entries:
        check_trimmed_string(root_entries["author"], "author", 100)
    if "supportUri" in root_entries:
        check_url_string(root_entries["supportUri"], "supportUri")

    return {
        "schema": 2,
        "id": pack_id,
        "name": name,
        "version": version_i64,
        "min_engine": min_engine_i64,
        "apps": apps_out,
    }


def collect_v2_errors(root, limit=50):
    """Collect independent schema-2 static errors in document order.

    The collector mirrors compile_v2_pack's checks where they are independent
    between fields, apps, scenes and rules. Checks whose inputs depend on an
    earlier failed section are skipped to avoid cascading false reports.
    """
    errors = []
    seen = set()

    def add(code, field, detail):
        if len(errors) >= limit:
            return
        path_value = field if field not in (None, "") else None
        key = (code, path_value, detail)
        if key in seen:
            return
        seen.add(key)
        errors.append({"code": code, "path": path_value, "detail": detail})

    def capture(func):
        try:
            return func(), True
        except RuleError as exc:
            add(exc.code, exc.field, exc.detail)
            return None, False

    try:
        check_no_controls(root, "")
    except RuleError as exc:
        add(exc.code, exc.field, exc.detail)
        return errors
    if not isinstance(root, dict):
        add("invalid_json", "", "root must be object")
        return errors

    if "schema" not in root:
        add("invalid_json", "schema", "missing schema")
        return errors
    schema_val = ji64(root["schema"])
    if schema_val is None:
        add("invalid_json", "schema", "schema must be integer")
        return errors
    if schema_val != 2:
        add("unsupported_schema", "schema", "schema must be 2")
        return errors

    for key in root:
        if key not in V2_TOP_KEYS:
            add("unsupported_rule_feature", join_path("", key), "unknown field")

    pack_id = None
    if "id" not in root:
        add("invalid_json", "id", "missing id")
    else:
        candidate = jstr(root["id"])
        if candidate is None or not valid_pack_id(candidate):
            add("invalid_json", "id", "invalid pack id")
        else:
            pack_id = candidate

    if "name" not in root:
        add("invalid_json", "name", "missing name")
    else:
        capture(lambda: check_trimmed_string(root["name"], "name", 200))

    if "version" not in root:
        add("invalid_json", "version", "missing version")
    else:
        def check_version():
            number = require_i64(root["version"], "version")
            if number < 0 or number > U32_MAX:
                raise RuleError("invalid_json", "version", "version out of range")

        capture(check_version)

    if "minEngine" not in root:
        add("min_engine_required", "minEngine", "missing minEngine")
    else:
        def check_min_engine():
            number = require_i64(root["minEngine"], "minEngine")
            if number < 0:
                raise RuleError("invalid_json", "minEngine", "minEngine must be non-negative")
            if number < V2_ENGINE:
                raise RuleError("min_engine_required", "minEngine", "minEngine must be >= 2")
            if number > V2_ENGINE:
                raise RuleError("min_engine_too_new", "minEngine", "minEngine too new")

        capture(check_min_engine)

    defs = {"tables": {}, "values": {}, "value_raw": {}, "selectors": {}, "templates": {}}
    defs_ok = True
    if "defs" in root:
        parsed_defs, defs_ok = capture(lambda: _v2_parse_defs(root["defs"], "defs"))
        if defs_ok:
            defs = parsed_defs

    apps_val = None
    if "apps" not in root:
        add("invalid_json", "apps", "missing apps")
    elif not isinstance(root["apps"], list):
        add("invalid_json", "apps", "apps must be array")
    elif len(root["apps"]) == 0:
        add("invalid_json", "apps", "apps empty")
    else:
        apps_val = root["apps"]

    declared_scenes = set()
    rule_ids = set()
    total_rules = 0
    unique_packages = set()
    if apps_val is not None:
        for app_index, app_val in enumerate(apps_val):
            base = "apps[%d]" % app_index
            if app_index >= MAX_APPS_PER_PACK:
                add("too_many_rules", base, "too many apps")
                break
            if not isinstance(app_val, dict):
                add("invalid_json", base, "app must be object")
                continue
            for key in app_val:
                if key not in APP_KEYS:
                    add("unsupported_rule_feature", join_path(base, key), "unknown field")

            pkg_f = base + ".packageNames"
            pkg_names = []
            if "packageNames" not in app_val:
                add("invalid_json", pkg_f, "missing packageNames")
            else:
                pkgs = app_val["packageNames"]
                if not isinstance(pkgs, list) or len(pkgs) == 0 or len(pkgs) > 20:
                    add("invalid_json", pkg_f, "packageNames length out of range")
                else:
                    for item in pkgs:
                        spec = jstr(item)
                        if spec is None:
                            add("invalid_json", pkg_f, "packageNames must be strings")
                            continue
                        if not is_allowed_v2_pkg_spec(spec):
                            add("invalid_json", pkg_f, "packageName not allowed")
                            continue
                        if spec in pkg_names:
                            add("invalid_json", pkg_f, "duplicate package spec")
                            continue
                        pkg_names.append(spec)
                        unique_packages.add(spec)

            sc_f = base + ".scenes"
            app_scene_ids = set()
            if "scenes" not in app_val:
                add("invalid_scene", sc_f, "missing scenes")
            else:
                scenes_val = app_val["scenes"]
                if not isinstance(scenes_val, list) or len(scenes_val) == 0 or len(scenes_val) > 100:
                    add("invalid_scene", sc_f, "scenes length out of range")
                else:
                    for si, scene_val in enumerate(scenes_val):
                        scene_base = "%s[%d]" % (sc_f, si)
                        scene, scene_ok = capture(
                            lambda: parse_scene(scene_val, scene_base, list(declared_scenes))
                        )
                        if scene_ok:
                            declared_scenes.add(scene["id"])
                            app_scene_ids.add(scene["id"])

            rl_f = base + ".rules"
            rules_val = []
            if "rules" not in app_val:
                add("invalid_json", rl_f, "missing rules")
            else:
                candidate_rules = app_val["rules"]
                if not isinstance(candidate_rules, list):
                    add("invalid_json", rl_f, "rules must be array")
                elif len(candidate_rules) == 0:
                    add("invalid_json", rl_f, "rules must not be empty")
                else:
                    rules_val = candidate_rules

            declared_modes = []
            for ri, rule_val in enumerate(rules_val):
                total_rules += 1
                rb = "%s[%d]" % (rl_f, ri)
                if total_rules > MAX_RULES_PER_PACK:
                    add("too_many_rules", rb, "too many rules")
                    break
                if not isinstance(rule_val, dict):
                    add("invalid_json", rb, "rule must be object")
                    continue
                for key in rule_val:
                    if key not in V2_RULE_KEYS:
                        add("unsupported_rule_feature", join_path(rb, key), "unknown field")

                rid = jstr(rule_val.get("id"))
                if rid is None or not valid_rule_id(rid):
                    add("invalid_json", rb + ".id", "invalid rule id")
                    rid = None
                elif rid in rule_ids:
                    add("invalid_json", rb + ".id", "duplicate rule id")
                    rid = None
                else:
                    rule_ids.add(rid)

                if "name" in rule_val:
                    capture(lambda: optional_trimmed(rule_val, "name", rb + ".name", 200))

                rmode = jstr(rule_val.get("mode"))
                if rmode not in ("a11y", "notice", "ocr"):
                    add("invalid_json", rb + ".mode", "invalid mode")
                    rmode = None
                elif rmode not in declared_modes:
                    declared_modes.append(rmode)

                rscene = jstr(rule_val.get("scene"))
                scene_ok = (
                    rscene is not None
                    and valid_scene_id(rscene)
                    and rscene in app_scene_ids
                )
                if not scene_ok:
                    add("invalid_scene", rb + ".scene", "rule.scene invalid or unresolved")
                    rscene = None

                if "version" in rule_val:
                    capture(lambda: parse_version_constraint(rule_val["version"], rb + ".version"))

                frame = {}
                stats = _v2_new_stats()
                deep_ok = (
                    defs_ok
                    and pack_id is not None
                    and rmode is not None
                    and rid is not None
                    and rscene is not None
                )
                when_ok = False
                if "when" not in rule_val:
                    add("invalid_json", rb + ".when", "missing when")
                elif deep_ok:
                    try:
                        _v2_parse_when_root(
                            rule_val["when"], rb + ".when", defs, frame, stats, mode=rmode
                        )
                        when_ok = True
                    except RuleError as exc:
                        add(exc.code, exc.field, exc.detail)

                steps_ok = True
                if "steps" in rule_val:
                    steps_ok = False
                    if deep_ok and when_ok:
                        try:
                            _v2_parse_steps(
                                rule_val["steps"],
                                rb + ".steps",
                                rmode,
                                pack_id,
                                pkg_names,
                                rscene,
                                rid,
                                defs,
                                frame,
                                stats,
                                False,
                                0,
                            )
                            steps_ok = True
                        except RuleError as exc:
                            add(exc.code, exc.field, exc.detail)

                if "emit" not in rule_val:
                    add("invalid_json", rb + ".emit", "missing emit")
                elif deep_ok and when_ok and steps_ok:
                    try:
                        _v2_parse_emit(
                            rule_val["emit"],
                            rb + ".emit",
                            rmode,
                            pack_id,
                            pkg_names,
                            rscene,
                            rid,
                            defs,
                            frame,
                            stats,
                        )
                    except RuleError as exc:
                        add(exc.code, exc.field, exc.detail)

                if "examples" in rule_val:
                    capture(lambda: parse_examples(rule_val["examples"], rb + ".examples"))

            for spec in pkg_names:
                for mode in declared_modes:
                    if not is_allowed_v2_pkg_spec_for_mode(spec, mode):
                        add("invalid_json", pkg_f, "packageName not allowed for mode")

            if "name" in app_val:
                capture(lambda: optional_trimmed(app_val, "name", base + ".name", 200))

    if len(unique_packages) > MAX_UNIQUE_PKGS_PER_PACK:
        add("invalid_json", "apps", "too many unique package specs")

    for key in ("updateUrl", "checkUpdateUrl"):
        if key in root:
            capture(lambda: check_url_string(root[key], key))
    if "author" in root:
        capture(lambda: check_trimmed_string(root["author"], "author", 100))
    if "supportUri" in root:
        capture(lambda: check_url_string(root["supportUri"], "supportUri"))
    return errors
