//! 零依赖严格 JSON 共享解析层与格式探针（ADR-0084 规则包 v1 冻结规范 §2）。
//!
//! 不引入 serde/regex：接受严格 JSON（RFC 8259 加大小/深度/集合/字符串字节/数字文法限额），
//! 拒绝注释/单引号/无引号键/尾逗号/NaN/重复键/孤立代理/指数/前导零；同时提供字符串感知的
//! JSON5 语法探针，导入前区分 `json5_unsupported` / `zip_unsupported` / `invalid_utf8`。

/// 最大输入字节数。
pub const MAX_JSON_BYTES: usize = 1024 * 1024;
/// 最大容器嵌套层数（根容器算第 1 层）。
pub const MAX_DEPTH: usize = 32;
/// 单个解码字符串（键与值）最大 UTF-8 字节数。
pub const MAX_STRING_BYTES: usize = 4096;
/// 单个数组/对象最大元素数。
pub const MAX_COLLECTION_LEN: usize = 2000;
/// 单个数字 token 最大字节数。
pub const MAX_NUMBER_TOKEN_BYTES: usize = 64;

/// 严格 JSON 值；对象保留插入顺序且已拒绝重复键。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum JsonValue {
    /// null。
    Null,
    /// 布尔。
    Bool(bool),
    /// 数值（保留原始十进制文本；数学整数用 [`JsonValue::as_i64`]）。
    Number(String),
    /// 字符串。
    String(String),
    /// 数组。
    Array(Vec<JsonValue>),
    /// 对象（键唯一）。
    Object(Vec<(String, JsonValue)>),
}

impl JsonValue {
    /// 对象取键。
    pub fn get(&self, key: &str) -> Option<&JsonValue> {
        match self {
            JsonValue::Object(entries) => entries.iter().find(|(k, _)| k == key).map(|(_, v)| v),
            _ => None,
        }
    }

    /// 字符串值。
    pub fn as_str(&self) -> Option<&str> {
        match self {
            JsonValue::String(s) => Some(s.as_str()),
            _ => None,
        }
    }

    /// 布尔值。
    pub fn as_bool(&self) -> Option<bool> {
        match self {
            JsonValue::Bool(b) => Some(*b),
            _ => None,
        }
    }

    /// 数学整数且在 i64 范围内时返回该值（`-0` 与 `1.0` 按数学值解释）。
    pub fn as_i64(&self) -> Option<i64> {
        match self {
            JsonValue::Number(raw) => parse_math_i64(raw),
            _ => None,
        }
    }

    /// 数字 token 按数学值是否为整数（不要求落在 i64 范围内）。
    pub fn is_math_integer(&self) -> bool {
        match self {
            JsonValue::Number(raw) => match raw.split_once('.') {
                Some((_, frac)) => !frac.is_empty() && frac.bytes().all(|b| b == b'0'),
                None => true,
            },
            _ => false,
        }
    }

    /// 数组。
    pub fn as_array(&self) -> Option<&[JsonValue]> {
        match self {
            JsonValue::Array(items) => Some(items.as_slice()),
            _ => None,
        }
    }

    /// 对象键值列表。
    pub fn as_object(&self) -> Option<&[(String, JsonValue)]> {
        match self {
            JsonValue::Object(entries) => Some(entries.as_slice()),
            _ => None,
        }
    }
}

fn parse_math_i64(raw: &str) -> Option<i64> {
    let (int_part, frac_part) = match raw.split_once('.') {
        Some((int_part, frac)) => (int_part, Some(frac)),
        None => (raw, None),
    };
    if let Some(frac) = frac_part {
        if frac.is_empty() || frac.bytes().any(|b| b != b'0') {
            return None;
        }
    }
    let trimmed = int_part.strip_prefix("-0").unwrap_or(int_part);
    if trimmed.is_empty() && int_part.starts_with("-0") {
        return Some(0);
    }
    trimmed.parse::<i64>().ok()
}

/// 严格 JSON 解析错误（内部诊断码 + 字节偏移）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct V1JsonError {
    /// 内部/稳定错误码（公共边界需经 [`public_code`] 映射）。
    pub code: &'static str,
    /// 出错位置（字节偏移）。
    pub offset: usize,
}

impl std::fmt::Display for V1JsonError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{} at byte {}", self.code, self.offset)
    }
}

fn err_at(code: &'static str, offset: usize) -> V1JsonError {
    V1JsonError { code, offset }
}

/// 公共边界错误码映射：内部深度/长度/数字/语法子码统一归 `invalid_json`。
pub fn public_code(code: &'static str) -> &'static str {
    match code {
        "file_too_large" | "zip_unsupported" | "invalid_utf8" | "json5_unsupported" => code,
        _ => "invalid_json",
    }
}

/// 解析严格 JSON 文本（调用方负责已剥除开头单个 BOM 与 UTF-8 校验）。
pub fn parse(input: &str) -> Result<JsonValue, V1JsonError> {
    if input.len() > MAX_JSON_BYTES {
        return Err(err_at("file_too_large", 0));
    }
    parse_text(input)
}

/// 解析严格 JSON 夹具文本：仅放宽单个字符串的字节上限，用于测试向量信封内的 base64
/// 边界输入（其余语法/深度/集合/数字规则与 [`parse`] 完全一致）；仅测试构建可见。
#[cfg(test)]
pub(crate) fn parse_fixture(input: &str) -> Result<JsonValue, V1JsonError> {
    if input.len() > MAX_JSON_BYTES {
        return Err(err_at("file_too_large", 0));
    }
    parse_text_with_limit(input, input.len().max(MAX_STRING_BYTES))
}

fn parse_text(input: &str) -> Result<JsonValue, V1JsonError> {
    parse_text_with_limit(input, MAX_STRING_BYTES)
}

fn parse_text_with_limit(input: &str, max_string_bytes: usize) -> Result<JsonValue, V1JsonError> {
    parse_text_with_span(input, max_string_bytes, None).map(|(value, _)| value)
}

fn parse_text_with_span(
    input: &str,
    max_string_bytes: usize,
    span_key: Option<&str>,
) -> Result<(JsonValue, Option<(usize, usize)>), V1JsonError> {
    if let Some(pos) = input.find('\u{feff}') {
        return Err(err_at("invalid_json", pos));
    }
    let mut parser = Parser {
        bytes: input.as_bytes(),
        pos: 0,
        max_string_bytes,
        span_key,
        top_level_span: None,
    };
    parser.skip_ws();
    let value = parser.parse_value(0)?;
    parser.skip_ws();
    if parser.pos != parser.bytes.len() {
        return Err(parser.err("invalid_json"));
    }
    Ok((value, parser.top_level_span))
}

fn parse_raw_inner(
    raw: &[u8],
    max_bytes: usize,
    span_key: Option<&str>,
) -> Result<(JsonValue, Option<(usize, usize)>), V1JsonError> {
    if raw.len() > max_bytes {
        return Err(err_at("file_too_large", 0));
    }
    if raw.starts_with(&[0x1f, 0x8b]) || raw.starts_with(b"PK\x03\x04") {
        return Err(err_at("zip_unsupported", 0));
    }
    let Ok(text) = std::str::from_utf8(raw) else {
        return Err(err_at("invalid_utf8", 0));
    };
    let (text, bom_len) = match text.strip_prefix('\u{feff}') {
        Some(rest) => (rest, 3),
        None => (text, 0),
    };
    if let Some(pos) = text.find('\u{feff}') {
        return Err(err_at("invalid_json", pos));
    }
    if has_json5_syntax(text) {
        return Err(err_at("json5_unsupported", 0));
    }
    let (value, span) = parse_text_with_span(text, MAX_STRING_BYTES, span_key)?;
    Ok((
        value,
        span.map(|(start, end)| (start + bom_len, end + bom_len)),
    ))
}

/// 按规范 §2.1 顺序解析原始字节：大小 → 压缩魔数 → 严格 UTF-8/BOM → JSON5 探针 → 严格 JSON。
///
/// 返回码保持内部子码；公共边界用 [`public_code`] 归一。
pub fn parse_raw(raw: &[u8], max_bytes: usize) -> Result<JsonValue, V1JsonError> {
    parse_raw_inner(raw, max_bytes, None).map(|(value, _)| value)
}

/// 按 [`parse_raw`] 完全相同的严格校验流程解析，并返回顶层对象中 `span_key` 对应值的
/// 原始 UTF-8 字节半开区间（相对原始输入字节，包含开头 BOM 偏移；从值首字节到值末
/// 字节之后，包含值内部空白/转义原文、不含值外空白）。未命中或顶层非对象时为 `None`；
/// 无论是否命中都完成全量严格校验，不提供任何放宽。
pub fn parse_raw_with_top_level_span(
    raw: &[u8],
    max_bytes: usize,
    span_key: &str,
) -> Result<(JsonValue, Option<(usize, usize)>), V1JsonError> {
    parse_raw_inner(raw, max_bytes, Some(span_key))
}

struct Parser<'a, 'k> {
    bytes: &'a [u8],
    pos: usize,
    max_string_bytes: usize,
    span_key: Option<&'k str>,
    top_level_span: Option<(usize, usize)>,
}

impl<'a, 'k> Parser<'a, 'k> {
    fn err(&self, code: &'static str) -> V1JsonError {
        V1JsonError {
            code,
            offset: self.pos,
        }
    }

    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    fn skip_ws(&mut self) {
        while matches!(self.peek(), Some(b' ' | b'\t' | b'\n' | b'\r')) {
            self.pos += 1;
        }
    }

    /// `depth` 为进入当前值前已进入的容器层数（根为 0）。
    fn parse_value(&mut self, depth: usize) -> Result<JsonValue, V1JsonError> {
        self.skip_ws();
        match self.peek() {
            Some(b'n') => self.parse_literal("null", JsonValue::Null),
            Some(b't') => self.parse_literal("true", JsonValue::Bool(true)),
            Some(b'f') => self.parse_literal("false", JsonValue::Bool(false)),
            Some(b'"') => self.parse_string().map(JsonValue::String),
            Some(b'[') => self.parse_array(depth + 1),
            Some(b'{') => self.parse_object(depth + 1),
            Some(b'-' | b'0'..=b'9') => self.parse_number(),
            _ => Err(self.err("invalid_json")),
        }
    }

    fn parse_literal(&mut self, lit: &str, value: JsonValue) -> Result<JsonValue, V1JsonError> {
        if self.bytes.len() - self.pos >= lit.len()
            && &self.bytes[self.pos..self.pos + lit.len()] == lit.as_bytes()
        {
            self.pos += lit.len();
            Ok(value)
        } else {
            Err(self.err("invalid_json"))
        }
    }

    fn parse_number(&mut self) -> Result<JsonValue, V1JsonError> {
        let start = self.pos;
        let bytes = self.bytes;
        if bytes.get(self.pos) == Some(&b'-') {
            self.pos += 1;
        }
        match self.peek() {
            Some(b'0') => {
                self.pos += 1;
                if matches!(self.peek(), Some(b'0'..=b'9')) {
                    return Err(self.err("invalid_json"));
                }
            }
            Some(b'1'..=b'9') => {
                self.pos += 1;
                while matches!(self.peek(), Some(b'0'..=b'9')) {
                    self.pos += 1;
                }
            }
            _ => return Err(self.err("invalid_json")),
        }
        if self.peek() == Some(b'.') {
            self.pos += 1;
            let frac_start = self.pos;
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.pos += 1;
            }
            if self.pos == frac_start {
                return Err(self.err("invalid_json"));
            }
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            return Err(self.err("unsupported_number"));
        }
        if self.pos - start > MAX_NUMBER_TOKEN_BYTES {
            return Err(self.err("json_too_long"));
        }
        let raw =
            std::str::from_utf8(&bytes[start..self.pos]).map_err(|_| self.err("invalid_json"))?;
        Ok(JsonValue::Number(raw.to_string()))
    }

    fn parse_string(&mut self) -> Result<String, V1JsonError> {
        if self.peek() != Some(b'"') {
            return Err(self.err("invalid_json"));
        }
        self.pos += 1;
        let mut out = String::new();
        loop {
            let Some(b) = self.peek() else {
                return Err(self.err("invalid_json"));
            };
            match b {
                b'"' => {
                    self.pos += 1;
                    if out.len() > self.max_string_bytes {
                        return Err(self.err("json_too_long"));
                    }
                    return Ok(out);
                }
                b'\\' => {
                    self.pos += 1;
                    let Some(esc) = self.peek() else {
                        return Err(self.err("invalid_json"));
                    };
                    self.pos += 1;
                    match esc {
                        b'"' => out.push('"'),
                        b'\\' => out.push('\\'),
                        b'/' => out.push('/'),
                        b'b' => out.push('\u{0008}'),
                        b'f' => out.push('\u{000c}'),
                        b'n' => out.push('\n'),
                        b'r' => out.push('\r'),
                        b't' => out.push('\t'),
                        b'u' => {
                            let code = self.parse_hex4()?;
                            let ch = if (0xD800..=0xDBFF).contains(&code) {
                                if self.bytes.get(self.pos..self.pos + 2) != Some(b"\\u") {
                                    return Err(self.err("invalid_json"));
                                }
                                self.pos += 2;
                                let low = self.parse_hex4()?;
                                if !(0xDC00..=0xDFFF).contains(&low) {
                                    return Err(self.err("invalid_json"));
                                }
                                0x10000 + (((code - 0xD800) as u32) << 10) + (low - 0xDC00) as u32
                            } else if (0xDC00..=0xDFFF).contains(&code) {
                                return Err(self.err("invalid_json"));
                            } else {
                                code as u32
                            };
                            let Some(ch) = char::from_u32(ch) else {
                                return Err(self.err("invalid_json"));
                            };
                            out.push(ch);
                        }
                        _ => return Err(self.err("invalid_json")),
                    }
                    if out.len() > self.max_string_bytes {
                        return Err(self.err("json_too_long"));
                    }
                }
                0x00..=0x1f => return Err(self.err("invalid_json")),
                _ => {
                    let start = self.pos;
                    self.pos += 1;
                    while self.pos < self.bytes.len()
                        && self.bytes[self.pos] >= 0x20
                        && self.bytes[self.pos] != b'"'
                        && self.bytes[self.pos] != b'\\'
                    {
                        self.pos += 1;
                    }
                    let chunk = std::str::from_utf8(&self.bytes[start..self.pos])
                        .map_err(|_| self.err("invalid_json"))?;
                    out.push_str(chunk);
                    if out.len() > self.max_string_bytes {
                        return Err(self.err("json_too_long"));
                    }
                }
            }
        }
    }

    fn parse_hex4(&mut self) -> Result<u16, V1JsonError> {
        if self.bytes.len() - self.pos < 4 {
            return Err(self.err("invalid_json"));
        }
        let mut value = 0u16;
        for _ in 0..4 {
            let Some(b) = self.peek() else {
                return Err(self.err("invalid_json"));
            };
            let digit = match b {
                b'0'..=b'9' => (b - b'0') as u16,
                b'a'..=b'f' => (b - b'a' + 10) as u16,
                b'A'..=b'F' => (b - b'A' + 10) as u16,
                _ => return Err(self.err("invalid_json")),
            };
            value = (value << 4) | digit;
            self.pos += 1;
        }
        Ok(value)
    }

    fn parse_array(&mut self, layer: usize) -> Result<JsonValue, V1JsonError> {
        if layer > MAX_DEPTH {
            return Err(self.err("json_too_deep"));
        }
        self.pos += 1;
        self.skip_ws();
        let mut items = Vec::new();
        if self.peek() == Some(b']') {
            self.pos += 1;
            return Ok(JsonValue::Array(items));
        }
        loop {
            if items.len() >= MAX_COLLECTION_LEN {
                return Err(self.err("json_too_long"));
            }
            items.push(self.parse_value(layer)?);
            self.skip_ws();
            match self.peek() {
                Some(b',') => {
                    self.pos += 1;
                    self.skip_ws();
                    if self.peek() == Some(b']') {
                        return Err(self.err("invalid_json"));
                    }
                }
                Some(b']') => {
                    self.pos += 1;
                    return Ok(JsonValue::Array(items));
                }
                _ => return Err(self.err("invalid_json")),
            }
        }
    }

    fn parse_object(&mut self, layer: usize) -> Result<JsonValue, V1JsonError> {
        if layer > MAX_DEPTH {
            return Err(self.err("json_too_deep"));
        }
        self.pos += 1;
        self.skip_ws();
        let mut entries: Vec<(String, JsonValue)> = Vec::new();
        if self.peek() == Some(b'}') {
            self.pos += 1;
            return Ok(JsonValue::Object(entries));
        }
        loop {
            if entries.len() >= MAX_COLLECTION_LEN {
                return Err(self.err("json_too_long"));
            }
            self.skip_ws();
            if self.peek() != Some(b'"') {
                return Err(self.err("invalid_json"));
            }
            let key_pos = self.pos;
            let key = self.parse_string()?;
            if entries.iter().any(|(existing, _)| existing == &key) {
                return Err(V1JsonError {
                    code: "invalid_json",
                    offset: key_pos,
                });
            }
            self.skip_ws();
            if self.peek() != Some(b':') {
                return Err(self.err("invalid_json"));
            }
            self.pos += 1;
            self.skip_ws();
            let value_start = self.pos;
            let record_span = layer == 1 && self.span_key == Some(key.as_str());
            let value = self.parse_value(layer)?;
            if record_span {
                self.top_level_span = Some((value_start, self.pos));
            }
            entries.push((key, value));
            self.skip_ws();
            match self.peek() {
                Some(b',') => {
                    self.pos += 1;
                    self.skip_ws();
                    if self.peek() == Some(b'}') {
                        return Err(self.err("invalid_json"));
                    }
                }
                Some(b'}') => {
                    self.pos += 1;
                    return Ok(JsonValue::Object(entries));
                }
                _ => return Err(self.err("invalid_json")),
            }
        }
    }
}

/// 导入前格式探针结果。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FormatProbe {
    /// 可进入严格 JSON 解码。
    StrictJson,
    /// JSON5 语法（注释/单引号/无引号键/尾逗号）。
    Json5Unsupported,
    /// 非 UTF-8 字节。
    InvalidUtf8,
    /// gzip/zip 压缩包魔数。
    ZipUnsupported,
}

/// 有界、字符串感知的格式探针（不构造完整对象、不 eval）。
pub fn probe_format(raw: &[u8]) -> FormatProbe {
    if raw.starts_with(&[0x1f, 0x8b]) || raw.starts_with(b"PK\x03\x04") {
        return FormatProbe::ZipUnsupported;
    }
    let Ok(text) = std::str::from_utf8(raw) else {
        return FormatProbe::InvalidUtf8;
    };
    let text = text.strip_prefix('\u{feff}').unwrap_or(text);
    if has_json5_syntax(text) {
        FormatProbe::Json5Unsupported
    } else {
        FormatProbe::StrictJson
    }
}

// RFC 8259 仅允许空格/TAB/LF/CR；VT(0x0B)/FF(0x0C) 不是 JSON 空白。
fn is_json_ws(b: u8) -> bool {
    matches!(b, b' ' | b'\t' | b'\n' | b'\r')
}

fn skip_ws_bytes(bytes: &[u8], mut i: usize) -> usize {
    while i < bytes.len() && is_json_ws(bytes[i]) {
        i += 1;
    }
    i
}

/// 字符串感知的 JSON5 语法探针：只在字符串外识别 `//`、`/*`、单引号、无引号键、尾逗号。
fn has_json5_syntax(text: &str) -> bool {
    #[derive(Clone, Copy, PartialEq, Eq)]
    enum Expect {
        Value,
        Key,
        Colon,
        Comma,
    }
    let bytes = text.as_bytes();
    let len = bytes.len();
    let mut i = 0usize;
    let mut stack: Vec<bool> = Vec::new(); // true = object
    let mut expect = Expect::Value;
    let mut comma_pending = false;

    while i < len {
        let c = bytes[i];
        if is_json_ws(c) {
            i += 1;
            continue;
        }
        if c == b'/' && i + 1 < len {
            match bytes[i + 1] {
                b'/' | b'*' => return true,
                _ => {}
            }
        }
        if c == b'"' || c == b'\'' {
            if c == b'\'' {
                return true;
            }
            i += 1;
            let mut closed = false;
            while i < len {
                let ch = bytes[i];
                if ch == b'\\' {
                    if i + 1 < len {
                        i += 2;
                    } else {
                        i += 1;
                    }
                    continue;
                }
                if ch == b'"' {
                    i += 1;
                    closed = true;
                    break;
                }
                if ch == b'\n' || ch == b'\r' {
                    break;
                }
                i += 1;
            }
            if closed {
                let in_key_position =
                    expect == Expect::Key && stack.last().copied().unwrap_or(false);
                if in_key_position {
                    expect = Expect::Colon;
                } else if stack.is_empty() {
                    expect = Expect::Value;
                } else {
                    expect = Expect::Comma;
                }
                comma_pending = false;
            }
            continue;
        }
        if c == b'{' {
            stack.push(true);
            expect = Expect::Key;
            comma_pending = false;
            i += 1;
            continue;
        }
        if c == b'[' {
            stack.push(false);
            expect = Expect::Value;
            comma_pending = false;
            i += 1;
            continue;
        }
        if c == b'}' || c == b']' {
            if comma_pending {
                return true;
            }
            stack.pop();
            expect = if stack.is_empty() {
                Expect::Value
            } else {
                Expect::Comma
            };
            comma_pending = false;
            i += 1;
            continue;
        }
        if c == b',' {
            comma_pending = true;
            let in_object = stack.last().copied().unwrap_or(false);
            expect = if in_object {
                Expect::Key
            } else {
                Expect::Value
            };
            i += 1;
            continue;
        }
        if c == b':' {
            expect = Expect::Value;
            comma_pending = false;
            i += 1;
            continue;
        }
        if c == b'-' || c.is_ascii_digit() {
            let start = i;
            i += 1;
            while i < len {
                let ch = bytes[i];
                if is_json_ws(ch)
                    || matches!(
                        ch,
                        b',' | b'}' | b']' | b'/' | b':' | b'{' | b'[' | b'"' | b'\''
                    )
                {
                    break;
                }
                i += 1;
            }
            if i == start {
                i += 1;
                continue;
            }
            let in_key_position = expect == Expect::Key && stack.last().copied().unwrap_or(false);
            if in_key_position && next_non_ws_is_colon(bytes, i) {
                return true;
            }
            expect = if stack.is_empty() {
                Expect::Value
            } else {
                Expect::Comma
            };
            comma_pending = false;
            continue;
        }
        // 标识符/字面量/其它 token。
        let start = i;
        i += 1;
        while i < len {
            let ch = bytes[i];
            if is_json_ws(ch)
                || matches!(
                    ch,
                    b',' | b'}' | b']' | b'/' | b':' | b'{' | b'[' | b'"' | b'\''
                )
            {
                break;
            }
            i += 1;
        }
        if i == start {
            i += 1;
            continue;
        }
        let in_key_position = expect == Expect::Key && stack.last().copied().unwrap_or(false);
        if in_key_position && next_non_ws_is_colon(bytes, i) {
            return true;
        }
        expect = if stack.is_empty() {
            Expect::Value
        } else {
            Expect::Comma
        };
        comma_pending = false;
    }
    false
}

fn next_non_ws_is_colon(bytes: &[u8], mut i: usize) -> bool {
    i = skip_ws_bytes(bytes, i);
    bytes.get(i) == Some(&b':')
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::expect_used)]
    use super::*;

    #[test]
    fn strict_json_parses_and_rejects_non_strict() {
        let v = parse(r#"{"schema":1,"id":"a","apps":[],"ok":true,"n":null}"#).expect("parse");
        assert_eq!(v.get("schema").and_then(|x| x.as_i64()), Some(1));
        assert_eq!(v.get("id").and_then(|x| x.as_str()), Some("a"));
        for bad in [
            "{schema:1}",
            "{'schema':1}",
            "{\"a\":1,}",
            "{\"a\":1, \"a\":2}",
            "{\"a\":NaN}",
            "{\"a\":/*x*/1}",
            "{\"a\":1} // tail",
            "{\"a\":01}",
            "{\"a\":1e3}",
            "{\"a\":\"\\x\"}",
            "{\"a\":\"unterminated}",
            "{\"a\":+1}",
            "{\"a\":.5}",
            "{\"a\":1.}",
        ] {
            assert!(parse(bad).is_err(), "should reject: {bad}");
        }
        assert_eq!(
            parse("\"\\u4f60\\u597d\"").expect("unicode"),
            JsonValue::String("你好".into())
        );
    }

    #[test]
    fn strict_whitespace_rejects_vt_and_ff_at_edges_and_between_tokens() {
        // RFC 8259 仅允许空格/TAB/LF/CR；VT(0x0B)/FF(0x0C) 在首尾与 token 间都非法。
        let bad: &[&[u8]] = &[
            b"\x0b{\"a\":1}",
            b"\x0c{\"a\":1}",
            b"{\"a\":1}\x0b",
            b"{\"a\":1}\x0c",
            b"{\"a\":\x0b1}",
            b"{\"a\":\x0c1}",
            b"[1,\x0b2]",
            b"[1,\x0c2]",
            b"{\"a\"\x0b:1}",
            b"{\"a\":1,\x0c\"b\":2}",
        ];
        for raw in bad {
            assert_eq!(
                parse_raw(raw, 1024).unwrap_err().code,
                "invalid_json",
                "{raw:?}"
            );
            assert_eq!(probe_format(raw), FormatProbe::StrictJson, "{raw:?}");
        }
        // 四种合法 JSON 空白仍可出现在首尾与 token 间。
        assert!(parse_raw(b" \t\r\n{\"a\" \t: \r\n1}\n", 1024).is_ok());
    }

    #[test]
    fn math_integer_and_number_token_limits() {
        let v = parse("[-0, 1.0, -12.000, 1.5]").expect("numbers");
        let arr = v.as_array().expect("array");
        assert_eq!(arr[0].as_i64(), Some(0));
        assert_eq!(arr[1].as_i64(), Some(1));
        assert_eq!(arr[2].as_i64(), Some(-12));
        assert_eq!(arr[3].as_i64(), None);
        assert!(!arr[3].is_math_integer());
        // 数字 token 上限 64 字节：65 字节拒绝。
        let ok = "1".to_string() + &"0".repeat(63);
        assert!(parse(&ok).is_ok());
        let too_long = "1".to_string() + &"0".repeat(64);
        assert_eq!(parse(&too_long).unwrap_err().code, "json_too_long");
    }

    #[test]
    fn depth_counts_containers_with_root_as_one() {
        let depth32 = format!("{}1{}", "[".repeat(32), "]".repeat(32));
        assert!(parse(&depth32).is_ok());
        let depth33 = format!("{}1{}", "[".repeat(33), "]".repeat(33));
        assert_eq!(parse(&depth33).unwrap_err().code, "json_too_deep");
        // 33 层空容器也拒绝。
        let empty33 = format!("{}1{}", "{\"a\":".repeat(32), "}".repeat(32));
        let too_deep = format!("{}1{}", "{\"a\":".repeat(33), "}".repeat(33));
        assert!(parse(&empty33).is_ok());
        assert_eq!(parse(&too_deep).unwrap_err().code, "json_too_deep");
        // 标量根合法。
        assert_eq!(
            parse("123").expect("scalar"),
            JsonValue::Number("123".into())
        );
    }

    #[test]
    fn collection_and_string_limits() {
        let arr_ok = format!(
            "[{}]",
            (0..2000)
                .map(|i| i.to_string())
                .collect::<Vec<_>>()
                .join(",")
        );
        assert!(parse(&arr_ok).is_ok());
        let arr_bad = format!(
            "[{}]",
            (0..2001)
                .map(|i| i.to_string())
                .collect::<Vec<_>>()
                .join(",")
        );
        assert_eq!(parse(&arr_bad).unwrap_err().code, "json_too_long");
        let obj_ok = format!(
            "{{{}}}",
            (0..2000)
                .map(|i| format!("\"k{i}\":0"))
                .collect::<Vec<_>>()
                .join(",")
        );
        assert!(parse(&obj_ok).is_ok());
        let obj_bad = format!(
            "{{{}}}",
            (0..2001)
                .map(|i| format!("\"k{i}\":0"))
                .collect::<Vec<_>>()
                .join(",")
        );
        assert_eq!(parse(&obj_bad).unwrap_err().code, "json_too_long");
        // 4096 UTF-8 字节通过；4097 拒绝；多字节按字节计数。
        let s4096 = format!("\"{}\"", "a".repeat(4096));
        assert!(parse(&s4096).is_ok());
        let s4097 = format!("\"{}\"", "a".repeat(4097));
        assert_eq!(parse(&s4097).unwrap_err().code, "json_too_long");
        let cjk = format!("\"{}\"", "你".repeat(1365)); // 4095 字节
        assert!(parse(&cjk).is_ok());
        let cjk_bad = format!("\"{}\"", "你".repeat(1366)); // 4098 字节
        assert_eq!(parse(&cjk_bad).unwrap_err().code, "json_too_long");
        // 键同样受限。
        let key_bad = format!("{{{:?}:0}}", "k".repeat(4097));
        assert_eq!(parse(&key_bad).unwrap_err().code, "json_too_long");
    }

    #[test]
    fn strings_reject_lone_surrogates_and_duplicate_decoded_keys() {
        assert!(parse(r#""\ud83d\ude00""#).is_ok());
        assert!(parse(r#""\ud83d""#).is_err());
        assert!(parse(r#""\ude00""#).is_err());
        assert_eq!(
            parse(r#"{"a":1,"\u0061":2}"#).unwrap_err().code,
            "invalid_json"
        );
        assert_eq!(
            parse("\"\\u0000\"").expect("escaped c0 accepted").as_str(),
            Some("\0")
        );
    }

    #[test]
    fn raw_span_tracks_top_level_value_and_keeps_full_validation() {
        let raw =
            "  {\"meta\":{\"pack\":0},\"pack\" : { \"a\" : \"你好\" } ,\"tail\":[1]} \n".as_bytes();
        let (_, span) = parse_raw_with_top_level_span(raw, 1024, "pack").expect("parse");
        let (start, end) = span.expect("span");
        assert_eq!(&raw[start..end], "{ \"a\" : \"你好\" }".as_bytes());

        // BOM 偏移计入原始输入字节坐标。
        let mut with_bom = b"\xef\xbb\xbf".to_vec();
        with_bom.extend_from_slice(raw);
        let (_, span) = parse_raw_with_top_level_span(&with_bom, 1024, "pack").expect("bom");
        let (start, end) = span.expect("bom span");
        assert_eq!(&with_bom[start..end], "{ \"a\" : \"你好\" }".as_bytes());

        // 值外空白不计入跨度；嵌套同名键/数组根不记录。
        let raw2 = br#"{"pack":   [1, 2]   }"#;
        let (_, span) = parse_raw_with_top_level_span(raw2, 1024, "pack").expect("spacing");
        let (start, end) = span.expect("spacing span");
        assert_eq!(&raw2[start..end], b"[1, 2]");
        assert!(
            parse_raw_with_top_level_span(br#"{"meta":{"pack":1}}"#, 1024, "pack")
                .expect("nested")
                .1
                .is_none()
        );
        assert!(
            parse_raw_with_top_level_span(b"[{\"pack\":1}]", 1024, "pack")
                .expect("array")
                .1
                .is_none()
        );

        // 提取入口与生产 parse_raw 共享同一完整严格校验（错误一致、无放宽）。
        let bad = br#"{"pack":{"a":1,}}"#;
        assert_eq!(
            parse_raw(bad, 1024).unwrap_err(),
            parse_raw_with_top_level_span(bad, 1024, "pack").unwrap_err()
        );
        assert_eq!(
            public_code(
                parse_raw_with_top_level_span(b"{\"pack\":01}", 1024, "pack")
                    .unwrap_err()
                    .code
            ),
            "invalid_json"
        );
        assert_eq!(
            parse_raw_with_top_level_span(b"{\"pack\":1}", 3, "pack")
                .unwrap_err()
                .code,
            "file_too_large"
        );
        // 字符串上限仍固定 4096（不因带 span 而放宽）。
        let long = format!("{{\"pack\":\"{}\"}}", "a".repeat(4097));
        assert_eq!(
            parse_raw_with_top_level_span(long.as_bytes(), 64 * 1024, "pack")
                .unwrap_err()
                .code,
            "json_too_long"
        );
    }

    #[test]
    fn probe_is_string_aware() {
        assert_eq!(probe_format(b"PK\x03\x04rest"), FormatProbe::ZipUnsupported);
        assert_eq!(
            probe_format(&[0x1f, 0x8b, 0x08]),
            FormatProbe::ZipUnsupported
        );
        assert_eq!(probe_format(&[0xff, 0xfe]), FormatProbe::InvalidUtf8);
        let valid = br#"{"schema":1,"updateUrl":"https://example.com/a/*b*/","desc":"http://not-a-comment, 'x', trailing,","apps":[]}"#;
        assert_eq!(probe_format(valid), FormatProbe::StrictJson);
        for json5 in [
            br#"// c
{"schema":1}"#
                .as_slice(),
            br#"/* c */ {"schema":1}"#,
            br#"{'schema': 1}"#,
            br#"{schema: 1}"#,
            br#"{"schema":1,"x": [1,]}"#,
            br#"{"schema":1,}"#,
        ] {
            assert_eq!(
                probe_format(json5),
                FormatProbe::Json5Unsupported,
                "{}",
                String::from_utf8_lossy(json5)
            );
        }
    }

    #[test]
    fn parse_raw_order_and_public_mapping() {
        // 大小优先于魔数/UTF-8。
        let too_big = vec![0x1f, 0x8b, 0x00];
        assert_eq!(parse_raw(&too_big, 2).unwrap_err().code, "file_too_large");
        assert_eq!(parse_raw(&too_big, 10).unwrap_err().code, "zip_unsupported");
        // gzip 魔数优先于坏 UTF-8。
        assert_eq!(
            parse_raw(&[0x1f, 0x8b, 0xff], 10).unwrap_err().code,
            "zip_unsupported"
        );
        assert_eq!(
            parse_raw(&[0xff, 0xfe], 10).unwrap_err().code,
            "invalid_utf8"
        );
        // 单个开头 BOM 可剥；第二个 BOM 非法。
        let bom = [0xef, 0xbb, 0xbf];
        let mut raw = bom.to_vec();
        raw.extend_from_slice(b"{\"schema\":1}");
        assert!(parse_raw(&raw, 100).is_ok());
        let mut double_bom = bom.to_vec();
        double_bom.extend_from_slice(&bom);
        double_bom.extend_from_slice(b"{\"schema\":1}");
        assert_eq!(
            parse_raw(&double_bom, 100).unwrap_err().code,
            "invalid_json"
        );
        // JSON5 优先于严格语法错。
        assert_eq!(
            parse_raw(b"{schema:1}", 100).unwrap_err().code,
            "json5_unsupported"
        );
        assert_eq!(
            public_code(parse("{\"a\":01}").map(|_| ()).unwrap_err().code),
            "invalid_json"
        );
        assert_eq!(public_code("json_too_deep"), "invalid_json");
        assert_eq!(public_code("json_too_long"), "invalid_json");
        assert_eq!(public_code("unsupported_number"), "invalid_json");
        assert_eq!(public_code("json5_unsupported"), "json5_unsupported");
        assert_eq!(public_code("file_too_large"), "file_too_large");
    }
}
