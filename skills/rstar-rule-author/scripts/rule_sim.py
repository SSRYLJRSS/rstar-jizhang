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


# === v2 simulator ===


class _V2Missing(object):
    __slots__ = ()

    def __repr__(self):
        return "V2_MISSING"


V2_MISSING = _V2Missing()


class _V2Amount(object):
    __slots__ = ("cents",)

    def __init__(self, cents):
        self.cents = cents

    def __eq__(self, other):
        return isinstance(other, _V2Amount) and self.cents == other.cents


class _V2Record(object):
    __slots__ = ("kind", "fields")

    def __init__(self, kind, fields):
        self.kind = kind
        self.fields = fields

    def __eq__(self, other):
        return (
            isinstance(other, _V2Record)
            and self.kind == other.kind
            and self.fields == other.fields
        )


_V2_ASCII_WS = " \t\n\r\x0b\x0c"
_V2_UNICODE_WS = set(
    "\t\n\x0b\x0c\r \x85\xa0\u1680"
    "\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200a"
    "\u2028\u2029\u202f\u205f\u3000"
)
_V2_I64_MIN = -(1 << 63)
_V2_I64_MAX = (1 << 63) - 1
_V2_AMOUNT_LIMIT = 999999900

_V2_REASON_CODES = (
    "no_match",
    "no_rule_matched",
    "no_text",
    "own_ui",
    "ignored_page",
    "unsupported_package",
    "list_page",
    "notification_gate",
    "disabled_by_override",
    "scene_disabled",
    "mode_disabled",
    "selector_missing",
    "selector_ambiguous",
    "anchor_not_found",
    "anchor_ambiguous",
    "transform_failed",
    "value_too_long",
    "extract_missing",
    "extract_ambiguous",
    "number_overflow",
    "amount_invalid",
    "template_failed",
    "map_missing",
    "direction_missing",
    "direction_ambiguous",
    "direction_conflict",
    "time_invalid",
    "detail_stale",
    "ocr_anchor_missing",
    "currency_ambiguous",
    "validation_failed",
    "stopped_by_rule",
    "budget_exceeded",
)

_V2_OCR_TOKEN_VARIANTS = {
    "ocr:FailedPage": "FailedPage",
    "ocr:MultipleAmounts": "MultipleAmounts",
    "ocr:NoAmount": "NoAmount",
    "ocr:NoTime": "NoTime",
    "ocr:CurrencyAmbiguous": "CurrencyAmbiguous",
    "ocr:DirectionAmbiguous": "DirectionAmbiguous",
}

_V2_OCR_PRIORITY = {
    "NoText": 1,
    "UnsupportedPackage": 1,
    "ListPage": 1,
    "SceneDisabled": 2,
    "ModeDisabled": 2,
    "MultipleAmounts": 3,
    "CurrencyAmbiguous": 3,
    "DirectionAmbiguous": 3,
    "NoTime": 3,
    "NoAmount": 3,
    "FailedPage": 4,
    "VersionMismatch": 5,
    "NoRule": 6,
}

_V2_COORD_CLAMP = 536_870_911
_V2_ACCOUNT_HINT_KEEP_PACKAGES = (
    "com.eg.android.AlipayGphone",
    "com.mybank.android.phone",
    "com.tencent.mm",
)

_V2_ISO_4217_ACTIVE = frozenset(ISO_4217_ACTIVE)
_V2_CURRENCY_SYMBOLS = {
    "€": "EUR",
    "£": "GBP",
    "円": "JPY",
    "₩": "KRW",
    "฿": "THB",
    "₹": "INR",
    "₽": "RUB",
    "₺": "TRY",
}
_V2_LATIN_CURRENCY_WORDS = (
    (("us", "dollar"), "USD"),
    (("us", "dollars"), "USD"),
    (("hong", "kong", "dollar"), "HKD"),
    (("hong", "kong", "dollars"), "HKD"),
    (("japanese", "yen"), "JPY"),
    (("euro",), "EUR"),
    (("euros",), "EUR"),
    (("british", "pound"), "GBP"),
    (("british", "pounds"), "GBP"),
    (("chinese", "yuan"), "CNY"),
    (("renminbi",), "CNY"),
)
_V2_ZH_CURRENCY_WORDS = (
    ("瑞士法郎", "CHF"),
    ("新加坡元", "SGD"),
    ("印度卢比", "INR"),
    ("澳门元", "MOP"),
    ("新台币", "TWD"),
    ("人民币", "CNY"),
    ("美元", "USD"),
    ("日元", "JPY"),
    ("日币", "JPY"),
    ("港元", "HKD"),
    ("港币", "HKD"),
    ("欧元", "EUR"),
    ("英镑", "GBP"),
    ("韩元", "KRW"),
    ("澳元", "AUD"),
    ("加元", "CAD"),
    ("瑞郎", "CHF"),
    ("卢布", "RUB"),
    ("台币", "TWD"),
    ("泰铢", "THB"),
    ("越南盾", "VND"),
    ("印尼盾", "IDR"),
    ("林吉特", "MYR"),
    ("迪拉姆", "AED"),
)
_V2_ZH_AMBIGUOUS_WORDS = ("外币", "比索", "里亚尔")
_V2_NON_CURRENCY_LABELS = (
    "商户全称",
    "商户名称",
    "商户",
    "付款商家",
    "付款备注",
    "备注",
    "说明",
    "交易说明",
    "商品",
    "商品名称",
    "商品说明",
    "收款方",
    "付款方",
    "收款人",
    "付款人",
    "对方账号",
    "对方",
    "支付方式",
    "付款方式",
    "收款方式",
    "账户",
    "交易时间",
    "支付时间",
    "付款时间",
    "创建时间",
    "下单时间",
    "转账时间",
    "交易单号",
    "交易订单号",
    "商户单号",
    "付款单号",
    "订单编号",
    "Merchant",
    "Remark",
    "Note",
    "Memo",
    "Description",
    "Payee",
    "Payer",
    "Payment Method",
    "Transaction No.",
    "Transaction No",
    "Transaction ID",
    "Order Number",
    "Payment Time",
    "Transaction Time",
    "Created Time",
)
_V2_CURRENCY_LABELS = ("币种", "货币", "Currency", "Currency Type", "结算币种")

_V2_NOTIF_AMOUNT_LABELS = ("实付", "付款金额", "支付金额", "订单金额", "实付金额")
_V2_NOTIF_SKIP_WORDS = ("优惠", "立减", "满减", "抵扣", "券", "红包", "积分", "额度", "原价")
_V2_NOTIF_SEGMENT_PUNCT = set("，,。;；\n|、")

_V2_PRIORITY_LABELS = ("实付", "付款金额", "支付金额", "订单金额", "实付金额")
_V2_AMOUNT_LABELS = (
    "金额",
    "实付",
    "应付",
    "合计",
    "需付款",
    "付款金额",
    "订单金额",
    "支付金额",
    "收款金额",
)
_V2_ORDER_HINTS = ("单号", "流水", "尾号", "时间", "日期")
_V2_PAY_CONTEXT = ("支付成功", "付款成功", "收款成功", "转账成功")
_V2_METHOD_KEYS = ("交易方式", "付款方式", "支付方式", "资金渠道", "支付工具")
_V2_MERCHANT_NOISE_KEYS = (
    "支付成功",
    "付款成功",
    "交易方式",
    "付款方式",
    "支付方式",
    "资金渠道",
    "支付工具",
    "完成",
    "返回",
    "查看订单",
    "当前状态",
    "商户单号",
    "交易单号",
    "向商家付款",
    "二维码收款",
    "更改",
    "已选择",
)

_V2_UNIONPAY_FIELDS = (
    "交易类型",
    "商户名称",
    "乘车线路",
    "订单时间",
    "扣款时间",
    "交易时间",
    "付款卡号",
    "支付方式",
    "付款卡",
    "收款卡",
    "信用卡卡号",
    "订单金额",
    "订单编号",
    "订单状态",
    "商户订单号",
    "优惠抵扣",
    "银行名称",
    "交易流水号",
    "付款凭证号",
    "手机号码",
    "面值",
    "用户号",
    "转入卡号",
    "转出金额",
    "收款方附言",
)

_V2_NEGATION_TOKENS = frozenset(
    (
        "not",
        "no",
        "never",
        "unpaid",
        "unreceived",
        "failed",
        "fail",
        "failure",
        "pending",
        "waiting",
        "cancelled",
        "canceled",
        "refunded",
        "refund",
        "declined",
        "expired",
        "closed",
        "void",
        "voided",
    )
)
_V2_GENERIC_EXPENSE_ANCHORS = ("交易成功",)
_V2_ZH_EXPENSE_ANCHORS = (
    "支付成功",
    "付款成功",
    "扣款成功",
    "消费成功",
    "已支付",
    "交易成功",
    "付款完成",
)
_V2_ZH_INCOME_ANCHORS = ("收款成功", "收款到账", "已到账", "已收款", "已存入零钱")
_V2_MERCHANT_TRANSFER_ANCHORS = ("商家转账",) + _V2_ZH_INCOME_ANCHORS
_V2_EN_EXPENSE_ANCHORS = ("Payment Successful", "Payment Completed")
_V2_EN_INCOME_ANCHORS = ("Payment Received", "Payment Received Successfully")
_V2_ZH_TIME_LABELS = ("支付时间", "交易时间", "付款时间", "创建时间", "下单时间", "转账时间")
_V2_EN_TIME_LABELS = ("Payment Time", "Transaction Time", "Created Time")
_V2_ZH_ORDER_LABELS = ("交易单号", "交易订单号", "交易号", "商户单号", "订单编号", "付款单号")
_V2_EN_ORDER_LABELS = (
    "Transaction No.",
    "Transaction No",
    "Transaction ID",
    "Order Number",
)
_V2_STANDALONE_CONTEXT_ANCHORS = (
    "账单详情",
    "商家转账",
    "支付时间",
    "交易时间",
    "付款时间",
    "下单时间",
    "转账时间",
    "付款方式",
    "支付方式",
    "收款方式",
    "商品说明",
    "当前状态",
    "商户名称",
    "商户全称",
    "付款商家",
    "收款方",
    "转账金额",
    "交易单号",
    "交易订单号",
    "商户单号",
    "付款单号",
    "订单编号",
    "付款备注",
)

_V2_DEFAULT_CATEGORY_EXPENSE_RAW = """抽纸|生活用品
服务费|手续费
玩具|文具玩具
大桥|过路过桥
高速公路|过路过桥
ETC|过路过桥
药房|医疗药品
药店|医疗药品
药行|医疗药品
门诊|挂号门诊
医院|挂号门诊
骑行|自行车
青奇|自行车
单车|自行车
青桔|自行车
打车|打车
出行|打车
快车|打车
高德|打车
花小猪|打车
出租车|打车
铁路|火车
中铁|火车
供电|水电燃气
燃气|水电燃气
电费|水电燃气
水费|水电燃气
自来水|水电燃气
电力|水电燃气
生活缴费|水电燃气
红包|礼金红包
汽车站|长途汽车
客运|长途汽车
汽车票|长途汽车
汽车运输|长途汽车
途游|长途汽车
茶|饮料
饮料|饮料
星巴克|饮料
咖啡|饮料
气泡水|饮料
可乐|饮料
雪碧|饮料
七喜|饮料
益禾堂|饮料
蜜雪冰城|饮料
coffee|饮料
烧仙草|饮料
友宝|饮料
水果|水果
鲜果|水果
停车|停车费
车位|停车费
爱奇艺|影视会员
音乐|影视会员
视频|影视会员
绿钻|影视会员
书|报刊书籍
教材|报刊书籍
考试|培训考试
淘票票|电影
猫眼|电影
手机充值|话费
充值面值|话费
话费|话费
游戏|网游电玩
点数|网游电玩
点卡|网游电玩
点券|网游电玩
电竞|网游电玩
网易BUFF|网游电玩
miHoYo|网游电玩
地铁|地铁
轨道|地铁
丰巢|快递邮政
快递|快递邮政
取件|快递邮政
速运|快递邮政
顺丰|快递邮政
菜鸟|快递邮政
京邦达|快递邮政
石化|加油
充电桩|加油
石油|加油
美发|美发美容
造型|美发美容
快剪|美发美容
剪吹|美发美容
理发|美发美容
发廊|美发美容
航空|飞机
航班|飞机
小星记账|软件会员
激活|软件会员
充值|虚拟充值
服饰|服饰鞋包
鞋|服饰鞋包
帽|服饰鞋包
衣|服饰鞋包
裤|服饰鞋包
袜|服饰鞋包
男装|服饰鞋包
女装|服饰鞋包
童装|服饰鞋包
HM|服饰鞋包
UNIQLO|服饰鞋包
餐|$meal
早点|$meal
辣|$meal
饭|$meal
饺|$meal
煎|$meal
面|$meal
鸡|$meal
鸭|$meal
肉|$meal
烧|$meal
粥|$meal
包子|$meal
堡|$meal
汤|$meal
味|$meal
炒|$meal
烤|$meal
排档|$meal
粉|$meal
小吃|$meal
馒|$meal
馍|$meal
饼|$meal
菜|$meal
海底捞|$meal
馄饨|$meal
火锅|$meal
周麻婆|$meal
醉得意|$meal
肯德基|$meal
外卖|$meal
华莱士|$meal
麦当劳|$meal
德克士|$meal
美团|$meal
拉扎斯|$meal
食|$meal
饿了么|$meal
小厨|$meal
点心|$meal"""
_V2_DEFAULT_CATEGORY_EXPENSE = tuple(
    tuple(line.split("|", 1)) for line in _V2_DEFAULT_CATEGORY_EXPENSE_RAW.splitlines()
)
_V2_PUBLIC_TRANSIT_WORDS = (
    "乘车",
    "公共交通",
    "公交",
    "通卡",
    "交通卡",
    "交通联合",
    "城市通",
    "交通汽运",
    "琴岛通",
    "燕赵通",
    "武汉通",
    "明珠卡",
    "盛京通",
    "长安通",
    "吉林通",
    "潇湘卡",
    "深圳通",
    "赣州通",
    "岭南通",
    "泉城通",
    "绍兴通",
    "绿城通",
    "天府通",
    "甬城通",
    "东莞通",
)
_V2_SHOPPING_WORDS = ("便利", "超市", "京东", "拼多多", "天猫", "淘宝", "闲鱼")


class _V2BudgetError(Exception):
    def __init__(self, scope):
        Exception.__init__(self, scope)
        self.scope = scope


class _V2Failure(Exception):
    def __init__(
        self,
        reason_code,
        reason_text=None,
        ocr_error=None,
        stop=False,
        validation_token=False,
    ):
        Exception.__init__(self, reason_code)
        self.reason_code = reason_code
        self.reason_text = reason_text
        self.ocr_error = ocr_error
        self.stop = stop
        self.validation_token = validation_token


class _V2Stopped(Exception):
    def __init__(self, variant, reason_text):
        Exception.__init__(self, variant)
        self.variant = variant
        self.reason_text = reason_text


class _V2EmitMatched(object):
    __slots__ = ("result",)

    def __init__(self, result):
        self.result = result


class _V2Budget(object):
    def __init__(self):
        self.rule_used = 0
        self.pack_used = 0
        self.event_used = 0
        self.exceeded = False

    def begin_pack(self):
        self.pack_used = 0

    def begin_rule(self):
        self.rule_used = 0

    def charge(self, count=1):
        if count <= 0:
            return
        self.rule_used += count
        self.pack_used += count
        self.event_used += count
        if self.event_used > 500000:
            self.exceeded = True
            raise _V2BudgetError("event")
        if self.pack_used > 100000:
            self.exceeded = True
            raise _V2BudgetError("pack")
        if self.rule_used > 10000:
            self.exceeded = True
            raise _V2BudgetError("rule")


def _v2_i64(value):
    if isinstance(value, bool):
        return None
    if isinstance(value, int):
        return value if _V2_I64_MIN <= value <= _V2_I64_MAX else None
    number = ji64(value)
    if number is None or number < _V2_I64_MIN or number > _V2_I64_MAX:
        return None
    return number


def _v2_jnum_tree(value):
    from rule_common import JNum

    if isinstance(value, bool):
        return value
    if isinstance(value, int):
        return JNum(str(value))
    if isinstance(value, list):
        return [_v2_jnum_tree(item) for item in value]
    if isinstance(value, dict):
        return {key: _v2_jnum_tree(item) for key, item in value.items()}
    return value


def _v2_plain_tree(value):
    if value is None or isinstance(value, (str, bool)):
        return value
    number = ji64(value)
    if number is not None:
        return number
    if isinstance(value, list):
        return [_v2_plain_tree(item) for item in value]
    if isinstance(value, dict):
        return {
            key: _v2_plain_tree(item) for key, item in value.items()
        }
    return value


def _v2_checked_add(a, b):
    value = a + b
    return value if _V2_I64_MIN <= value <= _V2_I64_MAX else None


def _v2_checked_mul(a, b):
    value = a * b
    return value if _V2_I64_MIN <= value <= _V2_I64_MAX else None


def _v2_u_trim(text):
    start = 0
    end = len(text)
    while start < end and text[start] in _V2_UNICODE_WS:
        start += 1
    while end > start and text[end - 1] in _V2_UNICODE_WS:
        end -= 1
    return text[start:end]


def _v2_u_trim_left(text):
    start = 0
    while start < len(text) and text[start] in _V2_UNICODE_WS:
        start += 1
    return text[start:]


def _v2_ascii_trim(text):
    return ascii_trim(text)


def _v2_ascii_fold(text):
    out = []
    for ch in text:
        if "A" <= ch <= "Z":
            out.append(chr(ord(ch) + 32))
        else:
            out.append(ch)
    return "".join(out)


def _v2_normalize_width(text):
    out = []
    for ch in text:
        code = ord(ch)
        if 0xFF01 <= code <= 0xFF5E:
            out.append(chr(code - 0xFEE0))
        elif code == 0x3000:
            out.append(" ")
        else:
            out.append(ch)
    return "".join(out)


def _v2_normalize_fullwidth_ascii(text):
    out = []
    for ch in text:
        code = ord(ch)
        if 0xFF10 <= code <= 0xFF19:
            out.append(chr(code - 0xFF10 + 0x30))
        elif code == 0xFF0E:
            out.append(".")
        elif code == 0xFF0C:
            out.append(",")
        elif code == 0xFF0B:
            out.append("+")
        elif code in (0xFF0D, 0x2212, 0x2014, 0x2013):
            out.append("-")
        elif code == 0xFF1A:
            out.append(":")
        elif code == 0xFF05:
            out.append("%")
        else:
            out.append(ch)
    return "".join(out)


def _v2_charge(budget, count=1):
    if budget is not None:
        budget.charge(count)


def _v2_rust_parse_int(text):
    if not text:
        return None
    index = 0
    negative = False
    if text[0] in "+-":
        negative = text[0] == "-"
        index = 1
    if index >= len(text):
        return None
    digits = text[index:]
    if any(not _v2_is_ascii_digit(ch) for ch in digits):
        return None
    value = int(digits, 10)
    if negative:
        value = -value
    if value < _V2_I64_MIN or value > _V2_I64_MAX:
        return None
    return value


def _v2_is_ascii_digit(ch):
    return "0" <= ch <= "9"


def _v2_is_ascii_alnum(ch):
    return (
        ("0" <= ch <= "9")
        or ("A" <= ch <= "Z")
        or ("a" <= ch <= "z")
    )


def _v2_is_ascii_alpha(ch):
    return ("A" <= ch <= "Z") or ("a" <= ch <= "z")


def _v2_tokenize_non_ascii_alnum(text, ascii_case_insensitive=True):
    tokens = []
    current = []
    for ch in text:
        if _v2_is_ascii_alnum(ch):
            current.append(
                _v2_ascii_fold(ch) if ascii_case_insensitive else ch
            )
        elif current:
            tokens.append("".join(current))
            current = []
    if current:
        tokens.append("".join(current))
    return tokens


def _v2_contains_token_sequence(haystack, needle):
    if not needle or len(needle) > len(haystack):
        return False
    width = len(needle)
    for index in range(len(haystack) - width + 1):
        if haystack[index : index + width] == needle:
            return True
    return False


def _v2_is_number(value):
    return isinstance(value, _V2Amount) or (
        isinstance(value, int) and not isinstance(value, bool)
    )


def _v2_number_value(value):
    if isinstance(value, _V2Amount):
        return value.cents
    if isinstance(value, int) and not isinstance(value, bool):
        return value
    return None


def _v2_equal(left, right):
    if left is V2_MISSING or right is V2_MISSING:
        return False
    if _v2_is_number(left) and _v2_is_number(right):
        return _v2_number_value(left) == _v2_number_value(right)
    if isinstance(left, bool) or isinstance(right, bool):
        return isinstance(left, bool) and isinstance(right, bool) and left == right
    return left == right


def _v2_canonical(value):
    if value is V2_MISSING:
        return ("missing",)
    if isinstance(value, _V2Amount):
        return ("amount", value.cents)
    if isinstance(value, bool):
        return ("bool", value)
    if isinstance(value, int):
        return ("int", value)
    if isinstance(value, str):
        return ("string", value)
    if isinstance(value, list):
        return ("array", tuple(_v2_canonical(item) for item in value))
    if isinstance(value, _V2Record):
        return (
            "record",
            value.kind,
            tuple((key, _v2_canonical(val)) for key, val in value.fields.items()),
        )
    if isinstance(value, dict):
        return (
            "dict",
            tuple(
                (key, _v2_canonical(value[key])) for key in sorted(value)
            ),
        )
    return ("other", repr(value))


def _v2_path_parse(raw):
    if not isinstance(raw, str) or not raw:
        return None
    n = len(raw)
    if not ("a" <= raw[0] <= "z"):
        return None
    index = 1
    while index < n and (
        ("A" <= raw[index] <= "Z")
        or ("a" <= raw[index] <= "z")
        or ("0" <= raw[index] <= "9")
        or raw[index] == "_"
    ):
        index += 1
    root = raw[:index]
    if len(root) > 64:
        return None
    segments = []
    while index < n:
        ch = raw[index]
        if ch == ".":
            index += 1
            if index >= n or not ("a" <= raw[index] <= "z"):
                return None
            start = index
            index += 1
            while index < n and (
                ("A" <= raw[index] <= "Z")
                or ("a" <= raw[index] <= "z")
                or ("0" <= raw[index] <= "9")
                or raw[index] == "_"
            ):
                index += 1
            field = raw[start:index]
            if len(field) > 64:
                return None
            segments.append(("field", field))
        elif ch == "[":
            index += 1
            start = index
            while index < n and _v2_is_ascii_digit(raw[index]):
                index += 1
            if index == start or index >= n or raw[index] != "]":
                return None
            digits = raw[start:index]
            if len(digits) > 1 and digits[0] == "0":
                return None
            number = int(digits, 10)
            if number > 255:
                return None
            index += 1
            segments.append(("index", number))
        else:
            return None
    return (root, segments)


def _v2_template_parse(raw):
    placeholders = []
    literal = False
    index = 0
    while index < len(raw):
        ch = raw[index]
        if ch == "{":
            close = raw.find("}", index + 1)
            if close < 0:
                return None
            content = raw[index + 1 : close]
            optional = content.endswith("?")
            if optional:
                content = content[:-1]
            parsed = _v2_path_parse(content)
            if parsed is None:
                return None
            placeholders.append((parsed, optional))
            index = close + 1
        elif ch == "}":
            return None
        else:
            literal = True
            next_open = raw.find("{", index)
            next_close = raw.find("}", index)
            choices = [pos for pos in (next_open, next_close) if pos >= 0]
            index = min(choices) if choices else len(raw)
    return placeholders, (not literal and len(placeholders) == 1)


def _v2_resolve_path(parsed, frame, now_ms):
    root, segments = parsed
    if root == "now":
        value = now_ms
    else:
        value = frame.get(root, V2_MISSING)
    for kind, key in segments:
        if value is V2_MISSING:
            return V2_MISSING
        if kind == "field":
            if isinstance(value, _V2Record):
                value = value.fields.get(key, V2_MISSING)
            elif isinstance(value, dict):
                value = value.get(key, V2_MISSING)
            else:
                return V2_MISSING
        else:
            if not isinstance(value, list) or key >= len(value):
                return V2_MISSING
            value = value[key]
    return value


def _v2_resolve_path_string(raw, frame, now_ms):
    parsed = _v2_path_parse(raw)
    if parsed is None:
        return V2_MISSING
    return _v2_resolve_path(parsed, frame, now_ms)


def _v2_resolve_value_source(raw, frame, now_ms):
    if not isinstance(raw, str) or not raw.startswith("value:"):
        return V2_MISSING
    return _v2_resolve_path_string(raw[6:], frame, now_ms)


def _v2_resolve_value_ref(value, defs):
    if isinstance(value, dict) and "valueRef" in value:
        return defs["values"].get(value["valueRef"], V2_MISSING)
    return value


def _v2_resolve_string_list(value, defs):
    resolved = _v2_resolve_value_ref(value, defs)
    if resolved is V2_MISSING:
        return V2_MISSING
    if isinstance(resolved, list):
        return list(resolved)
    return V2_MISSING


def _v2_serialize_value(value):
    if value is V2_MISSING:
        return None
    if isinstance(value, _V2Amount):
        cents = value.cents
        sign = "-" if cents < 0 else ""
        value_cents = -cents if cents < 0 else cents
        return "%s%d.%02d" % (sign, value_cents // 100, value_cents % 100)
    if isinstance(value, bool):
        return None
    if isinstance(value, int):
        return str(value)
    if isinstance(value, str):
        return value
    return None


def _v2_render_template(raw, frame, now_ms, budget, missing_code="template_failed"):
    parsed = _v2_template_parse(raw)
    if parsed is None:
        raise _V2Failure("template_failed")
    placeholders, _single = parsed
    out = []
    index = 0
    while index < len(raw):
        if raw[index] == "{":
            close = raw.find("}", index + 1)
            content = raw[index + 1 : close]
            optional = content.endswith("?")
            if optional:
                content = content[:-1]
            path = _v2_path_parse(content)
            value = _v2_resolve_path(path, frame, now_ms)
            budget.charge(1)
            if value is V2_MISSING:
                if optional:
                    out.append("")
                else:
                    return V2_MISSING
            else:
                serialized = _v2_serialize_value(value)
                if serialized is None:
                    raise _V2Failure(missing_code)
                out.append(serialized)
            index = close + 1
        else:
            next_open = raw.find("{", index)
            end = next_open if next_open >= 0 else len(raw)
            out.append(raw[index:end])
            index = end
    result = "".join(out)
    if len(result) > 4096:
        raise _V2Failure("value_too_long")
    return result


def _v2_parse_amount_cents(
    text, allow_commas=True, limit=True, allow_sign=True
):
    if not isinstance(text, str):
        return None
    value = _v2_ascii_trim(text)
    if not value:
        return None
    sign = 1
    if value[0] in "+-":
        if not allow_sign:
            return None
        if value[0] == "-":
            sign = -1
        value = value[1:]
    if not value:
        return None
    if allow_commas:
        if value.startswith(",") or value.endswith(",") or ",," in value:
            return None
        value = value.replace(",", "")
    elif "," in value:
        return None
    if value.count(".") > 1:
        return None
    if "." in value:
        integer, fraction = value.split(".", 1)
    else:
        integer, fraction = value, ""
    if not integer or any(not _v2_is_ascii_digit(ch) for ch in integer):
        return None
    if any(not _v2_is_ascii_digit(ch) for ch in fraction):
        return None
    yuan = 0
    for ch in integer:
        yuan = yuan * 10 + (ord(ch) - 48)
        if yuan > _V2_I64_MAX:
            return None
    cents = _v2_checked_mul(yuan, 100)
    if cents is None:
        return None
    if len(fraction) >= 1:
        cents = _v2_checked_add(cents, (ord(fraction[0]) - 48) * 10)
        if cents is None:
            return None
    if len(fraction) >= 2:
        cents = _v2_checked_add(cents, ord(fraction[1]) - 48)
        if cents is None:
            return None
    if len(fraction) >= 3 and fraction[2] >= "5":
        cents = _v2_checked_add(cents, 1)
        if cents is None:
            return None
    cents *= sign
    if limit and abs(cents) > _V2_AMOUNT_LIMIT:
        return None
    return cents


def _v2_kernel_split_sign(text):
    trimmed = _v2_u_trim(text)
    for neg in ("-", "\u2212", "\uFF0D"):
        if trimmed.startswith(neg):
            return True, trimmed[len(neg) :]
    for plus in ("+", "\uFF0B"):
        if trimmed.startswith(plus):
            return False, trimmed[len(plus) :]
    return False, trimmed


def _v2_kernel_all_ascii_digits(text):
    return bool(text) and all(_v2_is_ascii_digit(ch) for ch in text)


def _v2_kernel_parse_amount_raw(text):
    negative, body = _v2_kernel_split_sign(text)
    if "." in body:
        yuan_part, fraction = body.split(".", 1)
        if any(not _v2_is_ascii_digit(ch) for ch in fraction):
            return None
        padded = fraction + "0" * max(0, 2 - len(fraction))
        keep = padded[:2]
        rest = padded[2:]
        cents = int(keep, 10)
        if rest and _v2_is_ascii_digit(rest[0]) and rest[0] >= "5":
            cents += 1
        yuan = _v2_rust_parse_int(yuan_part)
        if yuan is None:
            return None
    else:
        yuan = _v2_rust_parse_int(body)
        if yuan is None:
            return None
        cents = 0
    value = _v2_checked_mul(yuan, 100)
    if value is None:
        return None
    value = _v2_checked_add(value, cents)
    if value is None:
        return None
    return -value if negative else value


def _v2_checked_abs(value):
    if value is None or value == _V2_I64_MIN:
        return None
    return -value if value < 0 else value


def _v2_is_amount_text_max(text, max_abs_cents):
    negative, body = _v2_kernel_split_sign(text)
    if negative:
        int_ok = _v2_kernel_all_ascii_digits(body) and not body.startswith("0")
    else:
        int_ok = body == "0" or (
            _v2_kernel_all_ascii_digits(body) and not body.startswith("0")
        )
    if "." in body:
        integer, fraction = body.split(".", 1)
        dec_ok = (
            (
                _v2_kernel_all_ascii_digits(integer)
                and not integer.startswith("0")
                and _v2_kernel_all_ascii_digits(fraction)
            )
            or (
                integer == "0"
                and bool(fraction)
                and _v2_kernel_all_ascii_digits(fraction)
                and any(ch != "0" for ch in fraction)
            )
            or (
                (integer == "" or integer == "0")
                and bool(fraction)
                and all(ch == "0" for ch in fraction)
            )
        )
    else:
        dec_ok = False
    ok = dec_ok if "." in text else int_ok
    if not ok:
        return False
    parsed = _v2_checked_abs(_v2_kernel_parse_amount_raw(text))
    return parsed is not None and parsed <= max_abs_cents


def _v2_kernel_to_cents_raw(text):
    if not _v2_is_amount_text_max(text, _V2_AMOUNT_LIMIT):
        return None
    return _v2_checked_abs(_v2_kernel_parse_amount_raw(text))


def _v2_kernel_to_cents(text, budget=None):
    _v2_charge(budget)
    return _v2_kernel_to_cents_raw(text)


def _v2_kernel_bare_cents(text, budget=None):
    _v2_charge(budget)
    value = _v2_u_trim(text)
    if "." not in value:
        return None
    int_part, frac = value.split(".", 1)
    if not _v2_kernel_all_ascii_digits(int_part):
        return None
    if len(frac) != 2 or any(not _v2_is_ascii_digit(ch) for ch in frac):
        return None
    parsed = _v2_kernel_parse_amount_raw(value)
    if parsed is None or parsed <= 0:
        return None
    return parsed


def _v2_kernel_dot_two(text, signed=True, budget=None):
    _v2_charge(budget)
    trimmed = _v2_u_trim(text)
    negative = False
    if signed:
        if trimmed.startswith(("-", "\u2212", "\uFF0D")):
            negative = True
            unsigned = trimmed[1:]
        elif trimmed.startswith(("+", "\uFF0B")):
            unsigned = trimmed[1:]
        else:
            unsigned = trimmed
    else:
        if trimmed.startswith(("-", "\u2212", "\uFF0D", "+", "\uFF0B")):
            return None
        unsigned = trimmed
    if "." not in unsigned:
        return None
    int_part, frac = unsigned.split(".", 1)
    if not _v2_kernel_all_ascii_digits(int_part):
        return None
    if len(frac) != 2 or any(not _v2_is_ascii_digit(ch) for ch in frac):
        return None
    cents = _v2_kernel_to_cents_raw(unsigned)
    if cents is None:
        return None
    if negative and cents > 0:
        cents = -cents
    return _V2Amount(cents)


def _v2_leading_amount_in_max(rest, max_abs_cents):
    skip = ":： \u3000\t¥￥"
    index = 0
    while index < len(rest) and rest[index] in skip:
        index += 1
    body = []
    while index < len(rest) and (
        _v2_is_ascii_digit(rest[index]) or rest[index] in ".,"
    ):
        if rest[index] != ",":
            body.append(rest[index])
        index += 1
    raw = "".join(body)
    if not raw:
        return None
    if _v2_is_amount_text_max(raw, max_abs_cents):
        return raw
    return None


def _v2_labeled_amount_budget(texts, labels, max_abs_cents, budget=None):
    for label in labels:
        for index, raw in enumerate(texts):
            _v2_charge(budget)
            trimmed = _v2_u_trim(raw)
            pos = trimmed.find(label)
            if pos >= 0:
                body = _v2_leading_amount_in_max(
                    trimmed[pos + len(label) :], max_abs_cents
                )
                if body is not None:
                    return index, body
    for label in labels:
        for index, raw in enumerate(texts):
            _v2_charge(budget)
            trimmed = _v2_u_trim(raw)
            trimmed = trimmed.rstrip(":： \u3000")
            trimmed = _v2_u_trim(trimmed)
            if trimmed == label and index + 1 < len(texts):
                body = _v2_leading_amount_in_max(
                    _v2_u_trim(texts[index + 1]), max_abs_cents
                )
                if body is not None:
                    return index + 1, body
    return None


def _v2_kernel_is_year_like(text):
    if len(text) != 4:
        return False
    value = _v2_rust_parse_int(text)
    return value is not None and 1900 <= value <= 2100


def _v2_kernel_builtin_money(texts, params=None, budget=None):
    params = params or {}
    priority = params.get("priorityLabels", _V2_PRIORITY_LABELS)
    amount_labels = params.get("amountLabels", _V2_AMOUNT_LABELS)
    order_hints = params.get("orderHints", _V2_ORDER_HINTS)
    pay_context = params.get("payContext", _V2_PAY_CONTEXT)
    limit = params.get("maxAbsCents", _V2_AMOUNT_LIMIT)

    found = _v2_labeled_amount_budget(texts, priority, limit, budget)
    if found is not None:
        value = _v2_checked_abs(_v2_kernel_parse_amount_raw(found[1]))
        return _V2Amount(value) if value is not None else None

    zero = None
    for text in texts:
        _v2_charge(budget)
        if not text.startswith(("¥", "￥")):
            continue
        body = _v2_u_trim(text[1:]).replace(",", "")
        if body.endswith("元"):
            body = body[:-1]
        if not _v2_is_amount_text_max(body, limit):
            continue
        parsed = _v2_kernel_parse_amount_raw(body)
        value = parsed if parsed is not None else 0
        if value > 0:
            return _V2Amount(value)
        if zero is None:
            zero = _v2_checked_abs(parsed)

    for text in texts:
        _v2_charge(budget)
        plain = _v2_u_trim(text).replace(",", "")
        body = plain[:-1] if plain.endswith("元") else plain
        if "." in body and _v2_is_amount_text_max(body, limit):
            value = _v2_checked_abs(_v2_kernel_parse_amount_raw(body))
            return _V2Amount(value) if value is not None else None

    has_pay_context = any(
        any(key in text for key in pay_context) for text in texts
    )
    for index, text in enumerate(texts):
        _v2_charge(budget)
        plain = _v2_u_trim(text).replace(",", "")
        with_yuan = plain.endswith("元")
        body = plain[:-1] if with_yuan else plain
        if "." in body or not _v2_is_amount_text_max(body, limit):
            continue
        if _v2_kernel_is_year_like(body) or len(body) > 7:
            continue
        prev = texts[index - 1] if index > 0 else ""
        next_text = texts[index + 1] if index + 1 < len(texts) else ""
        near_order = any(
            hint in candidate
            for candidate in (prev, text, next_text)
            for hint in order_hints
        )
        if near_order:
            continue
        labeled = with_yuan or any(key in prev for key in amount_labels)
        if labeled or has_pay_context:
            value = _v2_checked_abs(_v2_kernel_parse_amount_raw(body))
            return _V2Amount(value) if value is not None else None

    if zero is not None:
        return _V2Amount(zero)
    return None


def _v2_notif_segment_before(text, pos):
    start = 0
    for index in range(pos - 1, -1, -1):
        if text[index] in _V2_NOTIF_SEGMENT_PUNCT:
            start = index + 1
            break
    return text[start:pos]


def _v2_notif_segment_after(text, pos):
    end = len(text)
    for index in range(pos, len(text)):
        if text[index] in _V2_NOTIF_SEGMENT_PUNCT:
            end = index
            break
    return text[pos:end]


def _v2_notif_numeric_candidates(text):
    out = []
    index = 0
    while index < len(text):
        if not _v2_is_ascii_digit(text[index]):
            index += 1
            continue
        start = index
        buf = []
        cursor = index
        while cursor < len(text) and (
            _v2_is_ascii_digit(text[cursor]) or text[cursor] in ".,"
        ):
            if text[cursor] != ",":
                buf.append(text[cursor])
            cursor += 1
        out.append(("".join(buf), start, cursor))
        index = max(cursor, index + 1)
    return out


def _v2_notif_number_at(text, pos):
    rest = text[pos:]
    trimmed = rest.lstrip(" \u3000\t:：¥￥")
    lead = len(rest) - len(trimmed)
    start = pos + lead
    candidates = _v2_notif_numeric_candidates(text[start:])
    if not candidates:
        return None
    buf, rel_start, rel_end = candidates[0]
    if rel_start != 0 or not _v2_is_amount_text_max(buf, _V2_AMOUNT_LIMIT):
        return None
    return buf, start + rel_start, start + rel_end


def _v2_currency_amount(text):
    search = 0
    while search < len(text):
        found = -1
        for symbol in ("¥", "￥"):
            pos = text.find(symbol, search)
            if pos >= 0 and (found < 0 or pos < found):
                found = pos
        if found < 0:
            return None
        after = found + 1
        before_seg = _v2_notif_segment_before(text, found)
        if not any(word in before_seg for word in _V2_NOTIF_SKIP_WORDS):
            number = _v2_notif_number_at(text, after)
            if number is not None:
                buf, _start, end = number
                after_seg = _v2_notif_segment_after(text, end)
                if not any(
                    word in after_seg for word in _V2_NOTIF_SKIP_WORDS
                ):
                    value = _v2_checked_abs(
                        _v2_kernel_parse_amount_raw(buf)
                    )
                    if value is not None and value > 0:
                        return value
        search = after
    return None


def _v2_kernel_notification_amount(texts, budget=None):
    found = _v2_labeled_amount_budget(
        texts, _V2_NOTIF_AMOUNT_LABELS, _V2_AMOUNT_LIMIT, budget
    )
    if found is not None:
        value = _v2_checked_abs(_v2_kernel_parse_amount_raw(found[1]))
        if value is not None and value > 0:
            return _V2Amount(value)
    for text in texts:
        _v2_charge(budget)
        value = _v2_currency_amount(text)
        if value is not None:
            return _V2Amount(value)
    for text in texts:
        _v2_charge(budget)
        for candidate, start, end in _v2_notif_numeric_candidates(text):
            if "." not in candidate or not _v2_is_amount_text_max(
                candidate, _V2_AMOUNT_LIMIT
            ):
                continue
            before = _v2_notif_segment_before(text, start)
            after = _v2_notif_segment_after(text, end)
            if any(
                word in before or word in after
                for word in _V2_NOTIF_SKIP_WORDS
            ):
                continue
            if start > 0 and _v2_is_ascii_alpha(text[start - 1]):
                continue
            if end < len(text) and text[end] in "年月日版%":
                continue
            if "日期" in before or "时间" in before or "版本" in before:
                continue
            value = _v2_checked_abs(
                _v2_kernel_parse_amount_raw(candidate)
            )
            if value is not None and value > 0:
                return _V2Amount(value)
            return None
    return None


def _v2_extract_number_raw(text):
    if not text:
        return None
    cleaned = text.replace(",", "")
    chars = list(cleaned)
    index = 0
    while index < len(chars):
        if not _v2_is_ascii_digit(chars[index]):
            index += 1
            continue
        end = index
        while end < len(chars) and _v2_is_ascii_digit(chars[end]):
            end += 1
        if (
            end + 1 < len(chars)
            and chars[end] == "."
            and _v2_is_ascii_digit(chars[end + 1])
        ):
            cursor = end + 1
            while cursor < len(chars) and _v2_is_ascii_digit(chars[cursor]):
                cursor += 1
            return "".join(chars[index:cursor])
        index = end
    out = []
    seen_dot = False
    for ch in chars:
        if _v2_is_ascii_digit(ch):
            out.append(ch)
        elif ch == ".":
            if out:
                if seen_dot:
                    break
                out.append(".")
                seen_dot = True
        elif out:
            break
    result = "".join(out).rstrip(".")
    return result if result else None


def _v2_kernel_extract_number(text, budget=None):
    _v2_charge(budget)
    return _v2_extract_number_raw(text)


def _v2_ocr_signed_amount_raw(text):
    value = _v2_normalize_fullwidth_ascii(text)
    runs = []
    current = []
    started = False
    saw_plus = False
    saw_minus = False
    for ch in value:
        if _v2_is_ascii_digit(ch) or ch in ".,":
            started = True
            current.append(ch)
            continue
        if ch == "+":
            saw_plus = True
        elif ch == "-":
            saw_minus = True
        if started and current:
            runs.append("".join(current))
            current = []
            started = False
    if current:
        runs.append("".join(current))
    if saw_plus and saw_minus:
        return None
    sign = "plus" if saw_plus else ("minus" if saw_minus else "none")
    if len(runs) != 1:
        return None
    body = runs[0].replace(",", "")
    if not body or body == ".":
        return None
    if "." in body:
        integer, fraction = body.split(".", 1)
        if "." in fraction:
            return None
    else:
        integer, fraction = body, ""
    if (
        not integer
        or any(not _v2_is_ascii_digit(ch) for ch in integer)
    ) and not (not integer and fraction):
        return None
    if not integer and not fraction:
        return None
    if any(not _v2_is_ascii_digit(ch) for ch in fraction):
        return None
    if integer:
        yuan = _v2_rust_parse_int(integer)
        if yuan is None:
            return None
    else:
        yuan = 0
    d1 = ord(fraction[0]) - 48 if len(fraction) >= 1 else 0
    d2 = ord(fraction[1]) - 48 if len(fraction) >= 2 else 0
    d3 = ord(fraction[2]) - 48 if len(fraction) >= 3 else 0
    cents = d1 * 10 + d2
    if d3 >= 5:
        cents += 1
    total = _v2_checked_mul(yuan, 100)
    if total is None:
        return None
    total = _v2_checked_add(total, cents)
    if total is None or total <= 0:
        return None
    return _V2Record(
        "ocrSignedAmount",
        {"cents": _V2Amount(total), "sign": sign},
    )


def _v2_kernel_ocr_signed_amount(text, budget=None):
    _v2_charge(budget)
    return _v2_ocr_signed_amount_raw(text)


def _v2_kernel_group_total(text, marker, budget=None):
    _v2_charge(budget)
    if not marker:
        return None
    value = _v2_u_trim(text)
    pos = value.find(marker)
    if pos < 0:
        return None
    count_raw = _v2_u_trim(value[:pos])
    if not _v2_kernel_all_ascii_digits(count_raw):
        return None
    count = int(count_raw, 10)
    if count <= 0 or count > 0xFFFFFFFF:
        return None
    rest = _v2_u_trim_left(value[pos + len(marker) :])
    index = 0
    body = []
    while index < len(rest) and (
        _v2_is_ascii_digit(rest[index]) or rest[index] in ".,"
    ):
        if rest[index] != ",":
            body.append(rest[index])
        index += 1
    raw = "".join(body)
    if not raw:
        return None
    amount = _v2_kernel_parse_amount_raw(raw)
    if amount is None or amount <= 0:
        return None
    return _V2Record(
        "groupTotal", {"count": count, "amountCents": _V2Amount(amount)}
    )


def _v2_kernel_ocr_order_id(raw, budget=None):
    _v2_charge(budget)
    value = _v2_normalize_fullwidth_ascii(raw)
    out = []
    for ch in value:
        if ch in _V2_UNICODE_WS or ch == "-":
            continue
        if not _v2_is_ascii_digit(ch):
            return None
        out.append(ch)
    if len(out) < 8:
        return None
    return "".join(out)


def _v2_kernel_merchant_guess(texts, account_name=None, budget=None):
    skip_next = False
    for text in texts[:8]:
        _v2_charge(budget)
        trimmed = _v2_u_trim(text)
        if not trimmed:
            continue
        if trimmed in _V2_METHOD_KEYS:
            skip_next = True
            continue
        if skip_next:
            skip_next = False
            continue
        if (
            trimmed.startswith(("¥", "￥"))
            or _v2_is_amount_text_max(trimmed.replace(",", ""), _V2_AMOUNT_LIMIT)
            or any(key in trimmed for key in _V2_MERCHANT_NOISE_KEYS)
            or (account_name is not None and trimmed == account_name)
        ):
            continue
        if len(trimmed) <= 20:
            return trimmed
    return None


def _v2_kernel_packet_sender(texts, budget=None):
    for text in texts:
        _v2_charge(budget)
        trimmed = _v2_u_trim(text)
        if trimmed.endswith("的红包") and len(trimmed) > 3:
            return trimmed[:-3]
    return None


def _v2_unionpay_default_state():
    return _V2Record(
        "unionpayState",
        {
            "kind": "expense",
            "account": V2_MISSING,
            "account2": V2_MISSING,
            "remark": V2_MISSING,
            "shop": V2_MISSING,
            "amount": V2_MISSING,
            "found": False,
        },
    )


def _v2_copy_unionpay_state(state):
    if not isinstance(state, _V2Record) or state.kind != "unionpayState":
        return _v2_unionpay_default_state()
    return _V2Record("unionpayState", dict(state.fields))


def _v2_kernel_unionpay_split_node(node, state=None, budget=None):
    current = (
        _v2_unionpay_default_state()
        if state is V2_MISSING or state is None
        else _v2_copy_unionpay_state(state)
    )
    fields = current.fields
    changed = node
    for name in _V2_UNIONPAY_FIELDS:
        changed = changed.replace(name, " " + name)
    parts = changed.split(" ")
    _v2_charge(budget, len(_V2_UNIONPAY_FIELDS) + len(parts))
    skip_next = False
    for index, part in enumerate(parts):
        if skip_next:
            skip_next = False
            continue
        if "商户名称" in part:
            fields["remark"] = part.replace("商户名称", "")
        elif "乘车线路" in part:
            fields["remark"] = part.replace("乘车线路", "")
            fields["shop"] = "公交"
        elif (
            any(key in part for key in ("订单时间", "扣款时间", "交易时间"))
            and index + 1 < len(parts)
        ):
            skip_next = True
        elif "付款卡号" in part:
            fields["account"] = part.replace("付款卡号", "")
        elif "支付方式" in part:
            fields["account"] = part.replace("支付方式", "")
        elif "付款卡" in part:
            fields["account"] = part.replace("付款卡", "")
        elif "收款卡" in part and fields["kind"] == "income":
            fields["account"] = part.replace("收款卡", "")
        elif "交易类型" in part:
            value = part.replace("交易类型", "")
            if fields["remark"] is V2_MISSING:
                fields["remark"] = value
            if value == "信用卡还款":
                fields["kind"] = "transfer"
        elif "信用卡卡号" in part:
            fields["account2"] = part.replace("信用卡卡号", "")
            if fields["account"] is V2_MISSING:
                fields["account"] = ""
        elif fields["found"] is False and "¥" in part:
            raw = part
            for ch in "¥-+,":
                raw = raw.replace(ch, "")
            cents = _v2_kernel_to_cents_raw(raw)
            if cents is not None:
                fields["amount"] = _V2Amount(cents)
                fields["found"] = True
                if part.startswith("+"):
                    fields["kind"] = "income"
    return current


def _v2_kernel_unionpay_mixed_node(node):
    return "交易" in node and "状态" in node and "时间" in node


def _v2_kernel_pdd_split_pay(texts, label_index, budget=None):
    _v2_charge(budget)
    empty = _V2Record("pddSplitPay", {"multi": False, "account": V2_MISSING})
    if (
        label_index is V2_MISSING
        or not isinstance(label_index, int)
        or isinstance(label_index, bool)
        or label_index < 0
        or label_index + 1 >= len(texts)
    ):
        return empty
    text = texts[label_index + 1]
    if "：" in text:
        if "\n" in text:
            rows = text.split("\n")
        elif (
            label_index + 2 < len(texts)
            and "：" in texts[label_index + 2]
        ):
            rows = [text, texts[label_index + 2]]
        else:
            rows = []
        if len(rows) == 2:
            multi = True
            for row in rows:
                pieces = row.split("：")
                if len(pieces) < 2:
                    multi = False
                    break
                amount = pieces[1]
                if not amount.startswith("¥"):
                    multi = False
                    break
                number = _v2_extract_number_raw(amount)
                if number is None or not _v2_is_amount_text_max(
                    number, _V2_AMOUNT_LIMIT
                ):
                    multi = False
                    break
            if multi:
                return _V2Record("pddSplitPay", {"multi": True, "account": V2_MISSING})
    return _V2Record("pddSplitPay", {"multi": False, "account": text})


def _v2_match_tokens_budget(haystack, needle, ci, budget=None):
    _v2_charge(budget)
    hay = _v2_ascii_fold(haystack) if ci else haystack
    ndl = _v2_ascii_fold(needle) if ci else needle
    hay_tokens = _v2_tokenize_non_ascii_alnum(hay, False)
    needle_tokens = _v2_tokenize_non_ascii_alnum(ndl, False)
    if not needle_tokens or len(needle_tokens) > len(hay_tokens):
        return False
    width = len(needle_tokens)
    for start in range(len(hay_tokens) - width + 1):
        _v2_charge(budget)
        if hay_tokens[start : start + width] == needle_tokens:
            return True
    return False


def _v2_eval_table_kernel(table, text, budget=None):
    match = table.get("match", "exact")
    ci = bool(table.get("asciiCaseInsensitive", False))
    needle = _v2_ascii_fold(text) if ci else text
    for key, value in table.get("entries", []):
        _v2_charge(budget)
        compare = _v2_ascii_fold(key) if ci else key
        hit = False
        if match == "exact":
            hit = needle == compare
        elif match == "contains":
            hit = compare in needle
        elif match == "prefix":
            hit = needle.startswith(compare)
        elif match == "suffix":
            hit = needle.endswith(compare)
        elif match == "token":
            hit = _v2_match_tokens_budget(text, key, ci, budget)
        if hit:
            return "value", value
    fallback = table.get("fallback", "empty")
    if fallback == "keep":
        return "keep", None
    if fallback == "empty":
        return "empty", None
    return "value", fallback


def _v2_table_lookup(table, text, budget=None):
    match = table.get("match", "exact")
    ci = bool(table.get("asciiCaseInsensitive", False))
    needle = _v2_ascii_fold(text) if ci else text
    for key, value in table.get("entries", []):
        _v2_charge(budget)
        compare = _v2_ascii_fold(key) if ci else key
        if match == "exact":
            hit = needle == compare
        elif match == "contains":
            hit = compare in needle
        elif match == "prefix":
            hit = needle.startswith(compare)
        elif match == "suffix":
            hit = needle.endswith(compare)
        elif match == "token":
            hit = _v2_match_tokens_budget(text, key, ci, budget)
        else:
            hit = False
        if hit:
            return value
    return None


def _v2_meal_category(hour):
    if isinstance(hour, int) and not isinstance(hour, bool):
        if 4 <= hour <= 9:
            return "早餐"
        if 10 <= hour <= 14:
            return "午餐"
        if 15 <= hour <= 20:
            return "晚餐"
    return "夜宵"


def _v2_kernel_category_for(
    text,
    kind,
    hour,
    incoming,
    defs,
    budget=None,
):
    tables = defs.get("tables", {})
    if kind == "transfer":
        table = tables.get("categoryTransfer")
        if isinstance(table, dict):
            state, value = _v2_eval_table_kernel(table, text, budget)
            if state == "value":
                return value
            if state == "keep":
                return text
            return None
        _v2_charge(budget)
        if any(word in text for word in ("还", "白条", "花呗", "月付")):
            return "信用还款"
        return "账户互转"
    if kind == "borrow":
        table = tables.get("categoryBorrow")
        if isinstance(table, dict):
            state, value = _v2_eval_table_kernel(table, text, budget)
            if state == "value":
                return value
            if state == "keep":
                return text
            return "借入" if incoming else "借出"
        _v2_charge(budget)
        if "备用金取出" in text:
            return "借入"
        if "备用金归还" in text:
            return "还款"
        return "借入" if incoming else "借出"
    if kind == "income":
        table = tables.get("categoryIncome")
        if isinstance(table, dict):
            state, value = _v2_eval_table_kernel(table, text, budget)
            if state == "value":
                return value
            if state == "keep":
                return text
            return None
        _v2_charge(budget)
        if "退" in text or "返" in text:
            return "退款返款"
        if "工资" in text or "薪" in text:
            return "工资薪水"
        if "收款" in text and "群收款" not in text:
            return "营业收入"
        if "补偿" in text:
            return "福利补贴"
        if "收益" in text:
            return "利息"
        return None
    if kind == "expense":
        table = tables.get("categoryExpense")
        if isinstance(table, dict):
            state, value = _v2_eval_table_kernel(table, text, budget)
            if state == "value":
                return _v2_meal_category(hour) if value == "$meal" else value
            if state == "keep":
                return text
        else:
            for keyword, category in _V2_DEFAULT_CATEGORY_EXPENSE:
                _v2_charge(budget)
                if keyword in text:
                    return (
                        _v2_meal_category(hour)
                        if category == "$meal"
                        else category
                    )
        _v2_charge(budget)
        if any(word in text for word in _V2_PUBLIC_TRANSIT_WORDS):
            if "充" in text:
                return "公交卡充值"
            if ("地铁" in text or "轨道" in text) and "公交" not in text:
                return "地铁"
            return "公交"
        if any(word in text for word in _V2_SHOPPING_WORDS):
            return "购物其它"
        return None
    return None


def _v2_line_height(line):
    height = line["bottom"] - line["top"]
    return height if height > 0 else 1


def _v2_same_row(left, right):
    left_height = _v2_line_height(left)
    right_height = _v2_line_height(right)
    minimum = min(left_height, right_height)
    overlap = min(left["bottom"], right["bottom"]) - max(left["top"], right["top"])
    if overlap > 0:
        return overlap * 2 >= minimum
    left_center = left["top"] + left["bottom"]
    right_center = right["top"] + right["bottom"]
    return abs(left_center - right_center) <= minimum


def _v2_make_ordered(lines):
    row_lists = []
    ordered_indices = sorted(
        range(len(lines)),
        key=lambda index: (
            lines[index]["top"] + lines[index]["bottom"],
            lines[index]["left"],
            lines[index]["top"],
            index,
        ),
    )
    for index in ordered_indices:
        placed = False
        for members in row_lists:
            if any(_v2_same_row(lines[index], lines[member]) for member in members):
                members.append(index)
                placed = True
                break
        if not placed:
            row_lists.append([index])
    row_lists.sort(
        key=lambda members: min(
            (
                lines[index]["top"],
                lines[index]["bottom"],
                lines[index]["left"],
                index,
            )
            for index in members
        )
    )
    rows = []
    row_of = [0] * len(lines)
    order = []
    for row_index, members in enumerate(row_lists):
        members.sort(
            key=lambda index: (
                lines[index]["left"],
                lines[index]["top"],
                index,
            )
        )
        rows.append(list(members))
        for index in members:
            row_of[index] = row_index
            order.append(index)
    return _V2Record(
        "orderedLines",
        {"lines": lines, "rows": rows, "order": order, "rowOf": row_of},
    )


def _v2_ordered_from_value(value, fallback_ordered):
    if isinstance(value, _V2Record) and value.kind == "orderedLines":
        return value
    if isinstance(value, list):
        lines = []
        for item in value:
            if isinstance(item, _V2Record) and item.kind == "ocrLine":
                lines.append(item.fields)
            elif isinstance(item, dict):
                lines.append(item)
            else:
                return None
        return _v2_make_ordered(lines)
    if value is V2_MISSING:
        return None
    return fallback_ordered


def _v2_find_label_occurrence(text, label, ci):
    trimmed = _v2_u_trim(text)
    compare = _v2_ascii_fold(trimmed) if ci else trimmed
    needle = _v2_ascii_fold(label) if ci else label
    if not compare.startswith(needle):
        return False, None
    rest = trimmed[len(label) :]
    separators = set(":： \u3000\t")
    if not rest or all(ch in separators for ch in rest):
        return True, None
    first = rest[0]
    value_starts = set("+-−－＋$¥￥€£₩฿₹₽₺")
    valid = (
        first in separators
        or _v2_is_ascii_digit(first)
        or first in value_starts
        or (
            label.endswith(".")
            and _v2_is_ascii_alnum(first)
        )
    )
    if not valid:
        return False, None
    remainder = rest
    while remainder and remainder[0] in "：:.\u3000\t ":
        remainder = remainder[1:]
    remainder = _v2_u_trim(remainder)
    return True, (remainder if remainder else None)


def _v2_same_row_right_core(ordered, label_index):
    fields = ordered.fields
    lines = fields["lines"]
    label = lines[label_index]
    label_height = _v2_line_height(label)
    label_row = fields["rowOf"][label_index]
    candidates = []
    for index in fields["rows"][label_row]:
        if index == label_index:
            continue
        other = lines[index]
        if other["left"] >= label["right"] - label_height and _v2_u_trim(other["text"]):
            candidates.append(index)
    if not candidates:
        return None, []
    candidates.sort(key=lambda index: (lines[index]["left"], index))
    text = " ".join(_v2_u_trim(lines[index]["text"]) for index in candidates)
    return text, candidates


def _v2_same_row_right_info(ordered, label_index, budget):
    text, candidates = _v2_same_row_right_core(ordered, label_index)
    if text is None:
        return None, []
    budget.charge(len(candidates))
    return text, candidates


def _v2_next_line_below_core(ordered, label_index):
    fields = ordered.fields
    lines = fields["lines"]
    label = lines[label_index]
    height = _v2_line_height(label)
    label_width = max(label["right"] - label["left"], 1)
    label_row = fields["rowOf"][label_index]
    for row_index in range(label_row + 1, len(fields["rows"])):
        members = fields["rows"][row_index]
        row_top = min(lines[index]["top"] for index in members)
        if row_top < label["top"] + height // 2:
            continue
        best = None
        for index in members:
            candidate = lines[index]
            if not _v2_u_trim(candidate["text"]):
                continue
            candidate_width = max(candidate["right"] - candidate["left"], 1)
            overlap = min(label["right"], candidate["right"]) - max(
                label["left"], candidate["left"]
            )
            center_diff = abs(
                candidate["left"]
                + candidate["right"]
                - label["left"]
                - label["right"]
            )
            degenerate = label["left"] == 0 and label["right"] == 0
            if not (
                degenerate
                or overlap > 0
                or center_diff <= max(label_width + candidate_width, height * 3)
            ):
                continue
            score = min(-overlap, center_diff)
            if best is None or score < best[0]:
                best = (score, index)
        if best is not None:
            index = best[1]
            return _v2_u_trim(lines[index]["text"]), [index]
    return None, []


def _v2_next_line_below_info(ordered, label_index, budget):
    text, indices = _v2_next_line_below_core(ordered, label_index)
    if text is not None:
        budget.charge(1)
    return text, indices


def _v2_extend_continuation(
    ordered, last_index, terminal, max_lines, ctx, frame, budget
):
    if (
        not isinstance(last_index, int)
        or isinstance(last_index, bool)
        or last_index < 0
        or last_index >= len(ordered.fields["lines"])
    ):
        return None
    fields = ordered.fields
    lines = fields["lines"]
    order = fields["order"]
    try:
        position = order.index(last_index)
    except ValueError:
        return None
    last_line = lines[last_index]
    last_height = _v2_line_height(last_line)
    last_row = fields["rowOf"][last_index]
    out = _v2_u_trim(last_line["text"])
    count = 1
    used = [last_index]
    for next_index in order[position + 1 :]:
        if fields["rowOf"][next_index] <= last_row:
            continue
        if count >= max_lines:
            break
        line = lines[next_index]
        trimmed = _v2_normalize_fullwidth_ascii(_v2_u_trim(line["text"]))
        budget.charge(1)
        if terminal is not None and _v2_eval_when(
            terminal, ctx, frame, element=line, elem_only=True
        ):
            break
        if terminal is None:
            if not trimmed or any(
                not (_v2_is_ascii_alnum(ch) or ch.isspace() or ch == "-")
                for ch in trimmed
            ):
                break
        last_width = last_line["right"] - last_line["left"]
        x_overlap = min(last_line["right"], line["right"]) - max(
            last_line["left"], line["left"]
        )
        if x_overlap < 0:
            x_overlap = 0
        if (
            line["top"] < last_line["bottom"] - last_height
            or line["top"] > last_line["bottom"] + last_height * 3
            or (
                x_overlap <= 0
                and abs(
                    line["left"]
                    + line["right"]
                    - last_line["left"]
                    - last_line["right"]
                )
                > max(last_width, last_height * 3)
            )
        ):
            break
        out = out + (" " if terminal is not None else "") + trimmed
        used.append(next_index)
        count += 1
    ctx.participate(used)
    return out


def _v2_extract_standalone_amount(text):
    symbols = "¥￥$€£₩฿₹₽₺"
    normalized = _v2_normalize_fullwidth_ascii(text)
    value = _v2_u_trim(normalized)
    if not value:
        return None
    sign = False
    saw_symbol = False
    while True:
        value = _v2_u_trim_left(value)
        if not sign:
            if value.startswith("-"):
                sign = True
                value = value[1:]
                continue
            if value.startswith("+"):
                sign = True
                value = value[1:]
                continue
        if not saw_symbol and value and value[0] in symbols:
            saw_symbol = True
            value = value[1:]
            continue
        break
    end = len(value)
    while end > 0 and value[end - 1] in _V2_UNICODE_WS:
        end -= 1
    body = value[:end]
    if body.endswith("元"):
        body = body[:-1]
        end = len(body)
        while end > 0 and body[end - 1] in _V2_UNICODE_WS:
            end -= 1
        body = body[:end]
    elif not saw_symbol:
        if body and body[-1] in symbols:
            body = body[:-1]
            end = len(body)
            while end > 0 and body[end - 1] in _V2_UNICODE_WS:
                end -= 1
            body = body[:end]
    body = _v2_u_trim(body)
    if not body:
        return None
    if "." not in body:
        return None
    int_part, frac_part = body.split(".", 1)
    if (
        not int_part
        or len(frac_part) != 2
        or any(not _v2_is_ascii_digit(ch) for ch in frac_part)
    ):
        return None
    if "," in int_part:
        groups = int_part.split(",")
        first = groups[0]
        if (
            not first
            or len(first) > 3
            or any(not _v2_is_ascii_digit(ch) for ch in first)
        ):
            return None
        for group in groups[1:]:
            if len(group) != 3 or any(
                not _v2_is_ascii_digit(ch) for ch in group
            ):
                return None
    elif any(not _v2_is_ascii_digit(ch) for ch in int_part):
        return None
    return _v2_ocr_signed_amount_raw(normalized)


def _v2_build_generic_excluded(ordered, budget=None):
    del budget
    count = len(ordered.fields["lines"])
    excluded = [False] * count
    for label in _V2_NON_CURRENCY_LABELS:
        for label_index in ordered.fields["order"]:
            if label_index >= count or excluded[label_index]:
                continue
            line = ordered.fields["lines"][label_index]
            matched, inline = _v2_find_label_occurrence(line["text"], label, True)
            if not matched:
                continue
            excluded[label_index] = True
            if inline is None:
                _text, value_indices = _v2_same_row_right_core(ordered, label_index)
                if not value_indices:
                    _text, value_indices = _v2_next_line_below_core(
                        ordered, label_index
                    )
                for index in value_indices:
                    if 0 <= index < count:
                        excluded[index] = True
    return excluded


def _v2_dollar_prefix_iso(chars, index):
    if index >= 2:
        first = chars[index - 2].upper() if "a" <= chars[index - 2] <= "z" else chars[index - 2]
        second = chars[index - 1].upper() if "a" <= chars[index - 1] <= "z" else chars[index - 1]
        boundary = index < 3 or not _v2_is_ascii_alnum(chars[index - 3])
        if boundary:
            pair = first + second
            if pair == "US":
                return "USD"
            if pair == "HK":
                return "HKD"
            if pair == "NT":
                return "TWD"
            if pair == "AU":
                return "AUD"
            if pair == "CA":
                return "CAD"
            if pair == "SG":
                return "SGD"
    if index >= 1:
        last = chars[index - 1].upper() if "a" <= chars[index - 1] <= "z" else chars[index - 1]
        boundary = index < 2 or not _v2_is_ascii_alnum(chars[index - 2])
        if boundary:
            if last == "A":
                return "AUD"
            if last == "C":
                return "CAD"
            if last == "S":
                return "SGD"
    return None


def _v2_currency_scan_symbols(text, explicit, state):
    chars = list(text)
    for index, ch in enumerate(chars):
        if ch == "$":
            iso = _v2_dollar_prefix_iso(chars, index)
            if iso is not None:
                explicit.add(iso)
            else:
                state["bare_dollar"] = True
        elif ch in _V2_CURRENCY_SYMBOLS:
            explicit.add(_V2_CURRENCY_SYMBOLS[ch])


def _v2_currency_scan_iso_tokens(text, explicit):
    chars = list(text)
    if len(chars) < 3:
        return
    for index in range(len(chars) - 2):
        code = "".join(chars[index : index + 3])
        if not all("A" <= ch <= "Z" for ch in code):
            continue
        before_ok = index == 0 or not _v2_is_ascii_alpha(chars[index - 1])
        after_ok = (
            index + 3 >= len(chars)
            or not _v2_is_ascii_alpha(chars[index + 3])
        )
        if not before_ok or not after_ok:
            continue
        if code == "RMB":
            explicit.add("CNY")
        elif code in _V2_ISO_4217_ACTIVE:
            explicit.add(code)


def _v2_currency_scan_rm(text, explicit):
    chars = list(text)
    if len(chars) < 2:
        return
    for index in range(len(chars) - 1):
        if chars[index] != "R" or chars[index + 1] != "M":
            continue
        before_ok = index == 0 or not _v2_is_ascii_alpha(chars[index - 1])
        after_ok = (
            index + 2 >= len(chars)
            or not _v2_is_ascii_alpha(chars[index + 2])
        )
        if before_ok and after_ok:
            explicit.add("MYR")


def _v2_currency_scan_chinese_words(text, explicit, state):
    if any(word in text for word in _V2_ZH_AMBIGUOUS_WORDS):
        state["ambiguous_word"] = True
    for word, code in _V2_ZH_CURRENCY_WORDS:
        if word in text:
            explicit.add(code)


def _v2_currency_scan_line(text, explicit, state, context):
    _v2_currency_scan_symbols(text, explicit, state)
    _v2_currency_scan_iso_tokens(text, explicit)
    _v2_currency_scan_rm(text, explicit)
    tokens = _v2_tokenize_non_ascii_alnum(text)
    for phrase, code in _V2_LATIN_CURRENCY_WORDS:
        if _v2_contains_token_sequence(tokens, list(phrase)):
            explicit.add(code)
    if context:
        _v2_currency_scan_chinese_words(text, explicit, state)


def _v2_classify_currency(ordered, rule_pairs, template, budget):
    count = len(ordered.fields["lines"])
    excluded = _v2_build_generic_excluded(ordered, budget)
    amount_pair_lines = set()
    for pair in rule_pairs:
        label_index = pair["label_line"]
        value_indices = pair["value_lines"]
        if pair["field"] == "amount":
            if 0 <= label_index < count:
                amount_pair_lines.add(label_index)
            for index in value_indices:
                if 0 <= index < count:
                    amount_pair_lines.add(index)
        else:
            if 0 <= label_index < count:
                excluded[label_index] = True
            for index in value_indices:
                if 0 <= index < count:
                    excluded[index] = True

    currency_label_lines = set()
    for label in _V2_CURRENCY_LABELS:
        for label_index in ordered.fields["order"]:
            line = ordered.fields["lines"][label_index]
            matched, inline = _v2_find_label_occurrence(line["text"], label, True)
            budget.charge(1)
            if not matched:
                continue
            currency_label_lines.add(label_index)
            if inline is None:
                _text, value_indices = _v2_same_row_right_info(
                    ordered, label_index, budget
                )
                if not value_indices:
                    _text, value_indices = _v2_next_line_below_info(
                        ordered, label_index, budget
                    )
                for index in value_indices:
                    currency_label_lines.add(index)
    amount_like = set()
    for index, line in enumerate(ordered.fields["lines"]):
        if excluded[index]:
            continue
        text = _v2_normalize_fullwidth_ascii(line["text"])
        if any(_v2_is_ascii_digit(ch) for ch in text):
            amount_like.add(index)
    seeds = (
        {index for index in amount_pair_lines if not excluded[index]}
        | amount_like
        | {index for index in currency_label_lines if not excluded[index]}
    )
    context = [False] * count
    if seeds:
        seed_rows = {ordered.fields["rowOf"][index] for index in seeds}
        for row_index in seed_rows:
            candidates = list(ordered.fields["rows"][row_index])
            if row_index > 0:
                candidates.extend(ordered.fields["rows"][row_index - 1])
            if row_index + 1 < len(ordered.fields["rows"]):
                candidates.extend(ordered.fields["rows"][row_index + 1])
            for index in candidates:
                if excluded[index]:
                    continue
                limit = 40 if ordered.fields["rowOf"][index] == row_index else 24
                if len(_v2_u_trim(ordered.fields["lines"][index]["text"])) <= limit:
                    context[index] = True
    if not amount_like:
        for index, line in enumerate(ordered.fields["lines"]):
            if not excluded[index] and len(_v2_u_trim(line["text"])) <= 32:
                context[index] = True

    explicit = set()
    state = {"bare_dollar": False, "ambiguous_word": False}
    for index, line in enumerate(ordered.fields["lines"]):
        if excluded[index]:
            continue
        if context[index]:
            budget.charge(1)
        _v2_currency_scan_line(line["text"], explicit, state, context[index])
    if state["bare_dollar"] or state["ambiguous_word"] or len(explicit) > 1:
        raise _V2Failure("currency_ambiguous", ocr_error="CurrencyAmbiguous")
    if len(explicit) == 1:
        return next(iter(explicit))
    if template is not None and template in _V2_ISO_4217_ACTIVE:
        return template
    raise _V2Failure("currency_ambiguous", ocr_error="CurrencyAmbiguous")


def _v2_parse_fixture(value):
    if not isinstance(value, dict):
        raise RuleError("invalid_json", "fixture", "fixture must be object")
    if "version_name" in value:
        fixture = {
            "mode": value.get("mode"),
            "package": value.get("package"),
            "activity": value.get("activity"),
            "version_name": value.get("version_name"),
            "version_code": value.get("version_code"),
            "now_ms": value.get("now_ms"),
            "texts": list(value.get("texts", [])),
            "lines": [dict(line) for line in value.get("lines", [])],
            "ledger_currency": value.get("ledger_currency"),
            "hour": value.get("hour", V2_MISSING),
            "utc_offset_ms": value.get("utc_offset_ms", 0),
            "extra_ali_activities": list(value.get("extra_ali_activities", [])),
            "page_kind": value.get("page_kind"),
        }
    else:
        def req_str(key):
            item = value.get(key)
            if not isinstance(item, str):
                raise RuleError("invalid_json", "fixture." + key, "expected string")
            return item

        def req_i64(key):
            if key not in value:
                raise RuleError("invalid_json", "fixture." + key, "expected integer")
            number = _v2_i64(value[key])
            if number is None:
                raise RuleError("invalid_json", "fixture." + key, "expected integer")
            return number

        mode = req_str("mode")
        if mode not in ("a11y", "notice", "ocr"):
            raise RuleError("invalid_json", "fixture.mode", "invalid mode")
        package = req_str("package")
        activity = req_str("activity")
        version_name = req_str("versionName")
        version_code = req_i64("versionCode")
        now_ms = req_i64("nowMs")
        ledger_currency = req_str("ledgerCurrency")
        texts = []
        if "texts" in value:
            if not isinstance(value["texts"], list):
                raise RuleError("invalid_json", "fixture.texts", "expected array")
            for index, item in enumerate(value["texts"]):
                if not isinstance(item, str):
                    raise RuleError(
                        "invalid_json",
                        "fixture.texts[%d]" % index,
                        "expected string",
                    )
                texts.append(item)
        lines = []
        if "lines" in value:
            if not isinstance(value["lines"], list):
                raise RuleError("invalid_json", "fixture.lines", "expected array")
            for index, item in enumerate(value["lines"]):
                field = "fixture.lines[%d]" % index
                if not isinstance(item, dict) or not isinstance(item.get("text"), str):
                    raise RuleError("invalid_json", field, "invalid line")
                line = {"text": item["text"]}
                for key in ("left", "top", "right", "bottom", "confPermille"):
                    number = _v2_i64(item.get(key))
                    if number is None:
                        raise RuleError(
                            "invalid_json", field + "." + key, "expected integer"
                        )
                    line[key] = number
                lines.append(line)
        hour = V2_MISSING
        if "hour" in value:
            hour = _v2_i64(value["hour"])
            if hour is None or hour < 0 or hour > 23:
                raise RuleError("invalid_json", "fixture.hour", "expected 0..23")
        utc_offset = 0
        if "utcOffsetMs" in value:
            utc_offset = _v2_i64(value["utcOffsetMs"])
            if utc_offset is None:
                raise RuleError(
                    "invalid_json", "fixture.utcOffsetMs", "expected integer"
                )
        extra = []
        if "extraAliActivities" in value:
            if not isinstance(value["extraAliActivities"], list):
                raise RuleError(
                    "invalid_json", "fixture.extraAliActivities", "expected array"
                )
            for index, item in enumerate(value["extraAliActivities"]):
                if not isinstance(item, str):
                    raise RuleError(
                        "invalid_json",
                        "fixture.extraAliActivities[%d]" % index,
                        "expected string",
                    )
                extra.append(item)
        page_kind = value.get("pageKind")
        if page_kind is not None and page_kind not in (
            "PaySuccess",
            "ReceiveSuccess",
            "TransferSuccess",
            "BillDetail",
            "Unknown",
        ):
            raise RuleError("invalid_json", "fixture.pageKind", "invalid pageKind")
        fixture = {
            "mode": mode,
            "package": package,
            "activity": activity,
            "version_name": version_name,
            "version_code": version_code,
            "now_ms": now_ms,
            "texts": texts,
            "lines": lines,
            "ledger_currency": ledger_currency,
            "hour": hour,
            "utc_offset_ms": utc_offset,
            "extra_ali_activities": extra,
            "page_kind": page_kind,
        }
    if fixture["mode"] not in ("a11y", "notice", "ocr"):
        raise RuleError("invalid_json", "fixture.mode", "invalid mode")
    if fixture["now_ms"] is None or _v2_i64(fixture["now_ms"]) is None:
        raise RuleError("invalid_json", "fixture.nowMs", "expected integer")
    if fixture["version_code"] is None or _v2_i64(fixture["version_code"]) is None:
        raise RuleError("invalid_json", "fixture.versionCode", "expected integer")
    if fixture["utc_offset_ms"] is None or _v2_i64(fixture["utc_offset_ms"]) is None:
        raise RuleError("invalid_json", "fixture.utcOffsetMs", "expected integer")
    for line in fixture["lines"]:
        for key in ("left", "top", "right", "bottom"):
            line[key] = max(-_V2_COORD_CLAMP, min(_V2_COORD_CLAMP, line[key]))
        line["confPermille"] = max(0, min(1000, line["confPermille"]))
    return fixture


def _v2_pack_defs(pack):
    raw = pack.get("defs") or {}
    values = raw.get("values") or {}
    return {
        "tables": raw.get("tables") or {},
        "values": values,
        "selectors": raw.get("selectors") or {},
        "templates": raw.get("templates") or {},
    }


def _v2_normalize_ruleset(ruleset, fixture):
    ruleset = ruleset or {}
    extra = []
    seen = set()
    sources = []
    if isinstance(ruleset, dict):
        maybe = ruleset.get("extraAliActivities")
        if isinstance(maybe, list):
            sources.extend(maybe)
    if isinstance(fixture.get("extra_ali_activities"), list):
        sources.extend(fixture["extra_ali_activities"])
    for item in sources:
        if isinstance(item, str) and item not in seen:
            seen.add(item)
            extra.append(item)
    overrides = []
    raw_overrides = ruleset.get("categoryOverrides") if isinstance(ruleset, dict) else None
    if isinstance(raw_overrides, dict):
        for category, keywords in raw_overrides.items():
            if isinstance(category, str) and isinstance(keywords, list):
                overrides.append(
                    (category, tuple(item for item in keywords if isinstance(item, str)))
                )
    elif isinstance(raw_overrides, list):
        for item in raw_overrides:
            if (
                isinstance(item, list)
                and len(item) == 2
                and isinstance(item[0], str)
                and isinstance(item[1], list)
            ):
                overrides.append(
                    (
                        item[0],
                        tuple(entry for entry in item[1] if isinstance(entry, str)),
                    )
                )
            elif isinstance(item, dict):
                category = (
                    item.get("category")
                    or item.get("name")
                    or item.get("categoryName")
                )
                keywords = item.get("keywords")
                if isinstance(keywords, str):
                    keywords = [keywords]
                if isinstance(category, str) and isinstance(keywords, list):
                    overrides.append(
                        (
                            category,
                            tuple(entry for entry in keywords if isinstance(entry, str)),
                        )
                    )
    return {"extra_activities": extra, "category_overrides": overrides}


def _v2_hour_from_epoch(epoch_ms, offset_ms):
    local = (epoch_ms + offset_ms) // 3600000
    return local % 24


class _V2Context(object):
    def __init__(self, fixture, budget, ruleset):
        self.fixture = fixture
        self.mode = fixture["mode"]
        self.package = fixture["package"]
        self.activity = fixture["activity"]
        self.texts = fixture["texts"]
        self.lines = fixture["lines"]
        self.now_ms = fixture["now_ms"]
        self.offset_ms = fixture["utc_offset_ms"]
        self.hour = fixture["hour"]
        self.ledger_currency = fixture["ledger_currency"]
        self.extra_activities = ruleset["extra_activities"]
        self.category_overrides = ruleset["category_overrides"]
        self.budget = budget
        self.participating = set()
        self.pending_slots = []
        self.ordered = _v2_make_ordered(self.lines)
        self.active_page_kind = fixture.get("page_kind")

    def participate(self, indices):
        for index in indices:
            if isinstance(index, int) and 0 <= index < len(self.lines):
                self.participating.add(index)

    def min_conf_permille(self):
        if not self.participating:
            return 1000
        best = 1000
        for index in self.participating:
            conf = self.lines[index]["confPermille"]
            if conf < 0:
                conf = 0
            if conf > 1000:
                conf = 1000
            if conf < best:
                best = conf
        return best

def _v2_raise_budget(ctx, scope="rule"):
    ctx.budget.exceeded = True
    raise _V2BudgetError(scope)


def _v2_element_text(value):
    if isinstance(value, _V2Record) and value.kind == "ocrLine":
        return value.fields.get("text", V2_MISSING)
    if isinstance(value, dict) and isinstance(value.get("text"), str):
        return value["text"]
    if isinstance(value, str):
        return value
    return V2_MISSING


def _v2_text_entries(value, ctx):
    if value is V2_MISSING:
        return []
    if isinstance(value, _V2Record) and value.kind == "ocrLine":
        return [(value.fields.get("text", ""), None)]
    if isinstance(value, str):
        return [(value, None)]
    if not isinstance(value, list):
        return []
    out = []
    for index, item in enumerate(value):
        text = _v2_element_text(item)
        if text is not V2_MISSING:
            is_ocr_line = (
                isinstance(item, _V2Record) and item.kind == "ocrLine"
            )
            out.append((text, index if ctx.mode == "ocr" and is_ocr_line else None))
    return out


def _v2_source_value(source, ctx, frame, element, elem_only):
    if elem_only:
        return element
    if source is None:
        if ctx.mode == "ocr":
            return [_V2Record("ocrLine", dict(line)) for line in ctx.lines]
        return ctx.texts
    if not isinstance(source, str):
        return V2_MISSING
    if source in ("a11y.texts", "notice.texts"):
        return ctx.texts
    if source == "a11y.extraActivities":
        if len(ctx.extra_activities) > 256:
            _v2_raise_budget(ctx, "rule")
        return list(ctx.extra_activities)
    if source == "a11y.activity":
        return ctx.activity
    if source == "notice.title":
        return ctx.texts[0] if ctx.texts else V2_MISSING
    if source == "notice.body":
        return " ".join(ctx.texts[1:]) if len(ctx.texts) > 1 else V2_MISSING
    if source == "a11y.package":
        return ctx.package
    if source == "ocr.lines":
        return [_V2Record("ocrLine", dict(line)) for line in ctx.lines]
    if source == "ocr.rows":
        return ctx.ordered.fields["rows"]
    if source == "now":
        return ctx.now_ms
    if source == "event.hour":
        return ctx.hour
    if source == "event.utcOffsetMs":
        return ctx.offset_ms
    if source.startswith("value:"):
        return _v2_resolve_path_string(source[6:], frame, ctx.now_ms)
    if source.startswith("defValues:"):
        return ctx.defs["values"].get(source[10:], V2_MISSING)
    return V2_MISSING


def _v2_compare_integer(left, op, right):
    if op == "eq":
        return left == right
    if op == "ne":
        return left != right
    if op == "lt":
        return left < right
    if op == "le":
        return left <= right
    if op == "gt":
        return left > right
    if op == "ge":
        return left >= right
    return False


def _v2_condition_text_matches(op, texts, needle, ci, guard):
    folded_needle = _v2_ascii_fold(needle) if ci else needle
    needle_tokens = _v2_tokenize_non_ascii_alnum(needle, ci)
    matched_any = False
    for text in texts:
        compare = _v2_ascii_fold(text) if ci else text
        if op in ("exact", "absentExact"):
            hit = compare == folded_needle
        elif op in ("contains", "notContains", "absentContains"):
            hit = folded_needle in compare
        elif op in ("prefix", "notPrefix", "absentPrefix"):
            hit = compare.startswith(folded_needle)
        elif op == "suffix":
            hit = compare.endswith(folded_needle)
        elif op in ("token", "tokenGuarded"):
            tokens = _v2_tokenize_non_ascii_alnum(text, ci)
            hit = _v2_contains_token_sequence(tokens, needle_tokens)
            if hit and (op == "tokenGuarded" or guard == "ocrNegation"):
                guard_tokens = _v2_tokenize_non_ascii_alnum(text, True)
                if any(token in _V2_NEGATION_TOKENS for token in guard_tokens):
                    hit = False
        else:
            hit = False
        if hit:
            matched_any = True
            if not op.startswith("absent") and op not in (
                "notPrefix",
                "notContains",
            ):
                break
    if op.startswith("absent"):
        return not matched_any
    if op in ("notPrefix", "notContains"):
        return not matched_any
    return matched_any


def _v2_v1_when_condition(cond, ctx):
    if "text" in cond:
        if ctx.mode == "ocr":
            texts = [
                ctx.lines[index]["text"] for index in ctx.ordered.fields["order"]
            ]
        else:
            texts = ctx.texts
        return any(cond["text"] in text for text in texts)
    pair = cond.get("pair")
    if isinstance(pair, dict):
        texts = (
            ctx.texts
            if ctx.mode != "ocr"
            else [
                ctx.lines[index]["text"] for index in ctx.ordered.fields["order"]
            ]
        )
        return label_value(texts, pair.get("label", ""), pair.get("value", "nextLine")) is not None
    return False


def _v2_is_v1_when(when):
    if any(key in when for key in ("activityIds", "excludeActivityIds", "pageKind")):
        return True
    for key in ("all", "any", "none"):
        value = when.get(key)
        if isinstance(value, list):
            for item in value:
                if isinstance(item, dict) and len(item) == 1 and (
                    "text" in item or "pair" in item
                ):
                    return True
    return False


def _v2_eval_v1_when(when, ctx):
    if "activityIds" in when and ctx.activity not in when["activityIds"]:
        return False
    if "excludeActivityIds" in when and ctx.activity in when["excludeActivityIds"]:
        return False
    if "pageKind" in when:
        page = ctx.fixture.get("page_kind")
        if page != when["pageKind"]:
            return False
    for item in when.get("all", []):
        if not _v2_v1_when_condition(item, ctx):
            return False
    any_items = when.get("any", [])
    if any_items and not any(_v2_v1_when_condition(item, ctx) for item in any_items):
        return False
    for item in when.get("none", []):
        if _v2_v1_when_condition(item, ctx):
            return False
    return True


def _v2_eval_when(when, ctx, frame, element=V2_MISSING, elem_only=False):
    if not isinstance(when, dict) or not when:
        return True
    if not elem_only and _v2_is_v1_when(when):
        return _v2_eval_v1_when(when, ctx)
    if any(key in when for key in ("all", "any", "none", "not")):
        if "not" in when:
            return not _v2_eval_when(
                when["not"], ctx, frame, element=element, elem_only=elem_only
            )
        for key in ("all", "any", "none"):
            if key not in when:
                continue
            items = when[key]
            results = [
                _v2_eval_when(
                    item, ctx, frame, element=element, elem_only=elem_only
                )
                for item in items
            ]
            if key == "all" and not all(results):
                return False
            if key == "any" and not any(results):
                return False
            if key == "none" and any(results):
                return False
        return True

    op = when.get("op")
    raw_source = when.get("source")
    if not elem_only:
        source = _v2_source_value(
            raw_source, ctx, frame, element, False
        )
    else:
        source = element

    if op in (
        "exact",
        "contains",
        "prefix",
        "suffix",
        "absentExact",
        "absentContains",
        "absentPrefix",
        "notPrefix",
        "notContains",
        "token",
        "tokenGuarded",
    ):
        ordered_ocr = raw_source == "ocr.lines" or (
            raw_source is None and ctx.mode == "ocr" and not elem_only
        )
        if ordered_ocr and isinstance(source, list):
            entries = []
            for index in ctx.ordered.fields["order"]:
                if index < 0 or index >= len(source):
                    continue
                text = _v2_element_text(source[index])
                if text is not V2_MISSING:
                    entries.append((text, index))
        else:
            entries = _v2_text_entries(source, ctx)
        ctx.budget.charge(max(1, len(entries)))
        if not entries:
            if op in (
                "notPrefix",
                "notContains",
                "absentExact",
                "absentContains",
                "absentPrefix",
            ):
                return True
            return False
        result = _v2_condition_text_matches(
            op,
            [item[0] for item in entries],
            when.get("text", ""),
            bool(when.get("asciiCaseInsensitive", False)),
            when.get("guard"),
        )
        if result and not op.startswith("absent") and op not in (
            "notPrefix",
            "notContains",
        ):
            ci = bool(when.get("asciiCaseInsensitive", False))
            raw_needle = when.get("text", "")
            folded_needle = _v2_ascii_fold(raw_needle) if ci else raw_needle
            needle_tokens = _v2_tokenize_non_ascii_alnum(raw_needle, ci)
            guarded = (
                op == "tokenGuarded"
                or when.get("guard") == "ocrNegation"
            )
            for text, index in entries:
                compare = _v2_ascii_fold(text) if ci else text
                hit = (
                    (op in ("exact",) and compare == folded_needle)
                    or (op in ("contains",) and folded_needle in compare)
                    or (
                        op in ("prefix",)
                        and compare.startswith(folded_needle)
                    )
                    or (op in ("suffix",) and compare.endswith(folded_needle))
                    or (
                        op in ("token", "tokenGuarded")
                        and _v2_contains_token_sequence(
                            _v2_tokenize_non_ascii_alnum(text, ci),
                            needle_tokens,
                        )
                    )
                )
                if hit:
                    if guarded:
                        guard_tokens = _v2_tokenize_non_ascii_alnum(text, True)
                        if any(
                            token in _V2_NEGATION_TOKENS
                            for token in guard_tokens
                        ):
                            continue
                    if index is not None:
                        ctx.participate([index])
                    break
        return result

    if op in ("in", "notIn"):
        raw_values = when.get("values")
        dynamic_extra = (
            isinstance(raw_values, dict)
            and raw_values.get("source") == "a11y.extraActivities"
        )
        if dynamic_extra and len(ctx.extra_activities) > 256:
            _v2_raise_budget(ctx, "rule")
        if source is V2_MISSING:
            return op == "notIn"
        if not isinstance(source, str):
            return False
        if isinstance(raw_values, dict):
            if "valueRef" in raw_values:
                values = ctx.defs["values"].get(raw_values["valueRef"], [])
            else:
                values = ctx.extra_activities
        else:
            values = raw_values or []
        hit = False
        for candidate in values:
            ctx.budget.charge(1)
            if source == candidate:
                hit = True
                break
        return not hit if op == "notIn" else hit

    if op == "count":
        if not isinstance(source, list):
            return False
        count = 0
        where = when.get("where")
        for item in source:
            ctx.budget.charge(1)
            if where is None or _v2_eval_when(
                where, ctx, frame, element=item, elem_only=True
            ):
                count += 1
        return _v2_compare_integer(count, when.get("cmp"), when.get("value"))

    if op == "first":
        if not isinstance(source, list):
            return False
        for item in source:
            ctx.budget.charge(1)
            text = _v2_element_text(item)
            if text is V2_MISSING or not _v2_u_trim(text):
                continue
            if _v2_eval_when(
                when.get("cond"), ctx, frame, element=item, elem_only=True
            ):
                return True
        return False

    if op == "nth":
        if not isinstance(source, list):
            return False
        index = when.get("index")
        if not isinstance(index, int) or index < 0 or index >= len(source):
            return False
        ctx.budget.charge(1)
        return _v2_eval_when(
            when.get("cond"),
            ctx,
            frame,
            element=source[index],
            elem_only=True,
        )

    if op == "unique":
        if not isinstance(source, list):
            return False
        matches = 0
        for item in source:
            ctx.budget.charge(1)
            if _v2_eval_when(
                when.get("where"), ctx, frame, element=item, elem_only=True
            ):
                matches += 1
                if matches > 1:
                    return False
        return matches == 1

    if op == "intCmp":
        left = _v2_resolve_value_source(when.get("left"), frame, ctx.now_ms)
        right_raw = when.get("right")
        if isinstance(right_raw, str) and right_raw.startswith("value:"):
            right = _v2_resolve_value_source(right_raw, frame, ctx.now_ms)
        else:
            right = right_raw
        left_number = _v2_number_value(left)
        right_number = _v2_number_value(right)
        if left_number is None or right_number is None:
            return False
        return _v2_compare_integer(left_number, when.get("cmp"), right_number)

    if op == "valueEq":
        left = _v2_resolve_value_source(when.get("left"), frame, ctx.now_ms)
        right_raw = when.get("right")
        if isinstance(right_raw, str) and right_raw.startswith("value:"):
            right = _v2_resolve_value_source(right_raw, frame, ctx.now_ms)
        else:
            right = right_raw
        if left is V2_MISSING or right is V2_MISSING:
            return False
        return isinstance(left, str) and isinstance(right, str) and left == right
    return False


def _v2_bind_value(step, frame, name, value, failure_code, ctx):
    if value is V2_MISSING:
        required = step.get("required") is True
        on_missing = step.get("onMissing", "empty")
        if required or on_missing == "reject":
            raise _V2Failure(failure_code)
        if on_missing == "keep":
            if name not in frame:
                frame[name] = V2_MISSING
        else:
            frame[name] = V2_MISSING
        return
    if isinstance(value, str) and len(value) > 4096:
        raise _V2Failure("value_too_long")
    if isinstance(value, list):
        for item in value:
            if isinstance(item, str) and len(item) > 4096:
                raise _V2Failure("value_too_long")
    frame[name] = value


def _v2_selector_definition(where_obj, defs, depth=0):
    if depth > 8 or not isinstance(where_obj, dict):
        return None
    if len(where_obj) != 1 or "def" not in where_obj:
        return None
    key = where_obj["def"]
    obj = defs["selectors"].get(key)
    if not isinstance(obj, dict):
        return None
    out = {}
    nested_where = obj.get("where")
    if isinstance(nested_where, dict) and len(nested_where) == 1 and "def" in nested_where:
        inner = _v2_selector_definition(nested_where, defs, depth + 1)
        if inner is None:
            return None
        out.update(inner)
    for field, value in obj.items():
        if (
            field == "where"
            and isinstance(value, dict)
            and len(value) == 1
            and "def" in value
        ):
            continue
        out[field] = value
    return out


def _v2_effective_selector(step, defs):
    out = {}
    where_obj = step.get("where")
    if isinstance(where_obj, dict) and len(where_obj) == 1 and "def" in where_obj:
        selected = _v2_selector_definition(where_obj, defs)
        if selected is None:
            return None
        out.update(selected)
        out.update(
            {
                key: value
                for key, value in step.items()
                if key not in ("op", "as", "where", "matchedIndex", "required")
            }
        )
        return out
    out.update(step)
    return out


def _v2_text_for_anchor(item):
    return _v2_element_text(item)


def _v2_label_anchor_occurrences(seq, label, ctx):
    occurrences = []
    if ctx.mode == "ocr" and seq and any(
        isinstance(item, _V2Record) and item.kind == "ocrLine" for _orig, item in seq
    ):
        is_ascii = all(ord(ch) < 128 for ch in label)
        for seq_pos, (orig_idx, item) in enumerate(seq):
            ctx.budget.charge(1)
            text = _v2_text_for_anchor(item)
            if text is V2_MISSING:
                continue
            matched, inline = _v2_find_label_occurrence(text, label, is_ascii)
            if matched:
                occurrences.append((seq_pos, orig_idx, inline))
        return occurrences
    wanted = _v2_ascii_trim(label)
    for seq_pos, (orig_idx, item) in enumerate(seq):
        ctx.budget.charge(1)
        text = _v2_text_for_anchor(item)
        if text is V2_MISSING:
            continue
        trimmed = _v2_ascii_trim(text)
        inline = None
        matched = False
        if trimmed == wanted:
            matched = True
        else:
            pos = text.find(wanted)
            if pos >= 0:
                rest = _v2_ascii_trim(text[pos + len(wanted) :])
                while rest and rest[0] in ":： \t\n\r\x0b\x0c":
                    rest = rest[1:]
                matched = True
                inline = rest if rest else None
        if matched:
            occurrences.append((seq_pos, orig_idx, inline))
    return occurrences


def _v2_anchor_target(
    seq,
    seq_pos,
    inline,
    anchor,
    offset,
    want_text,
):
    direction = anchor["dir"]
    position = seq_pos
    if direction == "nextNonEmpty":
        if inline:
            if offset == 0:
                return inline, seq[seq_pos][0]
            position = seq_pos
        else:
            position = seq_pos + 1
            while position < len(seq):
                text = _v2_text_for_anchor(seq[position][1])
                if text is not V2_MISSING and _v2_u_trim(text):
                    break
                position += 1
            if position >= len(seq):
                return None, None
    elif direction == "next":
        position = seq_pos + 1
    else:
        position = seq_pos - 1
    position += offset
    if position < 0 or position >= len(seq):
        return None, None
    orig_idx, target = seq[position]
    if want_text:
        text = _v2_text_for_anchor(target)
        if text is V2_MISSING:
            return None, None
        return text, orig_idx
    return target, orig_idx


def _v2_select_candidates(seq, anchor, offset, ctx, frame, want_text):
    if "at" in anchor:
        at = anchor["at"]
        if at == "last":
            position = len(seq) - 1
        elif isinstance(at, str) and at.startswith("value:"):
            position = _v2_resolve_value_source(at, frame, ctx.now_ms)
            if (
                position is V2_MISSING
                or not isinstance(position, int)
                or isinstance(position, bool)
                or position < 0
                or position >= len(seq)
            ):
                return None, None, False
        else:
            position = at
        position += offset
        if position < 0 or position >= len(seq):
            return None, None, False
        orig_idx, item = seq[position]
        if want_text:
            text = _v2_text_for_anchor(item)
            return (text if text is not V2_MISSING else None), orig_idx, False
        return item, orig_idx, False
    occurrences = _v2_label_anchor_occurrences(seq, anchor["label"], ctx)
    if not occurrences:
        return None, None, False
    return occurrences, None, True


def _v2_ocr_anchor_lookup(anchor, ctx, frame):
    ref = _v2_resolve_ocr_ref(anchor.get("ref"), ctx, frame)
    if ref is V2_MISSING or not isinstance(ref, int) or isinstance(ref, bool):
        return None, None, []
    if ref < 0 or ref >= len(ctx.ordered.fields["lines"]):
        return None, None, []
    kind = anchor.get("ocr")
    if kind == "sameRowRight":
        text, value_indices = _v2_same_row_right_info(
            ctx.ordered, ref, ctx.budget
        )
        if text is None:
            return None, None, []
        return text, ref, [ref] + list(value_indices)
    if kind == "nextLineBelow":
        text, value_indices = _v2_next_line_below_info(
            ctx.ordered, ref, ctx.budget
        )
        if text is None:
            return None, None, []
        return text, ref, [ref] + list(value_indices)
    if kind == "continuation":
        text = _v2_extend_continuation(
            ctx.ordered,
            ref,
            anchor.get("terminal"),
            8,
            ctx,
            frame,
            ctx.budget,
        )
        if text is None:
            return None, None, []
        return text, ref, [ref]
    return None, None, []


def _v2_step_select(step, ctx, frame, defs):
    effective = _v2_effective_selector(step, defs)
    if effective is None:
        raise _V2Failure("selector_missing")
    name = step["as"]
    source = _v2_source_value(
        effective.get("source"), ctx, frame, V2_MISSING, False
    )
    if source is V2_MISSING or not isinstance(source, list):
        _v2_bind_value(
            {
                "required": step.get("required"),
                "onMissing": effective.get("onMissing", "empty"),
            },
            frame,
            name,
            V2_MISSING,
            "selector_missing",
            ctx,
        )
        if "matchedIndex" in step:
            frame[step["matchedIndex"]] = V2_MISSING
        return
    indexed = list(enumerate(source))
    if effective.get("sort") == "ocrRows":
        if indexed and all(
            isinstance(item, _V2Record) and item.kind == "ocrLine"
            for _idx, item in indexed
        ):
            lines = [item.fields for _idx, item in indexed]
            ordered = _v2_make_ordered(lines)
            indexed = [(index, indexed[index][1]) for index in ordered.fields["order"]]
    after_index = effective.get("afterIndex")
    if isinstance(after_index, str) and after_index.startswith("value:"):
        after_index = _v2_resolve_value_source(after_index, frame, ctx.now_ms)
    if after_index is V2_MISSING:
        if effective.get("afterIndexMissing", "start") == "reject":
            indexed = []
        else:
            after_index = None
    if isinstance(after_index, int) and not isinstance(after_index, bool):
        indexed = [
            (orig_idx, item)
            for orig_idx, item in indexed
            if orig_idx > after_index
        ]
    where = effective.get("where")
    where_kind = None
    if isinstance(where, dict) and len(where) == 1 and "kind" in where:
        where_kind = where["kind"]
    filtered = []
    for orig_idx, item in indexed:
        ctx.budget.charge(1)
        if where_kind is not None:
            text = _v2_element_text(item)
            hit = False
            if isinstance(text, str):
                if where_kind == "dotTwo":
                    hit = _v2_kernel_dot_two(text, budget=ctx.budget) is not None
                elif where_kind == "bareCents":
                    hit = _v2_kernel_bare_cents(text, budget=ctx.budget) is not None
                elif where_kind == "unionpayMixedNode":
                    ctx.budget.charge(1)
                    hit = _v2_kernel_unionpay_mixed_node(text)
            else:
                ctx.budget.charge(1)
            if hit:
                filtered.append((orig_idx, item))
        elif isinstance(where, dict):
            if _v2_eval_when(
                where, ctx, frame, element=item, elem_only=True
            ):
                filtered.append((orig_idx, item))
        else:
            filtered.append((orig_idx, item))
    indexed = filtered

    anchor = effective.get("anchor")
    has_anchor = isinstance(anchor, dict)
    want_text = has_anchor and any(
        isinstance(item, _V2Record) and item.kind == "ocrLine"
        for _orig, item in indexed
    )
    tracks_lines = ctx.mode == "ocr" and (
        effective.get("source") == "ocr.lines"
        or (
            bool(indexed)
            and all(
                isinstance(item, _V2Record) and item.kind == "ocrLine"
                for _orig, item in indexed
            )
        )
    )
    top_offset = effective.get("offset", 0)
    if has_anchor and "at" not in anchor:
        offset = anchor.get("offset", top_offset)
    else:
        offset = top_offset
    selected = None
    matched_index = V2_MISSING
    take = effective.get("take")
    occurrence = effective.get("occurrence")
    if has_anchor and "ocr" in anchor:
        ocr_text, ocr_ref, ocr_parts = _v2_ocr_anchor_lookup(anchor, ctx, frame)
        require = effective.get("require")
        count = 0 if ocr_text is None else 1
        if isinstance(require, str) and require.startswith("exact:"):
            if count != int(require[6:], 10):
                raise _V2Failure("anchor_ambiguous")
        if ocr_text is None:
            selected = V2_MISSING
        elif occurrence is not None and occurrence != 1:
            selected = V2_MISSING
        else:
            matched_index = ocr_ref
            selected = [ocr_text] if take == "all" else ocr_text
            if ctx.mode == "ocr" and ocr_parts:
                ctx.participate(ocr_parts)
    elif has_anchor:
        anchor_result, anchor_idx, multi_occurrences = _v2_select_candidates(
            indexed, anchor, offset, ctx, frame, want_text
        )
        if multi_occurrences:
            occurrences = anchor_result
            require = effective.get("require")
            if (
                require == "one"
                and take is None
                and occurrence is None
                and len(occurrences) > 1
            ):
                raise _V2Failure("anchor_ambiguous")
            if (
                isinstance(require, str)
                and require.startswith("exact:")
                and len(occurrences) != int(require[6:], 10)
            ):
                raise _V2Failure("anchor_ambiguous")
            if take == "all":
                values = []
                for seq_pos, orig_idx, inline in occurrences:
                    value, idx = _v2_anchor_target(
                        indexed, seq_pos, inline, anchor, offset, want_text
                    )
                    if value is None:
                        continue
                    values.append(value)
                    if tracks_lines:
                        ctx.participate([orig_idx, idx])
                if len(values) > 256:
                    _v2_raise_budget(ctx, "rule")
                if not values:
                    selected = V2_MISSING
                else:
                    selected = values
            else:
                if occurrence is not None:
                    if occurrence < 1 or occurrence > len(occurrences):
                        selected = V2_MISSING
                    else:
                        seq_pos, orig_idx, inline = occurrences[occurrence - 1]
                        selected, matched_index = _v2_anchor_target(
                            indexed,
                            seq_pos,
                            inline,
                            anchor,
                            offset,
                            want_text,
                        )
                        if selected is None:
                            selected = V2_MISSING
                        else:
                            if tracks_lines:
                                ctx.participate([orig_idx, matched_index])
                else:
                    if take == "last":
                        seq_pos, orig_idx, inline = occurrences[-1]
                    else:
                        seq_pos, orig_idx, inline = occurrences[0]
                    selected, matched_index = _v2_anchor_target(
                        indexed, seq_pos, inline, anchor, offset, want_text
                    )
                    if selected is None:
                        selected = V2_MISSING
                    else:
                        if tracks_lines:
                            ctx.participate([orig_idx, matched_index])
        else:
            selected = V2_MISSING if anchor_result is None else anchor_result
            matched_index = anchor_idx if anchor_idx is not None else V2_MISSING
            if selected is not V2_MISSING and tracks_lines:
                ctx.participate(
                    [index for index in (matched_index,) if isinstance(index, int)]
                )
    else:
        candidates = indexed
        require = effective.get("require")
        offset = top_offset
        if take == "all":
            values = []
            for position in range(len(candidates)):
                target = position + offset
                if target < 0 or target >= len(candidates):
                    continue
                orig_idx, item = candidates[target]
                values.append(item)
                if tracks_lines:
                    ctx.participate([orig_idx])
            if len(values) > 256:
                _v2_raise_budget(ctx, "rule")
            selected = values if values else V2_MISSING
        else:
            base = None
            if occurrence is not None:
                if 1 <= occurrence <= len(candidates):
                    base = occurrence - 1
            elif require == "one" and take is None:
                if len(candidates) > 1:
                    raise _V2Failure("selector_ambiguous")
                if candidates:
                    base = 0
            elif require == "some":
                if candidates:
                    base = len(candidates) - 1 if take == "last" else 0
            elif isinstance(require, str) and require.startswith("exact:"):
                required_count = int(require[6:], 10)
                if len(candidates) != required_count:
                    if required_count == 0 and not candidates:
                        base = None
                    else:
                        raise _V2Failure("selector_ambiguous")
                elif candidates:
                    base = len(candidates) - 1 if take == "last" else 0
            elif take == "last":
                if candidates:
                    base = len(candidates) - 1
            elif candidates:
                base = 0
            if base is None:
                selected = V2_MISSING
            else:
                target = base + offset
                if target < 0 or target >= len(candidates):
                    selected = V2_MISSING
                else:
                    matched_index, selected = candidates[target]
                    if tracks_lines:
                        ctx.participate([matched_index])
    if take == "all" and isinstance(selected, list) and len(selected) > 256:
        _v2_raise_budget(ctx, "rule")
    failure_code = "anchor_not_found" if has_anchor else "selector_missing"
    bind_step = {
        "required": step.get("required"),
        "onMissing": effective.get("onMissing", "empty"),
    }
    _v2_bind_value(bind_step, frame, name, selected, failure_code, ctx)
    if "matchedIndex" in step:
        frame[step["matchedIndex"]] = matched_index


def _v2_transform_trim(text, mode):
    if mode == "ascii":
        return _v2_ascii_trim(text)
    if mode == "unicode":
        return _v2_u_trim(text)
    return text


def _v2_step_transform(step, ctx, frame, defs):
    name = step["as"]
    if step.get("source") == "literal":
        value = step.get("value", "")
    else:
        value = _v2_source_value(
            step.get("source"), ctx, frame, V2_MISSING, False
        )
    matched_index = V2_MISSING
    for op_obj in step["ops"]:
        op = op_obj["op"]
        if value is V2_MISSING:
            if op == "sliceFromNode":
                value = [] if op_obj.get("fallback", "all") == "empty" else V2_MISSING
            continue
        if op == "trim":
            ctx.budget.charge(max(1, len(value)))
            value = _v2_u_trim(value)
        elif op == "trimAscii":
            ctx.budget.charge(max(1, len(value)))
            value = _v2_ascii_trim(value)
        elif op == "normalizeWidth":
            ctx.budget.charge(max(1, len(value)))
            value = _v2_normalize_width(value)
        elif op == "asciiLower":
            ctx.budget.charge(max(1, len(value)))
            value = "".join(
                chr(ord(ch) + 32) if "A" <= ch <= "Z" else ch for ch in value
            )
        elif op == "asciiUpper":
            ctx.budget.charge(max(1, len(value)))
            value = "".join(
                chr(ord(ch) - 32) if "a" <= ch <= "z" else ch for ch in value
            )
        elif op in ("stripPrefix", "stripSuffix"):
            ctx.budget.charge(max(1, len(value)))
            needle = op_obj["text"]
            hit = value.startswith(needle) if op == "stripPrefix" else value.endswith(needle)
            if hit:
                value = value[len(needle) :] if op == "stripPrefix" else value[: -len(needle)]
            elif op_obj.get("require") is True:
                raise _V2Failure("transform_failed")
        elif op == "removeLiteral":
            ctx.budget.charge(max(1, len(value)))
            value = value.replace(op_obj["text"], "")
        elif op == "removeChars":
            ctx.budget.charge(max(1, len(value)))
            remove = set(op_obj["chars"])
            value = "".join(ch for ch in value if ch not in remove)
        elif op == "replace":
            ctx.budget.charge(max(1, len(value)))
            pairs = op_obj.get("pairs")
            if isinstance(pairs, dict):
                pairs = defs["values"].get(pairs.get("valueRef"), [])
            for index, pair in enumerate(pairs or []):
                ctx.budget.charge(1)
                if not isinstance(pair, list) or len(pair) != 2 or not pair[0]:
                    raise _V2Failure("transform_failed")
                value = value.replace(pair[0], pair[1])
        elif op == "split":
            ctx.budget.charge(max(1, len(value)))
            pieces = value.split(op_obj["sep"])
            trim_mode = op_obj.get("trim", "none")
            pieces = [_v2_transform_trim(piece, trim_mode) for piece in pieces]
            if "take" in op_obj:
                take = op_obj["take"]
                if take == "first":
                    value = pieces[0] if pieces else V2_MISSING
                elif take == "last":
                    value = pieces[-1] if pieces else V2_MISSING
                else:
                    index = int(take, 10) if isinstance(take, str) else take
                    value = pieces[index] if 0 <= index < len(pieces) else V2_MISSING
            else:
                value = pieces
        elif op == "slice":
            ctx.budget.charge(max(1, len(value)))
            start = op_obj["start"]
            if start < 0:
                start += len(value)
            if start < 0:
                start = 0
            if start > len(value):
                start = len(value)
            end = op_obj.get("end", len(value))
            if end < 0:
                end += len(value)
            if end < 0:
                end = 0
            if end > len(value):
                end = len(value)
            value = value[start:end] if end >= start else ""
        elif op == "sliceFromNode":
            titles = _v2_resolve_string_list(op_obj.get("titles"), defs)
            if titles is V2_MISSING or not isinstance(value, list):
                value = V2_MISSING
                continue
            min_index = op_obj.get("minIndex", 1)
            found = None
            for title in titles:
                for index in range(min_index, len(value)):
                    ctx.budget.charge(1)
                    if value[index] == title:
                        found = index
                        break
                if found is not None:
                    break
            if found is None:
                if op_obj.get("fallback", "all") == "empty":
                    value = []
                matched_index = V2_MISSING
            else:
                value = value[found:]
                matched_index = found
        elif op == "afterAnyKey":
            keys = _v2_resolve_string_list(op_obj.get("keys"), defs)
            if keys is V2_MISSING:
                value = V2_MISSING
                continue
            found = None
            for key in keys:
                pos = value.find(key)
                if pos >= 0:
                    found = pos, key
                    break
            if found is None:
                value = V2_MISSING
                continue
            pos, key = found
            value = _v2_u_trim(value[pos + len(key) :])
            if op_obj.get("stripColon", True):
                while value and value[0] in ":： ":
                    value = value[1:]
                value = _v2_u_trim(value)
        elif op == "truncateBefore":
            ctx.budget.charge(max(1, len(value)))
            pos = value.find(op_obj["text"])
            if pos >= 0:
                value = value[:pos]
        elif op == "join":
            ctx.budget.charge(max(1, len(value)))
            value = op_obj["sep"].join(value)
        elif op == "dropTrailing":
            suffixes = _v2_resolve_string_list(op_obj.get("suffixes"), defs)
            if suffixes is V2_MISSING:
                value = V2_MISSING
                continue
            ctx.budget.charge(max(1, len(value)))
            for suffix in suffixes:
                if value.endswith(suffix):
                    value = value[: -len(suffix)] if suffix else value
                    break
        else:
            raise _V2Failure("transform_failed")
        if isinstance(value, str) and len(value) > 4096:
            raise _V2Failure("value_too_long")
        if isinstance(value, list):
            if any(isinstance(item, str) and len(item) > 4096 for item in value):
                raise _V2Failure("value_too_long")
    _v2_bind_value(step, frame, name, value, "transform_failed", ctx)
    if "matchedIndex" in step:
        frame[step["matchedIndex"]] = matched_index


def _v2_by_hour_value(entries, hour, ctx):
    if hour is V2_MISSING or not isinstance(hour, int) or isinstance(hour, bool):
        return None
    for item in entries:
        ctx.budget.charge(1)
        if item["from"] <= hour <= item["to"]:
            return item["value"]
    return None


def _v2_step_map(step, ctx, frame, defs):
    name = step["as"]
    has_table = "table" in step
    has_by_hour = "byHour" in step
    if step.get("source") == "literal":
        effective = step.get("value")
    elif "source" in step:
        effective = _v2_source_value(
            step["source"], ctx, frame, V2_MISSING, False
        )
    else:
        effective = V2_MISSING
    if not has_table:
        if isinstance(effective, int) and not isinstance(effective, bool):
            hour_for_by_hour = effective
        elif effective is V2_MISSING and "source" not in step:
            hour_for_by_hour = ctx.hour
        else:
            hour_for_by_hour = None
    else:
        hour_for_by_hour = ctx.hour

    table = None
    if has_table:
        raw_table = step["table"]
        table = defs["tables"].get(raw_table) if isinstance(raw_table, str) else raw_table
        if not isinstance(table, dict):
            table = None

    original_str = effective if isinstance(effective, str) else None
    trimmed_input = None
    if original_str is not None:
        trim_mode = step.get("trim", "none")
        if trim_mode != "none":
            ctx.budget.charge(max(1, len(original_str)))
        trimmed_input = _v2_transform_trim(original_str, trim_mode)

    def lookup_table():
        if table is None or trimmed_input is None:
            return None
        return _v2_table_lookup(table, trimmed_input, ctx.budget)

    def table_fallback():
        if table is None:
            return None
        fallback = table.get("fallback", "empty")
        if fallback == "keep":
            return original_str
        if fallback == "empty":
            return None
        return fallback

    hour_entries = step.get("byHour", [])
    by_hour_arg = hour_for_by_hour if hour_for_by_hour is not None else V2_MISSING
    mode = step.get("byHourMode", "fallback")
    result = None
    if mode == "override":
        if has_by_hour:
            result = _v2_by_hour_value(hour_entries, by_hour_arg, ctx)
        if result is None and has_table:
            result = lookup_table()
            if result is None:
                result = table_fallback()
    else:
        if has_table:
            result = lookup_table()
        if result is None and has_by_hour:
            result = _v2_by_hour_value(hour_entries, by_hour_arg, ctx)
        if result is None and has_table:
            result = table_fallback()
    _v2_bind_value(
        step,
        frame,
        name,
        V2_MISSING if result is None else result,
        "map_missing",
        ctx,
    )


def _v2_ocr_line_matches_phrase(text, phrase, english, guarded):
    if not english:
        return phrase in text
    tokens = _v2_tokenize_non_ascii_alnum(text, True)
    if guarded and any(token in _V2_NEGATION_TOKENS for token in tokens):
        return False
    phrase_tokens = _v2_tokenize_non_ascii_alnum(phrase, True)
    return _v2_contains_token_sequence(tokens, phrase_tokens)


_V2_DIRECTION_RULE_SETS = {
    "wechat.ocr.merchant_transfer": "merchant",
    "wechat.ocr.pay_detail_en": "en",
    "wechat.ocr.receive_detail_en": "en",
    "wechat.ocr.pay_detail": "zh",
    "wechat.ocr.bill_detail": "zh",
    "alipay.ocr.bill_detail": "zh",
}


def _v2_direction_ocr(ctx, source_value, rule=None):
    sign = "none"
    if isinstance(source_value, str) and source_value in ("plus", "minus"):
        sign = source_value
    if ctx.mode == "ocr":
        ordered = ctx.ordered
        lines = ordered.fields["lines"]
        order = ordered.fields["order"]
        excluded = _v2_build_generic_excluded(ordered)
    else:
        lines = [{"text": text} for text in ctx.texts]
        order = list(range(len(lines)))
        excluded = [False] * len(lines)
    rule_id = rule.get("id") if isinstance(rule, dict) else None
    selected = _V2_DIRECTION_RULE_SETS.get(rule_id)
    if selected is None:
        active_indices = [index for index in order if not excluded[index]]
        has_merchant_transfer = any(
            "商家转账" in lines[index]["text"] for index in active_indices
        )
        has_english_anchor = any(
            _v2_ocr_line_matches_phrase(lines[index]["text"], anchor, True, True)
            for index in active_indices
            for anchor in _V2_EN_EXPENSE_ANCHORS + _V2_EN_INCOME_ANCHORS
        )
        if has_merchant_transfer:
            selected = "merchant"
        elif has_english_anchor:
            selected = "en"
        else:
            selected = "zh"
    if selected == "merchant":
        expense_anchors = _V2_ZH_EXPENSE_ANCHORS
        income_anchors = _V2_MERCHANT_TRANSFER_ANCHORS
        english = False
    elif selected == "en":
        expense_anchors = _V2_EN_EXPENSE_ANCHORS
        income_anchors = _V2_EN_INCOME_ANCHORS
        english = True
    else:
        expense_anchors = _V2_ZH_EXPENSE_ANCHORS
        income_anchors = _V2_ZH_INCOME_ANCHORS
        english = False
    strong_expense = False
    generic_expense = False
    income = False
    lines_hit = []
    for index in order:
        if excluded[index]:
            continue
        ctx.budget.charge(1)
        text = lines[index]["text"]
        line_hit = False
        for anchor in expense_anchors:
            if _v2_ocr_line_matches_phrase(text, anchor, english, True):
                if anchor in _V2_GENERIC_EXPENSE_ANCHORS:
                    generic_expense = True
                else:
                    strong_expense = True
                line_hit = True
        for anchor in income_anchors:
            if _v2_ocr_line_matches_phrase(text, anchor, english, True):
                income = True
                line_hit = True
        if line_hit:
            lines_hit.append(index)
    if sign == "minus":
        if english and income:
            return None, "direction_ambiguous"
        result = "expense"
    elif sign == "plus":
        if english and strong_expense:
            return None, "direction_ambiguous"
        result = "income"
    elif strong_expense and income:
        return None, "direction_ambiguous"
    elif strong_expense:
        result = "expense"
    elif income:
        result = "income"
    elif generic_expense:
        result = "expense"
    else:
        return None, "direction_ambiguous"
    ctx.participate(lines_hit)
    return result, None


def _v2_direction_tokens(value, defs):
    if isinstance(value, str):
        table = defs["tables"].get(value)
        if not isinstance(table, dict):
            return []
        return [entry[0] for entry in table.get("entries", [])]
    if isinstance(value, list):
        return list(value)
    return []


def _v2_step_direction(step, ctx, frame, defs, rule=None):
    name = step["as"]
    strategy = step["strategy"]
    missing_reason = None
    result = None
    if strategy == "fixed":
        ctx.budget.charge(1)
        result = step["target"]
    elif strategy == "page":
        ctx.budget.charge(1)
        page = ctx.fixture.get("page_kind") or ctx.active_page_kind
        result = {
            "PaySuccess": "expense",
            "ReceiveSuccess": "income",
            "TransferSuccess": "transfer",
        }.get(page)
        if result is None:
            missing_reason = "direction_missing"
    elif strategy == "sign":
        ctx.budget.charge(1)
        source = _v2_source_value(
            step.get("source"), ctx, frame, V2_MISSING, False
        )
        if isinstance(source, str) and source:
            first = None
            for ch in source:
                if not ch.isspace():
                    first = ch
                    break
            if first in "-−－":
                result = "expense"
            elif first in "+＋":
                result = "income"
        if result is None:
            missing_reason = "direction_missing"
    elif strategy == "ocr":
        source = V2_MISSING
        if "source" in step:
            source = _v2_source_value(
                step["source"], ctx, frame, V2_MISSING, False
            )
        result, missing_reason = _v2_direction_ocr(ctx, source, rule)
    elif strategy == "tokenScan":
        source = _v2_source_value(
            step.get("source"), ctx, frame, V2_MISSING, False
        )
        skip_labels = _v2_resolve_string_list(step.get("skipLabels", []), defs)
        skip_nodes = _v2_resolve_string_list(step.get("skipNodes", []), defs)
        if skip_labels is V2_MISSING:
            skip_labels = []
        if skip_nodes is V2_MISSING:
            skip_nodes = []
        token_map = {}
        for direction in ("expense", "income", "transfer"):
            token_map[direction] = _v2_direction_tokens(
                step["tokens"].get(direction, []), defs
            )
        hits = []
        if isinstance(source, list):
            skip_next_non_empty = False
            for node in source:
                ctx.budget.charge(1)
                if not isinstance(node, str):
                    continue
                if skip_next_non_empty:
                    if _v2_ascii_trim(node):
                        skip_next_non_empty = False
                    continue
                if any(needle in node for needle in skip_nodes):
                    continue
                trimmed = _v2_ascii_trim(node)
                if any(trimmed == label for label in skip_labels):
                    if step.get("skipValuesOfLabels", True):
                        skip_next_non_empty = True
                    continue
                for direction in ("expense", "income", "transfer"):
                    if any(token in node for token in token_map[direction]):
                        hits.append(direction)
        distinct = []
        for item in hits:
            if item not in distinct:
                distinct.append(item)
        if not distinct:
            missing_reason = "direction_missing"
        elif len(distinct) == 1:
            result = distinct[0]
        else:
            conflict = step.get("conflict", "reject")
            if conflict == "first":
                result = hits[0]
            elif conflict == "last":
                result = hits[-1]
            else:
                raise _V2Failure(
                    "direction_conflict", ocr_error="DirectionAmbiguous"
                )
    if result is None:
        if strategy == "ocr":
            raise _V2Failure("direction_ambiguous", ocr_error="DirectionAmbiguous")
        if step.get("onMissing", "reject") == "default":
            result = step.get("default")
            if result is None:
                raise _V2Failure(missing_reason or "direction_missing")
        else:
            raise _V2Failure(missing_reason or "direction_missing")
    frame[name] = result


def _v2_page_local_datetime_to_epoch(
    year, month, day, hour, minute, second, offset_ms
):
    if hour > 23 or minute > 59 or second > 59:
        return None
    adjusted_year = year - 1 if month <= 2 else year
    era = (
        _trunc_div(adjusted_year, 400)
        if adjusted_year >= 0
        else _trunc_div(adjusted_year - 399, 400)
    )
    yoe = adjusted_year - era * 400
    mp = month - 3 if month > 2 else month + 9
    doy = (153 * mp + 2) // 5 + day - 1
    doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    days = era * 146097 + doe - 719468
    local_ms = days * 86400000 + (hour * 3600 + minute * 60 + second) * 1000
    epoch = local_ms - offset_ms
    return epoch if _V2_I64_MIN <= epoch <= _V2_I64_MAX else None


def _v2_datetime_read_uint(chars, index, min_digits, max_digits):
    start = index
    while (
        index < len(chars)
        and index - start < max_digits
        and _v2_is_ascii_digit(chars[index])
    ):
        index += 1
    if index - start < min_digits:
        return None, start
    return int("".join(chars[start:index]), 10), index


def _v2_parse_builtin_page_time(raw, offset_ms):
    chars = list(_v2_u_trim(raw))
    index = 0
    year, index = _v2_datetime_read_uint(chars, index, 4, 4)
    if year is None or year < 1900 or year > 2100:
        return None
    if index >= len(chars):
        return None
    sep = chars[index]
    index += 1
    if sep == "年":
        month, index = _v2_datetime_read_uint(chars, index, 1, 2)
        if month is None or index >= len(chars) or chars[index] != "月":
            return None
        index += 1
        day, index = _v2_datetime_read_uint(chars, index, 1, 2)
        if day is None or index >= len(chars) or chars[index] != "日":
            return None
        index += 1
    elif sep in "-/":
        month, index = _v2_datetime_read_uint(chars, index, 1, 2)
        if month is None or index >= len(chars) or chars[index] != sep:
            return None
        index += 1
        day, index = _v2_datetime_read_uint(chars, index, 1, 2)
        if day is None:
            return None
    else:
        return None
    if month < 1 or month > 12 or day < 1 or day > 31:
        return None
    while index < len(chars) and chars[index] in " \u3000\tT":
        index += 1
    hour = minute = second = 0
    if index < len(chars):
        hour, index = _v2_datetime_read_uint(chars, index, 1, 2)
        if hour is None or index >= len(chars) or chars[index] != ":":
            return None
        index += 1
        minute, index = _v2_datetime_read_uint(chars, index, 1, 2)
        if minute is None:
            return None
        if index < len(chars) and chars[index] == ":":
            index += 1
            second, index = _v2_datetime_read_uint(chars, index, 1, 2)
            if second is None:
                return None
    if hour > 23 or minute > 59 or second > 59:
        return None
    return _v2_page_local_datetime_to_epoch(
        year, month, day, hour, minute, second, offset_ms
    )


def _v2_days_in_month(year, month):
    if month in (1, 3, 5, 7, 8, 10, 12):
        return 31
    if month in (4, 6, 9, 11):
        return 30
    if month == 2:
        leap = (year % 4 == 0 and year % 100 != 0) or year % 400 == 0
        return 29 if leap else 28
    return 0


def _v2_normalize_fullwidth_digits(text):
    out = []
    for ch in text:
        code = ord(ch)
        if 0xFF10 <= code <= 0xFF19:
            out.append(chr(code - 0xFF10 + 0x30))
        else:
            out.append(ch)
    return "".join(out)


def _v2_parse_v1_datetime_utc8(raw):
    text = _v2_u_trim(raw)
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
    for position in (0, 1, 2, 3, 5, 6, 8, 9, 11, 12, 14, 15, 17, 18):
        if not _v2_is_ascii_digit(text[position]):
            return None
    year = int(text[0:4], 10)
    month = int(text[5:7], 10)
    day = int(text[8:10], 10)
    hour = int(text[11:13], 10)
    minute = int(text[14:16], 10)
    second = int(text[17:19], 10)
    if (
        year < 1900
        or year > 2100
        or month < 1
        or month > 12
        or day == 0
        or day > _v2_days_in_month(year, month)
        or hour > 23
        or minute > 59
        or second > 59
    ):
        return None
    return _v2_page_local_datetime_to_epoch(
        year, month, day, hour, minute, second, 28800000
    )


def _v2_parse_english_time(raw, offset_ms):
    chars = list(_v2_normalize_fullwidth_digits(raw))
    if chars and chars[0].isspace():
        return None
    index = 0
    year, index = _v2_datetime_read_uint(chars, index, 4, 4)
    if year is None or year < 1900 or year > 2100:
        return None
    if index >= len(chars) or chars[index] not in "-/":
        return None
    sep = chars[index]
    index += 1
    month, index = _v2_datetime_read_uint(chars, index, 1, 2)
    if month is None or index >= len(chars) or chars[index] != sep:
        return None
    index += 1
    day, index = _v2_datetime_read_uint(chars, index, 1, 2)
    if (
        day is None
        or month < 1
        or month > 12
        or day == 0
        or day > _v2_days_in_month(year, month)
    ):
        return None
    if index >= len(chars) or chars[index] != " ":
        return None
    index += 1
    hour, index = _v2_datetime_read_uint(chars, index, 1, 2)
    if hour is None or index >= len(chars) or chars[index] != ":":
        return None
    index += 1
    minute, index = _v2_datetime_read_uint(chars, index, 1, 2)
    if minute is None:
        return None
    second = 0
    if index < len(chars) and chars[index] == ":":
        index += 1
        second, index = _v2_datetime_read_uint(chars, index, 1, 2)
        if second is None:
            return None
    if hour > 23 or minute > 59 or second > 59:
        return None
    if any(not ch.isspace() for ch in chars[index:]):
        return None
    return _v2_page_local_datetime_to_epoch(
        year, month, day, hour, minute, second, offset_ms
    )


def _v2_find_builtin_page_time_with_lines(entries, labels, offset_ms, budget):
    for position, (orig_idx, raw) in enumerate(entries):
        budget.charge(1)
        trimmed = _v2_u_trim(raw)
        for label in labels:
            if not trimmed.startswith(label):
                continue
            after = trimmed[len(label) :]
            starts_value = (
                not after
                or after[0] in ":： \u3000\t"
                or _v2_is_ascii_digit(after[0])
            )
            if starts_value:
                rest = after
                while rest and rest[0] in ":： \u3000\t":
                    rest = rest[1:]
                parsed = _v2_parse_builtin_page_time(rest, offset_ms)
                if parsed is not None:
                    return parsed, [orig_idx]
        bare = trimmed
        while bare and bare[-1] in ":： \u3000\t":
            bare = bare[:-1]
        if bare in labels:
            for next_orig_idx, next_text in entries[position + 1 :]:
                next_trimmed = _v2_u_trim(next_text)
                if not next_trimmed:
                    continue
                parsed = _v2_parse_builtin_page_time(next_trimmed, offset_ms)
                if parsed is not None:
                    return parsed, [orig_idx, next_orig_idx]
                break
    return None, []


def _v2_page_time_from_texts(texts, labels, offset_ms, budget):
    parsed, _lines = _v2_find_builtin_page_time_with_lines(
        list(enumerate(texts)), labels, offset_ms, budget
    )
    return parsed


def _v2_find_english_ocr_time_in_texts(entries, labels, offset_ms, budget):
    for position, (orig_idx, raw) in enumerate(entries):
        budget.charge(1)
        trimmed = _v2_u_trim(raw)
        lowered = _v2_ascii_fold(trimmed)
        for label in labels:
            label_low = _v2_ascii_fold(label)
            if not lowered.startswith(label_low):
                continue
            after = trimmed[len(label) :]
            while after and after[0] in ":： \u3000\t":
                after = after[1:]
            if after:
                parsed = _v2_parse_english_time(after, offset_ms)
                if parsed is not None:
                    return parsed, [orig_idx]
            elif position + 1 < len(entries):
                parsed = _v2_parse_english_time(
                    _v2_u_trim(entries[position + 1][1]), offset_ms
                )
                if parsed is not None:
                    return parsed, [orig_idx, entries[position + 1][0]]
    return None, []


def _v2_extract_labeled_texts_with_indices(value):
    if isinstance(value, list):
        if value and all(
            isinstance(item, _V2Record) and item.kind == "ocrLine" for item in value
        ):
            lines = [item.fields for item in value]
            ordered = _v2_make_ordered(lines)
            return [
                (index, lines[index]["text"])
                for index in ordered.fields["order"]
            ]
        out = []
        for index, item in enumerate(value):
            if isinstance(item, str):
                out.append((index, item))
            elif isinstance(item, _V2Record) and item.kind == "ocrLine":
                out.append((index, item.fields["text"]))
        return out
    if isinstance(value, _V2Record) and value.kind == "orderedLines":
        lines = value.fields.get("lines", [])
        out = []
        for raw_index in value.fields.get("order", []):
            if not isinstance(raw_index, int) or isinstance(raw_index, bool):
                continue
            if raw_index < 0 or raw_index >= len(lines):
                continue
            line = lines[raw_index]
            if isinstance(line, _V2Record):
                text = line.fields.get("text")
            elif isinstance(line, dict):
                text = line.get("text")
            else:
                text = None
            if isinstance(text, str):
                out.append((raw_index, text))
        return out
    if isinstance(value, str):
        return [(0, value)]
    return []


def _v2_saturating_sub_i64(left, right):
    difference = left - right
    if difference < _V2_I64_MIN:
        return _V2_I64_MIN
    if difference > _V2_I64_MAX:
        return _V2_I64_MAX
    return difference


def _v2_step_time(step, ctx, frame, defs):
    name = step["as"]
    source = _v2_source_value(
        step.get("source"), ctx, frame, V2_MISSING, False
    )
    ctx.budget.charge(1)
    kind = step["kind"]
    parsed_epoch = None
    parsed_items = []
    if kind == "now":
        parsed_epoch = ctx.now_ms
    elif kind == "epochMs":
        if isinstance(source, int) and not isinstance(source, bool):
            parsed_epoch = source
        elif isinstance(source, str):
            parsed_epoch = parse_i64_ascii(_v2_u_trim(source))
    elif kind == "v1DateTime":
        if isinstance(source, str):
            parsed_epoch = _v2_parse_v1_datetime_utc8(source)
    elif kind == "builtinPage":
        labels = _v2_resolve_string_list(
            step.get("labels", list(_V2_ZH_TIME_LABELS)), defs
        )
        if labels is V2_MISSING:
            labels = list(_V2_ZH_TIME_LABELS)
        parsed_epoch, parsed_items = _v2_find_builtin_page_time_with_lines(
            _v2_extract_labeled_texts_with_indices(source),
            labels,
            ctx.offset_ms,
            ctx.budget,
        )
    elif kind == "englishOcrTime":
        labels = _v2_resolve_string_list(
            step.get("labels", list(_V2_EN_TIME_LABELS)), defs
        )
        if labels is V2_MISSING:
            labels = list(_V2_EN_TIME_LABELS)
        if isinstance(source, str):
            parsed_epoch = _v2_parse_english_time(source, ctx.offset_ms)
        else:
            parsed_epoch, parsed_items = _v2_find_english_ocr_time_in_texts(
                _v2_extract_labeled_texts_with_indices(source),
                labels,
                ctx.offset_ms,
                ctx.budget,
            )
    stale = step.get("stale")
    if isinstance(stale, dict):
        if parsed_epoch is not None:
            is_stale = (
                _v2_saturating_sub_i64(ctx.now_ms, parsed_epoch)
                > stale["maxAgeMs"]
            )
        else:
            is_stale = stale.get("onlyIfTimePresent", True) is False
        if is_stale:
            if stale.get("onStale", "reject") == "clear":
                if ctx.mode == "ocr":
                    ctx.participate(parsed_items)
                frame[name] = V2_MISSING
                return
            raise _V2Failure("detail_stale")
    if parsed_epoch is not None:
        hour = _v2_hour_from_epoch(parsed_epoch, ctx.offset_ms)
        if ctx.mode == "ocr":
            ctx.participate(parsed_items)
        value = _V2Record("timeValue", {"epochMs": parsed_epoch, "hour": hour})
        _v2_bind_value(step, frame, name, value, "time_invalid", ctx)
        return
    fallback = "reject" if ctx.mode == "ocr" else step.get("fallback", "none")
    if fallback == "now":
        hour = _v2_hour_from_epoch(ctx.now_ms, ctx.offset_ms)
        if ctx.mode == "ocr":
            ctx.participate(parsed_items)
        value = _V2Record("timeValue", {"epochMs": ctx.now_ms, "hour": hour})
        _v2_bind_value(step, frame, name, value, "time_invalid", ctx)
        return
    if fallback == "reject":
        raise _V2Failure("time_invalid", ocr_error="NoTime")
    if ctx.mode == "ocr":
        ctx.participate(parsed_items)
    _v2_bind_value(step, frame, name, V2_MISSING, "time_invalid", ctx)


def _v2_scan_integer_candidates(text):
    out = []
    index = 0
    while index < len(text):
        start = index
        if text[index] in "+-" and index + 1 < len(text) and _v2_is_ascii_digit(text[index + 1]):
            index += 1
        elif not _v2_is_ascii_digit(text[index]):
            index += 1
            continue
        digits_start = index
        while index < len(text) and _v2_is_ascii_digit(text[index]):
            index += 1
        if index == digits_start:
            index += 1
            continue
        raw = text[start:index]
        number = parse_i64_ascii(raw)
        if number is not None:
            out.append((number, start, index))
    return out


def _v2_scan_decimal_candidates(text):
    out = []
    index = 0
    while index < len(text):
        start = index
        if text[index] in "+-" and index + 1 < len(text) and _v2_is_ascii_digit(text[index + 1]):
            index += 1
        elif not _v2_is_ascii_digit(text[index]):
            index += 1
            continue
        digits_start = index
        while index < len(text) and _v2_is_ascii_digit(text[index]):
            index += 1
        if index == digits_start:
            index += 1
            continue
        if index < len(text) and text[index] == ".":
            dot = index
            index += 1
            frac_start = index
            while index < len(text) and _v2_is_ascii_digit(text[index]):
                index += 1
            if index == frac_start:
                index = dot
        raw = text[start:index]
        cents = _v2_parse_amount_cents(
            raw, allow_commas=False, limit=False, allow_sign=True
        )
        if cents is not None:
            out.append(_V2Amount(cents))
    return out


def _v2_scan_digits(text, min_len=None, max_len=None):
    out = []
    index = 0
    while index < len(text):
        if not _v2_is_ascii_digit(text[index]):
            index += 1
            continue
        start = index
        while index < len(text) and _v2_is_ascii_digit(text[index]):
            index += 1
        value = text[start:index]
        if min_len is not None and len(value) < min_len:
            continue
        if max_len is not None and len(value) > max_len:
            continue
        out.append(value)
    return out


def _v2_extract_between(text, params):
    start_marker = params.get("startsAfter")
    end_marker = params.get("endsBefore")
    trim_mode = params.get("trim", "none")
    out = []
    if start_marker is None:
        if end_marker is None:
            pieces = [(0, len(text))]
        else:
            end = text.find(end_marker)
            pieces = [] if end < 0 else [(0, end)]
    else:
        pieces = []
        cursor = 0
        while cursor <= len(text):
            start = text.find(start_marker, cursor)
            if start < 0:
                break
            begin = start + len(start_marker)
            if end_marker is None:
                pieces.append((begin, len(text)))
                break
            end = text.find(end_marker, begin)
            if end < 0:
                break
            pieces.append((begin, end))
            cursor = end + len(end_marker)
    for begin, end in pieces:
        value = _v2_transform_trim(text[begin:end], trim_mode)
        if value:
            out.append(value)
    return out


def _v2_sanitize_order_id(raw):
    value = _v2_ascii_trim(raw)
    if not value or len(value) > 128:
        return None
    for ch in value:
        if not (
            _v2_is_ascii_alnum(ch) or ch in "._:-"
        ):
            return None
    return value


def _v2_resolve_ocr_pairs(raw_pairs, frame, ctx):
    out = []
    for pair in raw_pairs or []:
        label_raw = pair.get("labelLine")
        if isinstance(label_raw, int) and not isinstance(label_raw, bool):
            label_line = label_raw
        else:
            label_value = _v2_resolve_value_source(
                label_raw, frame, ctx.now_ms
            )
            label_line = label_value
        value_raw = pair.get("valueLines")
        if isinstance(value_raw, int) and not isinstance(value_raw, bool):
            value_lines = [value_raw]
        elif isinstance(value_raw, list):
            value_lines = list(value_raw)
        else:
            resolved = _v2_resolve_value_source(value_raw, frame, ctx.now_ms)
            if isinstance(resolved, list):
                value_lines = list(resolved)
            elif isinstance(resolved, int) and not isinstance(resolved, bool):
                value_lines = [resolved]
            else:
                value_lines = []
        out.append(
            {
                "field": pair.get("field"),
                "label_line": label_line,
                "value_lines": value_lines,
            }
        )
    return out


def _v2_extract_oc_continuation(step, source, ctx, frame, defs):
    ordered = _v2_extract_ordered_from_value(source)
    if ordered is None:
        return None
    params = step.get("params") or {}
    ref_raw = params.get("ref")
    if isinstance(ref_raw, int) and not isinstance(ref_raw, bool):
        ref = ref_raw
    else:
        ref = _v2_resolve_value_source(ref_raw, frame, ctx.now_ms)
    if isinstance(ref, _V2Record) and ref.kind == "ocrLine":
        try:
            ref = ordered.fields["lines"].index(ref.fields)
        except ValueError:
            return None
    if not isinstance(ref, int) or isinstance(ref, bool):
        return None
    return _v2_extend_continuation(
        ordered,
        ref,
        params.get("terminal"),
        params.get("maxLines", 8),
        ctx,
        frame,
        ctx.budget,
    )


def _v2_extract_ordered_from_value(value):
    if isinstance(value, _V2Record) and value.kind == "orderedLines":
        return value
    if isinstance(value, list):
        lines = []
        for item in value:
            if isinstance(item, _V2Record) and item.kind == "ocrLine":
                lines.append(item.fields)
            elif isinstance(item, dict) and all(
                key in item for key in ("text", "left", "top", "right", "bottom")
            ):
                lines.append(item)
        return _v2_make_ordered(lines)
    return None


def _v2_apply_exclude_pairs(excluded, raw_pairs, frame, ctx):
    count = len(excluded)
    for pair in raw_pairs or []:
        if not isinstance(pair, dict):
            continue
        label_raw = pair.get("labelLine")
        if isinstance(label_raw, int) and not isinstance(label_raw, bool):
            ctx.budget.charge(1)
            if 0 <= label_raw < count:
                excluded[label_raw] = True
        elif isinstance(label_raw, str):
            resolved = _v2_resolve_value_source(label_raw, frame, ctx.now_ms)
            if isinstance(resolved, int) and not isinstance(resolved, bool):
                ctx.budget.charge(1)
                if 0 <= resolved < count:
                    excluded[resolved] = True
        value_raw = pair.get("valueLines")
        if isinstance(value_raw, list):
            for index in value_raw:
                ctx.budget.charge(1)
                if (
                    isinstance(index, int)
                    and not isinstance(index, bool)
                    and 0 <= index < count
                ):
                    excluded[index] = True
        elif isinstance(value_raw, str):
            resolved = _v2_resolve_value_source(value_raw, frame, ctx.now_ms)
            if isinstance(resolved, list):
                for index in resolved:
                    ctx.budget.charge(1)
                    if (
                        isinstance(index, int)
                        and not isinstance(index, bool)
                        and 0 <= index < count
                    ):
                        excluded[index] = True
            elif isinstance(resolved, int) and not isinstance(resolved, bool):
                ctx.budget.charge(1)
                if 0 <= resolved < count:
                    excluded[resolved] = True


def _v2_has_standalone_amount_context(ordered, anchors, budget):
    if not anchors:
        return False
    for line in ordered.fields["lines"]:
        budget.charge(1)
        if any(anchor in line["text"] for anchor in anchors):
            return True
    return False


def _v2_extract_standalone(step, source, ctx, frame, defs):
    params = step.get("params") or {}
    if "contextAnchors" in params:
        anchors = _v2_resolve_string_list(params["contextAnchors"], defs)
    else:
        anchors = list(_V2_STANDALONE_CONTEXT_ANCHORS)
    if anchors is V2_MISSING or not isinstance(anchors, list):
        anchors = []
    ordered = _v2_extract_ordered_from_value(source)
    if ordered is None:
        if step.get("required") is True:
            raise _V2Failure("amount_invalid", ocr_error="NoAmount")
        if ctx.mode == "ocr":
            ctx.pending_slots.append((3, "NoAmount", "amount_invalid", None))
        return None, None
    excluded = _v2_build_generic_excluded(ordered)
    _v2_apply_exclude_pairs(excluded, params.get("excludePairs", []), frame, ctx)
    hits = []
    for index in ordered.fields["order"]:
        ctx.budget.charge(1)
        if excluded[index]:
            continue
        value = _v2_extract_standalone_amount(ordered.fields["lines"][index]["text"])
        if value is not None:
            hits.append((index, value))
    if len(hits) > 1:
        raise _V2Failure("extract_ambiguous", ocr_error="MultipleAmounts")
    has_context = _v2_has_standalone_amount_context(ordered, anchors, ctx.budget)
    if len(hits) == 0 or not has_context:
        if step.get("required") is True:
            raise _V2Failure("amount_invalid", ocr_error="NoAmount")
        if ctx.mode == "ocr":
            ctx.pending_slots.append((3, "NoAmount", "amount_invalid", None))
        return None, None
    index, value = hits[0]
    ctx.participate([index])
    return value, index


def _v2_collect_texts(value):
    if isinstance(value, str):
        return [value]
    if isinstance(value, list):
        out = []
        for item in value:
            if isinstance(item, str):
                out.append(item)
            elif isinstance(item, _V2Record) and item.kind == "ocrLine":
                out.append(item.fields["text"])
        return out
    return []


def _v2_extract_candidates(step, source, ctx, frame, defs):
    kind = step["kind"]
    params = step.get("params") or {}
    source = _v2_resolve_value_ref(source, defs)
    if kind == "int":
        ctx.budget.charge(1)
        if not isinstance(source, str):
            return []
        candidates = []
        for number, _start, _end in _v2_scan_integer_candidates(source):
            if "min" in params and number < params["min"]:
                continue
            if "max" in params and number > params["max"]:
                continue
            if "excludeMin" in params and number <= params["excludeMin"]:
                continue
            if "excludeMax" in params and number >= params["excludeMax"]:
                continue
            candidates.append(number)
        return candidates
    if kind == "decimal":
        ctx.budget.charge(1)
        if not isinstance(source, str):
            return []
        return _v2_scan_decimal_candidates(source)
    if kind == "digits":
        ctx.budget.charge(1)
        if not isinstance(source, str):
            return []
        return _v2_scan_digits(source, params.get("minLen"), params.get("maxLen"))
    if kind == "between":
        ctx.budget.charge(1)
        if not isinstance(source, str):
            return []
        return _v2_extract_between(source, params)
    if kind == "orderId":
        ctx.budget.charge(1)
        if not isinstance(source, str):
            return []
        value = _v2_sanitize_order_id(source)
        return [] if value is None else [value]
    if kind == "ocrOrderId":
        if isinstance(source, str):
            value = _v2_kernel_ocr_order_id(source, budget=ctx.budget)
            return [] if value is None else [value]
        if isinstance(source, list):
            ordered = _v2_extract_ordered_from_value(source)
            if "labels" in params and params.get("labels") is not None:
                labels = _v2_resolve_string_list(params["labels"], defs)
                if labels is V2_MISSING:
                    labels = []
            else:
                labels = list(_V2_ZH_ORDER_LABELS) + list(_V2_EN_ORDER_LABELS)
            for label in labels:
                is_ascii = all(ord(ch) < 128 for ch in label)
                for index in ordered.fields["order"]:
                    ctx.budget.charge(1)
                    line = ordered.fields["lines"][index]
                    matched, inline = _v2_find_label_occurrence(
                        line["text"], label, is_ascii
                    )
                    if not matched:
                        continue
                    if inline is not None:
                        text, value_indices = inline, [index]
                    else:
                        text, value_indices = _v2_same_row_right_core(ordered, index)
                        if text is None:
                            text, value_indices = _v2_next_line_below_core(
                                ordered, index
                            )
                    if text is not None:
                        value = _v2_kernel_ocr_order_id(text, budget=ctx.budget)
                        if value is not None:
                            ctx.participate([index] + list(value_indices))
                            return [value]
            return []
        return []
    if kind == "ocrContinuation":
        value = _v2_extract_oc_continuation(step, source, ctx, frame, defs)
        return [] if value is None else [value]
    if kind == "bareCents":
        if not isinstance(source, str):
            return []
        value = _v2_kernel_bare_cents(source, budget=ctx.budget)
        return [] if value is None else [_V2Amount(value)]
    if kind == "dotTwo":
        if not isinstance(source, str):
            return []
        value = _v2_kernel_dot_two(
            source, params.get("signed", True), budget=ctx.budget
        )
        return [] if value is None else [value]
    if kind == "builtinMoney":
        resolved_params = {
            "maxAbsCents": params.get("maxAbsCents", _V2_AMOUNT_LIMIT)
        }
        for key in ("priorityLabels", "amountLabels", "orderHints", "payContext"):
            if key in params:
                resolved = _v2_resolve_string_list(params[key], defs)
                if resolved is not V2_MISSING:
                    resolved_params[key] = resolved
        value = _v2_kernel_builtin_money(
            _v2_collect_texts(source), resolved_params, budget=ctx.budget
        )
        return [] if value is None else [value]
    if kind == "notificationAmount":
        value = _v2_kernel_notification_amount(
            _v2_collect_texts(source), budget=ctx.budget
        )
        return [] if value is None else [value]
    if kind == "extractNumber":
        if not isinstance(source, str):
            return []
        value = _v2_kernel_extract_number(source, budget=ctx.budget)
        return [] if value is None else [value]
    if kind == "toCents":
        if not isinstance(source, str):
            return []
        value = _v2_kernel_to_cents(source, budget=ctx.budget)
        return [] if value is None else [_V2Amount(value)]
    if kind == "ocrSignedAmount":
        if not isinstance(source, str):
            return []
        value = _v2_kernel_ocr_signed_amount(source, budget=ctx.budget)
        return [] if value is None else [value]
    if kind == "groupTotal":
        if not isinstance(source, str):
            return []
        value = _v2_kernel_group_total(
            source, params["marker"], budget=ctx.budget
        )
        return [] if value is None else [value]
    if kind == "merchantGuess":
        account = V2_MISSING
        if "accountName" in params:
            account = _v2_resolve_value_source(
                params["accountName"], frame, ctx.now_ms
            )
        value = _v2_kernel_merchant_guess(
            _v2_collect_texts(source),
            account if isinstance(account, str) else None,
            budget=ctx.budget,
        )
        return [] if value is None else [value]
    if kind == "packetSender":
        value = _v2_kernel_packet_sender(
            _v2_collect_texts(source), budget=ctx.budget
        )
        return [] if value is None else [value]
    if kind == "unionpaySplitNode":
        if not isinstance(source, str):
            return []
        state = V2_MISSING
        if "state" in params:
            state = _v2_resolve_value_source(
                params["state"], frame, ctx.now_ms
            )
        return [_v2_kernel_unionpay_split_node(source, state, budget=ctx.budget)]
    if kind == "pddSplitPay":
        raw_index = params["labelIndex"]
        if isinstance(raw_index, int) and not isinstance(raw_index, bool):
            label_index = raw_index
        else:
            label_index = _v2_resolve_value_source(
                raw_index, frame, ctx.now_ms
            )
        return [
            _v2_kernel_pdd_split_pay(
                _v2_collect_texts(source), label_index, budget=ctx.budget
            )
        ]
    if kind == "categoryFor":
        if not isinstance(source, str):
            return []
        hour_param = params.get("hour")
        if hour_param is None or hour_param == "event.hour":
            hour = ctx.hour
        else:
            hour = _v2_resolve_value_source(hour_param, frame, ctx.now_ms)
        value = _v2_kernel_category_for(
            source,
            params["kind"],
            hour,
            params.get("incoming", False),
            defs,
            budget=ctx.budget,
        )
        return [] if value is None else [value]
    return []


def _v2_amount_related_kind(kind):
    return kind in (
        "decimal",
        "bareCents",
        "dotTwo",
        "toCents",
        "builtinMoney",
        "notificationAmount",
        "groupTotal",
    )


def _v2_step_extract(step, ctx, frame, defs):
    name = step["as"]
    source = _v2_source_value(
        step.get("source"), ctx, frame, V2_MISSING, False
    )
    if step["kind"] == "standaloneAmount":
        value, leaf_index = _v2_extract_standalone(
            step, source, ctx, frame, defs
        )
        if value is None:
            if (
                step.get("required") is not True
                and step.get("onMissing", "empty") != "keep"
            ):
                frame[name] = V2_MISSING
            return
        frame[name] = value
        return
    candidates = _v2_extract_candidates(step, source, ctx, frame, defs)
    if not candidates:
        _v2_bind_value(
            step, frame, name, V2_MISSING, "extract_missing", ctx
        )
        return
    on_multiple = step.get("onMultiple", "reject")
    if on_multiple == "first":
        value = candidates[0]
    elif on_multiple == "last":
        value = candidates[-1]
    elif on_multiple == "allSame":
        first = _v2_canonical(candidates[0])
        if any(_v2_canonical(item) != first for item in candidates[1:]):
            raise _V2Failure(
                "extract_ambiguous",
                ocr_error=(
                    "MultipleAmounts"
                    if _v2_amount_related_kind(step["kind"])
                    else None
                ),
            )
        value = candidates[0]
    else:
        if len(candidates) > 1:
            raise _V2Failure(
                "extract_ambiguous",
                ocr_error=(
                    "MultipleAmounts"
                    if _v2_amount_related_kind(step["kind"])
                    else None
                ),
            )
        value = candidates[0]
    _v2_bind_value(step, frame, name, value, "extract_missing", ctx)


def _v2_resolve_ocr_ref(raw, ctx, frame):
    if isinstance(raw, int) and not isinstance(raw, bool):
        return raw
    value = _v2_resolve_value_source(raw, frame, ctx.now_ms)
    if isinstance(value, _V2Record) and value.kind == "ocrLine":
        for index, line in enumerate(ctx.ordered.fields["lines"]):
            if line == value.fields:
                return index
    if isinstance(value, int) and not isinstance(value, bool):
        return value
    return V2_MISSING


def _v2_step_ocr(step, ctx, frame, defs):
    name = step["as"]
    action = step["action"]
    if action == "orderLines":
        if "lines" in step:
            source = _v2_source_value(
                step["lines"], ctx, frame, V2_MISSING, False
            )
            ordered = _v2_ordered_from_value(source, None)
        else:
            ordered = ctx.ordered
        if ordered is None:
            ordered = _v2_make_ordered([])
        frame[name] = ordered
        return
    if action == "classifyCurrency":
        if "lines" in step:
            source = _v2_source_value(
                step["lines"], ctx, frame, V2_MISSING, False
            )
            ordered = _v2_ordered_from_value(source, ctx.ordered)
        else:
            ordered = ctx.ordered
        pairs = _v2_resolve_ocr_pairs(step.get("pairs", []), frame, ctx)
        currency = _v2_classify_currency(
            ordered,
            pairs,
            step.get("template"),
            ctx.budget,
        )
        frame[name] = currency
        return
    ref = _v2_resolve_ocr_ref(step.get("ref"), ctx, frame)
    if ref is V2_MISSING or ref < 0 or ref >= len(ctx.ordered.fields["lines"]):
        _v2_bind_value(step, frame, name, V2_MISSING, "ocr_anchor_missing", ctx)
        return
    if action == "sameRowRight":
        text, value_indices = _v2_same_row_right_info(
            ctx.ordered, ref, ctx.budget
        )
        if text is not None:
            ctx.participate([ref] + value_indices)
        _v2_bind_value(
            step, frame, name, V2_MISSING if text is None else text, "ocr_anchor_missing", ctx
        )
        return
    if action == "nextLineBelow":
        text, value_indices = _v2_next_line_below_info(
            ctx.ordered, ref, ctx.budget
        )
        if text is not None:
            ctx.participate([ref] + value_indices)
        _v2_bind_value(
            step, frame, name, V2_MISSING if text is None else text, "ocr_anchor_missing", ctx
        )
        return
    if action == "continuation":
        value = _v2_extend_continuation(
            ctx.ordered,
            ref,
            step.get("terminal"),
            8,
            ctx,
            frame,
            ctx.budget,
        )
        ctx.participate([ref])
        _v2_bind_value(
            step, frame, name, V2_MISSING if value is None else value, "ocr_anchor_missing", ctx
        )
        return
    raise _V2Failure("ocr_anchor_missing")


def _v2_step_validate(step, ctx, frame):
    for check in step["checks"]:
        ctx.budget.charge(1)
        kind = check["kind"]
        passed = True
        if kind == "required":
            value = _v2_resolve_path_string(check["ref"], frame, ctx.now_ms)
            passed = value is not V2_MISSING and not (
                isinstance(value, str) and len(value) == 0
            )
        elif kind == "equals":
            left = _v2_resolve_path_string(check["left"], frame, ctx.now_ms)
            right_raw = check["right"]
            if isinstance(right_raw, dict):
                right = _v2_resolve_path_string(
                    right_raw["ref"], frame, ctx.now_ms
                )
            else:
                right = right_raw
            passed = left is not V2_MISSING and right is not V2_MISSING and _v2_equal(
                left, right
            )
        elif kind == "allSame":
            value = _v2_resolve_path_string(check["ref"], frame, ctx.now_ms)
            require_nonempty = check.get("requireNonEmpty", False)
            if value is V2_MISSING:
                passed = not require_nonempty
            elif not isinstance(value, list):
                passed = False
            else:
                items = []
                for item in value:
                    if "field" in check:
                        if isinstance(item, _V2Record):
                            item = item.fields.get(check["field"], V2_MISSING)
                        elif isinstance(item, dict):
                            item = item.get(check["field"], V2_MISSING)
                        else:
                            passed = False
                            break
                    items.append(item)
                if passed:
                    if require_nonempty:
                        passed = bool(items) and all(
                            item is not V2_MISSING
                            and not (isinstance(item, str) and len(item) == 0)
                            for item in items
                        )
                    if passed and items:
                        first = _v2_canonical(items[0])
                        passed = all(_v2_canonical(item) == first for item in items[1:])
        elif kind == "unique":
            value = _v2_resolve_path_string(check["ref"], frame, ctx.now_ms)
            if value is V2_MISSING:
                passed = True
            elif not isinstance(value, list):
                passed = False
            else:
                seen = set()
                passed = True
                for item in value:
                    ctx.budget.charge(1)
                    canon = _v2_canonical(item)
                    if canon in seen:
                        passed = False
                        break
                    seen.add(canon)
        elif kind == "countEq":
            value = _v2_resolve_path_string(check["ref"], frame, ctx.now_ms)
            passed = isinstance(value, list) and len(value) == check["value"]
        elif kind in ("min", "max"):
            value = _v2_resolve_path_string(check["ref"], frame, ctx.now_ms)
            number = _v2_number_value(value)
            if number is None:
                passed = False
            elif kind == "min":
                passed = number >= check["value"]
            else:
                passed = number <= check["value"]
        elif kind in ("present", "absent"):
            matched = _v2_eval_when(check["cond"], ctx, frame)
            passed = matched if kind == "present" else not matched
        elif kind == "match":
            value = _v2_resolve_path_string(check["ref"], frame, ctx.now_ms)
            raw_values = check["values"]
            if isinstance(raw_values, dict):
                values = ctx.defs["values"].get(raw_values.get("valueRef"), [])
            else:
                values = raw_values
            passed = value is not V2_MISSING and any(
                _v2_equal(value, candidate) for candidate in values
            )
        if passed:
            continue
        reason = step.get("reason")
        token = (
            _V2_OCR_TOKEN_VARIANTS.get(reason)
            if isinstance(reason, str)
            else None
        )
        reason_text = None if token is not None or not reason else reason
        if step.get("onFail", "continue") == "stop":
            raise _V2Stopped(token or "NoRule", reason_text)
        raise _V2Failure(
            "validation_failed",
            reason_text=reason_text,
            ocr_error=token,
            validation_token=token is not None,
        )


def _v2_emit_page_kind(emit):
    if "pageKind" in emit:
        return emit["pageKind"]
    return {
        "expense": "PaySuccess",
        "income": "ReceiveSuccess",
        "transfer": "TransferSuccess",
    }.get(emit.get("type"), "Unknown")


def _v2_render_emit_template(raw, frame, ctx, defs):
    if isinstance(raw, dict) and "templateRef" in raw:
        raw = defs["templates"].get(raw["templateRef"], "")
    return _v2_render_template(raw, frame, ctx.now_ms, ctx.budget)


def _v2_emit_fallback(key, emit, defs, frame, ctx):
    for path in emit.get("fallbacks", {}).get(key, []):
        ctx.budget.charge(1)
        value = _v2_resolve_path_string(path, frame, ctx.now_ms)
        if isinstance(value, str) and value:
            return value
    return V2_MISSING


def _v2_emit_field(emit, key, defs, frame, ctx):
    value = V2_MISSING
    if key in emit:
        value = _v2_render_emit_template(emit[key], frame, ctx, defs)
    if value is V2_MISSING or value == "":
        value = _v2_emit_fallback(key, emit, defs, frame, ctx)
    return value


def _v2_optional_text(value):
    if value is V2_MISSING or value is None or value == "":
        return None
    return value if isinstance(value, str) else str(value)


def _v2_hints_from_values(
    merchant, account_name, target_account_name, category_name, order_id
):
    return {
        "merchant": _v2_optional_text(merchant),
        "accountName": _v2_optional_text(account_name),
        "targetAccountName": _v2_optional_text(target_account_name),
        "categoryName": _v2_optional_text(category_name),
        "orderId": _v2_optional_text(order_id),
    }


def _v2_derive_source(pack_id, rule_id, mode, package, page, policy):
    if pack_id != "rstar.official":
        return "auto:sub:%s:%s" % (pack_id, rule_id)
    if policy == "redPacketIn":
        return "auto:wechat:redpacket_in"
    if policy == "redPacketOut":
        return "auto:wechat:redpacket_out"
    short_package = package.rsplit(".", 1)[-1] if package else ""
    if mode == "a11y":
        page_names = {
            "PaySuccess": "支付成功",
            "ReceiveSuccess": "收款成功",
            "TransferSuccess": "转账",
            "BillDetail": "账单详情",
            "Unknown": "未识别",
        }
        return "auto:%s:%s" % (short_package, page_names.get(page, "未识别"))
    if mode == "notice":
        return "auto:%s:notification" % short_package
    pieces = rule_id.split(".")
    app = pieces[0] if pieces else "unknown"
    return "auto:%s:%s" % (app, "_".join(pieces[1:]))


def _v2_find_classify_vars(steps):
    out = []
    for step in steps or []:
        if not isinstance(step, dict):
            continue
        if step.get("op") == "ocr" and step.get("action") == "classifyCurrency":
            out.append(step.get("as"))
        if step.get("op") == "branch":
            out.extend(_v2_find_classify_vars(step.get("then", [])))
            out.extend(_v2_find_classify_vars(step.get("else", [])))
    return out


def _v2_resolve_emit_time(emit, frame, ctx, defs):
    if "time" not in emit:
        return None
    raw = emit["time"]
    parsed = _v2_template_parse(raw)
    if parsed is None or not parsed[1]:
        raise _V2Failure("template_failed")
    value = _v2_resolve_path(parsed[0][0][0], frame, ctx.now_ms)
    ctx.budget.charge(1)
    if value is V2_MISSING:
        return None
    if isinstance(value, _V2Amount):
        return None
    if isinstance(value, int) and not isinstance(value, bool):
        return value
    if isinstance(value, str):
        text = _v2_ascii_trim(value)
        if len(text) == 19 and text[4] == "-" and text[10] == " ":
            return parse_epoch_ms(text)
    return None


def _v2_emit_result(emit, rule, pack, ctx, frame, defs, version_unknown):
    kind = emit["type"]
    page = _v2_emit_page_kind(emit)
    merchant_raw = _v2_emit_field(emit, "merchant", defs, frame, ctx)
    account_from_raw = _v2_emit_field(emit, "accountFrom", defs, frame, ctx)
    account_to_raw = _v2_emit_field(emit, "accountTo", defs, frame, ctx)
    category_raw = _v2_emit_field(emit, "categoryHint", defs, frame, ctx)
    note_raw = _v2_emit_field(emit, "note", defs, frame, ctx)
    order_raw = _v2_emit_field(emit, "orderId", defs, frame, ctx)
    merchant = _v2_optional_text(merchant_raw)
    account_name = _v2_optional_text(account_from_raw)
    target_account = _v2_optional_text(account_to_raw)
    category = _v2_optional_text(category_raw)
    if note_raw is V2_MISSING or note_raw == "":
        note = merchant if merchant is not None else ""
    else:
        note = note_raw
    order_id = None
    if order_raw is not V2_MISSING and order_raw != "":
        if ctx.mode == "ocr":
            order_id = _v2_kernel_ocr_order_id(order_raw, budget=ctx.budget)
        else:
            order_id = _v2_sanitize_order_id(order_raw)
    hints = _v2_hints_from_values(
        merchant, account_name, target_account, category, order_id
    )
    if emit.get("empty") is True:
        return {
            "kind": kind,
            "amount_cents": None,
            "occurred_at": None,
            "note": note,
            "merchant": merchant,
            "account_name": account_name,
            "target_account_name": target_account,
            "category_name": category,
            "order_id": order_id,
            "currency": None,
            "source": _v2_derive_source(
                pack["id"],
                rule["id"],
                ctx.mode,
                ctx.package,
                page,
                emit.get("sourcePolicy", "default"),
            ),
            "page": page,
            "scene_id": rule["scene"],
            "rule_id": rule["id"],
            "pack_id": pack["id"],
            "version_unknown": bool(version_unknown),
            "empty": True,
            "hints": hints,
        }
    amount_raw = emit.get("amount")
    parsed_amount = _v2_template_parse(amount_raw)
    if parsed_amount is None or not parsed_amount[1]:
        raise _V2Failure("template_failed")
    amount_value = _v2_resolve_path(
        parsed_amount[0][0][0], frame, ctx.now_ms
    )
    ctx.budget.charge(1)
    if amount_value is V2_MISSING:
        raise _V2Failure("amount_invalid", ocr_error="NoAmount")
    if not isinstance(amount_value, _V2Amount):
        raise _V2Failure("template_failed")
    cents = amount_value.cents
    if cents == 0:
        raise _V2Failure("amount_invalid", ocr_error="NoAmount")
    if cents == _V2_I64_MIN:
        raise _V2Failure("number_overflow")
    amount_cents = -cents if cents < 0 else cents
    currency = None
    if ctx.mode == "ocr":
        if "currency" in emit:
            currency = _v2_render_emit_template(
                emit["currency"], frame, ctx, defs
            )
        else:
            classify_vars = _v2_find_classify_vars(rule.get("steps", []))
            if len(classify_vars) == 1:
                currency = frame.get(classify_vars[0], V2_MISSING)
        if (
            not isinstance(currency, str)
            or currency not in _V2_ISO_4217_ACTIVE
            or currency != ctx.ledger_currency
        ):
            raise _V2Failure(
                "currency_ambiguous", ocr_error="CurrencyAmbiguous"
            )
    time_value = _v2_resolve_emit_time(emit, frame, ctx, defs)
    if time_value is None:
        default_time_fallback = "reject" if ctx.mode == "ocr" else "now"
        if emit.get("timeFallback", default_time_fallback) == "reject":
            raise _V2Failure("time_invalid", ocr_error="NoTime")
        time_value = ctx.now_ms
    source = _v2_derive_source(
        pack["id"],
        rule["id"],
        ctx.mode,
        ctx.package,
        page,
        emit.get("sourcePolicy", "default"),
    )
    return {
        "kind": kind,
        "amount_cents": amount_cents,
        "occurred_at": time_value,
        "note": note,
        "merchant": merchant,
        "account_name": account_name,
        "target_account_name": target_account,
        "category_name": category,
        "order_id": order_id,
        "currency": currency,
        "source": source,
        "page": page,
        "scene_id": rule["scene"],
        "rule_id": rule["id"],
        "pack_id": pack["id"],
        "version_unknown": bool(version_unknown),
        "empty": False,
        "hints": None,
    }


def _v2_eval_step_sequence(steps, rule, pack, ctx, frame, defs, version_unknown):
    for step in steps or []:
        op = step["op"]
        if op == "select":
            _v2_step_select(step, ctx, frame, defs)
        elif op == "transform":
            _v2_step_transform(step, ctx, frame, defs)
        elif op == "extract":
            _v2_step_extract(step, ctx, frame, defs)
        elif op == "map":
            _v2_step_map(step, ctx, frame, defs)
        elif op == "direction":
            _v2_step_direction(step, ctx, frame, defs, rule)
        elif op == "time":
            _v2_step_time(step, ctx, frame, defs)
        elif op == "ocr":
            _v2_step_ocr(step, ctx, frame, defs)
        elif op == "validate":
            _v2_step_validate(step, ctx, frame)
        elif op == "branch":
            selected = step.get("then", []) if _v2_eval_when(
                step["when"], ctx, frame
            ) else step.get("else", [])
            stopped = _v2_eval_step_sequence(
                selected, rule, pack, ctx, frame, defs, version_unknown
            )
            if stopped is not None:
                return stopped
        elif op == "emit":
            return _V2EmitMatched(
                _v2_emit_result(
                    step["emit"],
                    rule,
                    pack,
                    ctx,
                    frame,
                    defs,
                    version_unknown,
                )
            )
    return None


def _v2_rule_is_active(rule, ctx, defs, pack):
    ctx.defs = defs
    ctx.active_page_kind = (
        ctx.fixture.get("page_kind")
        or _v2_emit_page_kind(rule.get("emit") or {})
    )
    return _v2_eval_when(rule.get("when") or {}, ctx, {})


def _v2_eval_rule_body(rule, pack, ctx, defs, version_unknown, start_step=0):
    frame = {}
    try:
        matched = _v2_eval_step_sequence(
            rule.get("steps", [])[start_step:],
            rule,
            pack,
            ctx,
            frame,
            defs,
            version_unknown,
        )
        if matched is not None:
            return ("matched", matched.result)
        result = _v2_emit_result(
            rule["emit"],
            rule,
            pack,
            ctx,
            frame,
            defs,
            version_unknown,
        )
        return ("matched", result)
    except _V2Failure as failure:
        return ("failed", failure)
    except _V2Stopped as stopped:
        return ("stopped", stopped)


def _v2_version_constraint(rule):
    from rule_validate import parse_version_constraint

    if "version" in rule:
        return parse_version_constraint(
            _v2_jnum_tree(rule["version"]), "version"
        )
    return {
        "prefix": None,
        "names_any": [],
        "codes_min": None,
        "codes_max": None,
        "codes_any": [],
        "exclude_codes": [],
    }


def _v2_ocr_probe_len(rule):
    count = 0
    for step in rule.get("steps", []):
        if not isinstance(step, dict) or step.get("op") != "validate":
            break
        if step.get("onFail", "continue") != "continue":
            break
        reason = step.get("reason")
        if reason is not None and reason != "ocr:FailedPage":
            break
        checks = step.get("checks")
        if not isinstance(checks, list) or not all(
            isinstance(check, dict)
            and check.get("kind") in ("present", "absent")
            for check in checks
        ):
            break
        count += 1
    return count


def _v2_version_tier(constraint):
    if constraint["names_any"]:
        return 1
    if constraint["prefix"] is not None:
        return 2
    if constraint_needs_code(constraint):
        return 3
    return 4


def _v2_constraint_id(constraint):
    import hashlib
    import json

    def opt(value):
        return "null" if value is None else str(value)

    names = ",".join(
        json.dumps(item, ensure_ascii=False, separators=(",", ":"))
        for item in sorted(constraint["names_any"])
    )
    canonical = (
        '{"codesAny":[%s],"codesMax":%s,"codesMin":%s,'
        '"excludeCodes":[%s],"namesAny":[%s],"prefix":%s}'
        % (
            ",".join(str(item) for item in sorted(constraint["codes_any"])),
            opt(constraint["codes_max"]),
            opt(constraint["codes_min"]),
            ",".join(str(item) for item in sorted(constraint["exclude_codes"])),
            names,
            "null"
            if constraint["prefix"] is None
            else json.dumps(
                constraint["prefix"], ensure_ascii=False, separators=(",", ":")
            ),
        )
    )
    return hashlib.sha256(canonical.encode("utf-8")).hexdigest()


def _v2_version_groups(app, mode):
    groups = []
    for index, rule in enumerate(app.get("rules", [])):
        if rule.get("mode") != mode:
            continue
        constraint = _v2_version_constraint(rule)
        found = None
        for group in groups:
            if group["constraint"] == constraint:
                found = group
                break
        if found is None:
            groups.append(
                {
                    "id": _v2_constraint_id(constraint),
                    "constraint": constraint,
                    "first_index": index,
                    "rule_indices": [index],
                }
            )
        else:
            found["rule_indices"].append(index)
    groups.sort(
        key=lambda group: (
            _v2_version_tier(group["constraint"]),
            -(
                len(group["constraint"]["prefix"])
                if _v2_version_tier(group["constraint"]) == 2
                and group["constraint"]["prefix"] is not None
                else 0
            ),
            group["first_index"],
        )
    )
    return groups


def _v2_refund_marker(texts):
    markers = (
        "退款成功",
        "已退款",
        "退款到账",
        "退款完成",
        "退款详情",
        "退款金额",
        "已全额退款",
        "退款单号",
        "退款方式",
        "退款至",
        "退款时间",
    )
    return any(marker in text for text in texts for marker in markers)


def _v2_detail_stale(texts, ctx):
    parsed = _v2_page_time_from_texts(
        texts, _V2_ZH_TIME_LABELS, ctx.offset_ms, ctx.budget
    )
    if parsed is None:
        return False
    return ctx.now_ms - parsed > 1800000


def _v2_has_applicable(pack, package, mode):
    for app in pack.get("apps", []):
        if not any(
            _package_matches(spec, package) for spec in app.get("packageNames", [])
        ):
            continue
        if any(rule.get("mode") == mode for rule in app.get("rules", [])):
            return True
    return False


def _v2_pack_supports(pack, package):
    for app in pack.get("apps", []):
        if any(
            _package_matches(spec, package) for spec in app.get("packageNames", [])
        ):
            return True
    return False


def _v2_draft_from_match(match):
    return {
        "kind": match["kind"],
        "amountCents": match["amount_cents"],
        "occurredAtMs": match["occurred_at"],
        "note": match["note"] if match["note"] is not None else "",
        "merchant": match["merchant"] if match["merchant"] is not None else "",
        "accountName": (
            match["account_name"] if match["account_name"] is not None else ""
        ),
        "targetAccountName": (
            match["target_account_name"]
            if match["target_account_name"] is not None
            else ""
        ),
        "categoryName": (
            match["category_name"] if match["category_name"] is not None else ""
        ),
        "orderId": match["order_id"],
        "currency": match["currency"],
        "source": match["source"],
    }


def _v2_match_hints(match):
    return _v2_hints_from_values(
        match.get("merchant"),
        match.get("account_name"),
        match.get("target_account_name"),
        match.get("category_name"),
        match.get("order_id"),
    )


def _v2_output(
    ctx,
    outcome,
    matched_pack_id=None,
    matched_rule_id=None,
    scene_id=None,
    page="None",
    blocked=None,
    version_unknown=False,
    draft=None,
    hints=None,
    diag_rule_id=None,
    diag_error=None,
    reason_code=None,
    reason_text=None,
    min_conf_permille=None,
):
    if ctx.mode == "ocr":
        minimum = 1000 if min_conf_permille is None else min_conf_permille
        ocr_diag = {
            "minConfPermille": minimum,
            "lowConfidence": minimum < 600,
            "ruleId": diag_rule_id,
            "error": diag_error,
        }
    else:
        ocr_diag = None
    return {
        "outcome": outcome,
        "matchedPackId": matched_pack_id,
        "matchedRuleId": matched_rule_id,
        "sceneId": scene_id,
        "page": page,
        "blocked": blocked,
        "versionUnknown": bool(version_unknown),
        "draft": draft,
        "hints": hints,
        "ocrDiag": ocr_diag,
        "reasonCode": reason_code,
        "reasonText": reason_text,
        "budgetExceeded": bool(ctx.budget.exceeded),
    }


def _v2_no_match_output(
    ctx, reason_code, reason_text=None, diag_error=None
):
    return _v2_output(
        ctx,
        "no_match",
        diag_error=diag_error,
        reason_code=reason_code,
        reason_text=reason_text,
    )


def _v2_matched_output(
    ctx,
    match,
    overrides,
    cleared_reason=None,
    cleared_text=None,
):
    matched_min_conf = ctx.min_conf_permille()
    keep_account = ctx.package in _V2_ACCOUNT_HINT_KEEP_PACKAGES
    if cleared_reason is None and ctx.mode == "a11y":
        texts = ctx.texts
        detail_like = match["page"] == "BillDetail" or any(
            "收款详情" in text for text in texts
        )
        detail_stale = (
            (keep_account and detail_like)
            or (not keep_account and match["page"] == "BillDetail")
        ) and _v2_detail_stale(texts, ctx)
        refund_ignored = (
            keep_account
            and match["page"] == "BillDetail"
            and _v2_refund_marker(texts)
        )
        if detail_stale:
            cleared_reason = "detail_stale"
        elif refund_ignored:
            cleared_reason = "ignored_page"
            cleared_text = "refund_marker"
    if cleared_reason is not None:
        hints = _v2_match_hints(match)
        for key in (
            "merchant",
            "targetAccountName",
            "categoryName",
            "orderId",
        ):
            hints[key] = None
        if not keep_account:
            hints["accountName"] = None
        return _v2_output(
            ctx,
            "matched",
            matched_pack_id=match["pack_id"],
            matched_rule_id=match["rule_id"],
            scene_id=match["scene_id"],
            page=match["page"],
            version_unknown=match["version_unknown"],
            draft=None,
            hints=hints,
            diag_rule_id=match["rule_id"] if ctx.mode == "ocr" else None,
            diag_error=None,
            reason_code=cleared_reason,
            reason_text=cleared_text,
            min_conf_permille=matched_min_conf,
        )
    if ctx.mode in ("a11y", "notice") and not match.get("empty"):
        note = match.get("note") or ""
        for category, keywords in ctx.category_overrides:
            if any(keyword in note for keyword in keywords):
                match["category_name"] = category
                break
    blocked = None
    if not override_scene_enabled(
        overrides, ctx.package, match["scene_id"]
    ):
        blocked = "scene_disabled"
    elif not override_mode_enabled(
        overrides, ctx.package, match["scene_id"], ctx.mode
    ):
        blocked = "mode_disabled"
    if blocked is not None:
        hints = None if ctx.mode == "ocr" else _v2_match_hints(match)
        diag_error = (
            blocked
            if ctx.mode == "ocr"
            else None
        )
        return _v2_output(
            ctx,
            "blocked",
            matched_pack_id=match["pack_id"],
            matched_rule_id=match["rule_id"],
            scene_id=match["scene_id"],
            page=match["page"],
            blocked=blocked,
            version_unknown=match["version_unknown"],
            draft=None,
            hints=hints,
            diag_rule_id=match["rule_id"] if ctx.mode == "ocr" else None,
            diag_error=diag_error,
            reason_code=blocked,
            reason_text=None,
            min_conf_permille=matched_min_conf,
        )
    if match.get("empty"):
        return _v2_output(
            ctx,
            "matched",
            matched_pack_id=match["pack_id"],
            matched_rule_id=match["rule_id"],
            scene_id=match["scene_id"],
            page=match["page"],
            version_unknown=match["version_unknown"],
            draft=None,
            hints=_v2_match_hints(match),
            diag_rule_id=match["rule_id"] if ctx.mode == "ocr" else None,
            diag_error=None,
            reason_code=None,
            reason_text=None,
            min_conf_permille=matched_min_conf,
        )
    return _v2_output(
        ctx,
        "matched",
        matched_pack_id=match["pack_id"],
        matched_rule_id=match["rule_id"],
        scene_id=match["scene_id"],
        page=match["page"],
        version_unknown=match["version_unknown"],
        draft=_v2_draft_from_match(match),
        hints=None,
        diag_rule_id=match["rule_id"] if ctx.mode == "ocr" else None,
        diag_error=None,
        reason_code=None,
        reason_text=None,
        min_conf_permille=matched_min_conf,
    )


def _v2_stopped_output(ctx, pack, rule, stopped, version_unknown):
    diag_error = None
    if ctx.mode == "ocr":
        diag_error = stopped.variant or "NoRule"
    return _v2_output(
        ctx,
        "stopped",
        matched_pack_id=pack["id"],
        matched_rule_id=rule["id"],
        scene_id=rule["scene"],
        page="None",
        version_unknown=version_unknown,
        diag_rule_id=rule["id"] if ctx.mode == "ocr" else None,
        diag_error=diag_error,
        reason_code="stopped_by_rule",
        reason_text=stopped.reason_text,
    )


def _v2_ocr_failure_slot(failure):
    variant = failure.ocr_error
    if variant is None:
        if failure.reason_code == "amount_invalid":
            variant = "NoAmount"
        elif failure.reason_code == "time_invalid":
            variant = "NoTime"
        elif failure.reason_code == "currency_ambiguous":
            variant = "CurrencyAmbiguous"
        elif failure.reason_code in (
            "direction_ambiguous",
            "direction_conflict",
        ):
            variant = "DirectionAmbiguous"
        else:
            variant = "NoRule"
    return (
        _V2_OCR_PRIORITY[variant],
        variant,
        failure.reason_code,
        failure.reason_text,
    )


def _v2_budget_failure():
    return _V2Failure("budget_exceeded")


def _v2_eval_app_rules(
    pack,
    app,
    ctx,
    defs,
    mode,
    version,
    overrides,
    ignore_version,
):
    last_failure = None
    rules = app.get("rules", [])
    if ignore_version:
        for rule in rules:
            if rule.get("mode") != mode:
                continue
            ctx.budget.begin_rule()
            try:
                if not _v2_rule_is_active(rule, ctx, defs, pack):
                    continue
                outcome = _v2_eval_rule_body(rule, pack, ctx, defs, False)
            except _V2BudgetError as exc:
                if exc.scope != "rule":
                    raise
                last_failure = _v2_budget_failure()
                continue
            if outcome[0] == "matched":
                return "matched", outcome[1]
            if outcome[0] == "stopped":
                return "stopped", (rule, outcome[1], False)
            last_failure = outcome[1]
        return "continue", last_failure

    groups = _v2_version_groups(app, mode)
    if not groups:
        return "continue", last_failure
    app_index = next(
        (
            index
            for index, candidate in enumerate(pack.get("apps", []))
            if candidate is app
        ),
        0,
    )
    stored = override_version_group(
        overrides, "sub:%s:%d" % (pack["id"], app_index)
    )
    manual = next(
        (group for group in groups if group["id"] == stored), None
    )
    if manual is not None:
        for rule_index in manual["rule_indices"]:
            rule = rules[rule_index]
            ctx.budget.begin_rule()
            try:
                if not _v2_rule_is_active(rule, ctx, defs, pack):
                    continue
                outcome = _v2_eval_rule_body(
                    rule, pack, ctx, defs, False
                )
            except _V2BudgetError as exc:
                if exc.scope != "rule":
                    raise
                last_failure = _v2_budget_failure()
                continue
            if outcome[0] == "matched":
                return "matched", outcome[1]
            if outcome[0] == "stopped":
                return "stopped", (rule, outcome[1], False)
            last_failure = outcome[1]
        return "continue", last_failure
    matching = [
        group
        for group in groups
        if constraint_matches(group["constraint"], version)
    ]
    if not matching:
        return "continue", last_failure
    missing_evidence = any(
        (not constraint_is_any(group["constraint"]))
        and constraint_missing_evidence(group["constraint"], version)
        for group in groups
    )
    for group in matching:
        version_unknown = bool(
            constraint_is_any(group["constraint"]) and missing_evidence
        )
        for rule_index in group["rule_indices"]:
            rule = rules[rule_index]
            ctx.budget.begin_rule()
            try:
                if not _v2_rule_is_active(rule, ctx, defs, pack):
                    continue
                outcome = _v2_eval_rule_body(
                    rule, pack, ctx, defs, version_unknown
                )
            except _V2BudgetError as exc:
                if exc.scope != "rule":
                    raise
                last_failure = _v2_budget_failure()
                continue
            if outcome[0] == "matched":
                return "matched", outcome[1]
            if outcome[0] == "stopped":
                return "stopped", (rule, outcome[1], version_unknown)
            last_failure = outcome[1]
    return "continue", last_failure


def _v2_eval_non_ocr(ordered_packs, ctx, overrides):
    version = version_evidence(ctx.fixture)
    last_failure = None
    ignore_version = override_ignore_version(overrides, ctx.package)
    for _imported, pack in ordered_packs:
        if not _v2_has_applicable(pack, ctx.package, ctx.mode):
            continue
        defs = _v2_pack_defs(pack)
        ctx.defs = defs
        ctx.budget.begin_pack()
        try:
            for app in pack.get("apps", []):
                if not any(
                    _package_matches(spec, ctx.package)
                    for spec in app.get("packageNames", [])
                ):
                    continue
                kind, payload = _v2_eval_app_rules(
                    pack,
                    app,
                    ctx,
                    defs,
                    ctx.mode,
                    version,
                    overrides,
                    ignore_version,
                )
                if kind == "matched":
                    return _v2_matched_output(ctx, payload, overrides)
                if kind == "stopped":
                    rule, stopped, version_unknown = payload
                    return _v2_stopped_output(
                        ctx, pack, rule, stopped, version_unknown
                    )
                if payload is not None:
                    last_failure = payload
        except _V2BudgetError as exc:
            last_failure = _v2_budget_failure()
            if exc.scope == "event":
                return _v2_no_match_output(ctx, "budget_exceeded")
            if exc.scope == "pack":
                continue
            continue
    if last_failure is not None:
        return _v2_no_match_output(
            ctx,
            last_failure.reason_code,
            last_failure.reason_text,
        )
    return _v2_no_match_output(ctx, "no_rule_matched")


def _v2_eval_ocr(ordered_packs, ctx, overrides):
    version = version_evidence(ctx.fixture)
    ignore_version = override_ignore_version(overrides, ctx.package)
    for _imported, pack in ordered_packs:
        if not _v2_has_applicable(pack, ctx.package, "ocr"):
            continue
        defs = _v2_pack_defs(pack)
        ctx.defs = defs
        ctx.budget.begin_pack()
        try:
            for app in pack.get("apps", []):
                if not any(
                    _package_matches(spec, ctx.package)
                    for spec in app.get("packageNames", [])
                ):
                    continue
                for rule in app.get("rules", []):
                    if rule.get("mode") != "ocr":
                        continue
                    ctx.budget.begin_rule()
                    ctx.participating = set()
                    try:
                        if not _v2_rule_is_active(rule, ctx, defs, pack):
                            continue
                        probe_len = _v2_ocr_probe_len(rule)
                        probe_failure = None
                        for probe_step in rule.get("steps", [])[:probe_len]:
                            try:
                                _v2_step_validate(probe_step, ctx, {})
                            except _V2Failure as failure:
                                probe_failure = failure
                                break
                        if probe_failure is not None:
                            ctx.pending_slots.append(
                                _v2_ocr_failure_slot(probe_failure)
                            )
                            continue
                        constraint = _v2_version_constraint(rule)
                        if ignore_version:
                            version_unknown = False
                        elif constraint_missing_evidence(constraint, version):
                            version_unknown = True
                        elif not constraint_matches(constraint, version):
                            ctx.pending_slots.append(
                                (
                                    5,
                                    "VersionMismatch",
                                    "no_rule_matched",
                                    None,
                                )
                            )
                            continue
                        else:
                            version_unknown = False
                        outcome = _v2_eval_rule_body(
                            rule,
                            pack,
                            ctx,
                            defs,
                            version_unknown,
                            start_step=probe_len,
                        )
                    except _V2BudgetError as exc:
                        if exc.scope != "rule":
                            raise
                        ctx.pending_slots.append(
                            (6, "NoRule", "budget_exceeded", None)
                        )
                        continue
                    if outcome[0] == "matched":
                        return _v2_matched_output(
                            ctx, outcome[1], overrides
                        )
                    if outcome[0] == "stopped":
                        return _v2_stopped_output(
                            ctx,
                            pack,
                            rule,
                            outcome[1],
                            version_unknown,
                        )
                    ctx.pending_slots.append(
                        _v2_ocr_failure_slot(outcome[1])
                    )
        except _V2BudgetError as exc:
            ctx.pending_slots.append(
                (6, "NoRule", "budget_exceeded", None)
            )
            if exc.scope == "event":
                break
            continue
    if ctx.pending_slots:
        winner = ctx.pending_slots[0]
        for slot in ctx.pending_slots[1:]:
            if slot[0] < winner[0]:
                winner = slot
        return _v2_no_match_output(
            ctx,
            winner[2],
            winner[3],
            diag_error=winner[1],
        )
    return _v2_no_match_output(
        ctx,
        "no_rule_matched",
        diag_error="NoRule",
    )


def prepare_v2_packs(packs):
    """Validate and normalize v2 packs so batch runners can reuse them."""
    from rule_validate import compile_v2_pack

    entries = []
    for item in packs:
        imported = 0
        pack = item
        if isinstance(item, (tuple, list)) and len(item) == 2:
            imported = _v2_i64(item[0])
            pack = item[1]
            if imported is None:
                raise RuleError(
                    "invalid_json", "packs.importedAtMs", "expected integer"
                )
        elif isinstance(item, dict) and "pack" in item:
            imported = _v2_i64(item.get("importedAtMs", 0))
            pack = item["pack"]
            if imported is None:
                raise RuleError(
                    "invalid_json", "packs.importedAtMs", "expected integer"
                )
        if not isinstance(pack, dict):
            raise RuleError("invalid_json", "packs", "pack must be object")
        compile_v2_pack(_v2_jnum_tree(pack))
        entries.append((imported, _v2_plain_tree(pack)))
    return entries


def _v2_normalize_overrides(value):
    if value is None:
        return empty_overrides()
    if (
        isinstance(value, dict)
        and "apps" in value
        and "scenes" in value
        and "version_groups" in value
    ):
        return value
    return parse_overrides_value(value)


def _v2_order_packs(entries, preferred_pack_id):
    preferred = []
    rest = []
    for entry in entries:
        if preferred_pack_id is not None and entry[1].get("id") == preferred_pack_id:
            preferred.append(entry)
        else:
            rest.append(entry)
    rest.sort(key=lambda item: (item[0], item[1]["id"]))
    return preferred + rest


def simulate_v2_packs(
    packs,
    fixture,
    overrides,
    preferred_pack_id=None,
    ruleset=None,
):
    return simulate_v2_prepared_packs(
        prepare_v2_packs(packs),
        fixture,
        overrides,
        preferred_pack_id=preferred_pack_id,
        ruleset=ruleset,
    )


def simulate_v2_prepared_packs(
    pack_entries,
    fixture,
    overrides,
    preferred_pack_id=None,
    ruleset=None,
):
    """Simulate against pack entries already validated by prepare_v2_packs."""
    parsed_fixture = _v2_parse_fixture(fixture)
    ordered_packs = _v2_order_packs(pack_entries, preferred_pack_id)
    normalized_overrides = _v2_normalize_overrides(overrides)
    normalized_ruleset = _v2_normalize_ruleset(ruleset, parsed_fixture)
    budget = _V2Budget()
    ctx = _V2Context(parsed_fixture, budget, normalized_ruleset)
    ctx.defs = {"tables": {}, "values": {}, "selectors": {}, "templates": {}}

    if ctx.mode == "a11y":
        if not ctx.texts or all(
            _v2_ascii_trim(text) == "" for text in ctx.texts
        ):
            return _v2_no_match_output(ctx, "no_text")
        if is_own_ui(ctx.texts):
            return _v2_no_match_output(ctx, "own_ui")
        if is_ignored_page(ctx.package, ctx.activity, ctx.texts):
            return _v2_no_match_output(ctx, "ignored_page")
        return _v2_eval_non_ocr(ordered_packs, ctx, normalized_overrides)
    if ctx.mode == "notice":
        if not ctx.texts or all(
            _v2_ascii_trim(text) == "" for text in ctx.texts
        ):
            return _v2_no_match_output(ctx, "no_text")
        title = _v2_ascii_trim(ctx.texts[0]) if ctx.texts else ""
        body = " ".join(ctx.texts[1:])
        if not subscription_notification_content_allowed(title + " " + body):
            return _v2_no_match_output(ctx, "notification_gate")
        return _v2_eval_non_ocr(ordered_packs, ctx, normalized_overrides)

    if not ctx.lines or all(
        _v2_u_trim(line["text"]) == "" for line in ctx.lines
    ):
        return _v2_no_match_output(
            ctx, "no_text", diag_error="NoText"
        )
    supported = ctx.package in (
        "com.tencent.mm",
        "com.eg.android.AlipayGphone",
    ) or any(
        _v2_pack_supports(pack, ctx.package)
        for _imported, pack in ordered_packs
    )
    if not supported:
        return _v2_no_match_output(
            ctx, "unsupported_package", diag_error="UnsupportedPackage"
        )
    if is_list_page(ctx.lines):
        return _v2_no_match_output(
            ctx, "list_page", diag_error="ListPage"
        )
    return _v2_eval_ocr(ordered_packs, ctx, normalized_overrides)


def _v2_self_check():
    def check(condition, label):
        if not condition:
            raise AssertionError("v2 self-check failed: " + label)

    def amount(value):
        if value is None:
            return None
        return value.cents if isinstance(value, _V2Amount) else value

    for word in (
        "退款成功",
        "已退款",
        "退款到账",
        "退款完成",
        "退款详情",
        "退款金额",
        "已全额退款",
        "退款单号",
        "退款方式",
        "退款至",
        "退款时间",
    ):
        check(_v2_refund_marker([word]), "refund marker " + word)
    for word in ("全额退款", "退款已退回", "已原路退回", "退回原支付方式"):
        check(not _v2_refund_marker([word]), "non-refund marker " + word)

    epoch = _v2_page_local_datetime_to_epoch(2025, 1, 2, 10, 0, 0, 0)
    check(epoch == 1735812000000, "page epoch anchor")
    check(
        _v2_page_time_from_texts(
            ["支付时间", "", "2025-01-02T10:00"],
            _V2_ZH_TIME_LABELS,
            0,
            _V2Budget(),
        )
        == epoch,
        "page time label empty T",
    )
    check(
        _v2_page_time_from_texts(
            ["支付时间 2025-1-2 10:00"],
            _V2_ZH_TIME_LABELS,
            0,
            _V2Budget(),
        )
        == epoch,
        "page time single digit month day",
    )
    check(
        _v2_page_time_from_texts(
            ["2025-01-02 10:00:00"],
            _V2_ZH_TIME_LABELS,
            0,
            _V2Budget(),
        )
        is None,
        "page time requires label",
    )
    check(
        _v2_page_time_from_texts(
            ["支付时间 1700000000000"],
            _V2_ZH_TIME_LABELS,
            0,
            _V2Budget(),
        )
        is None,
        "page time rejects epoch",
    )
    check(
        _v2_page_time_from_texts(
            ["支付时间", "", "bad", "2025-01-02 10:00"],
            _V2_ZH_TIME_LABELS,
            0,
            _V2Budget(),
        )
        is None,
        "page time breaks on first non-empty",
    )
    check(
        _v2_page_time_from_texts(
            ["支付时间 1800-01-02 10:00"],
            _V2_ZH_TIME_LABELS,
            0,
            _V2Budget(),
        )
        is None,
        "page time year range",
    )
    check(
        _v2_page_local_datetime_to_epoch(2025, 2, 31, 0, 0, 0, 0) is not None,
        "page time day 31 without calendar check",
    )
    check(
        _v2_parse_english_time(
            "\uFF12\uFF10\uFF12\uFF15-\uFF11-\uFF12 \uFF11\uFF10:\uFF10\uFF10", 0
        )
        == epoch,
        "english time fullwidth digits",
    )
    check(_v2_parse_english_time("2025-01-02 10:00junk", 0) is None, "english time trailing")
    check(_v2_parse_english_time("2025-01-02", 0) is None, "english time needs clock")
    check(_v2_parse_english_time(" 2025-01-02 10:00", 0) is None, "english time leading space")
    check(_v2_parse_english_time("2025-01-02T10:00", 0) is None, "english time T separator")
    check(_v2_parse_english_time("2025-01-02  10:00", 0) is None, "english time double space")
    check(_v2_parse_english_time("2025-01-02 10\uff1a00", 0) is None, "english time fullwidth colon")
    check(_v2_parse_english_time("2025\u221201\u221202 10:00", 0) is None, "english time unicode minus")
    check(_v2_parse_english_time("2025/01/02 10:00", 0) == epoch, "english time slash")
    check(_v2_parse_english_time("2025-01/02 10:00", 0) is None, "english time mixed separator")
    check(_v2_parse_english_time("2025-02-30 10:00", 0) is None, "english time calendar")
    check(_v2_parse_english_time("2024-02-29 10:00", 0) is not None, "english time leap day")
    check(_v2_parse_english_time("2025-01-02 9:5", 0) is not None, "english time short clock")
    check(_v2_parse_english_time("1899-01-02 10:00", 0) is None, "english time year lower")
    check(_v2_parse_english_time("2101-01-02 10:00", 0) is None, "english time year upper")
    check(_v2_parse_english_time("2025-01-02 10:00  ", 0) == epoch, "english time trailing spaces")
    check(_v2_parse_v1_datetime_utc8("2024-02-29 12:30:45") is not None, "v1 datetime leap day")
    check(_v2_parse_v1_datetime_utc8("2025-02-29 12:30:45") is None, "v1 datetime non-leap")
    check(_v2_parse_v1_datetime_utc8("2026-01-02 03:04") is None, "v1 datetime needs seconds")
    check(
        _v2_normalize_fullwidth_ascii("\u2212\u2014\u2013\uFF0D\uFF0B\uFF11\uFF12\uFF0E\uFF13\uFF14")
        == "----+12.34",
        "fullwidth ascii normalize",
    )

    def line(text, top=0, left=0, right=200, conf=1000):
        return {
            "text": text,
            "left": left,
            "top": top,
            "right": right,
            "bottom": top + 20,
            "confPermille": conf,
        }

    excluded_ordered = _v2_make_ordered(
        [
            line("商户名称", 0, 0, 80),
            line("商户A", 0, 100, 200),
            line("商户名称", 100, 0, 80),
            line("商户B", 200, 0, 200),
        ]
    )
    check(
        _v2_build_generic_excluded(excluded_ordered, _V2Budget()) == [True] * 4,
        "generic excluded all hits",
    )
    check(
        _v2_classify_currency(_v2_make_ordered([line("RM")]), [], "CNY", _V2Budget())
        == "MYR",
        "currency RM alone",
    )
    check(
        _v2_classify_currency(
            _v2_make_ordered([line("USD " + "\u8bf4" * 40)]),
            [],
            "CNY",
            _V2Budget(),
        )
        == "USD",
        "currency long line non-context scan",
    )
    check(
        _v2_classify_currency(
            _v2_make_ordered([line("\u7f8e\u5143 " + "\u8bf4" * 40 + " 1")]),
            [],
            "CNY",
            _V2Budget(),
        )
        == "CNY",
        "currency chinese word requires context",
    )

    check(_v2_extract_standalone_amount("\u00a51.00\u00a5") is None, "standalone double symbol")
    symbol_then_sign = _v2_extract_standalone_amount("\u00a5-1.00")
    check(
        isinstance(symbol_then_sign, _V2Record)
        and amount(symbol_then_sign.fields["cents"]) == 100
        and symbol_then_sign.fields["sign"] == "minus",
        "standalone symbol then sign",
    )
    check(
        _v2_extract_standalone_amount("\u221212.34") is not None,
        "standalone unicode minus",
    )
    check(
        _v2_extract_standalone_amount("1,234.56\u5143") is not None,
        "standalone grouped yuan",
    )
    check(_v2_extract_standalone_amount("12.345") is None, "standalone 3 frac")
    check(_v2_extract_standalone_amount("1,23.45") is None, "standalone bad grouping")

    check(_v2_kernel_notification_amount(["0.00", "12.34"]) is None, "notif first zero short-circuit")
    check(_v2_kernel_to_cents("01.00") is None, "toCents leading zero")
    check(_v2_kernel_to_cents("1.") is None, "toCents trailing dot")
    check(_v2_kernel_to_cents("-0") is None, "toCents negative zero")
    check(_v2_kernel_to_cents("\u221212.34") == 1234, "toCents unicode minus")
    check(_v2_kernel_bare_cents("10000000.00") == 1000000000, "bareCents no limit")
    check(_v2_kernel_dot_two("01.00") is None, "dotTwo leading zero")
    check(amount(_v2_kernel_dot_two("0.00")) == 0, "dotTwo zero")
    check(_v2_kernel_merchant_guess(["\u4ea4\u6613\u65b9\u5f0f", "\u652f\u4ed8\u65b9\u5f0f", "\u661f\u5df4\u514b"]) is None, "merchant method skip")
    check(amount(_v2_kernel_builtin_money(["\u652f\u4ed8\u6210\u529f", "+2000"])) == 200000, "builtin plus")
    check(amount(_v2_kernel_builtin_money(["\u652f\u4ed8\u6210\u529f", "2000\u5143"])) is None, "builtin yuan no label")
    check(amount(_v2_kernel_builtin_money(["\u00a51.00 \u5143"])) == 100, "builtin yuan after symbol")
    check(amount(_v2_kernel_builtin_money([" \u00a512.34"])) is None, "builtin leading space symbol")
    check(
        _v2_kernel_category_for(
            "\u672a\u77e5\u5546\u6237",
            "transfer",
            None,
            False,
            {"tables": {"categoryTransfer": {"match": "contains", "entries": [], "fallback": "keep"}}},
        )
        == "\u672a\u77e5\u5546\u6237",
        "categoryFor keep",
    )
    check(
        _v2_kernel_category_for(
            "\u672a\u77e5\u5546\u6237",
            "transfer",
            None,
            False,
            {"tables": {"categoryTransfer": {"match": "contains", "entries": [], "fallback": "empty"}}},
        )
        is None,
        "categoryFor custom transfer empty",
    )

    budget = _V2Budget()
    _v2_kernel_bare_cents("x", budget=budget)
    check(budget.rule_used == 1, "bareCents budget")
    budget = _V2Budget()
    _v2_kernel_builtin_money(["\u7532", "\u4e59"], budget=budget)
    check(budget.rule_used == 26, "builtinMoney budget")
    budget = _V2Budget()
    _v2_kernel_notification_amount(["\u7532", "\u4e59"], budget=budget)
    check(budget.rule_used == 24, "notificationAmount budget")
    budget = _V2Budget()
    _v2_kernel_merchant_guess(["\u652f\u4ed8\u6210\u529f"] * 10, budget=budget)
    check(budget.rule_used == 8, "merchantGuess budget")
    budget = _V2Budget()
    _v2_kernel_category_for(
        "zzz",
        "expense",
        None,
        False,
        {"tables": {}},
        budget=budget,
    )
    check(budget.rule_used == 148, "categoryFor default budget")

    class DirectionCtx(object):
        def __init__(self, items):
            self.mode = "ocr"
            self.ordered = _v2_make_ordered(items)
            self.budget = _V2Budget()
            self.participating = set()

        def participate(self, indices):
            self.participating.update(indices)

    def direction(items, sign=V2_MISSING):
        holder = DirectionCtx(items)
        result, reason = _v2_direction_ocr(holder, sign)
        return result, reason, holder.participating

    check(direction([line("\u652f\u4ed8\u6210\u529f")])[0] == "expense", "direction zh expense")
    check(direction([line("\u4ea4\u6613\u6210\u529f")])[0] == "expense", "direction generic expense")
    check(
        direction([line("\u4ea4\u6613\u6210\u529f"), line("\u6536\u6b3e\u6210\u529f", 100)])[0]
        == "income",
        "direction income beats generic expense",
    )
    check(
        direction([line("\u652f\u4ed8\u6210\u529f"), line("\u6536\u6b3e\u6210\u529f", 100)])[0]
        is None,
        "direction strong expense plus income ambiguous",
    )
    check(direction([line("\u6536\u6b3e\u6210\u529f")])[0] == "income", "direction zh income")
    check(direction([line("\u5546\u5bb6\u8f6c\u8d26")])[0] == "income", "direction merchant transfer")
    check(direction([line("Payment Received Successfully")])[0] == "income", "direction en income")
    check(direction([line("Payment Successful")])[0] == "expense", "direction en expense")
    check(direction([line("Payment not Successful")])[0] is None, "direction negation guard")
    check(
        direction([line("Payment Received")], "minus")[0] is None,
        "direction en minus with income ambiguous",
    )
    check(
        direction([line("Payment Successful")], "plus")[0] is None,
        "direction en plus with expense ambiguous",
    )
    check(
        direction([line("\u652f\u4ed8\u6210\u529f")], "plus")[0] == "income",
        "direction zh plus has no en conflict",
    )
    check(
        direction([line("\u5546\u6237\u540d\u79f0"), line("\u652f\u4ed8\u6210\u529f", 100)])[0]
        is None,
        "direction excluded lines",
    )
    result, _reason, participating = direction(
        [line("\u5546\u5bb6\u8f6c\u8d26", 0, conf=400), line("\u6536\u6b3e\u6210\u529f", 100, conf=900)]
    )
    check(result == "income" and participating == {0, 1}, "direction participation")

    holder = DirectionCtx(
        [
            line("\u5546\u6237\u540d\u79f0", 0, 0, 80),
            line("\u5546\u6237A", 0, 100, 200),
            line("\u652f\u4ed8\u6210\u529f", 100, 0, 80),
        ]
    )
    check(
        _v2_direction_ocr(holder, V2_MISSING)[0] == "expense"
        and holder.budget.rule_used == 1,
        "direction ocr skips excluded without charge",
    )
    holder = DirectionCtx([line("Payment Successful")])
    check(
        _v2_direction_ocr(holder, V2_MISSING, {"id": "wechat.ocr.pay_detail_en"})[0]
        == "expense",
        "direction official en rule set",
    )

    class MinimalCtx(object):
        def __init__(self, mode="ocr", texts=None, lines=None, ordered=None, fixture=None):
            self.mode = mode
            self.texts = texts or []
            self.lines = lines or []
            self.ordered = ordered if ordered is not None else _v2_make_ordered([])
            self.budget = _V2Budget()
            self.participating = set()
            self.pending_slots = []
            self.hour = V2_MISSING
            self.offset_ms = 0
            self.now_ms = 1767344700000
            self.fixture = fixture or {}
            self.active_page_kind = None
            self.package = "com.tencent.mm"
            self.activity = ""

        def participate(self, indices):
            self.participating.update(indices)

    defs = {"tables": {}, "values": {}, "selectors": {}, "templates": {}}

    cctx = MinimalCtx(mode="a11y")
    cctx.hour = 12
    cats = _v2_extract_candidates(
        {"kind": "categoryFor", "params": {"kind": "expense"}},
        "\u9910",
        cctx,
        {},
        defs,
    )
    check(cats == ["\u5348\u9910"], "categoryFor omitted hour uses event hour")
    cctx = MinimalCtx(mode="a11y")
    cats = _v2_extract_candidates(
        {"kind": "categoryFor", "params": {"kind": "expense"}},
        "\u9910",
        cctx,
        {},
        defs,
    )
    check(
        cats == ["\u591c\u5bb5"],
        "categoryFor missing event hour falls to night snack",
    )

    for strategy, step, fixture in (
        ("fixed", {"as": "d", "strategy": "fixed", "target": "expense"}, {}),
        ("page", {"as": "d", "strategy": "page"}, {"page_kind": "PaySuccess"}),
        ("sign", {"as": "d", "strategy": "sign", "source": "value:s"}, {}),
    ):
        dctx = MinimalCtx(mode="a11y", fixture=fixture)
        _v2_step_direction(step, dctx, {"s": "-1.00"}, defs)
        check(dctx.budget.rule_used == 1, "direction base budget " + strategy)

    sctx = MinimalCtx(mode="a11y", texts=["12.34"])
    _v2_step_select(
        {"as": "x", "source": "a11y.texts", "where": {"kind": "dotTwo"}, "take": "first"},
        sctx,
        {},
        defs,
    )
    check(sctx.budget.rule_used == 2, "select where kind budget")

    tctx = MinimalCtx(mode="a11y")
    _v2_step_time({"as": "t", "source": "now", "kind": "now"}, tctx, {}, defs)
    check(tctx.budget.rule_used == 1, "time base budget")

    mctx = MinimalCtx(mode="a11y")
    mframe = {}
    _v2_step_map(
        {
            "as": "m",
            "source": "literal",
            "value": "x",
            "table": {
                "match": "exact",
                "entries": [["a", "1"], ["x", "2"]],
                "fallback": "empty",
            },
            "trim": "none",
            "onMissing": "empty",
        },
        mctx,
        mframe,
        defs,
    )
    check(
        mframe.get("m") == "2" and mctx.budget.rule_used == 2,
        "map trim none and first hit budget",
    )

    bctx = MinimalCtx(mode="ocr", lines=[line("Payment Successful"), line("2025-01-02 10:00", 100)])
    try:
        _v2_step_time(
            {"as": "t", "source": "ocr.lines", "kind": "englishOcrTime"},
            bctx,
            {},
            defs,
        )
        raised = False
    except _V2Failure as exc:
        raised = exc.reason_code == "time_invalid" and exc.ocr_error == "NoTime"
    check(raised and bctx.budget.rule_used == 3, "english ocr time label only")

    ectx = MinimalCtx(
        mode="ocr",
        lines=[line("Payment Time", 0), line("2020-01-02 09:05", 50, conf=400)],
    )
    eframe = {}
    _v2_step_time(
        {
            "as": "t",
            "source": "ocr.lines",
            "kind": "englishOcrTime",
            "stale": {"maxAgeMs": 1000, "onStale": "clear", "onlyIfTimePresent": True},
        },
        ectx,
        eframe,
        defs,
    )
    check(
        eframe.get("t") is V2_MISSING and ectx.participating == {0, 1},
        "time stale clear participation",
    )

    def ocr_records(texts, top_step=30):
        return [
            _V2Record("ocrLine", line(text, index * top_step))
            for index, text in enumerate(texts)
        ]

    sa_lines = ["账单详情", "¥128.88"] + ["普通行 %d" % i for i in range(2, 256)]
    sa_step = {
        "required": False,
        "params": {
            "excludePairs": [
                {"field": "remark", "labelLine": 99, "valueLines": [10, 20]}
            ],
            "contextAnchors": ["账单详情"],
        },
    }

    def run_standalone(precharge):
        ctx = MinimalCtx(
            mode="ocr",
            ordered=_v2_make_ordered(
                [line(text, index * 30) for index, text in enumerate(sa_lines)]
            ),
        )
        if precharge:
            ctx.budget.charge(precharge)
        try:
            value, _index = _v2_extract_standalone(
                sa_step, ocr_records(sa_lines), ctx, {}, defs
            )
            return value is not None, ctx.budget.rule_used, False
        except _V2BudgetError:
            return False, ctx.budget.rule_used, True

    ok_value, used, exceeded = run_standalone(0)
    check(
        ok_value and used == 260 and not exceeded,
        "standalone 256 line exact budget",
    )
    ok_value, used, exceeded = run_standalone(9740)
    check(ok_value and used == 10000 and not exceeded, "standalone budget 10000 boundary")
    _ok_value, _used, exceeded = run_standalone(9741)
    check(exceeded, "standalone budget 10001 overflow")

    oid_lines = [
        _V2Record("ocrLine", line("交易单号 42000012345678", 0)),
        _V2Record("ocrLine", line("订单编号 42000087654321", 100)),
    ]
    octx = MinimalCtx(mode="ocr")
    oid = _v2_extract_candidates(
        {"kind": "ocrOrderId", "params": {"labels": ["交易单号", "订单编号"]}},
        oid_lines,
        octx,
        {},
        defs,
    )
    check(
        oid == ["42000012345678"] and octx.budget.rule_used == 2,
        "ocrOrderId first valid id",
    )
    octx = MinimalCtx(mode="ocr")
    oid = _v2_extract_candidates(
        {"kind": "ocrOrderId", "params": {"labels": []}}, oid_lines, octx, {}, defs
    )
    check(oid == [] and octx.budget.rule_used == 0, "ocrOrderId explicit empty labels")

    ictx = MinimalCtx(mode="a11y")
    ints = _v2_extract_candidates(
        {"kind": "int", "params": {}}, "a1 b2", ictx, {}, defs
    )
    check(ints == [1, 2] and ictx.budget.rule_used == 1, "extract int base budget")
    bctx = MinimalCtx(mode="a11y")
    check(
        _v2_extract_candidates({"kind": "bareCents", "params": {}}, 12, bctx, {}, defs)
        == []
        and bctx.budget.rule_used == 0,
        "extract bareCents type guard",
    )

    geo_ordered = _v2_make_ordered(
        [line(" 商户名称 ", 0, 0, 80), line("  商户A  ", 0, 100, 200)]
    )
    text, indices = _v2_same_row_right_core(geo_ordered, 0)
    check(text == "商户A" and indices == [1], "same row right trimmed")
    geo_ordered = _v2_make_ordered(
        [line("商户名称", 0, 0, 80), line("  商户A  ", 100, 0, 80)]
    )
    text, indices = _v2_next_line_below_core(geo_ordered, 0)
    check(text == "商户A" and indices == [1], "next line below trimmed")
    return True
