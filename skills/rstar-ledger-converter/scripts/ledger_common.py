# Shared validation, CSV/XLSX IO, and spec-checksum logic for Rstar standard-ledger-v1/v2.
#
# Pure Python 3.8+ standard library. Zero network, zero subprocess, zero float.
# All monetary amounts and exchange rates use exact Decimal / integer math.
# All validation errors are strictly desensitized: no remark text, amount value,
# account/category/member name, or absolute file path is ever included.

import csv
import datetime
import decimal
from decimal import Decimal
import hashlib
import io
import json
import os
import posixpath
import re
import struct
import xml.etree.ElementTree as ET
import zipfile
import zlib

SPEC_FILENAME = "standard-ledger-v1.md"
SPEC_SHA_FILENAME = "standard-ledger-v1.sha256"
SPEC_V2_FILENAME = "standard-ledger-v2.md"
SPEC_V2_SHA_FILENAME = "standard-ledger-v2.sha256"
PHOTO_SPEC_FILENAME = "photo-package-v1.md"
PHOTO_SPEC_SHA_FILENAME = "photo-package-v1.sha256"
PHOTO_SPEC_V2_FILENAME = "photo-package-v2.md"
PHOTO_SPEC_V2_SHA_FILENAME = "photo-package-v2.sha256"

# Frozen spec digests remain available when SkillHub installs omit *.sha256 files.
BUILTIN_SPEC_SHA256 = {
    SPEC_FILENAME: "6776d8b669deb7ba533a8be4fe1dd5de90b055b09524a3097866927e789ef1bc",
    SPEC_V2_FILENAME: "1ed8930ea0682a9993068479d77de53548f69adf10ee7559b1ec2d09e117d900",
    PHOTO_SPEC_FILENAME: "86531657fa95d7fc62b98f65890a256d9b3d5a796602037d2a796d041ebfa4d7",
    PHOTO_SPEC_V2_FILENAME: "d79d0164d54d4c2ec85bda29857a7072fea4354a89bd28d6548db08fee4a1387",
}
BUILTIN_SKILL_VERSION = "1.5.0"

STANDARD_HEADERS = (
    "类型",
    "日期",
    "大类",
    "小类",
    "金额",
    "账户",
    "对方账户",
    "报销",
    "不计收支",
    "不计预算",
    "收付状态",
    "借贷对方",
    "备注",
    "币种",
    "优惠",
    "手续费",
    "原币金额",
    "汇率x1000",
)

STANDARD_LEDGER_V2_MARKER = "#rstar-standard-ledger-v2"
STANDARD_LEDGER_VERSION_PREFIX = "#rstar-standard-ledger-"
STANDARD_HEADERS_V2 = STANDARD_HEADERS + (
    "行角色",
    "行键",
    "父行键",
    "组合组键",
    "组合组名",
    "借贷方向",
    "对方金额",
    "到期还款日",
    "手续费含金额",
    "导入键",
    "是否报销",
)
V2_ROW_ROLES = ("普通", "退款子单", "退款差额")
V2_LOAN_ROLES = ("借入", "收款", "借出", "还款")
V2_IMPORT_KEY_SOURCES = (
    "legacy_rstar_csv",
    "legacy_xlsx6",
    "wechat",
    "alipay",
    "meituan",
    "jd",
    "bank",
    "xiaoxing",
    "qianji",
    "shayu",
    "shouji",
    "rstar_v2",
)
V2_ROW_KEY_RE = re.compile(r"^h2:[0-9a-f]{64}\Z", re.ASCII)
V2_COMBO_KEY_RE = re.compile(r"^c2:[0-9a-f]{64}\Z", re.ASCII)
V2_IMPORT_KEY_RE = re.compile(r"^h1:[0-9a-f]{64}\Z", re.ASCII)
V2_FULL_DATETIME_RE = re.compile(
    r"^([0-9]{4})-([0-9]{2})-([0-9]{2}) ([0-9]{2}):([0-9]{2}):([0-9]{2})\Z",
    re.ASCII,
)
V2_BOOL_TOKENS = ("", "是", "否")
V2_REFUND_ROLES = ("退款子单", "退款差额")

STANDARD_SHEET_NAME = "账单"

LEGACY_CSV_V1_HEADER = (
    "类型", "日期", "大类", "小类", "金额", "账户", "账户2",
    "报销", "备注", "图片", "角色", "标签", "币种", "商家",
)
LEGACY_CSV_V2_HEADER = (
    "类型", "日期", "大类", "小类", "金额", "账户", "账户2",
    "报销", "备注", "图片", "角色", "标签", "币种", "商家",
    "基准金额", "原币金额", "汇率x1000",
)
LEGACY_CSV_V3_HEADER = (
    "类型", "日期", "大类", "小类", "金额", "账户", "账户2",
    "报销", "备注", "图片", "角色", "标签", "币种代码", "商家",
    "基准金额", "原币金额", "汇率e8", "汇率日期", "汇率来源",
)
LEGACY_CSV_V4_HEADER = (
    "类型", "日期", "大类", "小类", "金额", "账户", "账户2",
    "报销", "备注", "图片", "币种", "基准金额", "原币金额", "汇率x1000",
)
LEGACY_SIX_SHEET_NAMES = frozenset(("支出", "收入", "转账", "借贷", "应付", "应收"))
LEGACY_XXJZ_SHEET_NAMES = frozenset(("支出", "收入", "转账", "借贷", "应付款", "应收款"))

# Exact numeric bounds matching ADR-0077 & ADR-0088.
MAX_CONVERT_AMOUNT_CENTS = 10_000_000_000_000  # 1e13
MAX_RATE_X1000 = 10_000_000  # 1e7
MAX_RATE_E8 = 1_000_000_000_000  # 1e12
DEFAULT_MAX_ERRORS = 200

# Security limits matching ADR-0088 §4.3 and Skill import normalization.
MAX_XML_BYTES = 16 * 1024 * 1024  # 16 MiB per XML entry
MAX_TOTAL_XML_BYTES = 48 * 1024 * 1024  # 48 MiB total XML entries
MAX_CSV_BYTES = 64 * 1024 * 1024  # 64 MiB CSV file cap
MAX_XLSX_ZIP_BYTES = 64 * 1024 * 1024  # 64 MiB compressed XLSX file cap
MAX_XLSX_ZIP_ENTRIES = 256  # OOXML parts cap
MAX_DATA_ROWS = 50_000
MAX_FIELD_BYTES = 1024 * 1024  # 1 MiB UTF-8 bytes per field/cell
MAX_ROW_BYTES = 4 * 1024 * 1024  # 4 MiB UTF-8 bytes per CSV/XLSX row
MAX_MISSING_ITEMS = 200
MAX_COLS_SCAN = 256
MAX_ROW_NUM = 1_000_000

PHOTO_PACKAGE_FORMAT = "photo-package-v1"
PHOTO_PACKAGE_FORMAT_V2 = "photo-package-v2"
PHOTO_PACKAGE_LEDGER_FILES = ("ledger.csv", "ledger.xlsx")
PHOTO_MANIFEST_FILE = "photos.csv"
PHOTO_EXPORT_MANIFEST_FILE = "export-manifest.json"
PHOTO_BINDING_HEADERS = ("数据行号", "图片路径", "顺序")
PHOTO_PHOTOS_HEADERS = ("数据行号", "图片顺序", "图片路径", "SHA256")
PHOTO_MAX_BYTES = 8 * 1024 * 1024
PHOTO_MAX_COUNT = 2_000
PHOTO_MAX_PACKAGE_ZIP_BYTES = 64 * 1024 * 1024
PHOTO_MAX_UNCOMPRESSED_BYTES = 128 * 1024 * 1024
PHOTO_MAX_ZIP_ENTRIES = 2_500
PHOTO_MAX_SKIPPED = 5_000
PHOTO_MAX_MANIFEST_BYTES = 1024 * 1024
PHOTO_MAX_PATH_CHARS = 200
PHOTO_MAX_PATH_DEPTH = 6
PHOTO_RATIO_MIN_UNCOMPRESSED = 64 * 1024
PHOTO_MAX_COMPRESSION_RATIO = 100
PHOTO_LEDGER_XLSX_MAX_XML_BYTES = 48 * 1024 * 1024
PHOTO_LEDGER_XLSX_MAX_ENTRIES = 256
PHOTO_ALLOWED_EXTENSIONS = {"jpg": "jpg", "jpeg": "jpg", "png": "png", "webp": "webp"}
PHOTO_REASONS = frozenset((
    "missing_file",
    "unsupported_format",
    "photo_too_large",
    "read_error",
    "invalid_img_json",
))
PHOTO_EXPORT_MANIFEST_KEYS = (
    "format",
    "kind",
    "exported_at_ms",
    "ledger_file",
    "ledger_rows",
    "photos_included",
    "photo_bytes",
    "missing_count",
    "unsupported_count",
    "missing_photos",
    "unsupported_photos",
    "invalid_refs",
)
PHOTO_SKIP_ITEM_KEYS = (
    "data_row",
    "source_order",
    "source_index",
    "detail_id",
    "source_batch_id",
    "key",
    "reason",
)
I64_MIN = -(1 << 63)
I64_MAX = (1 << 63) - 1

VALID_TYPES = {
    "支出": (0, False),
    "应付款": (0, True),
    "收入": (1, False),
    "应收款": (1, True),
    "转账": (2, False),
    "借贷": (3, False),
}
V2_REFUND_PARENT_TYPES = ("支出", "收入")
VALID_REIMBURSE = ("", "待报销", "已报销")
VALID_BOOL_YES = ("", "是")
VALID_PAID = ("", "未付", "已付")


def is_expense_income_type_token(token):
    """Return True only for the refund-eligible 支出/收入 type tokens."""
    return token in V2_REFUND_PARENT_TYPES

# Internal row-level regression fallback used by normalize_ledger_context.
# Every CLI entry requires a strict rstar-book-context.v1 file.
SUPPORTED_ISO_DECIMALS = {
    "CNY": 2,
    "USD": 2,
    "EUR": 2,
    "GBP": 2,
    "HKD": 2,
    "TWD": 2,
    "MOP": 2,
    "SGD": 2,
    "AUD": 2,
    "CAD": 2,
    "CHF": 2,
    "NZD": 2,
    "THB": 2,
    "MYR": 2,
    "PHP": 2,
    "IDR": 2,
    "INR": 2,
    "RUB": 2,
    "BRL": 2,
    "MXN": 2,
    "SEK": 2,
    "NOK": 2,
    "DKK": 2,
    "PLN": 2,
    "TRY": 2,
    "ZAR": 2,
    "AED": 2,
    "SAR": 2,
    "JPY": 0,
    "KRW": 0,
    "VND": 0,
}

# Known Chinese currency name aliases -> ISO code (fallback when ISO code not used).
ISO_NAME_ALIASES = {
    "人民币": "CNY",
    "美元": "USD",
    "欧元": "EUR",
    "英镑": "GBP",
    "港币": "HKD",
    "港元": "HKD",
    "新台币": "TWD",
    "台币": "TWD",
    "澳门元": "MOP",
    "新加坡元": "SGD",
    "澳元": "AUD",
    "澳大利亚元": "AUD",
    "加元": "CAD",
    "加拿大元": "CAD",
    "瑞士法郎": "CHF",
    "新西兰元": "NZD",
    "泰铢": "THB",
    "马来西亚林吉特": "MYR",
    "林吉特": "MYR",
    "菲律宾比索": "PHP",
    "印尼盾": "IDR",
    "印度卢比": "INR",
    "卢布": "RUB",
    "巴西雷亚尔": "BRL",
    "墨西哥比索": "MXN",
    "瑞典克朗": "SEK",
    "挪威克朗": "NOK",
    "丹麦克朗": "DKK",
    "波兰兹罗提": "PLN",
    "土耳其里拉": "TRY",
    "南非兰特": "ZAR",
    "阿联酋迪拉姆": "AED",
    "沙特里亚尔": "SAR",
    "日元": "JPY",
    "韩元": "KRW",
    "越南盾": "VND",
}

RECEIPTS_README_TEXT = (
    "Rstar Skill local work receipts\n"
    "\n"
    "- Receipts contain amount and row-count summaries for local verification only.\n"
    "- Do not put receipts in App imports; desensitize before sharing.\n"
    "- Cleanup rules (run/verify): remove unpublished staging directories, orphan .part\n"
    "  files and incomplete receipt directories under this receipt directory. User source\n"
    "  files and published output artifacts are never deleted by this cleanup.\n"
    "- Verify the artifact with the original source, confirmed mapping and strict context;\n"
    "  missing or mismatched receipts are treated as incomplete delivery.\n"
)

BOOK_CONTEXT_SCHEMA = "rstar-book-context.v1"
BOOK_CONTEXT_ALLOWED_KEYS = frozenset((
    "schema",
    "base_currency",
    "currencies",
    "accounts",
    "members",
    "groups",
))
BOOK_CONTEXT_REQUIRED_KEYS = ("schema", "base_currency", "currencies", "accounts", "groups")
BOOK_CONTEXT_CURRENCY_KEYS = frozenset((
    "code",
    "name",
    "decimals",
    "enabled",
    "deleted",
    "decimals_unknown",
))
BOOK_CONTEXT_MAX_BYTES = 4 * 1024 * 1024
EXCLUDE_REASONS = frozenset((
    "closed_order",
    "failed_order",
    "system_row",
    "refund",
    "neutral",
    "duplicate",
    "user_excluded",
))
_ISO_CODE_RE = re.compile(r"^[A-Z]{3}$", re.ASCII)

UNSUPPORTED_3_DECIMAL_ISO = frozenset(
    ("KWD", "BHD", "OMR", "JOD", "TND", "LYD", "IQD")
)

_DATETIME_RE = re.compile(r"^([0-9]{4})-([0-9]{2})-([0-9]{2}) ([0-9]{2}):([0-9]{2})(?::([0-9]{2}))?$", re.ASCII)
_DATETIME_COMMON_RE = re.compile(
    r"^([0-9]{4})[-/.]([0-9]{1,2})[-/.]([0-9]{1,2})[ T]+([0-9]{1,2}):([0-9]{1,2})(?::([0-9]{1,2}))?$",
    re.ASCII,
)
_DATETIME_CN_RE = re.compile(
    r"^([0-9]{4})\s*年\s*([0-9]{1,2})\s*月\s*([0-9]{1,2})\s*日\s*([0-9]{1,2})\s*(?:时|:)\s*([0-9]{1,2})(?:\s*分(?:\s*([0-9]{1,2})\s*秒?)?)?$",
    re.ASCII,
)
_DATETIME_COMPACT_RE = re.compile(
    r"^([0-9]{4})([0-9]{2})([0-9]{2})[ T]?([0-9]{2})([0-9]{2})([0-9]{2})?$",
    re.ASCII,
)
_DATE_ONLY_RE = re.compile(r"^([0-9]{4})[-/.]([0-9]{1,2})[-/.]([0-9]{1,2})$", re.ASCII)
_DATE_ONLY_COMPACT_RE = re.compile(r"^([0-9]{4})([0-9]{2})([0-9]{2})$", re.ASCII)
_DATE_ONLY_CN_RE = re.compile(r"^([0-9]{4})\s*年\s*([0-9]{1,2})\s*月\s*([0-9]{1,2})\s*日?$", re.ASCII)
_DATE_AMBIGUOUS_RE = re.compile(
    r"^([0-9]{1,2})[-/.]([0-9]{1,2})[-/.]([0-9]{2}|[0-9]{4})(?:[ T][0-9]{1,2}:[0-9]{1,2}(?::[0-9]{1,2})?)?$",
    re.ASCII,
)
_SERIAL_RE = re.compile(r"^[0-9]+(?:\.[0-9]+)?$", re.ASCII)
_FULLWIDTH_TRANS = dict([(0x3000, 0x20)] + [(0xFF01 + i, 0x21 + i) for i in range(0x5E)])
DEFAULT_AMOUNT_CURRENCY_SYMBOLS = ("¥", "￥", "$", "＄", "€", "£", "₩", "₫", "฿", "₽", "₹")
_DECIMAL_RE = re.compile(r"^[0-9]+(?:\.[0-9]+)?$", re.ASCII)
_UINT_RE = re.compile(r"^[0-9]+$", re.ASCII)
_CELL_REF_RE = re.compile(r"^([A-Za-z]+)([0-9]+)$", re.ASCII)
_DTD_ENTITY_RE = re.compile(rb"<!(?:DOCTYPE|ENTITY)\b", re.IGNORECASE)
_XML_ILLEGAL_CTRL_RE = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f]")
_ZIP_DATE = (2020, 1, 1, 0, 0, 0)


class LedgerIOError(Exception):
    """Sanitized IO/container error with stable ASCII code."""

    def __init__(self, code, detail):
        Exception.__init__(self, detail)
        self.code = code
        self.detail = detail


def make_issue(code, row, column, detail):
    return {
        "code": code,
        "row": row,
        "column": column,
        "detail": detail,
    }


def verify_named_spec_sha(md_bytes, sha_text, filename):
    """Verify raw LF-only spec bytes against '<64-hex>  <filename>'."""
    if b"\r" in md_bytes:
        return None
    if "\r" in sha_text:
        return None
    lines = [line for line in sha_text.split("\n") if line != ""]
    if len(lines) != 1:
        return None
    match = re.match(r"^([0-9a-f]{64})  (.+)$", lines[0])
    if not match:
        return None
    expected, recorded_name = match.group(1), match.group(2)
    if recorded_name != filename:
        return None
    actual = hashlib.sha256(md_bytes).hexdigest()
    if actual != expected:
        return None
    return actual


def builtin_spec_sha_text(filename):
    """Return the strict sha256 file text for a built-in frozen spec digest."""
    digest = BUILTIN_SPEC_SHA256[filename]
    return digest + "  " + filename + "\n"


def verify_spec_sha(md_bytes, sha_text):
    """Verify raw LF-only standard-ledger-v1 spec bytes.

    Never normalizes CRLF to LF; returns the verified hex digest or None.
    """
    return verify_named_spec_sha(md_bytes, sha_text, SPEC_FILENAME)


def verify_photo_spec_sha(md_bytes, sha_text):
    """Verify raw LF-only photo-package-v1 spec bytes."""
    return verify_named_spec_sha(md_bytes, sha_text, PHOTO_SPEC_FILENAME)


def verify_photo_v2_spec_sha(md_bytes, sha_text):
    """Verify raw LF-only photo-package-v2 spec bytes."""
    return verify_named_spec_sha(md_bytes, sha_text, PHOTO_SPEC_V2_FILENAME)


def photo_package_format(version):
    """Return the photo package format name for an embedded ledger version."""
    if version == "v2":
        return PHOTO_PACKAGE_FORMAT_V2
    return PHOTO_PACKAGE_FORMAT


def photo_ordinary_data_rows(version, rows):
    """Return 1-based data row numbers that may carry photos.

    v1 allows every row; v2 allows only rows whose 行角色 column is 普通.
    """
    ordinary = set()
    for index, entry in enumerate(rows):
        cells = entry[1] if isinstance(entry, tuple) else entry
        if version != "v2":
            ordinary.add(index + 1)
            continue
        if len(cells) >= 19 and cells[18].strip() == "普通":
            ordinary.add(index + 1)
    return ordinary


def verify_v2_spec_sha(md_bytes, sha_text):
    """Verify raw LF-only standard-ledger-v2 spec bytes."""
    return verify_named_spec_sha(md_bytes, sha_text, SPEC_V2_FILENAME)


# ---------------------------------------------------------------------------
# Strict Decimal & Date Parsing
# ---------------------------------------------------------------------------


def parse_decimal_cents(raw, decimals):
    """Parse non-negative decimal string strictly into integer x100 minor units.

    Returns (cents, None) on success, or (None, error_code) on failure.
    Never uses binary float.
    """
    text = raw.strip()
    if text == "":
        return None, "amount_empty"
    if decimals not in (0, 2):
        return None, "currency_decimals_unsupported"
    if not _DECIMAL_RE.match(text):
        return None, "amount_invalid"
    try:
        dec = Decimal(text)
    except decimal.InvalidOperation:
        return None, "amount_invalid"
    if dec < 0:
        return None, "amount_invalid"
    if "." in text:
        if decimals == 0:
            return None, "amount_invalid_decimals"
        frac = text.split(".", 1)[1]
        if len(frac) > 2:
            return None, "amount_invalid_decimals"
    # Multiply by 100 using exact Decimal arithmetic (all currencies store x100 minor units).
    scaled = dec * Decimal(100)
    if scaled != scaled.to_integral_value():
        return None, "amount_invalid_decimals"
    cents = int(scaled)
    if cents < 0 or cents > MAX_CONVERT_AMOUNT_CENTS:
        return None, "amount_overflow"
    return cents, None


def parse_signed_decimal_cents(raw, decimals):
    """Parse a signed decimal string strictly into integer x100 minor units.

    Only an optional leading ASCII '-' is accepted; '+' is rejected. Returns
    (cents, None) or (None, error_code). Never uses binary float.
    """
    text = raw.strip()
    if text == "":
        return None, "amount_empty"
    negative = False
    if text.startswith("-"):
        negative = True
        text = text[1:]
    if text == "" or text.startswith(("+", "-")):
        return None, "amount_invalid"
    cents, error_code = parse_decimal_cents(text, decimals)
    if error_code is not None:
        return None, error_code
    if negative and cents != 0:
        return -cents, None
    return cents, None


def normalize_order_id(raw):
    """Trim surrounding whitespace and matching wrapping quotes from an order id.

    Case and business characters are preserved. Returns None when nothing
    remains so callers never fabricate an import key.
    """
    if raw is None:
        return None
    text = str(raw).strip()
    quote_pairs = (('"', '"'), ("'", "'"), ("“", "”"), ("‘", "’"))
    changed = True
    while changed and len(text) >= 2:
        changed = False
        for left, right in quote_pairs:
            if text.startswith(left) and text.endswith(right):
                text = text[1:-1].strip()
                changed = True
                break
    if text == "":
        return None
    return text


def make_h1_import_key(source_kind, order_id):
    """Build h1:<sha256> from a fixed source kind and normalized order id.

    Returns None when the normalized order id is empty. Never accepts raw
    plaintext keys such as app_key:order_id.
    """
    if source_kind not in V2_IMPORT_KEY_SOURCES:
        raise ValueError("unsupported source_kind")
    normalized = normalize_order_id(order_id)
    if normalized is None:
        return None
    material = source_kind + "\x00" + normalized
    return "h1:" + hashlib.sha256(material.encode("utf-8")).hexdigest()


def is_valid_h1_import_key(value):
    """Return True when value is exactly h1:<64 lowercase hex>."""
    return isinstance(value, str) and V2_IMPORT_KEY_RE.match(value) is not None


def make_h2_row_key(source_sha256, source_row_number):
    """Build h2:<sha256> deterministically for a source file data row."""
    if not isinstance(source_sha256, str) or re.match(r"^[0-9a-f]{64}\Z", source_sha256, re.ASCII) is None:
        raise ValueError("source_sha256 must be 64 lowercase hex")
    if not isinstance(source_row_number, int) or isinstance(source_row_number, bool) or source_row_number <= 0:
        raise ValueError("source_row_number must be a positive integer")
    material = "rstar-ledger-v2-skill-row\x00" + source_sha256 + ":" + str(source_row_number)
    return "h2:" + hashlib.sha256(material.encode("utf-8")).hexdigest()


def make_c2_combo_key(seed_text):
    """Build c2:<sha256> deterministically for a synthetic combo group seed."""
    if not isinstance(seed_text, str) or seed_text == "":
        raise ValueError("combo seed must be non-empty")
    material = "rstar-ledger-v2-skill-combo\x00" + seed_text
    return "c2:" + hashlib.sha256(material.encode("utf-8")).hexdigest()


def parse_rate_x1000(raw):
    """Parse ASCII non-negative integer rate_x1000 in [0, MAX_RATE_X1000]."""
    text = raw.strip()
    if text == "" or not _UINT_RE.match(text):
        return None, "rate_invalid"
    val = int(text, 10)
    if val < 0 or val > MAX_RATE_X1000:
        return None, "rate_invalid"
    return val, None


def round_div_half_up_pos(numer, denom):
    """Exact half-up integer division for positive integers."""
    return (numer * 2 + denom) // (denom * 2)


def validate_local_datetime(raw):
    """Validate 'YYYY-MM-DD HH:MM:SS' or 'YYYY-MM-DD HH:MM' calendar date/time."""
    text = raw.strip()
    match = _DATETIME_RE.match(text)
    if not match:
        return False
    year = int(match.group(1), 10)
    month = int(match.group(2), 10)
    day = int(match.group(3), 10)
    hour = int(match.group(4), 10)
    minute = int(match.group(5), 10)
    second = int(match.group(6), 10) if match.group(6) is not None else 0
    if hour > 23 or minute > 59 or second > 59:
        return False
    try:
        datetime.date(year, month, day)
    except ValueError:
        return False
    return True


_THOUSANDS_GROUPED_RE = re.compile(
    r"^[+-]?(?:[0-9]+|[0-9]{1,3}(?:,[0-9]{3})+)(?:\.[0-9]+)?$",
    re.ASCII,
)


def normalize_fullwidth_ascii(text):
    """Normalize full-width ASCII variants and ideographic spaces to ASCII."""
    return str(text).translate(_FULLWIDTH_TRANS)


def normalize_amount_text(raw, strip_symbols=(), strip_thousands=False):
    """Normalize width/configured symbols/thousands without judging value sign."""
    text = normalize_fullwidth_ascii(raw).strip()
    symbols = [s for s in strip_symbols if isinstance(s, str) and s != ""]
    changed = True
    while changed and symbols:
        changed = False
        for symbol in symbols:
            symbol_norm = normalize_fullwidth_ascii(symbol)
            candidates = (symbol,) if symbol_norm == symbol else (symbol, symbol_norm)
            for candidate in candidates:
                if candidate and text.startswith(candidate):
                    text = text[len(candidate):].strip()
                    changed = True
                if candidate and text.endswith(candidate):
                    text = text[:-len(candidate)].strip()
                    changed = True
    if strip_thousands and "," in text and _THOUSANDS_GROUPED_RE.match(text):
        # Strip commas only when grouping is unambiguous; malformed commas stay
        # in place so strict decimal validation fails deterministically.
        text = text.replace(",", "")
    return text.strip()


def _format_calendar_datetime(year, month, day, hour, minute, second):
    if hour > 23 or minute > 59 or second > 59:
        return None
    try:
        datetime.date(year, month, day)
    except ValueError:
        return None
    return "%04d-%02d-%02d %02d:%02d:%02d" % (year, month, day, hour, minute, second)


def excel_serial_to_datetime_text(raw, date1904=False):
    """Convert an Excel serial date number to 'YYYY-MM-DD HH:MM:SS' text.

    Uses the 1900 workbook rule with the historical fake leap day (serial 60)
    rejected instead of silently fabricating 1900-02-29. Whole date-only
    serials map to midnight; fractions round half-up to the nearest second via
    exact Decimal/integer math (never float). Returns (text, error_code).
    """
    text = normalize_fullwidth_ascii(raw).strip()
    if not _SERIAL_RE.match(text):
        return None, "invalid_date"
    try:
        serial = Decimal(text)
    except decimal.InvalidOperation:
        return None, "invalid_date"
    if serial < 0:
        return None, "invalid_date"
    days = int(serial.to_integral_value(rounding=decimal.ROUND_FLOOR))
    fraction = serial - Decimal(days)
    seconds = int((fraction * Decimal(86400)).quantize(Decimal("1"), rounding=decimal.ROUND_HALF_UP))
    if seconds >= 86400:
        days += 1
        seconds -= 86400
    try:
        if date1904:
            base = datetime.date(1904, 1, 1)
            day = base + datetime.timedelta(days=days)
        else:
            if days == 60:
                return None, "invalid_date"
            if days < 60:
                base = datetime.date(1899, 12, 31)
                day = base + datetime.timedelta(days=days)
            else:
                base = datetime.date(1899, 12, 30)
                day = base + datetime.timedelta(days=days)
    except (OverflowError, ValueError):
        return None, "invalid_date"
    if day.year < 1 or day.year > 9999:
        return None, "invalid_date"
    hour = seconds // 3600
    minute = (seconds % 3600) // 60
    second = seconds % 60
    return (
        "%04d-%02d-%02d %02d:%02d:%02d" % (day.year, day.month, day.day, hour, minute, second),
        None,
    )


def normalize_source_datetime(raw, allow_serial=False, date1904=False):
    """Normalize unambiguous common date text formats to v1 text standard.

    Returns (text, status) where status is 'ok', 'ambiguous', or 'invalid'.
    'ambiguous' means missing time-of-day / day-month order ambiguity and must
    be sent back to the user instead of guessing a default time.
    """
    text = normalize_fullwidth_ascii(raw).strip()
    if text == "":
        return None, "invalid"
    match = _DATETIME_COMMON_RE.match(text)
    if match:
        year = int(match.group(1), 10)
        month = int(match.group(2), 10)
        day = int(match.group(3), 10)
        hour = int(match.group(4), 10)
        minute = int(match.group(5), 10)
        second = int(match.group(6), 10) if match.group(6) is not None else 0
        formatted = _format_calendar_datetime(year, month, day, hour, minute, second)
        return (formatted, "ok") if formatted is not None else (None, "invalid")
    match = _DATETIME_CN_RE.match(text)
    if match:
        year = int(match.group(1), 10)
        month = int(match.group(2), 10)
        day = int(match.group(3), 10)
        hour = int(match.group(4), 10)
        minute = int(match.group(5), 10)
        second = int(match.group(6), 10) if match.group(6) is not None else 0
        formatted = _format_calendar_datetime(year, month, day, hour, minute, second)
        return (formatted, "ok") if formatted is not None else (None, "invalid")
    match = _DATETIME_COMPACT_RE.match(text)
    if match:
        year = int(match.group(1), 10)
        month = int(match.group(2), 10)
        day = int(match.group(3), 10)
        hour = int(match.group(4), 10)
        minute = int(match.group(5), 10)
        second = int(match.group(6), 10) if match.group(6) is not None else 0
        formatted = _format_calendar_datetime(year, month, day, hour, minute, second)
        return (formatted, "ok") if formatted is not None else (None, "invalid")
    if (
        _DATE_ONLY_RE.match(text)
        or _DATE_ONLY_COMPACT_RE.match(text)
        or _DATE_ONLY_CN_RE.match(text)
        or _DATE_AMBIGUOUS_RE.match(text)
    ):
        return None, "ambiguous"
    if allow_serial and _SERIAL_RE.match(text):
        formatted, error_code = excel_serial_to_datetime_text(text, date1904=date1904)
        if error_code is None:
            return formatted, "ok"
        return None, "invalid"
    return None, "invalid"


# ---------------------------------------------------------------------------
# Currency Registry & Ledger Context
# ---------------------------------------------------------------------------


def _default_currency_info(code_or_name):
    token = code_or_name.strip()
    upper = token.upper()
    if upper in UNSUPPORTED_3_DECIMAL_ISO:
        return None, "currency_decimals_unsupported"
    if upper in SUPPORTED_ISO_DECIMALS:
        return {"code": upper, "decimals": SUPPORTED_ISO_DECIMALS[upper], "enabled": True, "decimals_unknown": False}, None
    alias_code = ISO_NAME_ALIASES.get(token)
    if alias_code is not None:
        return {"code": alias_code, "decimals": SUPPORTED_ISO_DECIMALS[alias_code], "enabled": True, "decimals_unknown": False}, None
    return None, "currency_unknown"


def _resolve_currency(raw, ledger_ctx):
    token = raw.strip()
    if ledger_ctx is None or not ledger_ctx.get("currencies_map"):
        return _default_currency_info(token)
    cmap = ledger_ctx["currencies_by_code"]
    nmap = ledger_ctx["currencies_by_name"]
    upper = token.upper()
    entry = cmap.get(upper)
    if entry is None:
        entry = nmap.get(token)
    if entry is None or entry.get("deleted", False):
        return None, "currency_unknown"
    if not entry.get("enabled", True):
        return None, "currency_disabled"
    if entry.get("decimals_unknown", False):
        return None, "currency_decimals_unsupported"
    if entry.get("decimals") not in (0, 2):
        return None, "currency_decimals_unsupported"
    return entry, None


def canonical_header_sha256(header):
    """Hash a header tuple/row as UTF-8 unit-separator joined canonical text."""
    return hashlib.sha256("\x1f".join(str(cell) for cell in header).encode("utf-8")).hexdigest()


def validate_strict_context(data):
    """Validate and normalize a parsed rstar-book-context.v1 object."""
    if not isinstance(data, dict):
        raise LedgerIOError("context_incomplete", "ledger context must be a JSON object")
    for key in data:
        if key not in BOOK_CONTEXT_ALLOWED_KEYS:
            raise LedgerIOError("context_unknown_field", "unknown ledger context field: " + str(key))
    for key in BOOK_CONTEXT_REQUIRED_KEYS:
        if key not in data:
            raise LedgerIOError("context_incomplete", "missing required field: " + key)
    if data.get("schema") != BOOK_CONTEXT_SCHEMA:
        raise LedgerIOError("context_schema_unsupported", "schema must be " + BOOK_CONTEXT_SCHEMA)

    base_raw = data.get("base_currency")
    if not isinstance(base_raw, str):
        raise LedgerIOError("context_incomplete", "base_currency must be a 3-letter ISO currency code")
    base_code = base_raw.strip().upper()
    if not _ISO_CODE_RE.match(base_code):
        raise LedgerIOError("context_incomplete", "base_currency must be a 3-letter ISO currency code")

    raw_currencies = data.get("currencies")
    if not isinstance(raw_currencies, list) or len(raw_currencies) == 0:
        raise LedgerIOError("context_incomplete", "currencies must be a non-empty array")
    currencies_by_code = {}
    currencies_by_name = {}
    for item in raw_currencies:
        if not isinstance(item, dict):
            raise LedgerIOError("context_incomplete", "currency entry must be an object")
        for key in item:
            if key not in BOOK_CONTEXT_CURRENCY_KEYS:
                raise LedgerIOError("context_unknown_field", "unknown currency field: " + str(key))
        for key in ("code", "name", "decimals", "enabled", "deleted", "decimals_unknown"):
            if key not in item:
                raise LedgerIOError("context_incomplete", "currency entry missing required field: " + key)
        code_raw = item.get("code")
        if not isinstance(code_raw, str):
            raise LedgerIOError("context_incomplete", "currency code must be a string")
        code = code_raw.strip().upper()
        if not _ISO_CODE_RE.match(code):
            raise LedgerIOError("context_incomplete", "currency code must be a 3-letter ISO code")
        if code in currencies_by_code:
            raise LedgerIOError("context_incomplete", "currencies contains duplicate code: " + code)
        name_raw = item.get("name")
        if not isinstance(name_raw, str) or not name_raw.strip():
            raise LedgerIOError("context_incomplete", "currency name must be a non-empty string")
        decimals = item.get("decimals")
        if not is_strict_int(decimals) or decimals < 0:
            raise LedgerIOError("context_incomplete", "currency decimals must be a non-negative integer")
        for flag in ("enabled", "deleted", "decimals_unknown"):
            if not isinstance(item.get(flag), bool):
                raise LedgerIOError("context_incomplete", "currency " + flag + " must be a boolean")
        entry = {
            "code": code,
            "name": name_raw.strip(),
            "decimals": decimals,
            "enabled": item["enabled"],
            "deleted": item["deleted"],
            "decimals_unknown": item["decimals_unknown"],
        }
        currencies_by_code[code] = entry
        currencies_by_name[entry["name"]] = entry

    base_entry = currencies_by_code.get(base_code)
    if base_entry is None or base_entry.get("deleted", False):
        raise LedgerIOError("currency_unknown", "base_currency must be listed and not deleted in currencies")
    if not base_entry.get("enabled", True):
        raise LedgerIOError("currency_disabled", "base_currency must be enabled in currencies")
    if base_entry.get("decimals_unknown", False) or base_entry.get("decimals") not in (0, 2):
        raise LedgerIOError("currency_decimals_unsupported", "base_currency decimals unsupported")
    base_decimals = base_entry["decimals"]

    raw_accounts = data.get("accounts")
    if not isinstance(raw_accounts, list) or len(raw_accounts) == 0:
        raise LedgerIOError("context_incomplete", "accounts must be a non-empty array")
    accounts = {}
    for name in raw_accounts:
        if not isinstance(name, str) or not name.strip():
            raise LedgerIOError("context_incomplete", "accounts entries must be non-empty strings")
        key = name.strip()
        if key in accounts:
            raise LedgerIOError("context_incomplete", "accounts must not contain duplicate names")
        accounts[key] = 1

    raw_groups = data.get("groups")
    if not isinstance(raw_groups, dict) or len(raw_groups) == 0:
        raise LedgerIOError("context_incomplete", "groups must be a non-empty object")
    groups_by_type = {}
    categories_by_type_group = {}
    for type_name, group_spec in raw_groups.items():
        if type_name not in VALID_TYPES:
            raise LedgerIOError("context_incomplete", "groups contains an unsupported type name")
        if not isinstance(group_spec, dict):
            raise LedgerIOError("context_incomplete", "group entries must map group name to category arrays")
        detail_type = VALID_TYPES[type_name][0]
        g_counts = groups_by_type.setdefault(detail_type, {})
        for group_name, cats in group_spec.items():
            if not isinstance(group_name, str) or not group_name.strip():
                raise LedgerIOError("context_incomplete", "group names must be non-empty strings")
            g_key = group_name.strip()
            if g_key in g_counts:
                raise LedgerIOError("context_incomplete", "groups contains duplicate group names")
            g_counts[g_key] = 1
            if not isinstance(cats, list):
                raise LedgerIOError("context_incomplete", "group categories must be an array")
            c_counts = categories_by_type_group.setdefault((detail_type, g_key), {})
            for cat in cats:
                if not isinstance(cat, str) or not cat.strip():
                    raise LedgerIOError("context_incomplete", "category names must be non-empty strings")
                c_key = cat.strip()
                if c_key in c_counts:
                    raise LedgerIOError("context_incomplete", "group contains duplicate category names")
                c_counts[c_key] = 1

    has_members = "members" in data
    members = {}
    if has_members:
        raw_members = data.get("members")
        if not isinstance(raw_members, list):
            raise LedgerIOError("context_incomplete", "members must be an array")
        for name in raw_members:
            if not isinstance(name, str) or not name.strip():
                raise LedgerIOError("context_incomplete", "members entries must be non-empty strings")
            key = name.strip()
            members[key] = members.get(key, 0) + 1

    return {
        "schema": BOOK_CONTEXT_SCHEMA,
        "strict_refs": True,
        "base_code": base_code,
        "base_decimals": base_decimals,
        "currencies_map": True,
        "currencies_by_code": currencies_by_code,
        "currencies_by_name": currencies_by_name,
        "accounts": accounts,
        "has_accounts": True,
        "groups_by_type": groups_by_type,
        "categories_by_type_group": categories_by_type_group,
        "has_groups": True,
        "members": members,
        "has_members": has_members,
    }


def parse_strict_context_bytes(raw):
    """Parse and strictly validate raw UTF-8 bytes of rstar-book-context.v1."""
    if len(raw) > BOOK_CONTEXT_MAX_BYTES:
        raise LedgerIOError("context_unreadable", "ledger context file exceeds size limit")
    try:
        data = strict_json_loads_bytes(raw, max_bytes=BOOK_CONTEXT_MAX_BYTES)
    except ValueError:
        raise LedgerIOError("context_invalid_json", "ledger context must be strict UTF-8 JSON")
    return validate_strict_context(data)


def load_strict_context(path):
    """Read and strictly validate an rstar-book-context.v1 JSON file."""
    if not isinstance(path, str) or path == "":
        raise LedgerIOError("context_unreadable", "ledger context file cannot be read")
    if not os.path.isfile(path):
        raise LedgerIOError("context_unreadable", "ledger context file does not exist or cannot be read")
    try:
        with open(path, "rb") as handle:
            raw = handle.read(BOOK_CONTEXT_MAX_BYTES + 1)
    except OSError:
        raise LedgerIOError("context_unreadable", "ledger context file cannot be read")
    return parse_strict_context_bytes(raw)


def strict_context_needs_members(header, rows):
    """Return True when any loan row carries a non-empty counterparty member."""
    header_tuple = tuple(header)
    if header_tuple not in (STANDARD_HEADERS, STANDARD_HEADERS_V2):
        return False
    width = len(header_tuple)
    for _row_num, cells in rows:
        if len(cells) != width or width <= 11:
            continue
        if cells[0].strip() == "借贷" and cells[11].strip() != "":
            return True
    return False


def ensure_strict_context_members(ledger_ctx, header, rows):
    """Reject a strict context whose members key is absent but required by rows."""
    if not isinstance(ledger_ctx, dict) or ledger_ctx.get("schema") != BOOK_CONTEXT_SCHEMA:
        return
    if not ledger_ctx.get("has_members") and strict_context_needs_members(header, rows):
        raise LedgerIOError(
            "context_incomplete",
            "members is required when a loan row has a non-empty counterparty",
        )


def normalize_ledger_context(raw_ctx, book_base_override=None, book_decimals_override=None):
    """Build normalized validation context from optional JSON dict and CLI overrides."""
    if raw_ctx is None:
        base_code = (book_base_override or "CNY").strip().upper()
        if book_decimals_override is not None:
            if book_decimals_override not in (0, 2):
                raise LedgerIOError("invalid_option", "book decimals must be 0 or 2")
            base_decimals = book_decimals_override
        elif base_code in SUPPORTED_ISO_DECIMALS:
            base_decimals = SUPPORTED_ISO_DECIMALS[base_code]
        elif base_code in UNSUPPORTED_3_DECIMAL_ISO:
            raise LedgerIOError("currency_decimals_unsupported", "base currency decimals unsupported")
        else:
            raise LedgerIOError("currency_unknown", "unknown base currency code")
        return {
            "strict_refs": False,
            "base_code": base_code,
            "base_decimals": base_decimals,
            "currencies_map": False,
            "currencies_by_code": {},
            "currencies_by_name": {},
            "accounts": {},
            "groups_by_type": {},
            "categories_by_type_group": {},
            "members": {},
        }

    if not isinstance(raw_ctx, dict):
        raise LedgerIOError("invalid_context", "ledger context must be a JSON object")

    currencies_by_code = {}
    currencies_by_name = {}
    raw_currencies = raw_ctx.get("currencies")
    has_currencies = isinstance(raw_currencies, list)
    if has_currencies:
        for item in raw_currencies:
            if not isinstance(item, dict):
                raise LedgerIOError("invalid_context", "currency entry must be an object")
            code = str(item.get("code", "")).strip().upper()
            if not code:
                raise LedgerIOError("invalid_context", "currency entry missing code")
            decimals = item.get("decimals")
            if not isinstance(decimals, int) or isinstance(decimals, bool):
                raise LedgerIOError("invalid_context", "currency decimals must be integer")
            entry = {
                "code": code,
                "name": str(item.get("name", "")).strip(),
                "decimals": decimals,
                "enabled": bool(item.get("enabled", True)),
                "deleted": bool(item.get("deleted", False)),
                "decimals_unknown": bool(item.get("decimals_unknown", False)),
            }
            currencies_by_code[code] = entry
            if entry["name"]:
                currencies_by_name[entry["name"]] = entry

    base_code = (book_base_override or str(raw_ctx.get("base_currency", "CNY"))).strip().upper()
    if book_decimals_override is not None:
        base_decimals = book_decimals_override
    elif has_currencies and base_code in currencies_by_code:
        base_decimals = currencies_by_code[base_code]["decimals"]
    elif base_code in SUPPORTED_ISO_DECIMALS:
        base_decimals = SUPPORTED_ISO_DECIMALS[base_code]
    else:
        raise LedgerIOError("currency_unknown", "unknown base currency code")
    if base_decimals not in (0, 2):
        raise LedgerIOError("currency_decimals_unsupported", "base currency decimals unsupported")

    def _count_map(items):
        counts = {}
        if isinstance(items, list):
            for name in items:
                if isinstance(name, str):
                    key = name.strip()
                    if key:
                        counts[key] = counts.get(key, 0) + 1
        return counts

    accounts = _count_map(raw_ctx.get("accounts"))
    members = _count_map(raw_ctx.get("members"))

    # groups: { "支出": { "餐饮": ["咖啡", "正餐"] }, ... } or { "支出": ["餐饮", ...] }
    groups_by_type = {}
    categories_by_type_group = {}
    raw_groups = raw_ctx.get("groups")
    if isinstance(raw_groups, dict):
        for type_name, group_spec in raw_groups.items():
            if type_name not in VALID_TYPES:
                continue
            detail_type = VALID_TYPES[type_name][0]
            g_counts = groups_by_type.setdefault(detail_type, {})
            if isinstance(group_spec, list):
                for g_name in group_spec:
                    if isinstance(g_name, str) and g_name.strip():
                        key = g_name.strip()
                        g_counts[key] = g_counts.get(key, 0) + 1
            elif isinstance(group_spec, dict):
                for g_name, cats in group_spec.items():
                    if not isinstance(g_name, str) or not g_name.strip():
                        continue
                    g_key = g_name.strip()
                    g_counts[g_key] = g_counts.get(g_key, 0) + 1
                    c_counts = categories_by_type_group.setdefault((detail_type, g_key), {})
                    if isinstance(cats, list):
                        for cat in cats:
                            if isinstance(cat, str) and cat.strip():
                                c_key = cat.strip()
                                c_counts[c_key] = c_counts.get(c_key, 0) + 1

    return {
        "strict_refs": True,
        "base_code": base_code,
        "base_decimals": base_decimals,
        "currencies_map": has_currencies,
        "currencies_by_code": currencies_by_code,
        "currencies_by_name": currencies_by_name,
        "accounts": accounts,
        "has_accounts": "accounts" in raw_ctx,
        "groups_by_type": groups_by_type,
        "categories_by_type_group": categories_by_type_group,
        "has_groups": "groups" in raw_ctx,
        "members": members,
        "has_members": "members" in raw_ctx,
    }


# ---------------------------------------------------------------------------
# CSV Reading & Writing
# ---------------------------------------------------------------------------


def decode_csv_source_bytes(data):
    """Decode CSV source bytes using the strict UTF-8/GB18030/GBK whitelist.

    UTF-8 BOM and plain UTF-8 are accepted; otherwise strict GB18030 is tried
    (covering GBK). Invalid bytes never use replacement characters and fail
    with a deterministic code. Unsupported BOM encodings ask for a local
    UTF-8 re-save and are rejected before parsing. Returns decoded text.
    """
    if data.startswith(b"\x00\x00\xfe\xff") or data.startswith(b"\xff\xfe\x00\x00"):
        raise LedgerIOError(
            "unsupported_encoding",
            "unsupported CSV encoding (UTF-32); save locally as UTF-8 and retry",
        )
    if data.startswith(b"\xfe\xff") or data.startswith(b"\xff\xfe"):
        raise LedgerIOError(
            "unsupported_encoding",
            "unsupported CSV encoding (UTF-16); save locally as UTF-8 and retry",
        )
    if data.startswith(b"\xef\xbb\xbf"):
        body = data[3:]
        if b"\x00" in body:
            raise LedgerIOError("invalid_char", "CSV contains forbidden NUL byte")
        try:
            return body.decode("utf-8")
        except UnicodeDecodeError:
            raise LedgerIOError(
                "invalid_utf8",
                "CSV is not valid UTF-8 or GB18030/GBK; save locally as UTF-8 and retry",
            )
    if b"\x00" in data:
        raise LedgerIOError("invalid_char", "CSV contains forbidden NUL byte")
    try:
        return data.decode("utf-8")
    except UnicodeDecodeError:
        try:
            return data.decode("gb18030")
        except UnicodeDecodeError:
            raise LedgerIOError(
                "invalid_utf8",
                "CSV is not valid UTF-8 or GB18030/GBK; save locally as UTF-8 and retry",
            )


def _check_field_and_row_limits(cells, field_code="field_too_large", row_code="row_too_large"):
    row_bytes = 0
    for cell in cells:
        cell_bytes = len(cell.encode("utf-8"))
        if cell_bytes > MAX_FIELD_BYTES:
            raise LedgerIOError(field_code, "a field or cell exceeds 1 MiB UTF-8 byte limit")
        row_bytes += cell_bytes
    if row_bytes > MAX_ROW_BYTES:
        raise LedgerIOError(row_code, "a row exceeds 4 MiB UTF-8 byte limit")


def _validate_raw_csv_records(text):
    """Reject overlong or too-wide CSV records before csv.reader allocation.

    Counts raw UTF-8 bytes of each record including commas, quotes and line
    terminators, and counts unquoted commas so an over-wide record cannot
    allocate a giant field list. Quoted commas and newlines stay in one record.
    """
    stream = io.StringIO(text, newline="")
    in_quotes = False
    record_bytes = 0
    record_commas = 0
    while True:
        line = stream.readline()
        if line == "":
            break
        if line.endswith("\r\n"):
            content = line[:-2]
        elif line.endswith("\n") or line.endswith("\r"):
            content = line[:-1]
        else:
            content = line
        line_bytes = len(line) if line.isascii() else len(line.encode("utf-8"))
        if record_bytes + line_bytes > MAX_ROW_BYTES:
            raise LedgerIOError("row_too_large", "a CSV record exceeds 4 MiB UTF-8 byte limit")
        record_bytes += line_bytes
        for ch in content:
            if ch == '"':
                in_quotes = not in_quotes
            elif ch == "," and not in_quotes:
                record_commas += 1
        if not in_quotes:
            if record_commas + 1 > MAX_COLS_SCAN:
                raise LedgerIOError("too_many_columns", "a CSV record exceeds 256 column limit")
            record_bytes = 0
            record_commas = 0


def read_csv_bytes_ex(data):
    """Read standard/third-party CSV bytes into (version, headers_tuple, rows).

    version is "v1" or "v2". The v2 marker must be the first non-empty record
    followed by the exact 29-column header; unknown #rstar-standard-ledger-
    version markers are rejected with standard_ledger_version_unsupported.
    """
    if len(data) > MAX_CSV_BYTES:
        raise LedgerIOError("file_too_large", "CSV exceeds maximum size limit")
    text = decode_csv_source_bytes(data)
    _validate_raw_csv_records(text)
    reader = csv.reader(io.StringIO(text, newline=""), delimiter=",", quotechar='"', strict=True)
    version = "v1"
    header = None
    awaiting_v2_header = False
    rows = []
    record_num = 0
    old_limit = csv.field_size_limit()
    try:
        csv.field_size_limit(MAX_FIELD_BYTES + 1)
        for row in reader:
            record_num += 1
            if len(row) > MAX_COLS_SCAN:
                raise LedgerIOError("too_many_columns", "a CSV record exceeds 256 column limit")
            _check_field_and_row_limits(row)
            if not row or all(cell == "" for cell in row):
                continue
            if header is None and not awaiting_v2_header:
                if len(row) == 1 and row[0] == STANDARD_LEDGER_V2_MARKER:
                    version = "v2"
                    awaiting_v2_header = True
                    continue
                if row and row[0].strip().startswith(STANDARD_LEDGER_VERSION_PREFIX):
                    raise LedgerIOError(
                        "standard_ledger_version_unsupported",
                        "unsupported standard ledger version marker; this file needs a newer Rstar",
                    )
                candidate = tuple(cell.strip() for cell in row)
                if candidate == STANDARD_HEADERS_V2:
                    raise LedgerIOError(
                        "invalid_header",
                        "standard-ledger-v2 header requires the leading version marker row",
                    )
                header = candidate
                continue
            if awaiting_v2_header:
                candidate = tuple(cell.strip() for cell in row)
                if candidate != STANDARD_HEADERS_V2:
                    raise LedgerIOError(
                        "invalid_header",
                        "v2 marker must be followed by the exact 29-column header",
                    )
                header = candidate
                awaiting_v2_header = False
                continue
            rows.append((record_num, list(row)))
            if len(rows) > MAX_DATA_ROWS:
                raise LedgerIOError("too_many_rows", "CSV exceeds 50000 data row limit")
    except csv.Error as exc:
        if "field larger" in str(exc):
            raise LedgerIOError("field_too_large", "a field or cell exceeds 1 MiB UTF-8 byte limit")
        raise LedgerIOError("invalid_csv", "malformed CSV quoting or structure")
    finally:
        csv.field_size_limit(old_limit)
    if header is None:
        if awaiting_v2_header:
            raise LedgerIOError("invalid_header", "v2 marker must be followed by the exact 29-column header")
        raise LedgerIOError("empty_file", "CSV has no header row")
    return version, header, rows


def read_csv_bytes(data):
    """Read standard/third-party CSV bytes into (headers_tuple, rows)."""
    _version, header, rows = read_csv_bytes_ex(data)
    return header, rows


def write_csv_bytes(header, rows, include_bom=True, lineterminator="\n", leading_rows=()):
    """Serialize rows to RFC 4180 UTF-8 CSV bytes (LF by default)."""
    buf = io.StringIO(newline="")
    writer = csv.writer(
        buf,
        delimiter=",",
        quotechar='"',
        quoting=csv.QUOTE_MINIMAL,
        lineterminator=lineterminator,
    )
    for leading in leading_rows:
        for cell in leading:
            if "\x00" in cell:
                raise LedgerIOError("invalid_char", "cell contains forbidden NUL byte")
        writer.writerow(leading)
    writer.writerow(header)
    for row in rows:
        for cell in row:
            if "\x00" in cell:
                raise LedgerIOError("invalid_char", "cell contains forbidden NUL byte")
        writer.writerow(row)
    encoded = buf.getvalue().encode("utf-8")
    return (b"\xef\xbb\xbf" + encoded) if include_bom else encoded


# ---------------------------------------------------------------------------
# Safe XLSX Reading & Writing (Pure Stdlib OOXML)
# ---------------------------------------------------------------------------


def _local_tag(tag):
    if "}" in tag:
        return tag.split("}", 1)[1]
    return tag


def _col_index_from_letters(letters):
    idx = 0
    for ch in letters.upper():
        code = ord(ch)
        if code < ord("A") or code > ord("Z"):
            return -1
        idx = idx * 26 + (code - ord("A") + 1)
    return idx - 1


def _col_letters(index):
    n = index + 1
    out = []
    while n > 0:
        n, rem = divmod(n - 1, 26)
        out.append(chr(ord("A") + rem))
    return "".join(reversed(out))


def _check_safe_zip_name(name):
    if "\\" in name or name.startswith("/") or ".." in name.split("/"):
        raise LedgerIOError("unsafe_zip_path", "XLSX archive contains unsafe entry path")


def _read_zip_xml_bounded(archive, entry_name, budget):
    _check_safe_zip_name(entry_name)
    try:
        info = archive.getinfo(entry_name)
    except KeyError:
        return None
    if info.file_size > MAX_XML_BYTES:
        raise LedgerIOError("xml_entry_too_large", "XLSX XML entry exceeds 16 MiB limit")
    with archive.open(info, "r") as stream:
        data = stream.read(MAX_XML_BYTES + 1)
    if len(data) > MAX_XML_BYTES:
        raise LedgerIOError("xml_entry_too_large", "XLSX XML entry exceeds 16 MiB limit")
    budget[0] += len(data)
    if budget[0] > MAX_TOTAL_XML_BYTES:
        raise LedgerIOError("xlsx_too_large", "XLSX total uncompressed XML exceeds limit")
    # Reject external/internal DTD and ENTITY declarations before parsing.
    if _DTD_ENTITY_RE.search(data):
        raise LedgerIOError("xml_dtd_forbidden", "XLSX XML contains forbidden DTD or ENTITY declaration")
    try:
        decoded = data.decode("utf-8")
    except UnicodeDecodeError:
        # Check UTF-16 DTD/ENTITY if someone encoded XML in UTF-16.
        try:
            decoded_u16 = data.decode("utf-16")
        except UnicodeDecodeError:
            raise LedgerIOError("invalid_utf8", "XLSX XML is not valid UTF-8")
        if re.search(r"<!(?:DOCTYPE|ENTITY)\b", decoded_u16, re.IGNORECASE):
            raise LedgerIOError("xml_dtd_forbidden", "XLSX XML contains forbidden DTD or ENTITY declaration")
        decoded = decoded_u16
    if re.search(r"<!(?:DOCTYPE|ENTITY)\b", decoded, re.IGNORECASE):
        raise LedgerIOError("xml_dtd_forbidden", "XLSX XML contains forbidden DTD or ENTITY declaration")
    try:
        return ET.fromstring(decoded)
    except ET.ParseError:
        raise LedgerIOError("invalid_xml", "XLSX contains malformed XML")


def _resolve_target_path(base_dir, target):
    if target.startswith("/"):
        return target.lstrip("/")
    return posixpath.normpath(posixpath.join(base_dir, target))


def _load_shared_strings(archive, budget):
    root = _read_zip_xml_bounded(archive, "xl/sharedStrings.xml", budget)
    if root is None:
        return []
    strings = []
    for elem in root:
        if _local_tag(elem.tag) != "si":
            continue
        parts = []
        for sub in elem.iter():
            if _local_tag(sub.tag) == "t" and sub.text is not None:
                parts.append(sub.text)
        strings.append("".join(parts))
    return strings


_BUILTIN_DATE_FMT_IDS = frozenset(
    list(range(14, 23))
    + list(range(27, 37))
    + list(range(45, 48))
    + list(range(50, 59))
)


def _format_code_is_date(code):
    """Return True when a custom Excel number format expresses date/time."""
    if not isinstance(code, str) or code.strip() == "":
        return False
    cleaned = []
    index = 0
    length = len(code)
    while index < length:
        ch = code[index]
        if ch == '"':
            index += 1
            while index < length and code[index] != '"':
                index += 1
            index += 1
            continue
        if ch in ("\\", "_", "*"):
            index += 2
            continue
        if ch == "[":
            end = code.find("]", index + 1)
            if end < 0:
                break
            index = end + 1
            continue
        cleaned.append(ch)
        index += 1
    token = "".join(cleaned).lower()
    return any(letter in token for letter in ("y", "m", "d", "h", "s"))


def _extract_cell_text(cell_elem, shared_strings, date_styles=None, date1904=False):
    cell_type = cell_elem.attrib.get("t", "")
    style_raw = cell_elem.attrib.get("s", "")
    style_index = None
    if style_raw != "":
        if not _UINT_RE.match(style_raw):
            raise LedgerIOError("invalid_xlsx", "invalid cell style index")
        style_index = int(style_raw, 10)
        if date_styles is not None and style_index >= len(date_styles):
            raise LedgerIOError("invalid_xlsx", "cell style index out of range")
    if cell_type == "inlineStr":
        parts = []
        for sub in cell_elem.iter():
            if _local_tag(sub.tag) == "t" and sub.text is not None:
                parts.append(sub.text)
        return "".join(parts)
    if cell_type == "s":
        for sub in cell_elem:
            if _local_tag(sub.tag) == "v" and sub.text is not None:
                raw_idx = sub.text.strip()
                if not _UINT_RE.match(raw_idx):
                    raise LedgerIOError("invalid_xlsx", "invalid shared string index")
                idx = int(raw_idx, 10)
                if idx >= len(shared_strings):
                    raise LedgerIOError("invalid_xlsx", "shared string index out of range")
                return shared_strings[idx]
        return ""
    if cell_type == "b":
        for sub in cell_elem:
            if _local_tag(sub.tag) == "v" and sub.text is not None:
                return "TRUE" if sub.text.strip() == "1" else "FALSE"
        return ""
    if cell_type == "str":
        for sub in cell_elem:
            if _local_tag(sub.tag) == "v" and sub.text is not None:
                return sub.text
        return ""
    raw_value = ""
    for sub in cell_elem:
        if _local_tag(sub.tag) == "v" and sub.text is not None:
            raw_value = sub.text
            break
    if cell_type in ("", "n") and raw_value != "":
        if (
            date_styles is not None
            and style_index is not None
            and style_index < len(date_styles)
            and date_styles[style_index]
        ):
            formatted, error_code = excel_serial_to_datetime_text(raw_value, date1904=date1904)
            if error_code is not None:
                raise LedgerIOError("invalid_date", "XLSX numeric date cell is invalid or out of range")
            return formatted
    return raw_value


def _parse_styles_root(styles_root):
    custom_formats = {}
    cell_xfs = None
    for elem in styles_root.iter():
        tag = _local_tag(elem.tag)
        if tag == "numFmt":
            raw_id = elem.attrib.get("numFmtId", "")
            if not _UINT_RE.match(raw_id):
                raise LedgerIOError("invalid_xlsx", "XLSX custom number format id is invalid")
            custom_formats[int(raw_id, 10)] = elem.attrib.get("formatCode", "")
        elif tag == "cellXfs":
            cell_xfs = elem
    if cell_xfs is None:
        return []
    flags = []
    for elem in cell_xfs:
        if _local_tag(elem.tag) != "xf":
            continue
        raw_fmt = elem.attrib.get("numFmtId", "0")
        if not _UINT_RE.match(raw_fmt):
            raise LedgerIOError("invalid_xlsx", "XLSX cell style number format id is invalid")
        fmt_id = int(raw_fmt, 10)
        is_date = fmt_id in _BUILTIN_DATE_FMT_IDS
        if not is_date and fmt_id in custom_formats:
            is_date = _format_code_is_date(custom_formats[fmt_id])
        flags.append(is_date)
    return flags


def _parse_workbook_sheets(archive, budget):
    sheets, _date1904 = _parse_workbook_sheets_and_meta(archive, budget)
    return sheets


def _parse_workbook_sheets_and_meta(archive, budget):
    wb_root = _read_zip_xml_bounded(archive, "xl/workbook.xml", budget)
    if wb_root is None:
        raise LedgerIOError("invalid_xlsx", "missing xl/workbook.xml")
    rels_root = _read_zip_xml_bounded(archive, "xl/_rels/workbook.xml.rels", budget)
    if rels_root is None:
        raise LedgerIOError("invalid_xlsx", "missing xl/_rels/workbook.xml.rels")

    date1904 = False
    for elem in wb_root.iter():
        if _local_tag(elem.tag) == "workbookPr":
            raw_flag = elem.attrib.get("date1904", "").strip().lower()
            date1904 = raw_flag in ("1", "true")

    rel_map = {}
    for elem in rels_root:
        if _local_tag(elem.tag) != "Relationship":
            continue
        _reject_external_relationship(elem)
        rid = elem.attrib.get("Id", "")
        target = elem.attrib.get("Target", "")
        if rid and target:
            rel_map[rid] = _resolve_target_path("xl", target)

    sheets = []
    for elem in wb_root.iter():
        if _local_tag(elem.tag) != "sheet":
            continue
        name = elem.attrib.get("name", "")
        rid = None
        for attr_key, attr_val in elem.attrib.items():
            if attr_key.endswith("}id") or attr_key == "r:id" or attr_key == "id":
                if attr_val in rel_map:
                    rid = attr_val
                    break
        if rid is None:
            continue
        sheets.append((name, rel_map[rid]))
    if not sheets:
        raise LedgerIOError("invalid_xlsx", "workbook contains no worksheets")
    return sheets, date1904


def _reject_external_relationship(elem):
    for attr_key, attr_val in elem.attrib.items():
        local = attr_key.split("}", 1)[1] if "}" in attr_key else attr_key
        lowered = local.lower()
        value = str(attr_val).strip()
        if lowered == "targetmode" and value.lower() == "external":
            raise LedgerIOError("external_link_forbidden", "XLSX external relationship is not allowed")
        if lowered == "target":
            lower_value = value.lower()
            if (
                lower_value.startswith(("http://", "https://", "ftp://", "file:", "mailto:"))
                or lower_value.startswith("//")
            ):
                raise LedgerIOError("external_link_forbidden", "XLSX external relationship target is not allowed")


def _scan_all_relationships(archive, budget):
    for info in archive.infolist():
        name = info.filename
        if not name.lower().endswith(".rels"):
            continue
        root = _read_zip_xml_bounded(archive, name, budget)
        if root is None:
            continue
        for elem in root:
            if _local_tag(elem.tag) == "Relationship":
                _reject_external_relationship(elem)


def read_xlsx_bytes_ex(data):
    """Read standard XLSX bytes into (sheet_name, version, headers, rows, legacy_flag).

    version is "v1" or "v2" (v2 requires marker row followed by exact 29-col
    header). legacy_flag is True when workbook looks like legacy 6-sheet export
    without '账单'. Rejects encrypted/password files, ZIP paths traversal,
    symlinks/duplicates, excessive entries/XML/rows/fields, DTD/ENTITY,
    formulas and external links.
    """
    if len(data) > MAX_XLSX_ZIP_BYTES:
        raise LedgerIOError("file_too_large", "XLSX file exceeds maximum size limit")
    if data.startswith(b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1"):
        raise LedgerIOError(
            "encrypted_file",
            "encrypted or legacy binary workbook is not supported; export plaintext XLSX/CSV locally",
        )
    try:
        zf = zipfile.ZipFile(io.BytesIO(data), "r")
    except (zipfile.BadZipFile, zipfile.LargeZipFile, OSError, ValueError, EOFError):
        raise LedgerIOError("invalid_xlsx", "input is not a valid XLSX zip archive")
    try:
        with zf as archive:
            infos = archive.infolist()
            if len(infos) > MAX_XLSX_ZIP_ENTRIES:
                raise LedgerIOError("xlsx_too_many_entries", "XLSX archive contains too many entries")
            seen_names = set()
            for info in infos:
                _check_safe_zip_name(info.filename)
                if info.filename in seen_names:
                    raise LedgerIOError("duplicate_zip_entry", "XLSX archive contains duplicate entry names")
                seen_names.add(info.filename)
                if info.flag_bits & 0x1:
                    raise LedgerIOError("encrypted_zip", "XLSX archive contains encrypted entries")
                if info.compress_type not in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED):
                    raise LedgerIOError("unsupported_compression", "XLSX archive uses unsupported compression")
                unix_mode = (info.external_attr >> 16) & 0o170000
                if unix_mode == 0o120000:
                    raise LedgerIOError("unsafe_zip_entry", "XLSX archive contains a symbolic link entry")
                if "externallinks/" in info.filename.lower():
                    raise LedgerIOError("external_link_forbidden", "XLSX external link part is not allowed")
            budget = [0]
            _scan_all_relationships(archive, budget)
            sheets, date1904 = _parse_workbook_sheets_and_meta(archive, budget)
            sheet_names = [item[0] for item in sheets]

            chosen = None
            for name, target in sheets:
                if name == STANDARD_SHEET_NAME:
                    chosen = (name, target)
                    break
            if chosen is None:
                name_set = set(sheet_names)
                if (
                    len(name_set) >= 2
                    and (name_set.issubset(LEGACY_SIX_SHEET_NAMES) or name_set.issubset(LEGACY_XXJZ_SHEET_NAMES))
                ):
                    return sheet_names[0], "v1", (), [], True
                chosen = sheets[0]

            shared_strings = _load_shared_strings(archive, budget)
            sheet_root = _read_zip_xml_bounded(archive, chosen[1], budget)
            if sheet_root is None:
                raise LedgerIOError("invalid_xlsx", "selected worksheet XML is missing")
            for elem in sheet_root.iter():
                if _local_tag(elem.tag) == "f":
                    raise LedgerIOError("formula_not_allowed", "XLSX worksheet contains a formula cell")
            styles_root = _read_zip_xml_bounded(archive, "xl/styles.xml", budget)
            date_styles = _parse_styles_root(styles_root) if styles_root is not None else None

            version = "v1"
            header = None
            awaiting_v2_header = False
            rows = []
            last_row_num = 0
            for elem in sheet_root.iter():
                if _local_tag(elem.tag) != "row":
                    continue
                r_attr = elem.attrib.get("r", "")
                if r_attr and _UINT_RE.match(r_attr):
                    row_num = int(r_attr, 10)
                else:
                    row_num = last_row_num + 1
                if row_num <= 0 or row_num > MAX_ROW_NUM:
                    raise LedgerIOError("invalid_xlsx", "worksheet row number out of bounds")
                last_row_num = row_num

                row_map = {}
                max_col = -1
                next_col = 0
                row_bytes = 0
                for c_elem in elem:
                    if _local_tag(c_elem.tag) != "c":
                        continue
                    ref = c_elem.attrib.get("r", "")
                    if ref:
                        match = _CELL_REF_RE.match(ref)
                        if not match:
                            raise LedgerIOError("invalid_xlsx", "invalid cell reference")
                        col_idx = _col_index_from_letters(match.group(1))
                    else:
                        col_idx = next_col
                    if col_idx < 0 or col_idx >= MAX_COLS_SCAN:
                        raise LedgerIOError("invalid_xlsx", "worksheet column index out of bounds")
                    next_col = col_idx + 1
                    text = _extract_cell_text(c_elem, shared_strings, date_styles, date1904)
                    if "\x00" in text:
                        raise LedgerIOError("invalid_char", "XLSX cell contains forbidden NUL byte")
                    cell_bytes = len(text.encode("utf-8"))
                    if cell_bytes > MAX_FIELD_BYTES:
                        raise LedgerIOError("field_too_large", "XLSX cell exceeds 1 MiB UTF-8 byte limit")
                    row_bytes += cell_bytes
                    if row_bytes > MAX_ROW_BYTES:
                        raise LedgerIOError("row_too_large", "XLSX row exceeds 4 MiB UTF-8 byte limit")
                    row_map[col_idx] = text
                    if col_idx > max_col:
                        max_col = col_idx

                if max_col < 0:
                    continue
                row_width = max_col + 1
                if header is not None and row_width < len(header):
                    # OOXML omits trailing empty cells; pad up to header width.
                    row_width = len(header)
                cells = [row_map.get(i, "") for i in range(row_width)]
                if all(cell == "" for cell in cells):
                    continue
                if header is None and not awaiting_v2_header:
                    marker_cells = list(cells)
                    while marker_cells and marker_cells[-1] == "":
                        marker_cells.pop()
                    if len(marker_cells) == 1 and marker_cells[0] == STANDARD_LEDGER_V2_MARKER:
                        version = "v2"
                        awaiting_v2_header = True
                        continue
                    if marker_cells and marker_cells[0].strip().startswith(STANDARD_LEDGER_VERSION_PREFIX):
                        raise LedgerIOError(
                            "standard_ledger_version_unsupported",
                            "unsupported standard ledger version marker; this file needs a newer Rstar",
                        )
                    candidate = tuple(cell.strip() for cell in cells)
                    if candidate == STANDARD_HEADERS_V2:
                        raise LedgerIOError(
                            "invalid_header",
                            "standard-ledger-v2 header requires the leading version marker row",
                        )
                    header = candidate
                    continue
                if awaiting_v2_header:
                    candidate = tuple(cell.strip() for cell in cells)
                    if candidate != STANDARD_HEADERS_V2:
                        raise LedgerIOError(
                            "invalid_header",
                            "v2 marker must be followed by the exact 29-column header",
                        )
                    header = candidate
                    awaiting_v2_header = False
                    continue
                rows.append((row_num, cells))
                if len(rows) > MAX_DATA_ROWS:
                    raise LedgerIOError("too_many_rows", "XLSX exceeds 50000 data row limit")

            if header is None:
                if awaiting_v2_header:
                    raise LedgerIOError("invalid_header", "v2 marker must be followed by the exact 29-column header")
                raise LedgerIOError("empty_file", "XLSX worksheet has no header row")
            return chosen[0], version, header, rows, False
    except LedgerIOError:
        raise
    except (zipfile.BadZipFile, zipfile.LargeZipFile, RuntimeError, NotImplementedError,
            KeyError, ValueError, zlib.error, EOFError, OSError):
        raise LedgerIOError("invalid_xlsx", "XLSX archive cannot be read safely")


def read_xlsx_bytes(data):
    """Read standard XLSX bytes into (sheet_name, headers_tuple, rows, legacy_flag)."""
    sheet_name, _version, header, rows, legacy_flag = read_xlsx_bytes_ex(data)
    return sheet_name, header, rows, legacy_flag


def _xml_escape_text(value):
    if _XML_ILLEGAL_CTRL_RE.search(value):
        raise LedgerIOError("invalid_char", "cell contains forbidden XML control character")
    return (
        value.replace("&", "&amp;")
        .replace("<", "&lt;")
        .replace(">", "&gt;")
        .replace('"', "&quot;")
        .replace("\r", "&#13;")
    )


def _inline_cell_xml(col_idx, row_num, value):
    return (
        '<c r="%s%d" t="inlineStr"><is><t xml:space="preserve">%s</t></is></c>'
        % (_col_letters(col_idx), row_num, _xml_escape_text(value))
    )


def write_xlsx_bytes(header, rows, sheet_name=STANDARD_SHEET_NAME, leading_rows=()):
    """Write minimal valid OOXML XLSX bytes using inlineStr for lossless round-trip."""
    if len(rows) > MAX_DATA_ROWS:
        raise LedgerIOError("too_many_rows", "XLSX exceeds 50000 data row limit")

    sheet_parts = [
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>',
        '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>',
    ]
    current_row = 1
    for leading in leading_rows:
        sheet_parts.append('<row r="%d">' % current_row)
        for ci, value in enumerate(leading):
            if value != "":
                sheet_parts.append(_inline_cell_xml(ci, current_row, value))
        sheet_parts.append("</row>")
        current_row += 1
    sheet_parts.append('<row r="%d">' % current_row)
    for ci, h in enumerate(header):
        sheet_parts.append(_inline_cell_xml(ci, current_row, h))
    sheet_parts.append("</row>")
    current_row += 1

    for row in rows:
        rnum = current_row
        sheet_parts.append('<row r="%d">' % rnum)
        for ci, value in enumerate(row):
            if value != "":
                sheet_parts.append(_inline_cell_xml(ci, rnum, value))
        sheet_parts.append("</row>")
        current_row += 1
    sheet_parts.append("</sheetData></worksheet>")
    sheet_xml = "".join(sheet_parts).encode("utf-8")

    content_types = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
        '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
        '<Default Extension="xml" ContentType="application/xml"/>'
        '<Override PartName="/xl/workbook.xml" '
        'ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>'
        '<Override PartName="/xl/worksheets/sheet1.xml" '
        'ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
        "</Types>"
    ).encode("utf-8")

    root_rels = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '<Relationship Id="rId1" '
        'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" '
        'Target="xl/workbook.xml"/>'
        "</Relationships>"
    ).encode("utf-8")

    wb_xml = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
        'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
        '<sheets><sheet name="%s" sheetId="1" r:id="rId1"/></sheets>'
        "</workbook>" % _xml_escape_text(sheet_name)
    ).encode("utf-8")

    wb_rels = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '<Relationship Id="rId1" '
        'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" '
        'Target="worksheets/sheet1.xml"/>'
        "</Relationships>"
    ).encode("utf-8")

    out = io.BytesIO()
    with zipfile.ZipFile(out, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        entries = (
            ("[Content_Types].xml", content_types),
            ("_rels/.rels", root_rels),
            ("xl/workbook.xml", wb_xml),
            ("xl/_rels/workbook.xml.rels", wb_rels),
            ("xl/worksheets/sheet1.xml", sheet_xml),
        )
        for name, body in entries:
            info = zipfile.ZipInfo(name, date_time=_ZIP_DATE)
            info.compress_type = zipfile.ZIP_DEFLATED
            info.create_system = 3
            info.external_attr = 0o100644 << 16
            archive.writestr(info, body)
    return out.getvalue()


# ---------------------------------------------------------------------------
# Header & Row Validation (Exact 18-column standard-ledger-v1)
# ---------------------------------------------------------------------------


def _detect_legacy_header(header):
    if header == LEGACY_CSV_V4_HEADER:
        return "legacy_csv_v4_header", "legacy Rstar CSV v4 header (14 cols); convert with skill first"
    if header == LEGACY_CSV_V1_HEADER:
        return "legacy_csv_v1_header", "legacy CSV v1 header (14 cols); convert with skill first"
    if header == LEGACY_CSV_V2_HEADER:
        return "legacy_csv_v2_header", "legacy CSV v2 header (17 cols); convert with skill first"
    if header == LEGACY_CSV_V3_HEADER:
        return "legacy_csv_v3_header", "legacy CSV v3 header (19 cols); convert with skill first"
    return None, None


_MISSING_ITEM_REF_CODES = frozenset((
    "account_missing",
    "target_account_missing",
    "account_ambiguous",
    "target_account_ambiguous",
    "group_missing",
    "group_ambiguous",
    "category_missing",
    "category_ambiguous",
    "member_missing",
    "member_ambiguous",
))


def build_missing_items(header, rows, ledger_ctx):
    """Inventory missing account/group/category/member/currency names for rows.

    Names, parent groups and referenced row numbers appear only in this explicit
    local inventory; validation errors and receipts never echo them. Rows are
    classified with the same strict validation rules as validate_table: missing
    or ambiguous reference errors feed this inventory, while any other row-level
    error (bad date/amount/enums, foreign snapshot/rate errors, disabled or
    unsupported currency, unknown non-ISO currency) skips the whole row. The
    inventory is deterministic and capped at MAX_MISSING_ITEMS entries.
    """
    if tuple(header) != STANDARD_HEADERS:
        raise LedgerIOError("invalid_header", "header must match the exact 18 standard columns")
    ensure_strict_context_members(ledger_ctx, STANDARD_HEADERS, rows)
    validation = validate_table(STANDARD_HEADERS, rows, ledger_ctx, max_errors=0)
    row_errors = {}
    for error in validation["errors"]:
        row_errors.setdefault(error["row"], []).append(error)
    accounts = ledger_ctx.get("accounts", {})
    members = ledger_ctx.get("members", {})
    groups_by_type = ledger_ctx.get("groups_by_type", {})
    categories_by_type_group = ledger_ctx.get("categories_by_type_group", {})
    strict_refs = bool(ledger_ctx.get("strict_refs"))
    has_accounts = bool(ledger_ctx.get("has_accounts"))
    has_groups = bool(ledger_ctx.get("has_groups"))
    has_members = bool(ledger_ctx.get("has_members"))
    missing = {}

    def add_missing(kind, name, detail_type=0, parent_group_name="", row_num=0, occurrences=1):
        if kind in ("account", "member", "currency"):
            key = (kind, name)
        elif kind == "group":
            key = (kind, name, detail_type)
        else:
            key = (kind, name, detail_type, parent_group_name)
        item = missing.get(key)
        if item is None:
            item = {
                "kind": kind,
                "name": name,
                "detail_type": detail_type,
                "parent_group_name": parent_group_name,
                "rows": set(),
                "ambiguous": occurrences > 1,
                "occurrences": occurrences,
            }
            missing[key] = item
        elif occurrences > item["occurrences"]:
            item["occurrences"] = occurrences
            item["ambiguous"] = occurrences > 1
        if row_num:
            item["rows"].add(row_num)

    def _known_supported_currency(raw):
        info, error_code = _default_currency_info(raw)
        return info is not None and error_code is None

    for row_num, raw_cells in rows:
        if len(raw_cells) != len(STANDARD_HEADERS):
            continue
        errors = row_errors.get(row_num)
        if not errors:
            continue
        cells = [c if i == 12 else c.strip() for i, c in enumerate(raw_cells)]
        currency_str = cells[13]
        eligible = True
        for error in errors:
            code = error.get("code")
            if code in _MISSING_ITEM_REF_CODES:
                continue
            if code == "currency_unknown" and _known_supported_currency(currency_str):
                continue
            eligible = False
            break
        if not eligible:
            continue

        type_info = VALID_TYPES.get(cells[0])
        if type_info is None:
            continue
        detail_type, _is_pre = type_info
        group_name = cells[2]
        category_name = cells[3]
        account_name = cells[5]
        target_account_name = cells[6]
        loan_member = cells[11]

        if strict_refs and has_accounts:
            if account_name != "":
                account_count = accounts.get(account_name, 0)
                if account_count == 0:
                    add_missing("account", account_name, row_num=row_num)
                elif account_count > 1:
                    add_missing("account", account_name, row_num=row_num, occurrences=account_count)
            if detail_type in (2, 3) and target_account_name != "":
                target_count = accounts.get(target_account_name, 0)
                if target_count == 0:
                    add_missing("account", target_account_name, row_num=row_num)
                elif target_count > 1:
                    add_missing(
                        "account",
                        target_account_name,
                        row_num=row_num,
                        occurrences=target_count,
                    )

        if detail_type != 2 and group_name != "" and strict_refs and has_groups:
            group_count = groups_by_type.get(detail_type, {}).get(group_name, 0)
            if group_count == 0:
                add_missing("group", group_name, detail_type=detail_type, row_num=row_num)
            elif group_count > 1:
                add_missing(
                    "group",
                    group_name,
                    detail_type=detail_type,
                    row_num=row_num,
                    occurrences=group_count,
                )
            if category_name != "":
                if group_count == 0:
                    add_missing(
                        "category",
                        category_name,
                        detail_type=detail_type,
                        parent_group_name=group_name,
                        row_num=row_num,
                    )
                elif group_count == 1:
                    category_count = categories_by_type_group.get(
                        (detail_type, group_name), {}
                    ).get(category_name, 0)
                    if category_count == 0:
                        add_missing(
                            "category",
                            category_name,
                            detail_type=detail_type,
                            parent_group_name=group_name,
                            row_num=row_num,
                        )
                    elif category_count > 1:
                        add_missing(
                            "category",
                            category_name,
                            detail_type=detail_type,
                            parent_group_name=group_name,
                            row_num=row_num,
                            occurrences=category_count,
                        )

        if detail_type == 3 and loan_member != "" and strict_refs and has_members:
            member_count = members.get(loan_member, 0)
            if member_count == 0:
                add_missing("member", loan_member, row_num=row_num)
            elif member_count > 1:
                add_missing("member", loan_member, row_num=row_num, occurrences=member_count)

        if currency_str != "":
            _entry, currency_err = _resolve_currency(currency_str, ledger_ctx)
            if currency_err == "currency_unknown" and _known_supported_currency(currency_str):
                add_missing("currency", currency_str, row_num=row_num)

    category_contexts = {}
    existing_category_parents = {}
    for (detail_type, group_name), cats in categories_by_type_group.items():
        for cat_name, count in cats.items():
            if count > 0:
                existing_category_parents.setdefault((detail_type, cat_name), set()).add(group_name)
    for item in missing.values():
        if item["kind"] != "category":
            continue
        category_contexts.setdefault((item["detail_type"], item["name"]), set()).add(
            item["parent_group_name"]
        )
    for item in missing.values():
        if item["kind"] != "category":
            continue
        key = (item["detail_type"], item["name"])
        involved = set(category_contexts.get(key, set()))
        involved.update(existing_category_parents.get(key, set()))
        if len(involved) > 1:
            item["name_conflict"] = True
            item["conflicting_parent_groups"] = sorted(involved)
        else:
            item["name_conflict"] = False
            item["conflicting_parent_groups"] = []

    kind_order = {"account": 0, "group": 1, "category": 2, "member": 3, "currency": 4}

    def create_defaults(kind, detail_type, parent_group_name):
        if kind == "account":
            return {
                "type": 0,
                "icon": "",
                "currency": ledger_ctx["base_code"],
                "opening_balance_cents": 0,
            }
        if kind == "group":
            return {"detail_type": detail_type, "icon": ""}
        if kind == "category":
            return {
                "detail_type": detail_type,
                "parent_group_name": parent_group_name,
                "icon": "",
            }
        if kind == "member":
            return {"is_default": False}
        return None

    all_items = []
    for item in missing.values():
        rows_sorted = sorted(item["rows"])
        kind = item["kind"]
        ambiguous = bool(item.get("ambiguous", False))
        candidates = [item["name"]] * item["occurrences"] if ambiguous else []
        all_items.append({
            "kind": kind,
            "name": item["name"],
            "detail_type": item["detail_type"],
            "parent_group_name": item["parent_group_name"],
            "ambiguous": ambiguous,
            "candidates": candidates,
            "name_conflict": bool(item.get("name_conflict", False)),
            "conflicting_parent_groups": list(item.get("conflicting_parent_groups", [])),
            "suggested_actions": ["map_existing"] if kind == "currency" else ["map_existing", "create"],
            "create_defaults": create_defaults(kind, item["detail_type"], item["parent_group_name"]),
            "reference_count": len(rows_sorted),
            "referenced_rows": rows_sorted[:50],
        })
    all_items.sort(
        key=lambda entry: (
            kind_order[entry["kind"]],
            entry["detail_type"],
            entry["parent_group_name"],
            entry["name"],
        )
    )
    counts = {}
    for entry in all_items:
        counts[entry["kind"]] = counts.get(entry["kind"], 0) + 1
    return {
        "schema": "rstar-missing-items.v1",
        "total_count": len(all_items),
        "counts": counts,
        "missing_items_truncated": len(all_items) > MAX_MISSING_ITEMS,
        "missing_items": all_items[:MAX_MISSING_ITEMS],
    }


def _parse_v2_bx_state(raw):
    if raw == "":
        return 0
    if raw == "待报销":
        return 1
    if raw == "已报销":
        return 2
    return None


def _valid_v2_full_datetime(raw):
    match = V2_FULL_DATETIME_RE.match(raw)
    if match is None:
        return False
    return validate_local_datetime(raw)


def v2_is_reimburse_triggered(detail_type, bx_state, is_reimburse):
    """Return True when v1 export cannot preserve is_reimburse/bx_state.

    Matches ADR-0095: is_reimburse != (exported_bx_state != 0) OR
    (detail_type in transfer/loan AND bx_state != 0).
    """
    if detail_type in (2, 3):
        exported_bx_state = 0
    else:
        exported_bx_state = 1 if bx_state else 0
    if bool(is_reimburse) != (exported_bx_state != 0):
        return True
    return detail_type in (2, 3) and bool(bx_state)


def normalize_v2_row(raw_cells, base_decimals=2):
    """Parse a 29-column v2 row into normalized fields without writing any DB.

    Transfer/loan ordinary rows keep is_reimburse from column 29 (or derive it
    when empty) while their historical residual bx_state is normalized to 0.
    """
    if len(raw_cells) != len(STANDARD_HEADERS_V2):
        raise ValueError("v2 row must contain exactly 29 cells")
    cells = [c if i == 12 else c.strip() for i, c in enumerate(raw_cells)]
    row_type = cells[0]
    detail_type = VALID_TYPES.get(row_type, (None, False))[0]
    role = cells[18]
    bx_state = _parse_v2_bx_state(cells[7])
    if bx_state is None:
        bx_state = 0
    normalized_bx_state = 0 if detail_type in (2, 3) else bx_state
    exported_bx_state = 0 if detail_type in (2, 3) else bx_state
    explicit_token = cells[28]
    if explicit_token == "是":
        explicit = True
    elif explicit_token == "否":
        explicit = False
    else:
        explicit = None
    if explicit is not None:
        is_reimburse = explicit
    else:
        is_reimburse = normalized_bx_state != 0
    if role == "退款子单":
        amount_cents, _err = parse_signed_decimal_cents(cells[4], base_decimals)
    else:
        amount_cents, _err = parse_decimal_cents(cells[4], base_decimals)
    target_cents = None
    if cells[24] != "":
        target_cents, _err = parse_decimal_cents(cells[24], base_decimals)
    return {
        "type": row_type,
        "detail_type": detail_type,
        "row_role": role,
        "row_key": cells[19],
        "parent_key": cells[20],
        "combo_key": cells[21],
        "combo_name": cells[22],
        "loan_role": cells[23],
        "target_amount_cents": target_cents,
        "due_date": cells[25],
        "due_date_ms": cells[25] if cells[25] != "" else None,
        "fee_included": cells[26] == "是",
        "fee_included_token": cells[26],
        "import_key": cells[27],
        "is_reimburse": is_reimburse,
        "is_reimburse_explicit": explicit,
        "bx_state": bx_state,
        "bx_state_normalized": normalized_bx_state,
        "exported_bx_state": exported_bx_state,
        "is_reimburse_triggered": v2_is_reimburse_triggered(
            detail_type, bx_state, is_reimburse
        ),
        "amount_cents": amount_cents,
        "combo_group_id_seed": cells[21],
        "cells": cells,
    }


def parse_v2_rows(rows, base_decimals=2):
    """Parse all 29-column v2 rows into normalized dicts (including row_num)."""
    out = []
    for row_num, raw_cells in rows:
        item = normalize_v2_row(raw_cells, base_decimals=base_decimals)
        item["row_num"] = row_num
        out.append(item)
    return out


def validate_v2_table(header, rows, ledger_ctx, max_errors=DEFAULT_MAX_ERRORS):
    """Validate parsed 29-column standard-ledger-v2 rows against strict context."""
    errors = []

    def add_err(code, row_num, col_name, detail):
        errors.append(make_issue(code, row_num, col_name, detail))

    if tuple(header) != STANDARD_HEADERS_V2:
        add_err("invalid_header", 1, None, "header must match the exact 29 standard-v2 columns")
        return {
            "ok": False,
            "rows": len(rows),
            "total_errors": 1,
            "truncated": False,
            "errors": errors,
        }

    base_code = ledger_ctx["base_code"]
    base_decimals = ledger_ctx["base_decimals"]
    strict_refs = ledger_ctx["strict_refs"]

    records = []
    for row_num, raw_cells in rows:
        rec = {"row_num": row_num, "raw_cells": list(raw_cells), "width_error": False}
        if len(raw_cells) != len(STANDARD_HEADERS_V2):
            rec["width_error"] = True
            records.append(rec)
            continue
        cells = [c if i == 12 else c.strip() for i, c in enumerate(raw_cells)]
        rec["cells"] = cells
        rec["role"] = cells[18]
        rec["row_key"] = cells[19]
        rec["parent_key"] = cells[20]
        rec["combo_key"] = cells[21]
        rec["combo_name"] = cells[22]
        rec["type_token"] = cells[0]
        type_info = VALID_TYPES.get(cells[0])
        rec["detail_type"] = type_info[0] if type_info is not None else None
        rec["is_pre"] = type_info[1] if type_info is not None else False
        rec["key_valid"] = V2_ROW_KEY_RE.match(cells[19]) is not None
        rec["key_first"] = None
        rec["import_key"] = cells[27]
        records.append(rec)

    key_occurrences = {}
    import_occurrences = {}
    for rec in records:
        if rec["width_error"]:
            continue
        if rec["key_valid"]:
            key_occurrences.setdefault(rec["row_key"], []).append(rec)
        if rec["import_key"] != "" and is_valid_h1_import_key(rec["import_key"]):
            import_occurrences.setdefault(rec["import_key"], []).append(rec)
    for occurrences in key_occurrences.values():
        for idx, rec in enumerate(occurrences):
            if idx > 0:
                rec["key_first"] = False
            elif rec["key_first"] is None:
                rec["key_first"] = True
    for occurrences in import_occurrences.values():
        for idx, rec in enumerate(occurrences):
            rec["import_duplicate"] = idx > 0

    key_map = {}
    for key, occurrences in key_occurrences.items():
        if len(occurrences) == 1:
            key_map[key] = occurrences[0]

    refund_parent_keys = set()
    for rec in records:
        if rec["width_error"] or rec.get("role") not in V2_REFUND_ROLES:
            continue
        parent = key_map.get(rec.get("parent_key", ""))
        if parent is not None and parent.get("role") == "普通":
            refund_parent_keys.add(parent["row_key"])

    combo_names_by_key = {}
    combo_first_name = {}
    for rec in records:
        if rec["width_error"] or rec.get("role") != "普通":
            continue
        combo_key = rec.get("combo_key", "")
        combo_name = rec.get("combo_name", "")
        if V2_COMBO_KEY_RE.match(combo_key) is None:
            continue
        if combo_name != "":
            combo_names_by_key.setdefault(combo_key, set()).add(combo_name)
            if combo_key not in combo_first_name:
                combo_first_name[combo_key] = combo_name

    ordinary_rows = []
    for rec in records:
        if not rec["width_error"] and rec.get("role") == "普通":
            ordinary_rows.append((rec["row_num"], rec["raw_cells"][:18]))
    v1_errors_by_row = {}
    if ordinary_rows:
        v1_result = validate_table(STANDARD_HEADERS, ordinary_rows, ledger_ctx, max_errors=0)
        for item in v1_result["errors"]:
            v1_errors_by_row.setdefault(item["row"], []).append(item)

    diff_count_by_parent = {}
    child_abs_by_parent = {}
    parent_cents_by_key = {}
    for rec in records:
        if rec["width_error"] or rec.get("role") != "普通":
            continue
        parent_cents, parent_err = parse_decimal_cents(rec["cells"][4], base_decimals)
        if parent_err is None and is_expense_income_type_token(rec.get("type_token")):
            parent_cents_by_key[rec["row_key"]] = parent_cents

    for rec in records:
        if rec["width_error"] or rec.get("role") not in V2_REFUND_ROLES:
            continue
        parent = key_map.get(rec.get("parent_key", ""))
        if parent is None or parent.get("role") != "普通":
            continue
        if not is_expense_income_type_token(parent.get("type_token")):
            continue
        if not is_expense_income_type_token(rec.get("type_token")):
            continue
        if rec.get("detail_type") != parent.get("detail_type"):
            continue
        if rec.get("role") == "退款差额":
            diff_count_by_parent[parent["row_key"]] = diff_count_by_parent.get(parent["row_key"], 0) + 1
        elif rec.get("role") == "退款子单":
            raw_amount = rec["cells"][4]
            cents, err = parse_signed_decimal_cents(raw_amount, base_decimals)
            if err is not None:
                continue
            if parent.get("detail_type") == 0 and cents <= 0:
                continue
            if parent.get("detail_type") == 1 and cents >= 0:
                continue
            child_abs_by_parent[parent["row_key"]] = (
                child_abs_by_parent.get(parent["row_key"], 0) + abs(cents)
            )

    seen_diff_by_parent = {}
    for rec in records:
        row_num = rec["row_num"]
        if rec["width_error"]:
            add_err(
                "column_count_mismatch",
                row_num,
                None,
                "expected 29 columns, got %d" % len(rec["raw_cells"]),
            )
            continue

        cells = rec["cells"]
        role = rec["role"]
        if not rec["key_valid"]:
            add_err("v2_row_key_invalid", row_num, "行键", "row key must be h2: followed by 64 lowercase hex")
        elif rec.get("key_first") is False:
            add_err("v2_row_key_duplicate", row_num, "行键", "row key is duplicated within this file")

        if role not in V2_ROW_ROLES:
            add_err("v2_row_role_invalid", row_num, "行角色", "row role must be ordinary, refund child, or refund diff")
            continue

        import_key = rec["import_key"]
        if import_key != "":
            if not is_valid_h1_import_key(import_key):
                add_err("v2_import_key_invalid", row_num, "导入键", "import key must be empty or h1: followed by 64 lowercase hex")
            elif rec.get("import_duplicate"):
                add_err("v2_import_key_duplicate", row_num, "导入键", "import key is duplicated within this file")

        type_info = VALID_TYPES.get(cells[0])
        detail_type = type_info[0] if type_info is not None else None

        if role == "普通":
            for item in v1_errors_by_row.get(row_num, []):
                errors.append(item)
            if cells[20] != "":
                add_err("v2_parent_key_invalid", row_num, "父行键", "ordinary row must leave parent key empty")
        else:
            # Refund child/diff base columns; forbidden snapshot/category fields are cleared.
            if type_info is None:
                add_err("invalid_type", row_num, "类型", "unsupported transaction type token")
            elif not is_expense_income_type_token(cells[0]):
                add_err("v2_refund_parent_mismatch", row_num, "类型", "refund row type must be expense or income")
            if not validate_local_datetime(cells[1]):
                add_err("invalid_date", row_num, "日期", "expected valid YYYY-MM-DD HH:MM(:SS)")

            amount_cents = None
            amount_err = None
            if role == "退款子单":
                amount_cents, amount_err = parse_signed_decimal_cents(cells[4], base_decimals)
            else:
                amount_cents, amount_err = parse_decimal_cents(cells[4], base_decimals)
            if amount_err is not None:
                add_err(amount_err, row_num, "金额", "invalid or out-of-range refund amount")
            elif role == "退款子单" and is_expense_income_type_token(cells[0]):
                if detail_type == 0 and amount_cents <= 0:
                    add_err("v2_refund_sign_invalid", row_num, "金额", "expense refund amount must be positive")
                elif detail_type == 1 and amount_cents >= 0:
                    add_err("v2_refund_sign_invalid", row_num, "金额", "income refund amount must be negative")

            account_name = cells[5]
            if account_name == "":
                add_err("account_required", row_num, "账户", "account is required")
            elif strict_refs and ledger_ctx.get("has_accounts"):
                acnt = ledger_ctx["accounts"].get(account_name, 0)
                if acnt == 0:
                    add_err("account_missing", row_num, "账户", "account does not exist in target book")
                elif acnt > 1:
                    add_err("account_ambiguous", row_num, "账户", "account name is duplicated in target book")

            bx_str = cells[7]
            if bx_str not in VALID_REIMBURSE:
                add_err("invalid_reimburse", row_num, "报销", "expected empty, pending, or done token")
            elif bx_str != "" and detail_type in (2, 3):
                add_err("reimburse_not_allowed", row_num, "报销", "transfer and loan rows cannot set reimburse state")
            if cells[8] not in VALID_BOOL_YES:
                add_err("invalid_flag", row_num, "不计收支", "expected empty or yes token")
            if cells[9] not in VALID_BOOL_YES:
                add_err("invalid_flag", row_num, "不计预算", "expected empty or yes token")
            if cells[10] not in VALID_PAID:
                add_err("invalid_paid_state", row_num, "收付状态", "expected empty, unpaid, or paid token")
            elif cells[10] != "":
                add_err("paid_state_not_allowed", row_num, "收付状态", "refund rows must leave paid state empty")
            if "\x00" in cells[12]:
                add_err("invalid_char", row_num, "备注", "remark contains forbidden NUL character")

            for idx, col_name in (
                (2, "大类"),
                (3, "小类"),
                (6, "对方账户"),
                (11, "借贷对方"),
                (13, "币种"),
                (14, "优惠"),
                (15, "手续费"),
                (16, "原币金额"),
                (17, "汇率x1000"),
            ):
                if cells[idx] != "":
                    add_err("v2_refund_field_not_allowed", row_num, col_name, "refund rows must leave this field empty")

            if rec["combo_key"] != "" or rec["combo_name"] != "":
                col_name = "组合组键" if rec["combo_key"] != "" else "组合组名"
                add_err("v2_combo_invalid", row_num, col_name, "refund rows cannot belong to a combo group")

            parent_key = rec["parent_key"]
            if parent_key == "" or V2_ROW_KEY_RE.match(parent_key) is None:
                add_err("v2_parent_key_invalid", row_num, "父行键", "refund row requires an existing ordinary parent row key")
            else:
                parent = key_map.get(parent_key)
                if parent is None or parent.get("role") != "普通" or not is_expense_income_type_token(parent.get("type_token")):
                    add_err("v2_parent_key_invalid", row_num, "父行键", "parent key must reference one ordinary expense or income row")
                elif is_expense_income_type_token(cells[0]) and detail_type != parent.get("detail_type"):
                    add_err("v2_refund_parent_mismatch", row_num, "类型", "refund row type must match its parent row")
                if (
                    parent is not None
                    and parent.get("role") == "普通"
                    and is_expense_income_type_token(parent.get("type_token"))
                    and is_expense_income_type_token(cells[0])
                    and detail_type == parent.get("detail_type")
                    and role == "退款差额"
                ):
                    count = seen_diff_by_parent.get(parent_key, 0) + 1
                    seen_diff_by_parent[parent_key] = count
                    if count > 1:
                        add_err("v2_refund_duplicate_diff", row_num, "行角色", "each parent allows at most one refund diff row")

        # Combo rules for ordinary rows and cross-row checks.
        if role == "普通":
            combo_key = rec["combo_key"]
            combo_name = rec["combo_name"]
            is_refund_parent = rec["row_key"] in refund_parent_keys
            combo_reported = False
            if combo_key != "":
                if V2_COMBO_KEY_RE.match(combo_key) is None:
                    add_err("v2_combo_invalid", row_num, "组合组键", "combo key must be c2: followed by 64 lowercase hex")
                    combo_reported = True
                elif is_refund_parent:
                    add_err("v2_combo_invalid", row_num, "组合组键", "refund parent must not also be a combo group member")
                    combo_reported = True
            if combo_name != "":
                if combo_key == "":
                    add_err("v2_combo_invalid", row_num, "组合组名", "combo name requires a combo key")
                    combo_reported = True
                elif V2_COMBO_KEY_RE.match(combo_key) is not None and combo_key in combo_names_by_key:
                    if len(combo_names_by_key[combo_key]) > 1 and combo_name != combo_first_name.get(combo_key):
                        add_err("v2_combo_invalid", row_num, "组合组名", "combo group names must be consistent for the same combo key")
                        combo_reported = True
            elif is_refund_parent and combo_key != "" and not combo_reported:
                add_err("v2_combo_invalid", row_num, "组合组键", "refund parent must not also be a combo group member")

        # Shared v2 columns.
        loan_role = cells[23]
        if loan_role != "":
            if role != "普通" or detail_type != 3 or loan_role not in V2_LOAN_ROLES:
                add_err("v2_loan_role_invalid", row_num, "借贷方向", "loan direction is only allowed on ordinary loan rows with a standard token")

        target_raw = cells[24]
        if target_raw != "":
            if role != "普通" or detail_type not in (2, 3):
                add_err("v2_target_amount_not_allowed", row_num, "对方金额", "target amount is only allowed on ordinary transfer or loan rows")
            else:
                _target_cents, target_err = parse_decimal_cents(target_raw, base_decimals)
                if target_err is not None:
                    add_err(target_err, row_num, "对方金额", "invalid or out-of-range target amount")

        due_raw = cells[25]
        if due_raw != "":
            if role != "普通" or detail_type != 3:
                add_err("v2_due_date_not_allowed", row_num, "到期还款日", "due date is only allowed on ordinary loan rows")
            elif not _valid_v2_full_datetime(due_raw):
                add_err("invalid_date", row_num, "到期还款日", "due date must be a valid local YYYY-MM-DD HH:MM:SS timestamp")

        fee_included_token = cells[26]
        if fee_included_token not in ("", "是"):
            add_err("v2_fee_included_invalid", row_num, "手续费含金额", "expected empty or yes token")
        elif role != "普通" and fee_included_token != "":
            add_err("v2_fee_included_invalid", row_num, "手续费含金额", "refund rows must leave fee included empty")

        is_reimburse_token = cells[28]
        if role == "普通":
            if is_reimburse_token not in V2_BOOL_TOKENS:
                add_err("v2_is_reimburse_invalid", row_num, "是否报销", "expected empty, yes, or no token")
        else:
            if is_reimburse_token != "":
                add_err("v2_is_reimburse_invalid", row_num, "是否报销", "refund rows must leave is_reimburse empty")

    for parent_key, total_abs in child_abs_by_parent.items():
        parent = key_map.get(parent_key)
        if parent is None or parent_key not in parent_cents_by_key:
            continue
        if total_abs > parent_cents_by_key[parent_key]:
            add_err(
                "v2_refund_over_amount",
                parent["row_num"],
                "金额",
                "total refund child amount exceeds parent amount",
            )

    indexed = list(enumerate(errors))
    indexed.sort(key=lambda pair: (
        1 if pair[1].get("row") is None else 0,
        pair[1].get("row") if isinstance(pair[1].get("row"), int) else 0,
        pair[0],
    ))
    ordered_errors = [item for _idx, item in indexed]
    total_errors = len(ordered_errors)
    truncated = max_errors > 0 and total_errors > max_errors
    out_errors = ordered_errors[:max_errors] if truncated else ordered_errors
    return {
        "ok": total_errors == 0,
        "rows": len(rows),
        "total_errors": total_errors,
        "truncated": truncated,
        "errors": out_errors,
    }


def validate_table(header, rows, ledger_ctx, max_errors=DEFAULT_MAX_ERRORS):
    """Validate parsed header + rows against standard-ledger-v1.

    Returns dict: {"ok": bool, "rows": int, "total_errors": int, "truncated": bool, "errors": [...]}
    """
    errors = []

    def add_err(code, row_num, col_name, detail):
        errors.append(make_issue(code, row_num, col_name, detail))

    if tuple(header) == STANDARD_HEADERS_V2:
        return validate_v2_table(header, rows, ledger_ctx, max_errors=max_errors)

    if header != STANDARD_HEADERS:
        legacy_code, legacy_detail = _detect_legacy_header(header)
        if legacy_code is not None:
            add_err(legacy_code, 1, None, legacy_detail)
        else:
            add_err(
                "invalid_header",
                1,
                None,
                "header must match the exact 18 standard columns",
            )
        return {
            "ok": False,
            "rows": len(rows),
            "total_errors": len(errors),
            "truncated": False,
            "errors": errors,
        }

    base_code = ledger_ctx["base_code"]
    base_decimals = ledger_ctx["base_decimals"]
    strict_refs = ledger_ctx["strict_refs"]

    for row_num, raw_cells in rows:
        if len(raw_cells) != len(STANDARD_HEADERS):
            add_err(
                "column_count_mismatch",
                row_num,
                None,
                "expected 18 columns, got %d" % len(raw_cells),
            )
            continue

        cells = [c if i == 12 else c.strip() for i, c in enumerate(raw_cells)]
        row_type = cells[0]
        dt_str = cells[1]
        group_name = cells[2]
        cat_name = cells[3]
        amount_str = cells[4]
        account_name = cells[5]
        target_account_name = cells[6]
        bx_str = cells[7]
        not_include_str = cells[8]
        budget_exclude_str = cells[9]
        paid_str = cells[10]
        loan_member = cells[11]
        remark = cells[12]
        currency_str = cells[13]
        pref_str = cells[14]
        fee_str = cells[15]
        orig_str = cells[16]
        rate_str = cells[17]

        # 1) 类型
        type_info = VALID_TYPES.get(row_type)
        if type_info is None:
            add_err("invalid_type", row_num, "类型", "unsupported transaction type token")
            continue
        detail_type, is_pre = type_info

        # 2) 日期
        if not validate_local_datetime(dt_str):
            add_err("invalid_date", row_num, "日期", "expected valid YYYY-MM-DD HH:MM(:SS)")

        # 3) 大类 / 4) 小类
        if detail_type == 2:  # 转账
            if group_name != "":
                add_err("group_not_allowed", row_num, "大类", "transfer row must leave group empty")
            if cat_name != "":
                add_err("category_not_allowed", row_num, "小类", "transfer row must leave category empty")
        else:
            if group_name == "":
                add_err("group_required", row_num, "大类", "group is required for non-transfer row")
            elif strict_refs and ledger_ctx.get("has_groups"):
                g_counts = ledger_ctx["groups_by_type"].get(detail_type, {})
                cnt = g_counts.get(group_name, 0)
                if cnt == 0:
                    add_err("group_missing", row_num, "大类", "group does not exist in target book for this type")
                elif cnt > 1:
                    add_err("group_ambiguous", row_num, "大类", "group name is duplicated in target book")

            if cat_name != "":
                if group_name == "":
                    add_err("category_without_group", row_num, "小类", "category requires non-empty group")
                elif strict_refs and ledger_ctx.get("has_groups"):
                    g_counts = ledger_ctx["groups_by_type"].get(detail_type, {})
                    if g_counts.get(group_name, 0) == 1:
                        c_counts = ledger_ctx["categories_by_type_group"].get((detail_type, group_name), {})
                        ccnt = c_counts.get(cat_name, 0)
                        if ccnt == 0:
                            add_err("category_missing", row_num, "小类", "category does not exist under this group")
                        elif ccnt > 1:
                            add_err("category_ambiguous", row_num, "小类", "category name is duplicated under this group")

        # 5) 金额 (authoritative book base amount_cents)
        base_cents, base_err = parse_decimal_cents(amount_str, base_decimals)
        if base_err is not None:
            add_err(base_err, row_num, "金额", "invalid or out-of-range base currency amount")

        # 6) 账户
        if account_name == "":
            add_err("account_required", row_num, "账户", "account is required")
        elif strict_refs and ledger_ctx.get("has_accounts"):
            acnt = ledger_ctx["accounts"].get(account_name, 0)
            if acnt == 0:
                add_err("account_missing", row_num, "账户", "account does not exist in target book")
            elif acnt > 1:
                add_err("account_ambiguous", row_num, "账户", "account name is duplicated in target book")

        # 7) 对方账户
        if detail_type == 2:  # 转账
            if target_account_name == "":
                add_err("target_account_required", row_num, "对方账户", "transfer row requires target account")
            elif account_name != "" and target_account_name == account_name:
                add_err("target_account_same", row_num, "对方账户", "transfer target account must differ from account")
            elif strict_refs and ledger_ctx.get("has_accounts"):
                tcnt = ledger_ctx["accounts"].get(target_account_name, 0)
                if tcnt == 0:
                    add_err("target_account_missing", row_num, "对方账户", "target account does not exist in target book")
                elif tcnt > 1:
                    add_err("target_account_ambiguous", row_num, "对方账户", "target account name is duplicated in target book")
        elif detail_type == 3:  # 借贷
            if target_account_name != "" and strict_refs and ledger_ctx.get("has_accounts"):
                tcnt = ledger_ctx["accounts"].get(target_account_name, 0)
                if tcnt == 0:
                    add_err("target_account_missing", row_num, "对方账户", "target account does not exist in target book")
                elif tcnt > 1:
                    add_err("target_account_ambiguous", row_num, "对方账户", "target account name is duplicated in target book")
        else:
            if target_account_name != "":
                add_err("target_account_not_allowed", row_num, "对方账户", "target account must be empty for this type")

        # 8) 报销 (compat: allow on 支出/收入/应付款/应收款, forbid on 转账/借贷)
        if bx_str not in VALID_REIMBURSE:
            add_err("invalid_reimburse", row_num, "报销", "expected empty, pending, or done token")
        elif bx_str != "" and detail_type in (2, 3):
            add_err("reimburse_not_allowed", row_num, "报销", "transfer and loan rows cannot set reimburse state")

        # 9) 不计收支
        if not_include_str not in VALID_BOOL_YES:
            add_err("invalid_flag", row_num, "不计收支", "expected empty or yes token")

        # 10) 不计预算
        if budget_exclude_str not in VALID_BOOL_YES:
            add_err("invalid_flag", row_num, "不计预算", "expected empty or yes token")

        # 11) 收付状态 (only 应付款/应收款)
        if paid_str not in VALID_PAID:
            add_err("invalid_paid_state", row_num, "收付状态", "expected empty, unpaid, or paid token")
        elif paid_str != "" and not is_pre:
            add_err("paid_state_not_allowed", row_num, "收付状态", "paid state is only allowed on payable/receivable rows")

        # 12) 借贷对方 (only 借贷)
        if loan_member != "":
            if detail_type != 3:
                add_err("loan_member_not_allowed", row_num, "借贷对方", "counterparty member is only allowed on loan rows")
            elif strict_refs and ledger_ctx.get("has_members"):
                mcnt = ledger_ctx["members"].get(loan_member, 0)
                if mcnt == 0:
                    add_err("member_missing", row_num, "借贷对方", "member does not exist in target book")
                elif mcnt > 1:
                    add_err("member_ambiguous", row_num, "借贷对方", "member name is duplicated in target book")

        # 13) 备注
        if "\x00" in remark:
            add_err("invalid_char", row_num, "备注", "remark contains forbidden NUL character")

        # 15) 优惠 (strictly ADR-0088: only 支出/收入)
        if pref_str != "":
            if is_pre or detail_type not in (0, 1):
                add_err("preferential_not_allowed", row_num, "优惠", "preferential is only allowed on expense or income rows")
            else:
                _p_cents, p_err = parse_decimal_cents(pref_str, base_decimals)
                if p_err is not None:
                    add_err(p_err, row_num, "优惠", "invalid or out-of-range preferential amount")

        # 16) 手续费 (strictly ADR-0088: only 支出/转账)
        if fee_str != "":
            if is_pre or detail_type not in (0, 2):
                add_err("fee_not_allowed", row_num, "手续费", "fee is only allowed on expense or transfer rows")
            else:
                _f_cents, f_err = parse_decimal_cents(fee_str, base_decimals)
                if f_err is not None:
                    add_err(f_err, row_num, "手续费", "invalid or out-of-range fee amount")

        # 14) 币种 / 17) 原币金额 / 18) 汇率x1000
        resolved_cur = None
        cur_ok = True
        if currency_str != "":
            resolved_cur, cur_err = _resolve_currency(currency_str, ledger_ctx)
            if cur_err is not None:
                add_err(cur_err, row_num, "币种", "currency is unknown, disabled, or has unsupported decimals")
                cur_ok = False

        is_snapshot = (
            (resolved_cur is not None and resolved_cur["code"] != base_code)
            or orig_str != ""
            or rate_str != ""
        )

        if not is_snapshot:
            # Normal row: cols 17 & 18 are guaranteed empty here.
            continue

        # Foreign currency snapshot validation (ADR-0077 §12 / ADR-0088 §2 col 18).
        if not cur_ok:
            continue
        if resolved_cur is None or resolved_cur["code"] == base_code:
            add_err(
                "foreign_row_invalid",
                row_num,
                "币种",
                "snapshot row requires a non-base currency code",
            )
            continue
        if orig_str == "":
            add_err("orig_amount_required", row_num, "原币金额", "snapshot row requires original currency amount")
        if rate_str == "":
            add_err("rate_required", row_num, "汇率x1000", "snapshot row requires rate_x1000 integer")
        if orig_str == "" or rate_str == "":
            continue

        orig_cents, orig_err = parse_decimal_cents(orig_str, resolved_cur["decimals"])
        if orig_err is not None:
            add_err(orig_err, row_num, "原币金额", "invalid or out-of-range original currency amount")
        rate_x1000, rate_err = parse_rate_x1000(rate_str)
        if rate_err is not None:
            add_err(rate_err, row_num, "汇率x1000", "rate_x1000 must be an integer in 0..10000000")

        if orig_err is not None or rate_err is not None or base_cents is None:
            continue

        if orig_cents == 0:
            if base_cents != 0:
                add_err(
                    "foreign_row_invalid",
                    row_num,
                    "金额",
                    "base amount must be zero when original currency amount is zero",
                )
            else:
                rate_e8 = rate_x1000 * 100_000 if rate_x1000 > 0 else 100_000_000
                if not (1 <= rate_e8 <= MAX_RATE_E8):
                    add_err("rate_invalid", row_num, "汇率x1000", "derived rate_e8 out of bounds")
        elif base_cents == 0:
            add_err(
                "rate_underflow",
                row_num,
                "汇率x1000",
                "original amount is positive while base amount is zero",
            )
        else:
            diff_milli = abs(base_cents * 1000 - orig_cents * rate_x1000)
            tol_cents = 100 if base_decimals == 0 else 1
            lhs = diff_milli * 1_000_000
            rhs = orig_cents * 500_005 + tol_cents * 1_000_000_000
            if lhs > rhs:
                add_err(
                    "rate_mismatch",
                    row_num,
                    "汇率x1000",
                    "base amount, original amount, and rate_x1000 exceed tolerance",
                )
            else:
                rate_e8 = round_div_half_up_pos(base_cents * 100_000_000, orig_cents)
                if not (1 <= rate_e8 <= MAX_RATE_E8):
                    add_err("rate_mismatch", row_num, "汇率x1000", "derived rate_e8 out of bounds")

    total_errors = len(errors)
    truncated = max_errors > 0 and total_errors > max_errors
    out_errors = errors[:max_errors] if truncated else errors
    return {
        "ok": total_errors == 0,
        "rows": len(rows),
        "total_errors": total_errors,
        "truncated": truncated,
        "errors": out_errors,
    }


def detect_format(path):
    lower = path.lower()
    if lower.endswith(".csv"):
        return "csv"
    if lower.endswith(".xlsx"):
        return "xlsx"
    return None


def read_tabular_file_ex(path):
    """Read a CSV or XLSX file read-only into (fmt, version, header, rows, legacy_flag)."""
    fmt = detect_format(path)
    if fmt is None:
        raise LedgerIOError("unsupported_extension", "input must be a .csv or .xlsx file")
    if not os.path.isfile(path):
        raise LedgerIOError("file_not_found", "input file does not exist")
    try:
        cap = MAX_CSV_BYTES if fmt == "csv" else MAX_XLSX_ZIP_BYTES
        with open(path, "rb") as handle:
            data = handle.read(cap + 1)
    except OSError:
        raise LedgerIOError("file_unreadable", "input file cannot be read")
    if len(data) > cap:
        raise LedgerIOError("file_too_large", "input file exceeds maximum size limit")
    if fmt == "csv":
        version, header, rows = read_csv_bytes_ex(data)
        return "csv", version, header, rows, False
    _sheet_name, version, header, rows, legacy_flag = read_xlsx_bytes_ex(data)
    return "xlsx", version, header, rows, legacy_flag


def read_tabular_file(path):
    """Read a CSV or XLSX file strictly read-only into (fmt, header, rows, legacy_flag)."""
    fmt, _version, header, rows, legacy_flag = read_tabular_file_ex(path)
    return fmt, header, rows, legacy_flag


# ---------------------------------------------------------------------------
# photo-package-v1 Shared Helpers
# ---------------------------------------------------------------------------


def validate_photo_relpath(raw, require_photos_prefix=False):
    """Validate a photo-package relative path; never echoes the raw value."""
    if not isinstance(raw, str):
        return False, "path must be a string"
    if raw == "" or len(raw) > PHOTO_MAX_PATH_CHARS:
        return False, "path is empty or exceeds 200 characters"
    for ch in raw:
        code = ord(ch)
        if code < 32 or code == 127 or ch == "\\":
            return False, "path contains forbidden characters"
    if raw.startswith("/"):
        return False, "path must be relative"
    if len(raw) >= 2 and raw[1] == ":" and (("a" <= raw[0].lower() <= "z")):
        return False, "path must not contain a drive prefix"
    parts = raw.split("/")
    if len(parts) > PHOTO_MAX_PATH_DEPTH:
        return False, "path exceeds maximum depth"
    for seg in parts:
        if seg == "" or seg == "." or seg == "..":
            return False, "path contains an empty or dot segment"
    if require_photos_prefix and (parts[0] != "photos" or len(parts) < 2):
        return False, "path must be under photos/"
    return True, ""


def detect_photo_magic(data):
    """Detect JPEG/PNG/WebP by magic bytes; returns jpg/png/webp or None."""
    if data.startswith(b"\xff\xd8\xff"):
        return "jpg"
    if data.startswith(b"\x89PNG\r\n\x1a\n"):
        return "png"
    if len(data) >= 12 and data[0:4] == b"RIFF" and data[8:12] == b"WEBP":
        return "webp"
    return None


def photo_ext_from_name(path):
    """Return the allowed canonical extension from a path, or None."""
    name = path.rsplit("/", 1)[-1]
    if "." not in name:
        return None
    suffix = name.rsplit(".", 1)[1].lower()
    return PHOTO_ALLOWED_EXTENSIONS.get(suffix)


def match_photo_format(path, data):
    """Require matching allowed extension and magic; returns canonical ext or None."""
    ext = photo_ext_from_name(path)
    magic = detect_photo_magic(data)
    if ext is None or magic is None or ext != magic:
        return None
    return ext


def strict_json_loads_bytes(raw, max_bytes=PHOTO_MAX_MANIFEST_BYTES):
    """Parse strict UTF-8 JSON: bounded, no duplicate keys, no NaN/Infinity."""
    if len(raw) > max_bytes:
        raise ValueError("json_too_large")
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        raise ValueError("invalid_utf8")

    def _pairs(items):
        obj = {}
        for key, value in items:
            if key in obj:
                raise ValueError("duplicate_key")
            obj[key] = value
        return obj

    def _reject_constant(_token):
        raise ValueError("invalid_constant")

    try:
        return json.loads(
            text,
            object_pairs_hook=_pairs,
            parse_constant=_reject_constant,
        )
    except (ValueError, TypeError, RecursionError):
        raise ValueError("invalid_json")


def is_strict_int(value):
    """True for JSON/Python integers excluding bool."""
    return isinstance(value, int) and not isinstance(value, bool)


def classify_img_json(raw):
    """Classify a details.img_json value using the frozen photo-package rules.

    NULL/empty/''/no refs/{"s":[]} mean no photo. Valid relative keys count as
    existing photos; malformed JSON or a bad element marks the record invalid.
    """
    result = {
        "empty": True,
        "valid_keys": [],
        "has_valid": False,
        "has_invalid": False,
        "whole_corrupt": False,
    }
    if raw is None:
        return result
    if isinstance(raw, bytes):
        try:
            raw = raw.decode("utf-8")
        except UnicodeDecodeError:
            result["empty"] = False
            result["has_invalid"] = True
            result["whole_corrupt"] = True
            return result
    if not isinstance(raw, str):
        result["empty"] = False
        result["has_invalid"] = True
        result["whole_corrupt"] = True
        return result
    if raw.strip() == "":
        return result
    result["empty"] = False
    try:
        obj = json.loads(raw)
    except (ValueError, TypeError):
        result["has_invalid"] = True
        result["whole_corrupt"] = True
        return result
    if not isinstance(obj, dict) or not isinstance(obj.get("s"), list):
        result["has_invalid"] = True
        result["whole_corrupt"] = True
        return result
    for item in obj.get("s"):
        if isinstance(item, str):
            ok, _detail = validate_photo_relpath(item, require_photos_prefix=False)
            if ok:
                result["valid_keys"].append(item)
                continue
        result["has_invalid"] = True
    result["has_valid"] = len(result["valid_keys"]) > 0
    result["empty"] = not result["has_valid"] and not result["has_invalid"]
    return result


def _strip_jpeg_metadata(data):
    if len(data) < 4 or not data.startswith(b"\xff\xd8"):
        raise LedgerIOError("strip_metadata_failed", "JPEG structure cannot be parsed safely")
    out = bytearray(data[:2])
    index = 2
    length = len(data)
    while index < length:
        if data[index] != 0xFF:
            raise LedgerIOError("strip_metadata_failed", "JPEG segment marker is malformed")
        while index < length and data[index] == 0xFF:
            index += 1
        if index >= length:
            raise LedgerIOError("strip_metadata_failed", "JPEG segment is truncated")
        marker = data[index]
        index += 1
        if marker == 0xD9:
            out.extend((0xFF, marker))
            return bytes(out)
        if marker == 0xD8 or marker == 0x01 or (0xD0 <= marker <= 0xD7):
            out.extend((0xFF, marker))
            continue
        if index + 2 > length:
            raise LedgerIOError("strip_metadata_failed", "JPEG segment length is missing")
        seg_len = (data[index] << 8) | data[index + 1]
        if seg_len < 2 or index + seg_len > length:
            raise LedgerIOError("strip_metadata_failed", "JPEG segment length is invalid")
        payload_start = index + 2
        payload_end = index + seg_len
        payload = data[payload_start:payload_end]
        if marker == 0xE1 and (
            payload.startswith(b"Exif\x00\x00")
            or payload.startswith(b"http://ns.adobe.com/xap/1.0/\x00")
        ):
            index = payload_end
            continue
        out.append(0xFF)
        out.append(marker)
        out.extend(data[index:payload_end])
        index = payload_end
        if marker == 0xDA:
            out.extend(data[index:])
            return bytes(out)
    raise LedgerIOError("strip_metadata_failed", "JPEG has no end marker")


def _strip_png_metadata(data):
    signature = b"\x89PNG\r\n\x1a\n"
    if not data.startswith(signature):
        raise LedgerIOError("strip_metadata_failed", "PNG structure cannot be parsed safely")
    out = bytearray(signature)
    index = len(signature)
    length = len(data)
    seen_end = False
    while index < length:
        if index + 12 > length:
            raise LedgerIOError("strip_metadata_failed", "PNG chunk is truncated")
        chunk_len = struct.unpack(">I", data[index:index + 4])[0]
        chunk_end = index + 12 + chunk_len
        if chunk_end > length:
            raise LedgerIOError("strip_metadata_failed", "PNG chunk length is invalid")
        chunk_type = data[index + 4:index + 8]
        payload = data[index + 8:index + 8 + chunk_len]
        stored_crc = data[index + 8 + chunk_len:chunk_end]
        expected_crc = struct.pack(">I", zlib.crc32(chunk_type + payload) & 0xFFFFFFFF)
        if stored_crc != expected_crc:
            raise LedgerIOError("strip_metadata_failed", "PNG chunk CRC mismatch")
        raw_chunk = data[index:chunk_end]
        index = chunk_end
        if chunk_type != b"eXIf":
            out.extend(raw_chunk)
        if chunk_type == b"IEND":
            seen_end = True
            break
    if not seen_end:
        raise LedgerIOError("strip_metadata_failed", "PNG has no IEND chunk")
    return bytes(out)


def _strip_webp_metadata(data):
    if len(data) < 12 or data[0:4] != b"RIFF" or data[8:12] != b"WEBP":
        raise LedgerIOError("strip_metadata_failed", "WebP structure cannot be parsed safely")
    chunks = []
    index = 12
    length = len(data)
    while index < length:
        if index + 8 > length:
            raise LedgerIOError("strip_metadata_failed", "WebP chunk is truncated")
        fourcc = data[index:index + 4]
        chunk_len = struct.unpack("<I", data[index + 4:index + 8])[0]
        padded_len = chunk_len + (chunk_len & 1)
        chunk_end = index + 8 + padded_len
        if chunk_end > length:
            raise LedgerIOError("strip_metadata_failed", "WebP chunk length is invalid")
        payload = bytearray(data[index + 8:index + 8 + chunk_len])
        index = chunk_end
        if fourcc == b"VP8X" and len(payload) >= 1:
            payload[0] = payload[0] & 0xF3
        if fourcc in (b"EXIF", b"XMP "):
            continue
        chunks.append((fourcc, bytes(payload)))
    body = bytearray(b"WEBP")
    for fourcc, payload in chunks:
        body.extend(fourcc)
        body.extend(struct.pack("<I", len(payload)))
        body.extend(payload)
        if len(payload) & 1:
            body.append(0)
    return b"RIFF" + struct.pack("<I", len(body)) + bytes(body)


def strip_photo_metadata(data, fmt):
    """Return a copy with JPEG EXIF/XMP, PNG eXIf, WebP EXIF/XMP removed."""
    if fmt == "jpg":
        return _strip_jpeg_metadata(data)
    if fmt == "png":
        return _strip_png_metadata(data)
    if fmt == "webp":
        return _strip_webp_metadata(data)
    raise LedgerIOError("unsupported_photo_format", "metadata stripping supports JPEG/PNG/WebP only")


def parse_skill_frontmatter_version(text):
    """Read SKILL.md frontmatter version; tolerate CRLF, BOM and quotes."""
    if not text:
        return None
    if text.startswith("\ufeff"):
        text = text[1:]
    normalized = text.replace("\r\n", "\n").replace("\r", "\n")
    lines = normalized.split("\n")
    if not lines or lines[0].strip() != "---":
        return None
    for line in lines[1:]:
        if line.strip() == "---":
            break
        if ":" not in line:
            continue
        key, raw = line.split(":", 1)
        if key.strip() != "version":
            continue
        value = raw.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in ('"', "'"):
            value = value[1:-1].strip()
        return value or None
    return None


def read_skill_version():
    skill_dir = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    path = os.path.join(skill_dir, "VERSION")
    try:
        with open(path, "r", encoding="utf-8") as handle:
            text = handle.read().strip()
    except (OSError, UnicodeDecodeError):
        text = ""
    if text:
        return text
    try:
        with open(os.path.join(skill_dir, "SKILL.md"), "r", encoding="utf-8") as handle:
            skill_md = handle.read()
    except (OSError, UnicodeDecodeError):
        skill_md = ""
    version = parse_skill_frontmatter_version(skill_md)
    if version:
        return version
    return BUILTIN_SKILL_VERSION


def ensure_receipts_readme(receipt_dir):
    os.makedirs(receipt_dir, exist_ok=True)
    path = os.path.join(receipt_dir, "README")
    if not os.path.exists(path):
        with open(path, "wb") as handle:
            handle.write(RECEIPTS_README_TEXT.encode("utf-8"))


def write_sidecar_receipt(receipt_dir, command, output_path, extra_fields=()):
    """Write a deterministic sidecar receipt without modifying the output bytes."""
    try:
        with open(output_path, "rb") as handle:
            data = handle.read()
    except OSError:
        raise LedgerIOError("file_unreadable", "output artifact cannot be read for receipt")
    digest = hashlib.sha256(data).hexdigest()
    payload = {
        "schema": "rstar-artifact-receipt.v1",
        "tool_version": read_skill_version(),
        "command": command,
        "verdict": "ok",
        "mode": "strict_context",
        "delivery": "final",
        "output_sha256": digest,
    }
    for key, value in extra_fields:
        payload[key] = value
    raw = (json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8")
    ensure_receipts_readme(receipt_dir)
    run_dir = os.path.join(receipt_dir, command + "-" + digest[:16])
    os.makedirs(run_dir, exist_ok=True)
    target = os.path.join(run_dir, "rstar-artifact-receipt.v1.json")
    tmp_path = target + ".part"
    try:
        with open(tmp_path, "wb") as handle:
            handle.write(raw)
        os.replace(tmp_path, target)
    finally:
        if os.path.exists(tmp_path):
            try:
                os.remove(tmp_path)
            except OSError:
                pass
    return digest


def write_photo_zip_entries(zip_path, entries):
    """Write deterministic ZIP entries: (name, bytes, is_photo) tuples."""
    with zipfile.ZipFile(zip_path, "w") as archive:
        for name, data, is_photo in entries:
            info = zipfile.ZipInfo(name, date_time=_ZIP_DATE)
            info.compress_type = zipfile.ZIP_STORED if is_photo else zipfile.ZIP_DEFLATED
            info.create_system = 3
            info.external_attr = 0o100644 << 16
            archive.writestr(info, data)


def read_photo_mapping_bytes(data):
    """Read the fixed 3-column mapping CSV; returns rows as 3-cell string lists."""
    if len(data) > MAX_CSV_BYTES:
        raise LedgerIOError("file_too_large", "mapping CSV exceeds maximum size limit")
    if b"\x00" in data:
        raise LedgerIOError("invalid_char", "mapping CSV contains forbidden NUL byte")
    try:
        text = data.decode("utf-8-sig")
    except UnicodeDecodeError:
        raise LedgerIOError("invalid_utf8", "mapping CSV is not valid UTF-8")
    reader = csv.reader(io.StringIO(text, newline=""), delimiter=",", quotechar='"', strict=True)
    header = None
    rows = []
    try:
        for cells in reader:
            if not cells or all(cell == "" for cell in cells):
                continue
            if header is None:
                header = tuple(cells)
                if header != PHOTO_BINDING_HEADERS:
                    raise LedgerIOError("invalid_header", "mapping header must be 数据行号,图片路径,顺序")
                continue
            if len(cells) != 3:
                raise LedgerIOError("invalid_row", "mapping row must have exactly 3 columns")
            rows.append(list(cells))
            if len(rows) > MAX_DATA_ROWS:
                raise LedgerIOError("too_many_rows", "mapping CSV exceeds 50000 rows")
    except csv.Error:
        raise LedgerIOError("invalid_csv", "mapping CSV has malformed quoting or structure")
    if header is None:
        raise LedgerIOError("empty_file", "mapping CSV has no header row")
    return rows


def read_photo_mapping_file(path):
    """Read a mapping CSV file strictly read-only (bounded)."""
    try:
        with open(path, "rb") as handle:
            data = handle.read(MAX_CSV_BYTES + 1)
    except OSError:
        raise LedgerIOError("file_unreadable", "mapping CSV cannot be read")
    if len(data) > MAX_CSV_BYTES:
        raise LedgerIOError("file_too_large", "mapping CSV exceeds maximum size limit")
    return read_photo_mapping_bytes(data)
