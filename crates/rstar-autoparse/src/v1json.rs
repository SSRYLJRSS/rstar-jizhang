//! 零依赖严格 JSON 解析与格式探针（ADR-0082）。
//!
//! 不引入 serde/regex：只接受严格 JSON（注释/单引号/尾逗号/无引号键/NaN/重复键一律拒绝）。
//! 同时提供字符串感知的 GKD 探针（跳过双引号与单引号字符串及其转义），用于导入前
//! 区分 `gkd_unsupported` / `json5_unsupported` / `zip_unsupported` / 合法严格 JSON。

/// 最大输入字节数。
pub const MAX_JSON_BYTES: usize = 1024 * 1024;
/// 最大嵌套深度。
pub const MAX_DEPTH: usize = 32;
/// 单个字符串最大字节数。
pub const MAX_STRING_BYTES: usize = 4096;
/// 单个数组/对象最大元素数。
pub const MAX_COLLECTION_LEN: usize = 2000;

/// 严格 JSON 值；对象保留插入顺序且已拒绝重复键。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum JsonValue {
    /// null。
    Null,
    /// 布尔。
    Bool(bool),
    /// 数值（保留原始十进制文本；整数用 [`JsonValue::as_i64`]）。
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

    /// 整数值。
    pub fn as_i64(&self) -> Option<i64> {
        match self {
            JsonValue::Number(raw)
                if !raw.contains('.') && !raw.contains('e') && !raw.contains('E') =>
            {
                raw.parse::<i64>().ok()
            }
            _ => None,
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

/// 严格 JSON 解析错误（稳定错误码 + 字节偏移）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct V1JsonError {
    /// 稳定错误码。
    pub code: &'static str,
    /// 出错位置（字节偏移）。
    pub offset: usize,
}

impl std::fmt::Display for V1JsonError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{} at byte {}", self.code, self.offset)
    }
}

/// 解析严格 JSON。
pub fn parse(input: &str) -> Result<JsonValue, V1JsonError> {
    if input.len() > MAX_JSON_BYTES {
        return Err(V1JsonError {
            code: "file_too_large",
            offset: 0,
        });
    }
    let mut parser = Parser {
        bytes: input.as_bytes(),
        pos: 0,
    };
    parser.skip_ws();
    let value = parser.parse_value(0)?;
    parser.skip_ws();
    if parser.pos != parser.bytes.len() {
        return Err(parser.err("invalid_json"));
    }
    Ok(value)
}

struct Parser<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> Parser<'a> {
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

    fn parse_value(&mut self, depth: usize) -> Result<JsonValue, V1JsonError> {
        if depth > MAX_DEPTH {
            return Err(self.err("json_too_deep"));
        }
        self.skip_ws();
        match self.peek() {
            Some(b'n') => self.parse_literal("null", JsonValue::Null),
            Some(b't') => self.parse_literal("true", JsonValue::Bool(true)),
            Some(b'f') => self.parse_literal("false", JsonValue::Bool(false)),
            Some(b'"') => self.parse_string().map(JsonValue::String),
            Some(b'[') => self.parse_array(depth),
            Some(b'{') => self.parse_object(depth),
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
        // 指数形式：严格 JSON 允许，但本引擎规则数值只接受整数/有限小数，直接拒绝。
        if matches!(self.peek(), Some(b'e' | b'E')) {
            return Err(self.err("unsupported_number"));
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
                    if out.len() > MAX_STRING_BYTES {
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

    fn parse_array(&mut self, depth: usize) -> Result<JsonValue, V1JsonError> {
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
            items.push(self.parse_value(depth + 1)?);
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

    fn parse_object(&mut self, depth: usize) -> Result<JsonValue, V1JsonError> {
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
            let value = self.parse_value(depth + 1)?;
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
    /// 疑似 GKD JSON5 订阅。
    GkdUnsupported,
    /// 非 GKD 的 JSON5（注释/单引号/尾逗号/无引号键）。
    Json5Unsupported,
    /// gzip/zip 压缩包魔数。
    ZipUnsupported,
}

/// 有界、字符串感知的格式探针（不构造完整对象、不 eval）。
pub fn probe_format(raw: &[u8]) -> FormatProbe {
    if raw.starts_with(&[0x1f, 0x8b]) || raw.starts_with(b"PK\x03\x04") {
        return FormatProbe::ZipUnsupported;
    }
    let Ok(text) = std::str::from_utf8(raw) else {
        // 非法 UTF-8 交给调用方按 invalid_utf8 处理；此处不误报 JSON5。
        return FormatProbe::StrictJson;
    };
    ProbeScanner::scan(text)
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum Token {
    Punct(char),
    Str { value: String, single: bool },
    Ident(String),
}

struct ProbeScanner;

impl ProbeScanner {
    fn scan(text: &str) -> FormatProbe {
        let bytes = text.as_bytes();
        let mut pos = 0usize;
        let mut tokens: Vec<Token> = Vec::new();
        let mut json5 = false;
        while pos < bytes.len() {
            let b = bytes[pos];
            match b {
                b' ' | b'\t' | b'\n' | b'\r' => pos += 1,
                b'"' => match read_string(bytes, &mut pos, b'"') {
                    Some(value) => tokens.push(Token::Str {
                        value,
                        single: false,
                    }),
                    None => break,
                },
                b'\'' => {
                    json5 = true;
                    match read_string(bytes, &mut pos, b'\'') {
                        Some(value) => tokens.push(Token::Str {
                            value,
                            single: true,
                        }),
                        None => break,
                    }
                }
                b'/' => {
                    if bytes.get(pos + 1) == Some(&b'/') {
                        json5 = true;
                        pos += 2;
                        while pos < bytes.len() && bytes[pos] != b'\n' {
                            pos += 1;
                        }
                    } else if bytes.get(pos + 1) == Some(&b'*') {
                        json5 = true;
                        pos += 2;
                        while pos + 1 < bytes.len()
                            && !(bytes[pos] == b'*' && bytes[pos + 1] == b'/')
                        {
                            pos += 1;
                        }
                        pos = (pos + 2).min(bytes.len());
                    } else {
                        pos += 1;
                    }
                }
                b'{' | b'}' | b'[' | b']' | b':' | b',' => {
                    tokens.push(Token::Punct(b as char));
                    pos += 1;
                }
                _ => {
                    let start = pos;
                    while pos < bytes.len()
                        && !matches!(
                            bytes[pos],
                            b' ' | b'\t'
                                | b'\n'
                                | b'\r'
                                | b'"'
                                | b'\''
                                | b'{'
                                | b'}'
                                | b'['
                                | b']'
                                | b':'
                                | b','
                                | b'/'
                        )
                    {
                        pos += 1;
                    }
                    if pos == start {
                        pos += 1;
                        continue;
                    }
                    let raw = String::from_utf8_lossy(&bytes[start..pos]).into_owned();
                    tokens.push(Token::Ident(raw));
                }
            }
        }
        if !json5 {
            // 严格 JSON 无注释/单引号/尾逗号/无引号键，不需要再扫；仍检测 GKD 结构。
        }

        #[derive(Clone, Copy, PartialEq, Eq)]
        enum Container {
            Object,
            Array,
        }
        let mut stack: Vec<Container> = Vec::new();
        let mut expect_key = false;
        let mut expect_value = true;
        let mut has_global_groups = false;
        let mut has_groups = false;
        let mut has_matches = false;
        let mut has_action = false;
        let mut top_has_schema = false;
        let mut top_is_object = false;
        let mut i = 0usize;
        let mut pending_key: Option<String> = None;
        while i < tokens.len() {
            let tok = &tokens[i];
            match tok {
                Token::Punct('{') => {
                    if stack.is_empty() {
                        top_is_object = true;
                    }
                    stack.push(Container::Object);
                    expect_key = true;
                    expect_value = false;
                }
                Token::Punct('[') => {
                    stack.push(Container::Array);
                    expect_key = false;
                    expect_value = true;
                }
                Token::Punct('}') | Token::Punct(']') => {
                    // 尾逗号：上一个有效 token 是 `,`（在剥离空白后直接相邻）。
                    if i > 0 && matches!(tokens.get(i - 1), Some(Token::Punct(','))) {
                        json5 = true;
                    }
                    stack.pop();
                    expect_key = false;
                    expect_value = false;
                }
                Token::Punct(':') => {
                    expect_key = false;
                    expect_value = true;
                }
                Token::Punct(',') => {
                    expect_key = matches!(stack.last(), Some(Container::Object));
                    expect_value = matches!(stack.last(), Some(Container::Array));
                }
                _ => {
                    let in_object = matches!(stack.last(), Some(Container::Object));
                    if in_object
                        && (expect_key
                            || pending_key.is_none()
                                && expect_value
                                && !matches!(tok, Token::Punct(_)))
                    {
                        let key = match tok {
                            Token::Str { value, .. } => Some(value.clone()),
                            Token::Ident(s) => {
                                let lower = s.as_str();
                                if !matches!(lower, "true" | "false" | "null") {
                                    json5 = true;
                                }
                                Some(lower.to_string())
                            }
                            _ => None,
                        };
                        if let Some(key) = key {
                            let depth = stack.len();
                            if depth == 1 && top_is_object && key == "schema" {
                                top_has_schema = true;
                            }
                            match key.as_str() {
                                "globalGroups" => has_global_groups = true,
                                "groups" => has_groups = true,
                                "matches" => has_matches = true,
                                "action" => has_action = true,
                                _ => {}
                            }
                            pending_key = Some(key);
                            expect_key = false;
                            expect_value = false;
                            // 期待冒号；若下一 token 不是冒号，不记录为 key。
                            if !matches!(tokens.get(i + 1), Some(Token::Punct(':'))) {
                                pending_key = None;
                            }
                        }
                    } else {
                        if let Token::Str { single: true, .. } = tok {
                            json5 = true;
                        }
                        pending_key = None;
                        expect_key = false;
                        expect_value = false;
                    }
                }
            }
            i += 1;
        }

        let gkd = has_global_groups || (has_groups && (has_matches || has_action));
        if gkd && !top_has_schema {
            FormatProbe::GkdUnsupported
        } else if json5 {
            FormatProbe::Json5Unsupported
        } else {
            FormatProbe::StrictJson
        }
    }
}

fn read_string(bytes: &[u8], pos: &mut usize, quote: u8) -> Option<String> {
    // 调用方已确认 quote 位置。
    *pos += 1;
    let mut out = String::new();
    while *pos < bytes.len() {
        let b = bytes[*pos];
        if b == quote {
            *pos += 1;
            return Some(out);
        }
        if b == b'\\' {
            *pos += 1;
            if *pos >= bytes.len() {
                return None;
            }
            let esc = bytes[*pos];
            *pos += 1;
            match esc {
                b'n' => out.push('\n'),
                b'r' => out.push('\r'),
                b't' => out.push('\t'),
                b'b' => out.push('\u{0008}'),
                b'f' => out.push('\u{000c}'),
                b'u' => {
                    if *pos + 4 <= bytes.len() {
                        if let Ok(hex) = std::str::from_utf8(&bytes[*pos..*pos + 4]) {
                            if let Ok(code) = u16::from_str_radix(hex, 16) {
                                if let Some(ch) = char::from_u32(u32::from(code)) {
                                    out.push(ch);
                                }
                                *pos += 4;
                            }
                        }
                    }
                }
                other => out.push(other as char),
            }
        } else {
            // 非转义按 UTF-8 字符推进，避免截断多字节字符。
            let rest = std::str::from_utf8(&bytes[*pos..]).ok()?;
            let ch = rest.chars().next()?;
            out.push(ch);
            *pos += ch.len_utf8();
        }
    }
    None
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
        ] {
            assert!(parse(bad).is_err(), "should reject: {bad}");
        }
        assert_eq!(
            parse("\"\\u4f60\\u597d\"").expect("unicode"),
            JsonValue::String("你好".into())
        );
    }

    #[test]
    fn probe_is_string_aware() {
        assert_eq!(probe_format(b"PK\x03\x04rest"), FormatProbe::ZipUnsupported);
        assert_eq!(
            probe_format(&[0x1f, 0x8b, 0x08]),
            FormatProbe::ZipUnsupported
        );
        let valid = br#"{"schema":1,"updateUrl":"https://example.com/a/*b*/","desc":"http://not-a-comment","apps":[]}"#;
        assert_eq!(probe_format(valid), FormatProbe::StrictJson);
        let gkd = br#"{id: 1, globalGroups: [], apps: []}"#;
        assert_eq!(probe_format(gkd), FormatProbe::GkdUnsupported);
        let gkd2 = br#"{"groups":[], "apps":[{"matches":[]}], "action": 1}"#;
        assert_eq!(probe_format(gkd2), FormatProbe::GkdUnsupported);
        let non_gkd_json5 = br#"{schema: 1, id: 'a', desc: 'globalGroups matches action'}"#;
        assert_eq!(probe_format(non_gkd_json5), FormatProbe::Json5Unsupported);
        let single_gkd = br#"{schema: 1, id: 'a', desc: 'globalGroups'}"#;
        assert_eq!(probe_format(single_gkd), FormatProbe::Json5Unsupported);
        let commented_strict = br#"{"schema":1, // c
            "apps":[]}"#;
        assert_eq!(
            probe_format(commented_strict),
            FormatProbe::Json5Unsupported
        );
        let trailing = br#"{"schema":1,"apps":[],}"#;
        assert_eq!(probe_format(trailing), FormatProbe::Json5Unsupported);
    }
}
