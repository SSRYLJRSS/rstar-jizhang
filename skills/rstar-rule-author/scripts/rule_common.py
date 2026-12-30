# Shared strict-JSON, validation and simulation engine for Rstar rule pack v1.
#
# Pure Python 3.8+ standard library.  No network, no subprocess, no eval/exec,
# no datetime, no locale, no third-party packages.  The strict JSON parser uses
# an explicit stack (never recursion) so hostile nesting cannot exhaust the
# Python stack.  Semantics mirror docs/rules/rule-pack-v1.md and the Rust/Dart
# implementations; this file is the single implementation shared by the CLI
# tools and copied verbatim into the packaged skill.

import hashlib

MAX_JSON_BYTES = 1024 * 1024
MAX_FIXTURE_BYTES = 2 * 1024 * 1024
MAX_DEPTH = 32
MAX_STRING_BYTES = 4096
MAX_COLLECTION_LEN = 2000
MAX_NUMBER_TOKEN_BYTES = 64
MAX_RULES_PER_PACK = 200
MAX_APPS_PER_PACK = 50
MAX_UNIQUE_PKGS_PER_PACK = 100
MAX_STRING_CHARS = 512
ENGINE_V1 = 1

I64_MIN = -(1 << 63)
I64_MAX = (1 << 63) - 1
U32_MAX = 4294967295

_ASCII_WS = "\t\n\x0b\x0c\r "
BOM_CHAR = chr(0xFEFF)


class JsonParseError(Exception):
    """Internal strict JSON error; code is an internal diagnostic token."""

    def __init__(self, code):
        Exception.__init__(self, code)
        self.code = code


class RuleError(Exception):
    """Stable validation/parsing error with optional field path."""

    def __init__(self, code, field=None, detail=""):
        Exception.__init__(self, code)
        self.code = code
        self.field = field
        self.detail = detail


def public_code(code):
    if code in ("file_too_large", "zip_unsupported", "invalid_utf8", "json5_unsupported"):
        return code
    return "invalid_json"


def parse_error_detail(code):
    if code == "file_too_large":
        return "input exceeds size limit"
    if code == "zip_unsupported":
        return "compressed input is not supported"
    if code == "invalid_utf8":
        return "input is not valid UTF-8"
    if code == "json5_unsupported":
        return "JSON5 syntax is not supported"
    if code in ("json_too_deep", "json_too_long", "unsupported_number"):
        return code
    return "strict JSON syntax error"


# ---------------------------------------------------------------------------
# JSON AST helpers
# ---------------------------------------------------------------------------


class JNum(object):
    """JSON number kept as its raw decimal token."""

    __slots__ = ("raw",)

    def __init__(self, raw):
        self.raw = raw

    def __repr__(self):
        return "JNum(%r)" % (self.raw,)


def jstr(value):
    return value if isinstance(value, str) else None


def jbool(value):
    return value if isinstance(value, bool) else None


def jarray(value):
    return value if isinstance(value, list) else None


def jobject(value):
    return value if isinstance(value, dict) else None


def _math_i64(raw):
    if "." in raw:
        int_part, frac = raw.split(".", 1)
        if frac == "" or any(ch != "0" for ch in frac):
            return None
    else:
        int_part = raw
    if len(int_part) > 64:
        return None
    try:
        value = int(int_part, 10)
    except ValueError:
        return None
    if value < I64_MIN or value > I64_MAX:
        return None
    return value


def ji64(value):
    if isinstance(value, JNum):
        return _math_i64(value.raw)
    return None


def is_math_integer(value):
    if not isinstance(value, JNum):
        return False
    if "." in value.raw:
        frac = value.raw.split(".", 1)[1]
        return frac != "" and all(ch == "0" for ch in frac)
    return True


# ---------------------------------------------------------------------------
# Strict JSON parser (iterative, explicit stack)
# ---------------------------------------------------------------------------


def _skip_ws_bytes(data, pos, length):
    while pos < length and data[pos] in (0x20, 0x09, 0x0A, 0x0D):
        pos += 1
    return pos


def has_json5_syntax(text):
    """String-aware JSON5 syntax probe; mirrors Rust v1json::has_json5_syntax."""
    data = text.encode("utf-8")
    n = len(data)
    i = 0
    stack = []  # True = object
    EXPECT_VALUE = 0
    EXPECT_KEY = 1
    EXPECT_COLON = 2
    EXPECT_COMMA = 3
    expect = EXPECT_VALUE
    comma_pending = False

    while i < n:
        c = data[i]
        if c in (0x20, 0x09, 0x0A, 0x0D):
            i += 1
            continue
        if c == 0x2F and i + 1 < n and data[i + 1] in (0x2F, 0x2A):
            return True
        if c == 0x22 or c == 0x27:
            if c == 0x27:
                return True
            i += 1
            closed = False
            while i < n:
                ch = data[i]
                if ch == 0x5C:
                    if i + 1 < n:
                        i += 2
                    else:
                        i += 1
                    continue
                if ch == 0x22:
                    i += 1
                    closed = True
                    break
                if ch == 0x0A or ch == 0x0D:
                    break
                i += 1
            if closed:
                in_key_position = expect == EXPECT_KEY and (stack[-1] if stack else False)
                if in_key_position:
                    expect = EXPECT_COLON
                elif not stack:
                    expect = EXPECT_VALUE
                else:
                    expect = EXPECT_COMMA
                comma_pending = False
            continue
        if c == 0x7B:
            stack.append(True)
            expect = EXPECT_KEY
            comma_pending = False
            i += 1
            continue
        if c == 0x5B:
            stack.append(False)
            expect = EXPECT_VALUE
            comma_pending = False
            i += 1
            continue
        if c == 0x7D or c == 0x5D:
            if comma_pending:
                return True
            if stack:
                stack.pop()
            expect = EXPECT_VALUE if not stack else EXPECT_COMMA
            comma_pending = False
            i += 1
            continue
        if c == 0x2C:
            comma_pending = True
            in_object = stack[-1] if stack else False
            expect = EXPECT_KEY if in_object else EXPECT_VALUE
            i += 1
            continue
        if c == 0x3A:
            expect = EXPECT_VALUE
            comma_pending = False
            i += 1
            continue
        if c == 0x2D or (0x30 <= c <= 0x39):
            start = i
            i += 1
            while i < n:
                ch = data[i]
                if (
                    ch in (0x20, 0x09, 0x0A, 0x0D)
                    or ch in (0x2C, 0x7D, 0x5D, 0x2F, 0x3A, 0x7B, 0x5B, 0x22, 0x27)
                ):
                    break
                i += 1
            if i == start:
                i += 1
                continue
            in_key_position = expect == EXPECT_KEY and (stack[-1] if stack else False)
            if in_key_position and _next_non_ws_is_colon(data, i, n):
                return True
            expect = EXPECT_VALUE if not stack else EXPECT_COMMA
            comma_pending = False
            continue
        start = i
        i += 1
        while i < n:
            ch = data[i]
            if (
                ch in (0x20, 0x09, 0x0A, 0x0D)
                or ch in (0x2C, 0x7D, 0x5D, 0x2F, 0x3A, 0x7B, 0x5B, 0x22, 0x27)
            ):
                break
            i += 1
        if i == start:
            i += 1
            continue
        in_key_position = expect == EXPECT_KEY and (stack[-1] if stack else False)
        if in_key_position and _next_non_ws_is_colon(data, i, n):
            return True
        expect = EXPECT_VALUE if not stack else EXPECT_COMMA
        comma_pending = False
    return False


def _next_non_ws_is_colon(data, pos, length):
    pos = _skip_ws_bytes(data, pos, length)
    return pos < length and data[pos] == 0x3A


class _Parser(object):
    __slots__ = ("data", "n", "pos", "max_string_bytes")

    def __init__(self, data, max_string_bytes):
        self.data = data
        self.n = len(data)
        self.pos = 0
        self.max_string_bytes = max_string_bytes

    def err(self, code="invalid_json"):
        raise JsonParseError(code)

    def skip_ws(self):
        while self.pos < self.n and self.data[self.pos] in (0x20, 0x09, 0x0A, 0x0D):
            self.pos += 1

    def peek(self):
        if self.pos < self.n:
            return self.data[self.pos]
        return None

    def parse_string(self):
        if self.peek() != 0x22:
            self.err()
        self.pos += 1
        out = bytearray()
        limit = self.max_string_bytes
        while True:
            if self.pos >= self.n:
                self.err()
            b = self.data[self.pos]
            if b == 0x22:
                self.pos += 1
                if len(out) > limit:
                    self.err("json_too_long")
                try:
                    return out.decode("utf-8")
                except UnicodeDecodeError:
                    self.err()
            elif b == 0x5C:
                self.pos += 1
                if self.pos >= self.n:
                    self.err()
                esc = self.data[self.pos]
                self.pos += 1
                if esc == 0x22:
                    out.extend(b'"')
                elif esc == 0x5C:
                    out.extend(b"\\")
                elif esc == 0x2F:
                    out.extend(b"/")
                elif esc == 0x62:
                    out.extend(b"\x08")
                elif esc == 0x66:
                    out.extend(b"\x0c")
                elif esc == 0x6E:
                    out.extend(b"\n")
                elif esc == 0x72:
                    out.extend(b"\r")
                elif esc == 0x74:
                    out.extend(b"\t")
                elif esc == 0x75:
                    code = self.parse_hex4()
                    if 0xD800 <= code <= 0xDBFF:
                        if self.pos + 2 > self.n or self.data[self.pos : self.pos + 2] != b"\\u":
                            self.err()
                        self.pos += 2
                        low = self.parse_hex4()
                        if not (0xDC00 <= low <= 0xDFFF):
                            self.err()
                        cp = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
                    elif 0xDC00 <= code <= 0xDFFF:
                        self.err()
                    else:
                        cp = code
                    if cp > 0x10FFFF:
                        self.err()
                    out.extend(chr(cp).encode("utf-8"))
                else:
                    self.err()
                if len(out) > limit:
                    self.err("json_too_long")
            elif 0x00 <= b <= 0x1F:
                self.err()
            else:
                start = self.pos
                self.pos += 1
                while (
                    self.pos < self.n
                    and self.data[self.pos] >= 0x20
                    and self.data[self.pos] != 0x22
                    and self.data[self.pos] != 0x5C
                ):
                    self.pos += 1
                out.extend(self.data[start : self.pos])
                if len(out) > limit:
                    self.err("json_too_long")

    def parse_hex4(self):
        if self.n - self.pos < 4:
            self.err()
        value = 0
        for _ in range(4):
            if self.pos >= self.n:
                self.err()
            b = self.data[self.pos]
            if 0x30 <= b <= 0x39:
                digit = b - 0x30
            elif 0x61 <= b <= 0x66:
                digit = b - 0x61 + 10
            elif 0x41 <= b <= 0x46:
                digit = b - 0x41 + 10
            else:
                self.err()
            value = (value << 4) | digit
            self.pos += 1
        return value

    def parse_number(self):
        start = self.pos
        data = self.data
        if data[self.pos] == 0x2D:
            self.pos += 1
        if self.pos >= self.n:
            self.err()
        b = data[self.pos]
        if b == 0x30:
            self.pos += 1
            if self.pos < self.n and 0x30 <= data[self.pos] <= 0x39:
                self.err()
        elif 0x31 <= b <= 0x39:
            self.pos += 1
            while self.pos < self.n and 0x30 <= data[self.pos] <= 0x39:
                self.pos += 1
        else:
            self.err()
        if self.pos < self.n and data[self.pos] == 0x2E:
            self.pos += 1
            frac_start = self.pos
            while self.pos < self.n and 0x30 <= data[self.pos] <= 0x39:
                self.pos += 1
            if self.pos == frac_start:
                self.err()
        if self.pos < self.n and data[self.pos] in (0x65, 0x45):
            self.err("unsupported_number")
        if self.pos - start > MAX_NUMBER_TOKEN_BYTES:
            self.err("json_too_long")
        return JNum(data[start : self.pos].decode("ascii"))

    def parse_literal(self, lit, value):
        lb = lit.encode("ascii")
        if self.n - self.pos >= len(lb) and self.data[self.pos : self.pos + len(lb)] == lb:
            self.pos += len(lb)
            return value
        self.err()


def _parse_value_start(parser, stack, layer):
    """Parse a value start.  Returns (True, scalar) or (False, None) after pushing."""
    parser.skip_ws()
    ch = parser.peek()
    if ch is None:
        parser.err()
    if ch == 0x7B or ch == 0x5B:
        if layer > MAX_DEPTH:
            parser.err("json_too_deep")
        parser.pos += 1
        if ch == 0x7B:
            stack.append(
                {"kind": "object", "layer": layer, "obj": {}, "state": "start", "key": None}
            )
        else:
            stack.append({"kind": "array", "layer": layer, "items": [], "state": "start"})
        return False, None
    if ch == 0x6E:
        return True, parser.parse_literal("null", None)
    if ch == 0x74:
        return True, parser.parse_literal("true", True)
    if ch == 0x66:
        return True, parser.parse_literal("false", False)
    if ch == 0x22:
        return True, parser.parse_string()
    if ch == 0x2D or 0x30 <= ch <= 0x39:
        return True, parser.parse_number()
    parser.err()


def parse_strict_text(text, max_string_bytes=MAX_STRING_BYTES):
    if BOM_CHAR in text:
        raise JsonParseError("invalid_json")
    parser = _Parser(text.encode("utf-8"), max_string_bytes)
    # Iterative state machine with an explicit container stack.
    stack = []
    has_pending = False
    pending = None
    have_root = False

    while True:
        if has_pending:
            if not stack:
                parser.skip_ws()
                if parser.pos != parser.n:
                    parser.err()
                return pending
            frame = stack[-1]
            if frame["kind"] == "array":
                frame["items"].append(pending)
            else:
                frame["obj"][frame["key"]] = pending
            frame["state"] = "after"
            has_pending = False
            continue

        if not stack:
            if have_root:
                parser.err()
            is_scalar, value = _parse_value_start(parser, stack, 1)
            if is_scalar:
                pending = value
                has_pending = True
                have_root = True
            continue

        frame = stack[-1]
        if frame["kind"] == "array":
            state = frame["state"]
            if state in ("start", "value"):
                parser.skip_ws()
                if parser.peek() == 0x5D:
                    if state == "value":
                        parser.err()
                    parser.pos += 1
                    popped = stack.pop()
                    pending = popped["items"]
                    has_pending = True
                    continue
                if len(frame["items"]) >= MAX_COLLECTION_LEN:
                    parser.err("json_too_long")
                is_scalar, value = _parse_value_start(parser, stack, frame["layer"] + 1)
                if is_scalar:
                    pending = value
                    has_pending = True
                continue
            # state == "after"
            parser.skip_ws()
            ch = parser.peek()
            if ch == 0x2C:
                parser.pos += 1
                frame["state"] = "value"
                continue
            if ch == 0x5D:
                parser.pos += 1
                popped = stack.pop()
                pending = popped["items"]
                has_pending = True
                continue
            parser.err()
        else:
            state = frame["state"]
            if state in ("start", "key"):
                parser.skip_ws()
                if parser.peek() == 0x7D:
                    if state == "key":
                        parser.err()
                    parser.pos += 1
                    popped = stack.pop()
                    pending = popped["obj"]
                    has_pending = True
                    continue
                if len(frame["obj"]) >= MAX_COLLECTION_LEN:
                    parser.err("json_too_long")
                if parser.peek() != 0x22:
                    parser.err()
                key = parser.parse_string()
                if key in frame["obj"]:
                    parser.err()
                parser.skip_ws()
                if parser.peek() != 0x3A:
                    parser.err()
                parser.pos += 1
                frame["key"] = key
                frame["state"] = "value"
                continue
            if state == "value":
                is_scalar, value = _parse_value_start(parser, stack, frame["layer"] + 1)
                if is_scalar:
                    pending = value
                    has_pending = True
                continue
            # state == "after"
            parser.skip_ws()
            ch = parser.peek()
            if ch == 0x2C:
                parser.pos += 1
                parser.skip_ws()
                if parser.peek() == 0x7D:
                    parser.err()
                frame["state"] = "key"
                continue
            if ch == 0x7D:
                parser.pos += 1
                popped = stack.pop()
                pending = popped["obj"]
                has_pending = True
                continue
            parser.err()


# ---------------------------------------------------------------------------
# Raw input order: size -> magic -> UTF-8/BOM -> JSON5 probe -> strict JSON
# ---------------------------------------------------------------------------


def parse_raw(raw, max_bytes=MAX_JSON_BYTES):
    if len(raw) > max_bytes:
        raise RuleError("file_too_large", None, parse_error_detail("file_too_large"))
    if raw[:2] == b"\x1f\x8b" or raw[:4] == b"PK\x03\x04":
        raise RuleError("zip_unsupported", None, parse_error_detail("zip_unsupported"))
    try:
        text = raw.decode("utf-8", "strict")
    except UnicodeDecodeError:
        raise RuleError("invalid_utf8", None, parse_error_detail("invalid_utf8"))
    if text.startswith(BOM_CHAR):
        text = text[1:]
    if BOM_CHAR in text:
        raise RuleError("invalid_json", None, "strict JSON syntax error")
    if has_json5_syntax(text):
        raise RuleError("json5_unsupported", None, parse_error_detail("json5_unsupported"))
    try:
        return parse_strict_text(text, MAX_STRING_BYTES)
    except JsonParseError as exc:
        code = public_code(exc.code)
        raise RuleError(code, None, parse_error_detail(exc.code))


def parse_fixture_text(text, relaxed_string_limit):
    """Strict parse of a test-vector envelope; only the string byte cap is relaxed."""
    raw_len = len(text.encode("utf-8"))
    if raw_len > MAX_JSON_BYTES:
        raise RuleError("file_too_large", None, parse_error_detail("file_too_large"))
    if BOM_CHAR in text:
        raise RuleError("invalid_json", None, "strict JSON syntax error")
    limit = max(MAX_STRING_BYTES, raw_len) if relaxed_string_limit else MAX_STRING_BYTES
    try:
        return parse_strict_text(text, limit)
    except JsonParseError as exc:
        code = public_code(exc.code)
        raise RuleError(code, None, parse_error_detail(exc.code))


# ---------------------------------------------------------------------------
# Validation helpers
# ---------------------------------------------------------------------------


def ascii_trim(text):
    start = 0
    end = len(text)
    while start < end and text[start] in _ASCII_WS:
        start += 1
    while end > start and text[end - 1] in _ASCII_WS:
        end -= 1
    return text[start:end]


def is_ascii_ws_char(ch):
    return ch in _ASCII_WS


def is_forbidden_control(ch):
    code = ord(ch)
    return code <= 0x1F or 0x7F <= code <= 0x9F


def has_control_char(text):
    for ch in text:
        if is_forbidden_control(ch):
            return True
    return False


def join_path(prefix, key):
    if prefix == "":
        return key
    return prefix + "." + key


def check_no_controls(value, path):
    if isinstance(value, str):
        if has_control_char(value):
            raise RuleError("invalid_json", path, "string contains control character")
        return
    if isinstance(value, list):
        for index, item in enumerate(value):
            check_no_controls(item, "%s[%d]" % (path, index))
        return
    if isinstance(value, dict):
        for key, child in value.items():
            if has_control_char(key):
                raise RuleError("invalid_json", path, "object key contains control character")
            check_no_controls(child, join_path(path, key))
        return


def check_unknown_keys(entries, allowed, prefix):
    allowed_set = allowed if isinstance(allowed, (set, frozenset)) else set(allowed)
    for key in entries:
        if key not in allowed_set:
            raise RuleError("unsupported_rule_feature", join_path(prefix, key), "unknown field")


def require_object(value, field, detail):
    if not isinstance(value, dict):
        raise RuleError("invalid_json", field, detail)
    return value


def check_trimmed_string(value, field, max_chars):
    if not isinstance(value, str):
        raise RuleError("invalid_json", field, "expected string")
    if has_control_char(value):
        raise RuleError("invalid_json", field, "string contains control character")
    trimmed = ascii_trim(value)
    length = len(trimmed)
    if length == 0 or length > max_chars:
        raise RuleError("invalid_json", field, "trimmed string length out of range")
    return trimmed


def optional_trimmed(entries, key, field, max_chars):
    if key not in entries:
        return None
    return check_trimmed_string(entries[key], field, max_chars)


def check_url_string(value, field):
    if not isinstance(value, str):
        raise RuleError("invalid_json", field, "expected string")
    length = len(value)
    if length == 0 or length > 2048:
        raise RuleError("invalid_json", field, "url length out of range")
    if has_control_char(value):
        raise RuleError("invalid_json", field, "string contains control character")
    if (value and is_ascii_ws_char(value[0])) or (value and is_ascii_ws_char(value[-1])):
        raise RuleError("invalid_json", field, "url outer whitespace not allowed")
    return value


def check_original_string(value, field, max_chars):
    if not isinstance(value, str):
        raise RuleError("invalid_json", field, "expected string")
    if has_control_char(value):
        raise RuleError("invalid_json", field, "string contains control character")
    length = len(value)
    if length == 0 or length > max_chars:
        raise RuleError("invalid_json", field, "string length out of range")
    return value


def require_i64(value, field):
    number = ji64(value)
    if number is None:
        raise RuleError("invalid_json", field, "expected integer")
    return number


def require_nonneg_i64(value, field):
    number = require_i64(value, field)
    if number < 0:
        raise RuleError("invalid_json", field, "expected non-negative integer")
    return number


def parse_unique_i64_array(value, field, min_len, max_len, non_negative):
    if not isinstance(value, list):
        raise RuleError("invalid_json", field, "expected array")
    if len(value) < min_len or len(value) > max_len:
        raise RuleError("invalid_json", field, "array length out of range")
    out = []
    for item in value:
        number = require_nonneg_i64(item, field) if non_negative else require_i64(item, field)
        if number in out:
            raise RuleError("invalid_json", field, "duplicate integer item")
        out.append(number)
    return out


def parse_unique_trimmed_strings(value, field, min_len, max_len, max_chars):
    if not isinstance(value, list):
        raise RuleError("invalid_json", field, "expected array")
    if len(value) < min_len or len(value) > max_len:
        raise RuleError("invalid_json", field, "array length out of range")
    out = []
    for item in value:
        cleaned = check_trimmed_string(item, field, max_chars)
        if cleaned in out:
            raise RuleError("invalid_json", field, "duplicate string item")
        out.append(cleaned)
    return out


# ---------------------------------------------------------------------------
# Frozen spec checksum verification
# ---------------------------------------------------------------------------

# Frozen digests remain available when SkillHub installs omit *.sha256 files.
BUILTIN_SPEC_SHA256 = {
    "rule-pack-v1.md": "ba60be4f2a1593efda6061573a6d3264d7d04bcd7ae1d938fe3e3d824c44ec1b",
    "rule-pack-v2.md": "53044f32a9068148c474cffe6ec5a1dd1256f8c4a3746a7a61794d711903e87d",
}


def builtin_spec_sha_text(filename):
    """Return the strict sha256 file text for a built-in frozen spec digest."""
    digest = BUILTIN_SPEC_SHA256[filename]
    return digest + "  " + filename + "\n"


def verify_spec_sha(md_bytes, sha_text):
    """Verify md_bytes against a sha256 file line ("<64hex>  rule-pack-v1.md").

    The frozen spec and sha file must remain LF with no line-ending conversion;
    only the raw md_bytes digest is accepted.  Returns the digest or None.
    """
    return verify_spec_sha_named(md_bytes, sha_text, "rule-pack-v1.md")


def verify_spec_sha_named(md_bytes, sha_text, expected_name):
    """Verify raw LF md_bytes against a sha256 file line for expected_name."""
    if "\r" in sha_text:
        return None
    tokens = sha_text.strip().split()
    if not tokens:
        return None
    recorded = tokens[0]
    if len(recorded) != 64 or recorded != recorded.lower():
        return None
    if len(tokens) > 1 and tokens[1].lstrip("*") != expected_name:
        return None
    if b"\r" in md_bytes:
        return None
    raw_digest = hashlib.sha256(md_bytes).hexdigest()
    if raw_digest == recorded:
        return recorded
    return None


def fold_ascii_lower(text):
    """Fold ASCII A-Z only; leave non-ASCII codepoints untouched."""
    out = []
    for ch in text:
        code = ord(ch)
        if 0x41 <= code <= 0x5A:
            out.append(chr(code + 32))
        else:
            out.append(ch)
    return "".join(out)


def check_original_string_range(value, field, min_chars, max_chars):
    """Validate string without trimming with inclusive char-count bounds."""
    if not isinstance(value, str):
        raise RuleError("invalid_json", field, "expected string")
    if has_control_char(value):
        raise RuleError("invalid_json", field, "string contains control character")
    length = len(value)
    if length < min_chars or length > max_chars:
        raise RuleError("invalid_json", field, "string length out of range")
    return value


def require_bool(value, field):
    if not isinstance(value, bool):
        raise RuleError("invalid_json", field, "expected boolean")
    return value
