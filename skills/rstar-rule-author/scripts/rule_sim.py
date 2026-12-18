# Runtime evaluation and simulation for Rstar rule pack v1 (rule-pack-v1 §4/§5/附录 A).
# Pure Python, standard library only; self-contained calendar/amount/template helpers.

from rule_common import RuleError, ascii_trim, is_ascii_ws_char, ji64
from rule_validate import (
    EXTRACT_ORDER,
    constraint_is_any,
    constraint_needs_code,
    constraint_needs_name,
)

# ---------------------------------------------------------------------------
# Basic v1 helpers
# ---------------------------------------------------------------------------

I64_MIN = -(1 << 63)
I64_MAX = (1 << 63) - 1


def _checked_add(a, b):
    result = a + b
    if result < I64_MIN or result > I64_MAX:
        return None
    return result


def _checked_mul(a, b):
    result = a * b
    if result < I64_MIN or result > I64_MAX:
        return None
    return result


def _checked_neg(a):
    if a == I64_MIN:
        return None
    return -a


def _is_ascii_digit(ch):
    return "0" <= ch <= "9"


def parse_i64_ascii(text):
    if not text:
        return None
    index = 0
    negative = False
    if text[0] in "+-":
        negative = text[0] == "-"
        index = 1
    if index >= len(text):
        return None
    value = 0
    for ch in text[index:]:
        if not _is_ascii_digit(ch):
            return None
        value = value * 10 + (ord(ch) - 48)
        if value > 9223372036854775808:
            return None
    if negative:
        if value == 9223372036854775808:
            return I64_MIN
        return -value
    if value > I64_MAX:
        return None
    return value


def parse_v1_amount(raw):
    text = ascii_trim(raw)
    length = len(text)
    index = 0
    negative = False
    if length > 0 and text[0] in "+-":
        negative = text[0] == "-"
        index = 1
    int_start = index
    int_part = 0
    while index < length and _is_ascii_digit(text[index]):
        int_part = _checked_mul(int_part, 10)
        if int_part is None:
            return None
        int_part = _checked_add(int_part, ord(text[index]) - 48)
        if int_part is None:
            return None
        index += 1
    if index == int_start:
        return None
    frac = []
    if index < length:
        if text[index] != ".":
            return None
        index += 1
        while index < length and _is_ascii_digit(text[index]):
            frac.append(ord(text[index]) - 48)
            index += 1
        if index != length:
            return None
    tens = frac[0] if len(frac) > 0 else 0
    units = frac[1] if len(frac) > 1 else 0
    cents = _checked_mul(int_part, 100)
    if cents is None:
        return None
    cents = _checked_add(cents, tens * 10 + units)
    if cents is None:
        return None
    if (frac[2] if len(frac) > 2 else 0) >= 5:
        cents = _checked_add(cents, 1)
        if cents is None:
            return None
    if negative:
        return _checked_neg(cents)
    return cents


def format_cents_decimal(cents):
    sign = "-" if cents < 0 else ""
    value = -cents if cents < 0 else cents
    return "%s%d.%02d" % (sign, value // 100, value % 100)


def _is_leap_year(year):
    return year % 400 == 0 or (year % 4 == 0 and year % 100 != 0)


def _days_in_month(year, month):
    if month in (1, 3, 5, 7, 8, 10, 12):
        return 31
    if month in (4, 6, 9, 11):
        return 30
    if month == 2:
        return 29 if _is_leap_year(year) else 28
    return 0


def _trunc_div(a, b):
    if a >= 0:
        return a // b
    return -((-a) // b)


def parse_epoch_ms(raw):
    text = ascii_trim(raw)
    if not text:
        return None
    direct = parse_i64_ascii(text)
    if direct is not None:
        return direct
    if len(text) != 19:
        return None
    if (
        text[4] != "-"
        or text[7] != "-"
        or text[10] != " "
        or text[13] != ":"
        or text[16] != ":"
    ):
        return None

    def digit_slice(start, end):
        segment = text[start:end]
        if not segment:
            return None
        value = 0
        for ch in segment:
            if not _is_ascii_digit(ch):
                return None
            value = value * 10 + (ord(ch) - 48)
        return value

    year = digit_slice(0, 4)
    month = digit_slice(5, 7)
    day = digit_slice(8, 10)
    hour = digit_slice(11, 13)
    minute = digit_slice(14, 16)
    second = digit_slice(17, 19)
    if (
        year is None
        or month is None
        or day is None
        or hour is None
        or minute is None
        or second is None
    ):
        return None
    if (
        month < 1
        or month > 12
        or day < 1
        or day > _days_in_month(year, month)
        or hour > 23
        or minute > 59
        or second > 59
    ):
        return None
    y = year - 1 if month <= 2 else year
    era = _trunc_div(y, 400) if y >= 0 else _trunc_div(y - 399, 400)
    yoe = y - era * 400
    mp = month - 3 if month > 2 else month + 9
    doy = (153 * mp + 2) // 5 + day - 1
    doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    days = era * 146097 + doe - 719468
    secs_of_day = hour * 3600 + minute * 60 + second
    return days * 86400000 + secs_of_day * 1000 - 8 * 3600000


def sanitize_v1_order_id(raw):
    trimmed = ascii_trim(raw)
    if len(trimmed) == 0 or len(trimmed) > 128:
        return None
    for ch in trimmed:
        if not (
            ("0" <= ch <= "9")
            or ("A" <= ch <= "Z")
            or ("a" <= ch <= "z")
            or ch in "._:-"
        ):
            return None
    return trimmed


def label_value(texts, label, take):
    label = ascii_trim(label)
    if not label:
        return None
    for index, text in enumerate(texts):
        trimmed = ascii_trim(text)
        if not trimmed:
            continue
        if trimmed == label:
            if take == "sameLine":
                return None
            return _next_nonempty_trimmed(texts, index + 1)
        pos = text.find(label)
        if pos >= 0:
            after = text[pos + len(label) :]
            rest = _strip_label_prefix(ascii_trim(after))
            if rest:
                return rest
            if take == "sameLine":
                return None
            return _next_nonempty_trimmed(texts, index + 1)
    return None


def _next_nonempty_trimmed(texts, start):
    for text in texts[start:]:
        trimmed = ascii_trim(text)
        if trimmed:
            return trimmed
    return None


def _strip_label_prefix(text):
    while text and (text[0] == ":" or text[0] == "：" or is_ascii_ws_char(text[0])):
        text = text[1:]
    return text


# ---------------------------------------------------------------------------
# Gates shared with the built-in parser
# ---------------------------------------------------------------------------


def is_own_ui(texts):
    if len(texts) >= 4:
        a = texts[1]
        b = texts[2]
        last = texts[len(texts) - 1]
        if a == "支出" and b == "收入" and last == "保存":
            return True
    if (
        len(texts) >= 2
        and texts[0] in ("R星记账", "Rstar", "小星记账")
        and texts[1] == "该账单已添加"
    ):
        return True
    return False


def _has_all(texts, keys):
    return all(any(t == k for t in texts) for k in keys)


_IGNORED_ACTS = (
    "com.jd.jrapp.bm.mainbox.main.MainActivity",
    "com.sankuai.waimai.business.page.homepage.MainActivity",
    "com.meituan.android.pt.homepage.activity.MainActivity",
    "com.xunmeng.pinduoduo.ui.activity.HomeActivity",
    "com.ss.android.ugc.aweme.wallet.ui.WalletActivity",
    "com.ss.android.ugc.aweme.main.MainActivity",
    "com.ss.android.ugc.live.main.MainActivity",
    "com.ss.android.ugc.live.wallet.ui.WalletAndDiamondActivity",
    "com.taobao.tao.TBMainActivity",
    "cn.gov.pbc.dcep.main.activity.MainActivity",
    "com.ss.android.ugc.aweme.splash.SplashActivity",
)


def is_ignored_page(package, activity, texts):
    if package == "com.unionpay" and activity == "com.unionpay.activity.UPActivityMain":
        return True
    if package == "com.tencent.mm" and activity == "com.tencent.mm.ui.LauncherUI":
        if _has_all(texts, ("浮窗",)) and _has_all(texts, ("搜索",)):
            return True
    if package == "com.eg.android.AlipayGphone":
        if activity in (
            "com.alipay.mobile.bill.list.ui.BillMainListActivity",
            "com.eg.android.AlipayGphone.AlipayLogin",
            "com.alipay.mobile.quinox.LauncherActivity",
        ):
            return True
        if _has_all(texts, ("扫一扫",)) and _has_all(texts, ("收付款",)):
            return True
        if _has_all(texts, ("发红包",)) and _has_all(texts, ("向TA转账",)):
            return True
    if activity in _IGNORED_ACTS:
        return True
    if activity == "com.tmall.wireless.maintab.module.TMMainTabActivity":
        if len(texts) > 0 and texts[0] != "购物车":
            return True
    if package == "com.unionpay" and len(texts) > 2 and texts[0] == "账单" and texts[1] == "全部":
        return True
    return False


NOTIF_EXPENSE = (
    "支付成功",
    "付款成功",
    "成功付款",
    "已成功付款",
    "扣款成功",
    "交易成功",
    "已支付",
    "购买成功",
    "支出",
)
NOTIF_INCOME = ("收款到账", "收款成功", "入账", "的收入")
NOTIF_DENY_STATUS = (
    "退款",
    "退回",
    "待支付",
    "待付款",
    "未支付",
    "支付失败",
    "付款失败",
    "交易失败",
    "交易关闭",
    "订单已关闭",
    "已取消",
    "验证码",
    "物流",
    "派送",
    "签收",
    "发货",
    "账单提醒",
    "还款",
    "提现",
    "转出",
    "取出",
    "充值",
    "转入",
    "提额",
    "额度",
    "报告",
    "收益",
    "先用后付",
)
NOTIF_DENY_MARKETING = ("优惠券", "消费券", "红包", "立减", "满减", "抽奖", "积分")


def subscription_notification_content_allowed(joined):
    for keyword in NOTIF_DENY_STATUS:
        if keyword in joined:
            return False
    paid = any(keyword in joined for keyword in NOTIF_EXPENSE)
    if not paid and any(keyword in joined for keyword in NOTIF_DENY_MARKETING):
        return False
    return True


ISO_4217_ACTIVE = (
    "AED", "AFN", "ALL", "AMD", "ANG", "AOA", "ARS", "AUD", "AWG", "AZN", "BAM", "BBD", "BDT",
    "BGN", "BHD", "BIF", "BMD", "BND", "BOB", "BOV", "BRL", "BSD", "BTN", "BWP", "BYN", "BZD",
    "CAD", "CDF", "CHE", "CHF", "CHW", "CLP", "CNY", "COP", "COU", "CRC", "CUP", "CVE", "CZK",
    "DJF", "DKK", "DOP", "DZD", "EGP", "ERN", "ETB", "EUR", "FJD", "FKP", "GBP", "GEL", "GHS",
    "GIP", "GMD", "GNF", "GTQ", "GYD", "HKD", "HNL", "HTG", "HUF", "IDR", "ILS", "INR", "IQD",
    "IRR", "ISK", "JMD", "JOD", "JPY", "KES", "KGS", "KHR", "KMF", "KPW", "KRW", "KWD", "KYD",
    "KZT", "LAK", "LBP", "LKR", "LRD", "LSL", "LYD", "MAD", "MDL", "MGA", "MKD", "MMK", "MNT",
    "MOP", "MRU", "MUR", "MVR", "MWK", "MXN", "MXV", "MYR", "MZN", "NAD", "NGN", "NIO", "NOK",
    "NPR", "NZD", "OMR", "PAB", "PEN", "PGK", "PHP", "PKR", "PLN", "PYG", "QAR", "RON", "RSD",
    "RUB", "RWF", "SAR", "SBD", "SCR", "SDG", "SEK", "SGD", "SHP", "SLE", "SOS", "SRD", "SSP",
    "STN", "SVC", "SYP", "SZL", "THB", "TJS", "TMT", "TND", "TOP", "TRY", "TTD", "TWD", "TZS",
    "UAH", "UGX", "USD", "USN", "UYU", "UZS", "VED", "VES", "VND", "VUV", "WST", "XAF", "XCD",
    "XCG", "XOF", "XPF", "YER", "ZAR", "ZMW", "ZWG",
)


def is_iso_currency_code(code):
    return code in ISO_4217_ACTIVE


def _normalize_fullwidth_ascii(text):
    out = []
    for ch in text:
        code = ord(ch)
        if 0xFF10 <= code <= 0xFF19:
            out.append(chr(code - 0xFF10 + 0x30))
        elif ch == "．":
            out.append(".")
        elif ch == "，":
            out.append(",")
        elif ch == "＋":
            out.append("+")
        elif ch == "－" or ch == "−" or ch == "—" or ch == "–":
            out.append("-")
        elif ch == "：":
            out.append(":")
        elif ch == "％":
            out.append("%")
        else:
            out.append(ch)
    return "".join(out)


def _tokenize_ascii_lower(text):
    tokens = []
    current = []
    for ch in text:
        if ("0" <= ch <= "9") or ("A" <= ch <= "Z") or ("a" <= ch <= "z"):
            current.append(ch.lower() if "A" <= ch <= "Z" else ch)
        elif current:
            tokens.append("".join(current))
            current = []
    if current:
        tokens.append("".join(current))
    return tokens


def _is_ascii_upper_or_lower(ch):
    return ("A" <= ch <= "Z") or ("a" <= ch <= "z")


_CURRENCY_SYMBOLS = set("$¥￥€£₩฿₹₽₺円")


def is_list_page(lines):
    list_anchor = False
    amount_lines = 0
    for line in lines:
        text = _normalize_fullwidth_ascii(line["text"])
        if (
            "账单列表" in text
            or "全部账单" in text
            or "筛选" in text
            or "本月账单" in text
            or "搜索" in text
        ):
            list_anchor = True
        tokens = _tokenize_ascii_lower(text)
        if any(token == "transactions" or token == "filter" for token in tokens):
            list_anchor = True
        trimmed = text.strip()
        has_digit = any(_is_ascii_digit(ch) for ch in trimmed)
        has_sign = len(trimmed) > 0 and trimmed[0] in ("-", "+", "−", "－", "＋")
        has_symbol = any(ch in _CURRENCY_SYMBOLS for ch in trimmed)
        if has_digit and (has_sign or has_symbol):
            amount_lines += 1
    return list_anchor and amount_lines >= 2


# ---------------------------------------------------------------------------
# Overrides (fixture / CLI JSON shape)
# ---------------------------------------------------------------------------


def empty_overrides():
    return {"apps": [], "scenes": [], "version_groups": []}


def parse_overrides_value(value, field="overrides"):
    out = empty_overrides()
    if value is None:
        return out
    if not isinstance(value, dict):
        raise RuleError("invalid_json", field, "overrides must be object")
    allowed = ("ignoreVersionPackages", "versionGroups", "scenes")
    for key in value:
        if key not in allowed:
            raise RuleError("invalid_json", field + "." + key, "unknown overrides field")
    if "ignoreVersionPackages" in value:
        packages = value["ignoreVersionPackages"]
        if not isinstance(packages, list):
            raise RuleError("invalid_json", field + ".ignoreVersionPackages", "expected array")
        for index, pkg in enumerate(packages):
            if not isinstance(pkg, str):
                raise RuleError(
                    "invalid_json",
                    "%s.ignoreVersionPackages[%d]" % (field, index),
                    "expected string",
                )
            out["apps"].append({"pkg_spec": pkg, "ignore_version": True})
    if "versionGroups" in value:
        groups = value["versionGroups"]
        if not isinstance(groups, dict):
            raise RuleError("invalid_json", field + ".versionGroups", "expected object")
        for app_key, group_id in groups.items():
            if not isinstance(group_id, str):
                raise RuleError(
                    "invalid_json", field + ".versionGroups." + app_key, "expected string"
                )
            out["version_groups"].append((app_key, group_id))
    if "scenes" in value:
        scenes = value["scenes"]
        if not isinstance(scenes, dict):
            raise RuleError("invalid_json", field + ".scenes", "expected object")
        for pkg, scene_map in scenes.items():
            pkg_field = field + ".scenes." + pkg
            if not isinstance(scene_map, dict):
                raise RuleError("invalid_json", pkg_field, "expected object")
            for scene_id, entry in scene_map.items():
                entry_field = pkg_field + "." + scene_id
                if not isinstance(entry, dict):
                    raise RuleError("invalid_json", entry_field, "expected object")
                for key in entry:
                    if key not in ("enabled", "modesOff"):
                        raise RuleError(
                            "invalid_json", entry_field + "." + key, "unknown scene override field"
                        )
                enabled = None
                if "enabled" in entry:
                    if entry["enabled"] is None:
                        enabled = None
                    elif isinstance(entry["enabled"], bool):
                        enabled = entry["enabled"]
                    else:
                        raise RuleError("invalid_json", entry_field + ".enabled", "expected bool")
                modes_off = []
                if "modesOff" in entry:
                    modes = entry["modesOff"]
                    if not isinstance(modes, list):
                        raise RuleError(
                            "invalid_json", entry_field + ".modesOff", "expected array"
                        )
                    for index, mode in enumerate(modes):
                        if not isinstance(mode, str) or mode not in ("a11y", "notice", "ocr"):
                            raise RuleError(
                                "invalid_json",
                                "%s.modesOff[%d]" % (entry_field, index),
                                "invalid mode",
                            )
                        modes_off.append(mode)
                out["scenes"].append(
                    {
                        "pkg_spec": pkg,
                        "scene_id": scene_id,
                        "enabled": enabled,
                        "modes_off": modes_off,
                    }
                )
    return out


def _find_spec(entries, pkg, get_spec):
    for entry in entries:
        if get_spec(entry) == pkg:
            return entry
    best = None
    best_len = -1
    for entry in entries:
        spec = get_spec(entry)
        if spec.endswith(".") and pkg.startswith(spec):
            length = len(spec)
            if length > best_len:
                best = entry
                best_len = length
    return best


def _find_scene(overrides, pkg, scene_id):
    candidates = [entry for entry in overrides["scenes"] if entry["scene_id"] == scene_id]
    return _find_spec(candidates, pkg, lambda entry: entry["pkg_spec"])


def override_ignore_version(overrides, pkg):
    entry = _find_spec(overrides["apps"], pkg, lambda item: item["pkg_spec"])
    return bool(entry is not None and entry["ignore_version"])


def override_scene_enabled(overrides, pkg, scene_id):
    entry = _find_scene(overrides, pkg, scene_id)
    if entry is None or entry["enabled"] is None:
        return True
    return entry["enabled"]


def override_mode_enabled(overrides, pkg, scene_id, mode):
    entry = _find_scene(overrides, pkg, scene_id)
    if entry is None:
        return True
    return mode not in entry["modes_off"]


def override_version_group(overrides, app_key):
    for key, group_id in overrides["version_groups"]:
        if key == app_key:
            return group_id
    return None


# ---------------------------------------------------------------------------
# Fixture parsing (simulate case / CLI)
# ---------------------------------------------------------------------------


def parse_fixture_value(value, field="fixture"):
    if not isinstance(value, dict):
        raise RuleError("invalid_json", field, "fixture must be object")

    def req_str(key):
        if key not in value or not isinstance(value[key], str):
            raise RuleError("invalid_json", field + "." + key, "expected string")
        return value[key]

    def req_i64(key):
        if key not in value:
            raise RuleError("invalid_json", field + "." + key, "expected integer")
        number = ji64(value[key])
        if number is None:
            raise RuleError("invalid_json", field + "." + key, "expected integer")
        return number

    mode = req_str("mode")
    if mode not in ("a11y", "notice", "ocr"):
        raise RuleError("invalid_json", field + ".mode", "invalid mode")
    package = req_str("package")
    activity = req_str("activity")
    version_name = req_str("versionName")
    version_code = req_i64("versionCode")
    now_ms = req_i64("nowMs")
    ledger_currency = req_str("ledgerCurrency")

    texts = []
    if "texts" in value:
        raw_texts = value["texts"]
        if not isinstance(raw_texts, list):
            raise RuleError("invalid_json", field + ".texts", "expected array")
        for index, item in enumerate(raw_texts):
            if not isinstance(item, str):
                raise RuleError(
                    "invalid_json", "%s.texts[%d]" % (field, index), "expected string"
                )
            texts.append(item)

    lines = []
    if "lines" in value:
        raw_lines = value["lines"]
        if not isinstance(raw_lines, list):
            raise RuleError("invalid_json", field + ".lines", "expected array")
        for index, item in enumerate(raw_lines):
            line_field = "%s.lines[%d]" % (field, index)
            if not isinstance(item, dict):
                raise RuleError("invalid_json", line_field, "expected object")
            if "text" not in item or not isinstance(item["text"], str):
                raise RuleError("invalid_json", line_field + ".text", "expected string")
            line = {"text": item["text"]}
            for key in ("left", "top", "right", "bottom", "confPermille"):
                if key not in item:
                    raise RuleError("invalid_json", line_field + "." + key, "expected integer")
                number = ji64(item[key])
                if number is None:
                    raise RuleError("invalid_json", line_field + "." + key, "expected integer")
                line[key] = number
            lines.append(line)

    return {
        "mode": mode,
        "package": package,
        "activity": activity,
        "version_name": version_name,
        "version_code": version_code,
        "now_ms": now_ms,
        "texts": texts,
        "lines": lines,
        "ledger_currency": ledger_currency,
    }


def version_evidence(fixture):
    name = ascii_trim(fixture["version_name"])
    if not name:
        name = None
    code = fixture["version_code"]
    if code < 0:
        code = None
    return {"name": name, "code": code}


# ---------------------------------------------------------------------------
# Version constraints and groups (§5)
# ---------------------------------------------------------------------------


def _name_evidence(version):
    name = version["name"]
    if name is None:
        return None
    trimmed = ascii_trim(name)
    return trimmed if trimmed else None


def _code_evidence(version):
    code = version["code"]
    if code is None or code < 0:
        return None
    return code


def constraint_matches(constraint, version):
    if constraint_is_any(constraint):
        return True
    name = _name_evidence(version)
    code = _code_evidence(version)
    if constraint["names_any"]:
        if name is None or name not in constraint["names_any"]:
            return False
    if constraint["prefix"] is not None:
        if name is None or not name.startswith(constraint["prefix"]):
            return False
    if constraint["codes_min"] is not None:
        if code is None or code < constraint["codes_min"]:
            return False
    if constraint["codes_max"] is not None:
        if code is None or code > constraint["codes_max"]:
            return False
    if constraint["codes_any"]:
        if code is None or code not in constraint["codes_any"]:
            return False
    if constraint["exclude_codes"]:
        if code is None or code in constraint["exclude_codes"]:
            return False
    return True


def constraint_missing_evidence(constraint, version):
    return (constraint_needs_name(constraint) and _name_evidence(version) is None) or (
        constraint_needs_code(constraint) and _code_evidence(version) is None
    )


def _group_tier(constraint):
    if constraint["names_any"]:
        return 1
    if constraint["prefix"] is not None:
        return 2
    if constraint_needs_code(constraint):
        return 3
    return 4


def version_groups(app):
    groups = []
    for index, rule in enumerate(app["rules"]):
        found = None
        for group in groups:
            if group["id"] == rule["version_group_id"]:
                found = group
                break
        if found is not None:
            found["rule_count"] += 1
            found["rule_indices"].append(index)
        else:
            groups.append(
                {
                    "id": rule["version_group_id"],
                    "constraint": rule["version"],
                    "first_index": index,
                    "rule_count": 1,
                    "rule_indices": [index],
                }
            )
    groups.sort(
        key=lambda group: (
            _group_tier(group["constraint"]),
            -(
                len(group["constraint"]["prefix"])
                if _group_tier(group["constraint"]) == 2
                and group["constraint"]["prefix"] is not None
                else 0
            ),
            group["first_index"],
        )
    )
    return groups


# ---------------------------------------------------------------------------
# Evaluation (§4)
# ---------------------------------------------------------------------------


def _package_matches(spec, pkg):
    if spec.endswith("."):
        return pkg.startswith(spec)
    return pkg == spec


def _condition_matches(condition, texts):
    if condition["kind"] == "text":
        needle = condition["text"]
        return any(needle in text for text in texts)
    return label_value(texts, condition["label"], condition["value"]) is not None


def run_when(when, activity, texts):
    if when["activity_ids"]:
        if activity is None:
            return False
        if activity not in when["activity_ids"]:
            return False
    if activity is not None:
        if activity in when["exclude_activity_ids"]:
            return False
    for condition in when["all"]:
        if not _condition_matches(condition, texts):
            return False
    if when["any"]:
        if not any(_condition_matches(condition, texts) for condition in when["any"]):
            return False
    for condition in when["none"]:
        if _condition_matches(condition, texts):
            return False
    return True


def _extract_value(field, texts, now_ms):
    source = field["from"]
    if source in ("label", "lineAfter.label"):
        label = field["label"] or ""
        if field["take"] is not None:
            take = field["take"]
        else:
            take = "nextLine" if source == "lineAfter.label" else "nextText"
        raw = label_value(texts, label, take)
    elif source == "notice.title":
        raw = texts[0] if texts else None
    elif source == "notice.text":
        raw = " ".join(texts[1:]) if len(texts) > 1 else None
    elif source == "now":
        raw = str(now_ms)
    else:
        raw = None

    value_type = field["value_type"]
    normalized = None
    if raw is not None:
        if value_type == "string":
            normalized = raw if len(raw) > 0 else None
        elif value_type == "int":
            trimmed = ascii_trim(raw)
            if trimmed:
                number = parse_i64_ascii(trimmed)
                if number is not None:
                    normalized = str(number)
        elif value_type == "decimal":
            cents = parse_v1_amount(raw)
            if cents is not None:
                normalized = format_cents_decimal(cents)
        elif value_type == "epochMs":
            ms = parse_epoch_ms(raw)
            if ms is not None:
                normalized = str(ms)
        else:
            normalized = raw if len(raw) > 0 else None
    if normalized is not None and normalized != "":
        return True, normalized
    if field["optional"]:
        return True, None
    return False, None


def _resolve_template(template, variables, now_ms):
    out = []
    rest = template
    while True:
        start = rest.find("{")
        if start < 0:
            break
        out.append(rest[:start])
        after = rest[start + 1 :]
        end = after.find("}")
        if end < 0:
            return None
        token = after[:end]
        rest = after[end + 1 :]
        if token == "now":
            out.append(str(now_ms))
            continue
        if token.endswith("?"):
            name = token[:-1]
            optional = True
        else:
            name = token
            optional = False
        if name not in variables:
            return None
        value = variables[name]
        if value is not None:
            out.append(value)
        elif optional:
            pass
        else:
            return None
    out.append(rest)
    result = "".join(out)
    if result == "":
        return None
    return result


def _nonempty(value):
    if value is None or value == "":
        return None
    return value


def _ascii_upper(text):
    out = []
    for ch in text:
        if "a" <= ch <= "z":
            out.append(chr(ord(ch) - 32))
        else:
            out.append(ch)
    return "".join(out)


def _rule_page(rule):
    if rule["when"]["page_kind"] is not None:
        return rule["when"]["page_kind"]
    kind = rule["emit"]["kind"]
    if kind == "expense":
        return "PaySuccess"
    if kind == "income":
        return "ReceiveSuccess"
    if kind == "transfer":
        return "TransferSuccess"
    return "Unknown"


def _make_failure(pack, rule, reason):
    return {
        "pack_id": pack["id"],
        "rule_id": rule["id"],
        "scene_id": rule["scene"],
        "page": _rule_page(rule),
        "reason": reason,
    }


def _build_result(pack, rule, texts, now_ms):
    variables = dict((name, None) for name in EXTRACT_ORDER)
    extract = rule["extract"]
    for name in EXTRACT_ORDER:
        field = extract.get(name)
        if field is not None:
            ok, value = _extract_value(field, texts, now_ms)
            if not ok:
                return None, "extract_failed"
            variables[name] = value
        else:
            variables[name] = None

    emit = rule["emit"]
    kind = emit["kind"]
    amount_text = _resolve_template(emit["amount"], variables, now_ms)
    if amount_text is None:
        return None, "template_failed"
    amount = parse_v1_amount(amount_text)
    if amount is None or amount <= 0:
        return None, "amount_invalid"

    time_ms = now_ms
    if emit["time"] is not None:
        resolved = _resolve_template(emit["time"], variables, now_ms)
        if resolved is not None:
            trimmed = ascii_trim(resolved)
            if trimmed == "" or trimmed == "now":
                time_ms = now_ms
            else:
                parsed = parse_epoch_ms(trimmed)
                time_ms = parsed if parsed is not None else now_ms

    def emit_resolved(key):
        template = emit[key]
        if template is None:
            return None
        return _resolve_template(template, variables, now_ms)

    emit_merchant_raw = _nonempty(emit_resolved("merchant"))
    extract_merchant = variables["merchant"]
    emit_note_raw = _nonempty(emit_resolved("note"))
    extract_note = variables["note"]
    merchant = emit_merchant_raw if emit_merchant_raw is not None else extract_merchant
    if emit_note_raw is not None:
        note = emit_note_raw
    elif extract_note is not None:
        note = extract_note
    elif emit_merchant_raw is not None:
        note = emit_merchant_raw
    elif extract_merchant is not None:
        note = extract_merchant
    else:
        note = ""

    account_name = _nonempty(emit_resolved("accountFrom"))
    if account_name is None:
        account_name = variables["account"]
    target_account_name = _nonempty(emit_resolved("accountTo"))
    if target_account_name is None:
        target_account_name = variables["accountTo"]
    category_name = _nonempty(emit_resolved("categoryHint"))
    raw_order_id = _nonempty(emit_resolved("orderId"))
    if raw_order_id is None:
        raw_order_id = variables["orderId"]
    order_id = sanitize_v1_order_id(raw_order_id) if raw_order_id is not None else None

    currency = None
    if emit["currency"] is not None:
        resolved_currency = _resolve_template(emit["currency"], variables, now_ms)
        if resolved_currency is not None and resolved_currency != "":
            currency = _ascii_upper(ascii_trim(resolved_currency))

    result = {
        "pack_id": pack["id"],
        "rule_id": rule["id"],
        "scene_id": rule["scene"],
        "page": _rule_page(rule),
        "kind": kind,
        "amount": amount,
        "occurred_at": time_ms,
        "note": note,
        "merchant": merchant,
        "account_name": account_name,
        "target_account_name": target_account_name,
        "category_name": category_name,
        "currency": currency,
        "order_id": order_id,
        "version_unknown": False,
    }
    return result, None


def _eval_rule(pack, rule, activity, texts, now_ms):
    if not run_when(rule["when"], activity, texts):
        return None, "condition_failed"
    return _build_result(pack, rule, texts, now_ms)


def eval_pack_mode(pack, package, activity, texts, mode, now_ms, version, overrides):
    ignore_version = override_ignore_version(overrides, package)
    matched_any_app = False
    last_kind = None
    last_payload = None
    for app_index, app in enumerate(pack["apps"]):
        if not any(_package_matches(spec, package) for spec in app["package_names"]):
            continue
        matched_any_app = True
        app_key = "sub:%s:%d" % (pack["id"], app_index)
        groups = version_groups(app)
        stored = override_version_group(overrides, app_key)
        manual_group = None
        if stored is not None:
            for group in groups:
                if group["id"] == stored:
                    manual_group = group
                    break

        if ignore_version:
            any_rule = False
            last_fail = None
            for rule in app["rules"]:
                if rule["mode"] != mode:
                    continue
                any_rule = True
                result, reason = _eval_rule(pack, rule, activity, texts, now_ms)
                if result is not None:
                    result["version_unknown"] = False
                    return "matched", result
                last_fail = _make_failure(pack, rule, reason)
            if last_fail is not None:
                last_kind, last_payload = "rule_failed", last_fail
            elif not any_rule:
                last_kind, last_payload = "version_not_matched", None
            continue

        if manual_group is not None:
            any_rule = False
            last_fail = None
            for index in manual_group["rule_indices"]:
                rule = app["rules"][index]
                if rule["mode"] != mode:
                    continue
                any_rule = True
                result, reason = _eval_rule(pack, rule, activity, texts, now_ms)
                if result is not None:
                    result["version_unknown"] = False
                    return "matched", result
                last_fail = _make_failure(pack, rule, reason)
            if not any_rule:
                return "manual_group_missing_for_mode", None
            if last_fail is not None:
                return "manual_group_no_draft", last_fail
            return "manual_group_missing_for_mode", None

        candidate_groups = [
            group
            for group in groups
            if any(app["rules"][index]["mode"] == mode for index in group["rule_indices"])
        ]
        if not candidate_groups:
            last_kind, last_payload = "version_not_matched", None
            continue
        matching_groups = [
            group
            for group in candidate_groups
            if constraint_matches(group["constraint"], version)
        ]
        if not matching_groups:
            last_kind, last_payload = "version_not_matched", None
            continue
        missing_evidence = any(
            (not constraint_is_any(group["constraint"]))
            and constraint_missing_evidence(group["constraint"], version)
            for group in candidate_groups
        )
        last_fail = None
        for group in matching_groups:
            none_group = constraint_is_any(group["constraint"])
            for index in group["rule_indices"]:
                rule = app["rules"][index]
                if rule["mode"] != mode:
                    continue
                result, reason = _eval_rule(pack, rule, activity, texts, now_ms)
                if result is not None:
                    result["version_unknown"] = bool(none_group and missing_evidence)
                    return "matched", result
                last_fail = _make_failure(pack, rule, reason)
        if last_fail is not None:
            last_kind, last_payload = "rule_failed", last_fail
        else:
            last_kind, last_payload = "version_not_matched", None
    if not matched_any_app:
        return "pack_no_match", None
    if last_kind is None:
        return "version_not_matched", None
    return last_kind, last_payload


# ---------------------------------------------------------------------------
# Simulation (§附录 A)
# ---------------------------------------------------------------------------


def _empty_sim(reason):
    return {
        "matchedPackId": None,
        "matchedRuleId": None,
        "sceneId": None,
        "page": "None",
        "blocked": None,
        "versionUnknown": False,
        "draft": None,
        "reason": reason,
    }


def _failure_sim(failure, reason):
    scene = failure["scene_id"]
    if scene == "":
        scene = None
    return {
        "matchedPackId": failure["pack_id"],
        "matchedRuleId": failure["rule_id"],
        "sceneId": scene,
        "page": failure["page"],
        "blocked": None,
        "versionUnknown": False,
        "draft": None,
        "reason": reason,
    }


def _draft_sim(result, currency):
    return {
        "kind": result["kind"],
        "amountCents": result["amount"],
        "occurredAtMs": result["occurred_at"],
        "note": result["note"],
        "merchant": result["merchant"] if result["merchant"] is not None else "",
        "accountName": result["account_name"] if result["account_name"] is not None else "",
        "targetAccountName": (
            result["target_account_name"] if result["target_account_name"] is not None else ""
        ),
        "categoryName": result["category_name"] if result["category_name"] is not None else "",
        "orderId": result["order_id"],
        "currency": currency,
    }


def _matched_sim(result, fixture, overrides, mode):
    sim = {
        "matchedPackId": result["pack_id"],
        "matchedRuleId": result["rule_id"],
        "sceneId": result["scene_id"] if result["scene_id"] != "" else None,
        "page": result["page"],
        "blocked": None,
        "versionUnknown": bool(result["version_unknown"]),
        "draft": None,
        "reason": None,
    }
    scene = result["scene_id"]
    if not override_scene_enabled(overrides, fixture["package"], scene):
        sim["blocked"] = "scene_disabled"
        return sim
    if not override_mode_enabled(overrides, fixture["package"], scene, mode):
        sim["blocked"] = "mode_disabled"
        return sim
    if mode == "ocr":
        currency = result["currency"] if result["currency"] is not None else "CNY"
        if not is_iso_currency_code(currency):
            sim["reason"] = "ocr_invalid_currency"
            return sim
        if currency != fixture["ledger_currency"]:
            sim["reason"] = "ocr_currency_mismatch"
            return sim
        sim["draft"] = _draft_sim(result, currency)
        return sim
    sim["draft"] = _draft_sim(result, None)
    return sim


def _pack_supports(packs, package):
    for _, pack in packs:
        for app in pack["apps"]:
            if any(_package_matches(spec, package) for spec in app["package_names"]):
                return True
    return False


def _eval_packs(packs, fixture, activity, texts, mode, version, overrides, now_ms):
    last_failure = None
    last_special = None
    manual_missing = False
    for _, pack in packs:
        kind, payload = eval_pack_mode(
            pack,
            fixture["package"],
            activity,
            texts,
            mode,
            now_ms,
            version,
            overrides,
        )
        if kind == "matched":
            return _matched_sim(payload, fixture, overrides, mode)
        if kind == "manual_group_missing_for_mode":
            manual_missing = True
        elif kind == "manual_group_no_draft":
            last_failure = _failure_sim(payload, "manual_group_no_draft")
        elif kind == "rule_failed":
            last_failure = _failure_sim(payload, payload["reason"])
        elif kind == "version_not_matched":
            last_special = _empty_sim("version_not_matched")
    if last_failure is not None:
        return last_failure
    if manual_missing:
        return _empty_sim("manual_group_missing_for_mode")
    return last_special


def simulate_packs(packs, fixture, overrides):
    """packs is a list of (importedAtMs, compiled_pack), already sorted."""
    version = version_evidence(fixture)
    mode = fixture["mode"]
    if mode == "a11y":
        texts = fixture["texts"]
        if not texts or all(ascii_trim(text) == "" for text in texts):
            return _empty_sim("no_text")
        if is_own_ui(texts):
            return _empty_sim("own_ui")
        if is_ignored_page(fixture["package"], fixture["activity"], texts):
            return _empty_sim("ignored_page")
        result = _eval_packs(
            packs,
            fixture,
            fixture["activity"],
            texts,
            "a11y",
            version,
            overrides,
            fixture["now_ms"],
        )
        return result if result is not None else _empty_sim("no_rule_matched")
    if mode == "notice":
        texts = fixture["texts"]
        if not texts or all(ascii_trim(text) == "" for text in texts):
            return _empty_sim("no_text")
        title = ascii_trim(texts[0])
        body = " ".join(texts[1:])
        joined = title + " " + body
        if not subscription_notification_content_allowed(joined):
            return _empty_sim("notification_gate")
        result = _eval_packs(
            packs,
            fixture,
            None,
            texts,
            "notice",
            version,
            overrides,
            fixture["now_ms"],
        )
        return result if result is not None else _empty_sim("no_rule_matched")
    lines = fixture["lines"]
    if not lines or all(ascii_trim(line["text"]) == "" for line in lines):
        return _empty_sim("no_text")
    if not _pack_supports(packs, fixture["package"]):
        return _empty_sim("unsupported_package")
    if is_list_page(lines):
        return _empty_sim("list_page")
    ordered = sorted(lines, key=lambda line: (line["top"], line["left"]))
    texts = [line["text"] for line in ordered]
    result = _eval_packs(
        packs,
        fixture,
        None,
        texts,
        "ocr",
        version,
        overrides,
        fixture["now_ms"],
    )
    return result if result is not None else _empty_sim("no_rule_matched")


def sort_pack_entries(entries):
    entries = sorted(entries, key=lambda item: (item[0], item[1]["id"]))
    return entries


def dumps_result_json(result):
    # Compact fixed-key-order JSON output (keys are already in the frozen order).
    import json

    return json.dumps(result, ensure_ascii=False, separators=(",", ":"))
