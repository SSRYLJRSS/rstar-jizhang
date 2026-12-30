#!/usr/bin/env python3
# Validate a Rstar rule pack v1 file (Python 3.8+ standard library only).
# Exit codes: 0 valid, 1 content invalid, 2 usage/environment error.

import json
import os
import stat as stat_module
import sys

sys.dont_write_bytecode = True

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from rule_common import MAX_JSON_BYTES, RuleError, ji64, parse_error_detail, parse_raw  # noqa: E402
from rule_validate import (  # noqa: E402
    collect_v2_errors,
    compile_pack,
    compile_v2_pack,
    lint_v2_warnings,
    lint_warnings,
)

USAGE = "usage: validate_rule_pack.py <path> [--schema <1|2>] [--json] [--human] [--lint] [--all-errors]"
HUMAN_USAGE = "用法：validate_rule_pack.py <文件路径> [--schema <1|2>] [--json] [--human] [--lint] [--all-errors]"
MAX_ALL_ERRORS = 50

HUMAN_CODE_TEXT = {
    "invalid_json": "规则包内容不符合规范",
    "invalid_scene": "场景定义不符合规范",
    "unsupported_schema": "不支持的规则包 schema",
    "unsupported_rule_feature": "包含不支持的字段或功能",
    "min_engine_required": "minEngine 缺失或过低",
    "min_engine_too_new": "minEngine 高于当前支持的引擎版本",
    "too_many_rules": "数量超过上限",
    "file_too_large": "文件超过大小上限",
    "zip_unsupported": "不支持压缩格式的规则包",
    "invalid_utf8": "文件不是合法的 UTF-8 编码",
    "json5_unsupported": "不支持 JSON5 语法",
    "json_too_deep": "JSON 嵌套层级过深",
    "json_too_long": "JSON 字符串过长",
    "unsupported_number": "不支持的数字格式",
}

HUMAN_DETAIL_EXACT = {
    "strict JSON syntax error": "JSON 语法错误",
    "input exceeds size limit": "文件大小超过上限",
    "compressed input is not supported": "不支持压缩格式的规则包",
    "input is not valid UTF-8": "文件不是合法的 UTF-8 编码",
    "JSON5 syntax is not supported": "不支持 JSON5 语法",
    "root must be object": "规则包顶层必须是对象",
    "unknown field": "包含不支持的字段",
    "missing schema": "缺少 schema",
    "schema must be integer": "schema 必须是整数",
    "schema must be 1": "schema 必须为 1",
    "schema must be 2": "schema 必须为 2",
    "missing id": "缺少 id",
    "invalid pack id": "规则包 id 不合法",
    "missing name": "缺少 name",
    "missing version": "缺少 version",
    "version out of range": "version 超出允许范围",
    "missing minEngine": "缺少 minEngine",
    "minEngine must be non-negative": "minEngine 不能为负数",
    "minEngine must be >= 2": "minEngine 必须不小于 2",
    "minEngine too new": "minEngine 高于当前支持的引擎版本",
    "missing apps": "缺少 apps",
    "apps must be array": "apps 必须是数组",
    "apps empty": "apps 不能为空",
    "app must be object": "应用条目必须是对象",
    "missing packageNames": "缺少 packageNames",
    "packageNames length out of range": "packageNames 数量超出允许范围",
    "packageNames must be strings": "packageNames 中的项必须是字符串",
    "packageName not allowed": "该包名不被允许（不能使用自家包、系统界面或输入法包）",
    "packageName not allowed for mode": "该包名不允许用于当前方式（通知与 OCR 只允许精确包名）",
    "duplicate package spec": "包名重复",
    "too many unique package specs": "不同包名数量超过上限",
    "missing scenes": "缺少 scenes",
    "scenes length out of range": "scenes 数量超出允许范围",
    "scene must be object": "场景条目必须是对象",
    "scene id missing": "缺少场景 id",
    "invalid scene id": "场景 id 不合法",
    "duplicate scene id": "场景 id 重复",
    "missing rules": "缺少 rules",
    "rules must be array": "rules 必须是数组",
    "rules must not be empty": "rules 不能为空",
    "rule must be object": "规则条目必须是对象",
    "invalid rule id": "规则 id 不合法",
    "duplicate rule id": "规则 id 重复",
    "invalid mode": "方式不合法（只允许 a11y、notice、ocr）",
    "rule.scene invalid": "规则引用的场景不合法",
    "rule.scene invalid or unresolved": "规则引用了不存在或不属于该应用的场景",
    "rule.scene missing": "规则缺少 scene",
    "rule.scene unresolved": "规则引用的场景未声明",
    "missing when": "缺少 when",
    "missing emit": "缺少 emit",
    "missing emit amount": "缺少 emit.amount",
    "emit.amount forbidden when empty=true": "empty 为 true 时不能声明 emit.amount",
    "missing example texts": "示例缺少 texts",
    "too many examples": "示例数量超过上限",
    "too many apps": "应用数量超过上限",
    "too many rules": "规则数量超过上限",
    "too many aliases": "别名数量超过上限",
    "selector limit exceeded": "选择器数量超过上限",
    "step limit exceeded": "步骤数量超过上限",
    "selector def depth exceeded": "选择器定义嵌套过深",
    "defs.selectors cycle detected": "选择器定义存在循环引用",
    "expected string": "应为字符串",
    "expected integer": "应为整数",
    "expected non-negative integer": "应为非负整数",
    "expected boolean": "应为布尔值",
    "expected array": "应为数组",
    "array length out of range": "数组长度超出允许范围",
    "string length out of range": "字符串长度超出允许范围",
    "trimmed string length out of range": "字符串长度超出允许范围",
    "string contains control character": "字符串包含不允许的控制字符",
    "object key contains control character": "对象键名包含不允许的控制字符",
    "url length out of range": "URL 长度超出允许范围",
    "url outer whitespace not allowed": "URL 首尾不能有空白字符",
    "duplicate integer item": "存在重复的整数项",
    "duplicate string item": "存在重复的字符串项",
}

HUMAN_LINT_TEXT = {
    "unused_scene": "场景没有被任何规则引用",
    "no_positive_when": "规则缺少正向触发条件，请至少添加一个正向匹配条件",
    "missing_examples": "规则缺少示例，建议添加至少一条合成示例",
    "currency_ignored": "非 OCR 规则中的 currency 会被忽略",
    "missing_app_name": "应用缺少展示名称（name），建议填写便于识别的名称",
    "missing_generic_version": "该场景与方式下只有带版本限制的规则，缺少不带 version 的通用兜底规则，应用升级后可能不再命中",
}

HUMAN_USAGE_ERRORS = {
    "missing path": "缺少输入文件路径",
    "too many paths": "只能指定一个输入文件",
    "unknown option": "存在未知选项",
    "invalid --schema option": "--schema 选项不完整或重复",
    "duplicate --schema option": "重复指定了 --schema",
    "--schema must be 1 or 2": "--schema 只能是 1 或 2",
    "--human and --json are mutually exclusive": "--human 与 --json 不能同时使用",
}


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


def error_object(code, field, detail):
    path_value = field if field not in (None, "") else None
    return {"code": code, "path": path_value, "detail": detail}


def parse_args(argv):
    options = {
        "path": None,
        "schema": None,
        "json": False,
        "human": False,
        "lint": False,
        "all_errors": False,
    }
    index = 0
    while index < len(argv):
        arg = argv[index]
        if arg == "--json":
            options["json"] = True
            index += 1
        elif arg == "--human":
            options["human"] = True
            index += 1
        elif arg == "--lint":
            options["lint"] = True
            index += 1
        elif arg == "--all-errors":
            options["all_errors"] = True
            index += 1
        elif arg == "--schema":
            if index + 1 >= len(argv) or options["schema"] is not None:
                return options, "invalid --schema option"
            val = argv[index + 1]
            if val not in ("1", "2"):
                return options, "--schema must be 1 or 2"
            options["schema"] = int(val)
            index += 2
        elif arg.startswith("--schema="):
            if options["schema"] is not None:
                return options, "duplicate --schema option"
            val = arg[len("--schema=") :]
            if val not in ("1", "2"):
                return options, "--schema must be 1 or 2"
            options["schema"] = int(val)
            index += 1
        elif arg.startswith("-"):
            return options, "unknown option"
        elif options["path"] is None:
            options["path"] = arg
            index += 1
        else:
            return options, "too many paths"
    if options["path"] is None:
        return options, "missing path"
    if options["json"] and options["human"]:
        return options, "--human and --json are mutually exclusive"
    return options, None


def human_detail_text(code, detail):
    if detail in HUMAN_DETAIL_EXACT:
        return HUMAN_DETAIL_EXACT[detail]
    if detail.startswith("missing "):
        return "缺少必填项 " + detail[len("missing ") :]
    if detail.startswith("duplicate "):
        return "存在重复项：" + detail[len("duplicate ") :]
    if detail.startswith("too many "):
        return "数量超过上限：" + detail[len("too many ") :]
    if detail.startswith("unknown "):
        return "无法识别的内容：" + detail[len("unknown ") :]
    if detail.startswith("invalid "):
        return "取值不合法：" + detail[len("invalid ") :]
    if detail.endswith(" must be string"):
        return detail[: -len(" must be string")] + " 必须是字符串"
    if detail.endswith(" must be array"):
        return detail[: -len(" must be array")] + " 必须是数组"
    if detail.endswith(" must be object"):
        return detail[: -len(" must be object")] + " 必须是对象"
    if detail.endswith(" must be bool"):
        return detail[: -len(" must be bool")] + " 必须是布尔值"
    if detail.endswith(" must be int"):
        return detail[: -len(" must be int")] + " 必须是整数"
    if "length out of range" in detail:
        return "长度超出允许范围"
    if "out of range" in detail:
        return "数值超出允许范围"
    return HUMAN_CODE_TEXT.get(code, "字段内容不符合规范")


def human_error_line(err, index=None):
    path_value = err.get("path")
    reason = human_detail_text(err["code"], err.get("detail") or "")
    where = "位置 " + path_value + "：" if path_value else ""
    prefix = str(index) + ". " if index is not None else ""
    return "%s%s%s（错误码 %s）" % (prefix, where, reason, err["code"])


def human_warning_line(warning, index):
    code = warning.get("code")
    path_value = warning.get("path")
    reason = HUMAN_LINT_TEXT.get(code, warning.get("detail") or "提示")
    where = "位置 " + path_value + "：" if path_value else ""
    return "  %d. %s%s（提示码 %s）" % (index, where, reason, code)


def emit_errors(errors, as_json, human):
    if as_json:
        write_stdout(
            json.dumps(
                {"ok": False, "errors": errors},
                ensure_ascii=False,
                separators=(",", ":"),
            )
        )
        return
    if human:
        write_stdout("校验失败，共 %d 条错误：" % len(errors))
        for index, err in enumerate(errors, 1):
            write_stdout("  " + human_error_line(err, index))
        return
    for err in errors:
        path_value = err["path"]
        if path_value is None:
            write_stdout("%s: %s" % (err["code"], err["detail"]))
        else:
            write_stdout("%s: %s: %s" % (err["code"], path_value, err["detail"]))


def emit_error(code, field, detail, as_json, human=False):
    err = error_object(code, field, detail)
    if human:
        write_stdout("校验失败，共 1 条错误：")
        write_stdout("  " + human_error_line(err, 1))
        return
    if as_json:
        write_stdout(
            json.dumps({"ok": False, "errors": [err]}, ensure_ascii=False, separators=(",", ":"))
        )
        return
    path_value = err["path"]
    if path_value is None:
        write_stdout("%s: %s" % (code, detail))
    else:
        write_stdout("%s: %s: %s" % (code, path_value, detail))


def emit_human_success(warnings):
    if not warnings:
        write_stdout("校验通过，没有提示")
        return
    write_stdout("校验通过，共 %d 条提示：" % len(warnings))
    for index, warning in enumerate(warnings, 1):
        write_stdout(human_warning_line(warning, index))


def main(argv):
    human_requested = "--human" in argv
    options, usage_error = parse_args(argv)
    human = options["human"] or human_requested
    as_json = options["json"]
    lint = options["lint"]
    if usage_error is not None:
        if human:
            write_stderr("错误：" + HUMAN_USAGE_ERRORS.get(usage_error, usage_error))
            write_stderr(HUMAN_USAGE)
        else:
            write_stderr("error: " + usage_error)
            write_stderr(USAGE)
        return 2

    path = options["path"]
    schema_mode = options["schema"]
    try:
        info = os.stat(path)
    except OSError:
        if human:
            write_stderr("错误：输入文件不存在或无法读取")
        else:
            write_stderr("error: input file not found or not readable")
        return 2
    if stat_module.S_ISDIR(info.st_mode):
        if human:
            write_stderr("错误：输入路径是目录")
        else:
            write_stderr("error: input path is a directory")
        return 2
    if info.st_size > MAX_JSON_BYTES:
        emit_error("file_too_large", None, parse_error_detail("file_too_large"), as_json, human)
        return 1
    try:
        with open(path, "rb") as handle:
            raw = handle.read()
    except OSError:
        if human:
            write_stderr("错误：输入文件无法读取")
        else:
            write_stderr("error: input file not readable")
        return 2

    try:
        value = parse_raw(raw, MAX_JSON_BYTES)
    except RuleError as exc:
        emit_error(exc.code, exc.field, exc.detail, as_json, human)
        return 1

    if schema_mode == 2:
        is_v2 = True
    elif schema_mode == 1:
        is_v2 = False
    else:
        is_v2 = isinstance(value, dict) and ji64(value.get("schema")) == 2

    try:
        if is_v2:
            pack = compile_v2_pack(value)
        else:
            pack = compile_pack(value)
    except RuleError as exc:
        if options["all_errors"] and is_v2:
            errors = collect_v2_errors(value, MAX_ALL_ERRORS)
            compile_err = error_object(exc.code, exc.field, exc.detail)
            if not errors:
                errors = [compile_err]
            elif compile_err not in errors:
                errors = ([compile_err] + errors)[:MAX_ALL_ERRORS]
            emit_errors(errors, as_json, human)
        else:
            emit_error(exc.code, exc.field, exc.detail, as_json, human)
        return 1

    warnings = None
    if lint:
        if is_v2:
            warnings = lint_v2_warnings(value)
        else:
            warnings = lint_warnings(pack)

    if human:
        if lint:
            emit_human_success(warnings)
        else:
            write_stdout("校验通过")
        return 0
    if as_json:
        if lint:
            write_stdout(
                json.dumps(
                    {"ok": True, "warnings": warnings},
                    ensure_ascii=False,
                    separators=(",", ":"),
                )
            )
        else:
            write_stdout(json.dumps({"ok": True}, ensure_ascii=False, separators=(",", ":")))
    elif lint:
        write_stdout(
            json.dumps(
                {"ok": True, "warnings": warnings},
                ensure_ascii=False,
                separators=(",", ":"),
            )
        )
    else:
        write_stdout("ok")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
