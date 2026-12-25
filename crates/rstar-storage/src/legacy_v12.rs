//! schema v12 清理式迁移的分类器与结构感知 JSON 清理（SCOPE59 / ADR-0081）。
//!
//! 本模块只读 v11 形状的库，产出迁移预览、删除集合 `D`、BORROW 对方归一结果与
//! 逻辑状态摘要；迁移执行（[`crate::migrate_v12`]）复用同一结果，保证预检清单与
//! 实际删除同源。JSON 清理按 AST 路径删键，不做字符串查找；解析失败保持原值。
//!
//! 成员分摊仅服务历史清理：非 BORROW 的单默认成员全额（含零占位与 legacy-only
//! data/map）归一保留，其余带分摊/对方数据的非借贷记录进入删除集；BORROW 一律
//! 保留并归一为唯一同账本对方（软删仍有效）。

use std::collections::{BTreeMap, BTreeSet, HashMap};

use rusqlite::types::ValueRef;
use rusqlite::Connection;
use sha2::{Digest, Sha256};

use crate::seed::{DEFAULT_BOOK_ID, SEED_DEFAULT_GROUP_NAME};
use crate::tabular_import::format_amount_by_decimals;
use crate::StorageError;

/// 公告清理清单项（稳定 `kind` 码；只输出 `count > 0` 的项）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MigrationCleanupItem {
    /// 稳定分类码（见 ADR-0081 规则 C）
    pub kind: String,
    /// 笔数/行数
    pub count: i64,
    /// 涉及金额合计（分；仅删除记录类有值）
    pub amount_cents: Option<i64>,
    /// 涉及名称（按 id 排序或去重排序；无名称时为空）
    pub names: Vec<String>,
}

/// 将被删除的明细逐条明细。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeletedDetailInfo {
    /// 明细 id
    pub id: i64,
    /// 账本名
    pub book_name: String,
    /// 发生时间（毫秒 UTC）
    pub time_ms: i64,
    /// 账单类型
    pub detail_type: i64,
    /// 金额（分）
    pub amount_cents: i64,
    /// 币种 id
    pub currency_id: i64,
    /// 币种名
    pub currency_name: String,
    /// 原币金额（分；0 = 无）
    pub currency_amount_cents: i64,
    /// 账户名
    pub account_name: String,
    /// 转账对方账户名
    pub target_account_name: String,
    /// 一级分类名
    pub group_name: String,
    /// 二级分类名
    pub category_name: String,
    /// 备注
    pub remark: String,
    /// 分摊/对方摘要
    pub share_summary: String,
    /// 原因码（`legacy_split`/`corrupt_share`/`combo_cascade`/`refund_cascade`）
    pub reason_code: String,
}

/// 被规则 D 拆单（清空组合指针）的幸存记录。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ComboSplitDetailInfo {
    /// 明细 id
    pub id: i64,
    /// 账本名
    pub book_name: String,
    /// 发生时间（毫秒 UTC）
    pub time_ms: i64,
    /// 账单类型
    pub detail_type: i64,
    /// 金额（分）
    pub amount_cents: i64,
    /// 币种 id
    pub currency_id: i64,
    /// 币种名
    pub currency_name: String,
    /// 原币金额（分；0 = 无）
    pub currency_amount_cents: i64,
    /// 账户名
    pub account_name: String,
    /// 转账对方账户名
    pub target_account_name: String,
    /// 一级分类名
    pub group_name: String,
    /// 二级分类名
    pub category_name: String,
    /// 备注
    pub remark: String,
    /// 原组合组 id
    pub combo_group_id: i64,
    /// 原组合组名
    pub combo_name: String,
    /// 借贷对方成员 id（0 = 无）
    pub counterparty_member_id: i64,
    /// 借贷对方成员名
    pub counterparty_member_name: String,
    /// 借贷对方成员是否已软删
    pub counterparty_member_deleted: bool,
}

/// v12 迁移预览（预检、公告与三路恢复共用）。
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct MigrationPreview {
    /// 原库 schema 版本
    pub source_schema_version: i32,
    /// 临时快照文件 sha256（由调用方填写）
    pub source_digest: String,
    /// 将删除的明细（含闭包连删）
    pub deleted_details: Vec<DeletedDetailInfo>,
    /// 将删除的未软删记录数
    pub deleted_live_count: i64,
    /// 将删除的回收站记录数
    pub deleted_recycle_count: i64,
    /// 迁移后剩余明细数
    pub remaining_details_count: i64,
    /// 迁移后剩余明细金额合计（分）
    pub remaining_amount_sum: i64,
    /// 迁移前明细数
    pub source_details_count: i64,
    /// 迁移前明细金额合计（分）
    pub source_amount_sum: i64,
    /// 删除标签数
    pub tags_removed_count: i64,
    /// 删除商家数
    pub shops_removed_count: i64,
    /// 删除标签分组数（排除 seed 默认分组）
    pub tag_groups_removed_count: i64,
    /// 删除商家分组数（排除 seed 默认分组）
    pub shop_groups_removed_count: i64,
    /// 删除明细标签关联数
    pub detail_tags_removed_count: i64,
    /// 被清旧商家字段的明细行数
    pub details_with_shop_cleared_count: i64,
    /// 被清理的预算项名称
    pub budget_items_cleaned: Vec<String>,
    /// 被清理的保存筛选配置数
    pub saved_filters_cleaned_count: i64,
    /// 被清理的模板数
    pub templates_cleaned_count: i64,
    /// 被删除的自动映射行数
    pub auto_maps_removed_count: i64,
    /// BORROW 对方同 id 归一计数（不计入公告变化）
    pub loan_counterparties_normalized_count: i64,
    /// BORROW 对方被清空计数
    pub loan_counterparties_cleared_count: i64,
    /// 单默认成员分摊关联归一计数
    pub single_default_normalized_count: i64,
    /// 规则 D 拆单幸存记录数
    pub combo_groups_split_cleared_count: i64,
    /// 将删除的带图记录数
    pub deleted_with_photos_count: i64,
    /// 规则 D 拆单明细
    pub combo_split_details: Vec<ComboSplitDetailInfo>,
    /// 公告清理清单（只含非空项）
    pub cleanup_items: Vec<MigrationCleanupItem>,
    /// 是否有用户数据变化
    pub has_changes: bool,
    /// 是否必须弹升级清理公告（与 `has_changes` 同值）
    pub announcement_required: bool,
    /// v12 → v13 待迁退款子单与差额行数（仅 v12 预览有值）
    pub refund_rows_count: i64,
    /// v12 → v13 孤儿/异常退款行数（仅 v12 预览有值，不删除）
    pub orphan_count: i64,
}

/// v11 形状分类结果（含逻辑摘要与删除集合，供 expected 比对）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct V11Classification {
    /// 预览/公告数据
    pub preview: MigrationPreview,
    /// v11 形状逻辑状态摘要（hex）
    pub logical_state_digest: String,
    /// 排序后的删除集合 D
    pub deleted_ids: Vec<i64>,
    /// BORROW 对方归一结果（detail_id → member_id）
    pub borrow_links: BTreeMap<i64, i64>,
}

// ---------------------------------------------------------------------------
// 最小 JSON AST（无新依赖；64 位整数按整数解析，不经浮点）
// ---------------------------------------------------------------------------

/// 最小 JSON 值：保留对象键序；整数与小数分开保存。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Json {
    /// null
    Null,
    /// true/false
    Bool(bool),
    /// 64 位整数
    Int(i64),
    /// 非整数数字（保留原始字面量）
    Num(String),
    /// 字符串（已解转义）
    Str(String),
    /// 数组
    Arr(Vec<Json>),
    /// 对象（保持键序）
    Obj(Vec<(String, Json)>),
}

impl Json {
    /// 取对象字段（重复键取最后一个）。
    pub fn get(&self, key: &str) -> Option<&Json> {
        match self {
            Json::Obj(fields) => fields.iter().rev().find(|(k, _)| k == key).map(|(_, v)| v),
            _ => None,
        }
    }

    /// 数组视图。
    pub fn as_array(&self) -> Option<&[Json]> {
        match self {
            Json::Arr(items) => Some(items),
            _ => None,
        }
    }

    /// 字符串视图。
    pub fn as_str(&self) -> Option<&str> {
        match self {
            Json::Str(s) => Some(s),
            _ => None,
        }
    }

    /// 整数视图（`Int` 或可解析为整数的字符串）。
    pub fn as_i64(&self) -> Option<i64> {
        match self {
            Json::Int(n) => Some(*n),
            Json::Str(s) => s.trim().parse().ok(),
            _ => None,
        }
    }

    /// 从对象删除指定顶层键；返回是否实际删除。
    pub fn remove_key(&mut self, key: &str) -> bool {
        match self {
            Json::Obj(fields) => {
                let before = fields.len();
                fields.retain(|(k, _)| k != key);
                fields.len() != before
            }
            _ => false,
        }
    }

    /// 序列化为紧凑 JSON 文本。
    pub fn to_json_string(&self) -> String {
        let mut out = String::new();
        self.write_to(&mut out);
        out
    }

    fn write_to(&self, out: &mut String) {
        match self {
            Json::Null => out.push_str("null"),
            Json::Bool(true) => out.push_str("true"),
            Json::Bool(false) => out.push_str("false"),
            Json::Int(n) => out.push_str(&n.to_string()),
            Json::Num(raw) => out.push_str(raw),
            Json::Str(s) => write_json_string(s, out),
            Json::Arr(items) => {
                out.push('[');
                for (i, item) in items.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    item.write_to(out);
                }
                out.push(']');
            }
            Json::Obj(fields) => {
                out.push('{');
                for (i, (k, v)) in fields.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    write_json_string(k, out);
                    out.push(':');
                    v.write_to(out);
                }
                out.push('}');
            }
        }
    }
}

fn write_json_string(s: &str, out: &mut String) {
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            '\u{08}' => out.push_str("\\b"),
            '\u{0c}' => out.push_str("\\f"),
            c if (c as u32) < 0x20 => {
                out.push_str(&format!("\\u{:04x}", c as u32));
            }
            c => out.push(c),
        }
    }
    out.push('"');
}

struct JsonParser<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> JsonParser<'a> {
    fn new(text: &'a str) -> Self {
        Self {
            bytes: text.as_bytes(),
            pos: 0,
        }
    }

    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    fn skip_ws(&mut self) {
        while let Some(b) = self.peek() {
            if matches!(b, b' ' | b'\t' | b'\n' | b'\r') {
                self.pos += 1;
            } else {
                break;
            }
        }
    }

    fn parse_value(&mut self) -> Option<Json> {
        self.skip_ws();
        match self.peek()? {
            b'n' => self.parse_literal(b"null", Json::Null),
            b't' => self.parse_literal(b"true", Json::Bool(true)),
            b'f' => self.parse_literal(b"false", Json::Bool(false)),
            b'"' => self.parse_string().map(Json::Str),
            b'[' => self.parse_array(),
            b'{' => self.parse_object(),
            b'-' | b'0'..=b'9' => self.parse_number(),
            _ => None,
        }
    }

    fn parse_literal(&mut self, lit: &[u8], value: Json) -> Option<Json> {
        if self.bytes.get(self.pos..self.pos + lit.len())? == lit {
            self.pos += lit.len();
            Some(value)
        } else {
            None
        }
    }

    fn parse_string(&mut self) -> Option<String> {
        if self.peek()? != b'"' {
            return None;
        }
        self.pos += 1;
        let mut out = String::new();
        loop {
            let b = self.peek()?;
            self.pos += 1;
            match b {
                b'"' => return Some(out),
                b'\\' => {
                    let esc = self.peek()?;
                    self.pos += 1;
                    match esc {
                        b'"' => out.push('"'),
                        b'\\' => out.push('\\'),
                        b'/' => out.push('/'),
                        b'b' => out.push('\u{08}'),
                        b'f' => out.push('\u{0c}'),
                        b'n' => out.push('\n'),
                        b'r' => out.push('\r'),
                        b't' => out.push('\t'),
                        b'u' => {
                            let unit = self.parse_hex4()?;
                            if (0xD800..=0xDBFF).contains(&unit) {
                                // 代理对：需要紧随 \uDC00..\uDFFF
                                if self.peek()? != b'\\' {
                                    return None;
                                }
                                self.pos += 1;
                                if self.peek()? != b'u' {
                                    return None;
                                }
                                self.pos += 1;
                                let low = self.parse_hex4()?;
                                if !(0xDC00..=0xDFFF).contains(&low) {
                                    return None;
                                }
                                let cp = 0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00);
                                out.push(char::from_u32(cp)?);
                            } else if (0xDC00..=0xDFFF).contains(&unit) {
                                return None;
                            } else {
                                out.push(char::from_u32(unit)?);
                            }
                        }
                        _ => return None,
                    }
                }
                _ => {
                    // 按 UTF-8 字符解码（含多字节）
                    let start = self.pos - 1;
                    let width = utf8_width(b)?;
                    let end = start + width;
                    if end > self.bytes.len() {
                        return None;
                    }
                    let s = std::str::from_utf8(&self.bytes[start..end]).ok()?;
                    out.push_str(s);
                    self.pos = end;
                }
            }
        }
    }

    fn parse_hex4(&mut self) -> Option<u32> {
        let mut value: u32 = 0;
        for _ in 0..4 {
            let b = self.peek()?;
            self.pos += 1;
            let digit = match b {
                b'0'..=b'9' => u32::from(b - b'0'),
                b'a'..=b'f' => u32::from(b - b'a') + 10,
                b'A'..=b'F' => u32::from(b - b'A') + 10,
                _ => return None,
            };
            value = value * 16 + digit;
        }
        Some(value)
    }

    fn parse_number(&mut self) -> Option<Json> {
        let start = self.pos;
        if self.peek() == Some(b'-') {
            self.pos += 1;
        }
        let digits_start = self.pos;
        while matches!(self.peek(), Some(b'0'..=b'9')) {
            self.pos += 1;
        }
        if self.pos == digits_start {
            return None;
        }
        let mut is_float = false;
        if self.peek() == Some(b'.') {
            is_float = true;
            self.pos += 1;
            let frac_start = self.pos;
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.pos += 1;
            }
            if self.pos == frac_start {
                return None;
            }
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            is_float = true;
            self.pos += 1;
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.pos += 1;
            }
            let exp_start = self.pos;
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.pos += 1;
            }
            if self.pos == exp_start {
                return None;
            }
        }
        let raw = std::str::from_utf8(&self.bytes[start..self.pos]).ok()?;
        if is_float {
            Some(Json::Num(raw.to_string()))
        } else {
            raw.parse::<i64>().ok().map(Json::Int)
        }
    }

    fn parse_array(&mut self) -> Option<Json> {
        if self.peek()? != b'[' {
            return None;
        }
        self.pos += 1;
        let mut items = Vec::new();
        self.skip_ws();
        if self.peek() == Some(b']') {
            self.pos += 1;
            return Some(Json::Arr(items));
        }
        loop {
            let value = self.parse_value()?;
            items.push(value);
            self.skip_ws();
            match self.peek()? {
                b',' => {
                    self.pos += 1;
                }
                b']' => {
                    self.pos += 1;
                    return Some(Json::Arr(items));
                }
                _ => return None,
            }
        }
    }

    fn parse_object(&mut self) -> Option<Json> {
        if self.peek()? != b'{' {
            return None;
        }
        self.pos += 1;
        let mut fields = Vec::new();
        self.skip_ws();
        if self.peek() == Some(b'}') {
            self.pos += 1;
            return Some(Json::Obj(fields));
        }
        loop {
            self.skip_ws();
            let key = self.parse_string()?;
            self.skip_ws();
            if self.peek()? != b':' {
                return None;
            }
            self.pos += 1;
            let value = self.parse_value()?;
            fields.push((key, value));
            self.skip_ws();
            match self.peek()? {
                b',' => {
                    self.pos += 1;
                }
                b'}' => {
                    self.pos += 1;
                    return Some(Json::Obj(fields));
                }
                _ => return None,
            }
        }
    }
}

fn utf8_width(first: u8) -> Option<usize> {
    if first < 0x80 {
        Some(1)
    } else if first & 0xE0 == 0xC0 {
        Some(2)
    } else if first & 0xF0 == 0xE0 {
        Some(3)
    } else if first & 0xF8 == 0xF0 {
        Some(4)
    } else {
        None
    }
}

/// 解析 JSON 文本；尾随非空白字符视为失败。
pub fn parse_json(text: &str) -> Option<Json> {
    let mut parser = JsonParser::new(text);
    let value = parser.parse_value()?;
    parser.skip_ws();
    if parser.pos == parser.bytes.len() {
        Some(value)
    } else {
        None
    }
}

// ---------------------------------------------------------------------------
// 结构感知 JSON 清理（迁移、分类计数与测试共用）
// ---------------------------------------------------------------------------

/// 清理 `budget_items.scope_json`：仅保留 `groups/categories/accounts` 三个合法数组。
///
/// 返回 `(新值, 是否有变化)`；有变化时 `None` 表示应写 `NULL`（空范围/非对象/非法）。
/// 无变化时调用方保持原值。
pub fn clean_budget_scope(raw: Option<&str>) -> (Option<String>, bool) {
    let Some(text) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
        return (None, false);
    };
    let Some(parsed) = parse_json(text) else {
        return (None, true);
    };
    let Json::Obj(fields) = parsed else {
        return (None, true);
    };
    let allowed = ["groups", "categories", "accounts"];
    let mut changed = false;
    let mut kept: Vec<(String, Json)> = Vec::new();
    for (key, value) in fields {
        if !allowed.contains(&key.as_str()) {
            changed = true;
            continue;
        }
        let valid = match &value {
            Json::Arr(items) => items.iter().all(|v| matches!(v, Json::Int(id) if *id > 0)),
            _ => false,
        };
        if valid {
            kept.push((key, value));
        } else {
            changed = true;
        }
    }
    if !changed {
        return (None, false);
    }
    if kept.is_empty() {
        return (None, true);
    }
    (Some(Json::Obj(kept).to_json_string()), true)
}

/// 清理 `saved_filters_*`：按每个数组元素的嵌套 `filter` 子对象删
/// `tagIds/memberIds/shopId`；返回 `(新值, 是否有变化, 被清理筛选名)`。
pub fn clean_saved_filters(raw: &str) -> (String, bool, Vec<String>) {
    let Some(parsed) = parse_json(raw) else {
        return (raw.to_string(), false, Vec::new());
    };
    let Json::Arr(mut items) = parsed else {
        return (raw.to_string(), false, Vec::new());
    };
    let mut changed_any = false;
    let mut names: Vec<String> = Vec::new();
    for item in &mut items {
        let Json::Obj(fields) = item else {
            continue;
        };
        let mut row_changed = false;
        for (key, value) in fields.iter_mut() {
            if key != "filter" {
                continue;
            }
            if let Json::Obj(_) = value {
                for drop_key in ["tagIds", "memberIds", "shopId"] {
                    if value.remove_key(drop_key) {
                        row_changed = true;
                    }
                }
            }
        }
        if row_changed {
            changed_any = true;
            if let Some(name) = item.get("name").and_then(Json::as_str) {
                if !name.trim().is_empty() {
                    names.push(name.to_string());
                }
            }
        }
    }
    if !changed_any {
        return (raw.to_string(), false, Vec::new());
    }
    (Json::Arr(items).to_json_string(), true, names)
}

/// 清理 `templates.detail_json`：删顶层 `shopId/shopName/tagIds`。
/// 解析失败或非对象保持原值。
pub fn clean_template_json(raw: &str) -> (String, bool) {
    let Some(parsed) = parse_json(raw) else {
        return (raw.to_string(), false);
    };
    let Json::Obj(_) = &parsed else {
        return (raw.to_string(), false);
    };
    let mut obj = parsed;
    let mut changed = false;
    for key in ["shopId", "shopName", "tagIds"] {
        if obj.remove_key(key) {
            changed = true;
        }
    }
    if changed {
        (obj.to_json_string(), true)
    } else {
        (raw.to_string(), false)
    }
}

// ---------------------------------------------------------------------------
// legacy member_amount_json 解析与分类
// ---------------------------------------------------------------------------

/// legacy 成员 JSON 的解析形态。
#[derive(Debug, Clone, PartialEq, Eq)]
enum LegacyParsed {
    /// 空/空白/null/[]/{}（或空 data）
    Empty,
    /// `{"data":[{...}]}`：每个元素解析为 Some((member_id, amount_cents)) 或 None（无效条目）
    Data(Vec<Option<(i64, i64)>>),
    /// `{"<id>": amount}` map 形态
    Map(Vec<Option<(i64, i64)>>),
    /// 无法解析/顶层非空数组/其他形态
    Corrupt,
}

impl LegacyParsed {
    fn is_empty(&self) -> bool {
        matches!(self, LegacyParsed::Empty)
    }

    /// 是否含可判定的损坏/非法条目（解析失败、无效条目、负金额、非 data/map）。
    fn is_dirty(&self) -> bool {
        match self {
            LegacyParsed::Empty => false,
            LegacyParsed::Corrupt => true,
            LegacyParsed::Data(v) | LegacyParsed::Map(v) => v.iter().any(|e| match e {
                None => true,
                Some((_, amount)) => *amount < 0,
            }),
        }
    }
}

/// 供历史分析/测试复用的成员 json 预扫描：返回 `(是否空, 条目列表, 是否损坏/含非法条目)`。
#[allow(dead_code)]
pub(crate) fn legacy_member_entries(raw: Option<&str>) -> (bool, Vec<Option<(i64, i64)>>, bool) {
    let parsed = parse_legacy_member_json(raw);
    let dirty = parsed.is_dirty();
    match parsed {
        LegacyParsed::Empty => (true, Vec::new(), false),
        LegacyParsed::Corrupt => (false, Vec::new(), true),
        LegacyParsed::Data(v) | LegacyParsed::Map(v) => (false, v, dirty),
    }
}

fn legacy_amount_cents_from_text(text: &str) -> Option<i64> {
    let text = text.trim().trim_matches('"').trim();
    let (negative, text) = match text.strip_prefix('-') {
        Some(rest) => (true, rest),
        None => (false, text),
    };
    let (int_part, frac_part) = match text.split_once('.') {
        Some((i, f)) => (i, Some(f)),
        None => (text, None),
    };
    if int_part.is_empty() || !int_part.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let int_value: i64 = int_part.parse().ok()?;
    let cents = match frac_part {
        None => int_value,
        Some(frac) => {
            if frac.is_empty() || !frac.bytes().all(|b| b.is_ascii_digit()) {
                return None;
            }
            let digits: Vec<u8> = frac.bytes().map(|b| b - b'0').collect();
            let tens = i64::from(*digits.first().unwrap_or(&0));
            let ones = i64::from(*digits.get(1).unwrap_or(&0));
            let mut frac_cents = tens * 10 + ones;
            if digits.get(2).copied().unwrap_or(0) >= 5 {
                frac_cents += 1;
            }
            int_value.checked_mul(100)?.checked_add(frac_cents)?
        }
    };
    Some(if negative { -cents } else { cents })
}

fn legacy_amount_cents_json(value: &Json) -> Option<i64> {
    match value {
        Json::Int(n) => Some(*n),
        Json::Num(raw) => {
            // 小数按元→分（与旧 helper 同口径）；指数形式不支持
            if raw.contains('e') || raw.contains('E') {
                return None;
            }
            legacy_amount_cents_from_text(raw)
        }
        Json::Str(s) => legacy_amount_cents_from_text(s),
        _ => None,
    }
}

fn legacy_data_entry(item: &Json) -> Option<(i64, i64)> {
    let Json::Obj(_) = item else {
        return None;
    };
    let member_id = item.get("memberId").and_then(Json::as_i64)?;
    let amount = legacy_amount_cents_json(item.get("amount")?)?;
    Some((member_id, amount))
}

/// 解析 legacy `member_amount_json`。顶层非空数组或其他形态为 `Corrupt`。
fn parse_legacy_member_json(raw: Option<&str>) -> LegacyParsed {
    let Some(text) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
        return LegacyParsed::Empty;
    };
    let Some(parsed) = parse_json(text) else {
        return LegacyParsed::Corrupt;
    };
    match parsed {
        Json::Null => LegacyParsed::Empty,
        Json::Arr(items) => {
            if items.is_empty() {
                LegacyParsed::Empty
            } else {
                LegacyParsed::Corrupt
            }
        }
        Json::Obj(fields) => {
            if fields.is_empty() {
                return LegacyParsed::Empty;
            }
            let has_data_key = fields.iter().any(|(k, _)| k == "data");
            if has_data_key {
                let Some(data) = fields.iter().find(|(k, _)| k == "data").map(|(_, v)| v) else {
                    return LegacyParsed::Corrupt;
                };
                let Json::Arr(items) = data else {
                    return LegacyParsed::Corrupt;
                };
                if items.is_empty() {
                    return LegacyParsed::Empty;
                }
                let entries = items.iter().map(legacy_data_entry).collect();
                return LegacyParsed::Data(entries);
            }
            let entries = fields
                .iter()
                .map(|(key, value)| {
                    let member_id: i64 = key.trim().parse().ok()?;
                    let amount = legacy_amount_cents_json(value)?;
                    Some((member_id, amount))
                })
                .collect();
            LegacyParsed::Map(entries)
        }
        _ => LegacyParsed::Corrupt,
    }
}

#[derive(Debug, Clone, Default)]
struct MemberRow {
    id: i64,
    book_id: i64,
    name: String,
    is_default: bool,
    deleted: bool,
}

#[derive(Debug, Clone)]
struct RelRow {
    member_id: i64,
    amount_cents: i64,
}

#[derive(Debug, Clone)]
struct DetailRow {
    id: i64,
    book_id: i64,
    detail_type: i64,
    from_src: i64,
    time_ms: i64,
    amount_cents: i64,
    currency_id: i64,
    currency_amount_cents: Option<i64>,
    account_id: Option<i64>,
    target_account_id: Option<i64>,
    group_id: Option<i64>,
    category_id: Option<i64>,
    combo_group_id: Option<i64>,
    combo_name: Option<String>,
    deleted: bool,
    remark: Option<String>,
    img_json: Option<String>,
    member_amount_json: Option<String>,
    cycle_id: Option<i64>,
    shop_id: Option<i64>,
    shop_name: Option<String>,
}

#[derive(Debug, Default)]
struct Maps {
    books: HashMap<i64, String>,
    book_currencies: HashMap<i64, i64>,
    accounts: HashMap<i64, String>,
    groups: HashMap<i64, String>,
    categories: HashMap<i64, String>,
    currencies: HashMap<i64, String>,
    currency_decimals: HashMap<i64, i64>,
}

fn load_maps(conn: &Connection) -> Result<Maps, StorageError> {
    let mut maps = Maps::default();
    let mut stmt = conn.prepare("SELECT id, name, currency_id FROM books")?;
    for row in stmt.query_map([], |r| {
        Ok((
            r.get::<_, i64>(0)?,
            r.get::<_, String>(1)?,
            r.get::<_, i64>(2)?,
        ))
    })? {
        let (id, name, currency_id) = row?;
        maps.books.insert(id, name);
        maps.book_currencies.insert(id, currency_id);
    }
    let mut stmt = conn.prepare("SELECT id, name FROM accounts")?;
    for row in stmt.query_map([], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?)))? {
        let (id, name) = row?;
        maps.accounts.insert(id, name);
    }
    let mut stmt = conn.prepare("SELECT id, name FROM type_groups")?;
    for row in stmt.query_map([], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?)))? {
        let (id, name) = row?;
        maps.groups.insert(id, name);
    }
    let mut stmt = conn.prepare("SELECT id, name FROM categories")?;
    for row in stmt.query_map([], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?)))? {
        let (id, name) = row?;
        maps.categories.insert(id, name);
    }
    let mut stmt = conn.prepare("SELECT id, name, decimals FROM currencies")?;
    for row in stmt.query_map([], |r| {
        Ok((
            r.get::<_, i64>(0)?,
            r.get::<_, String>(1)?,
            r.get::<_, i64>(2)?,
        ))
    })? {
        let (id, name, decimals) = row?;
        maps.currencies.insert(id, name);
        maps.currency_decimals.insert(id, decimals);
    }
    Ok(maps)
}

fn load_members(conn: &Connection) -> Result<HashMap<i64, MemberRow>, StorageError> {
    let mut out = HashMap::new();
    let mut stmt =
        conn.prepare("SELECT id, book_id, name, is_default, deleted FROM members ORDER BY id")?;
    for row in stmt.query_map([], |r| {
        Ok(MemberRow {
            id: r.get(0)?,
            book_id: r.get(1)?,
            name: r.get(2)?,
            is_default: r.get::<_, i64>(3)? != 0,
            deleted: r.get::<_, i64>(4)? != 0,
        })
    })? {
        let m = row?;
        out.insert(m.id, m);
    }
    Ok(out)
}

fn load_details(conn: &Connection) -> Result<Vec<DetailRow>, StorageError> {
    let mut stmt = conn.prepare(
        "SELECT id, book_id, detail_type, from_src, time_ms, amount_cents, currency_id,
                currency_amount_cents, account_id, target_account_id, group_id, category_id,
                combo_group_id, combo_name, deleted, remark, img_json, member_amount_json,
                cycle_id, shop_id, shop_name
         FROM details ORDER BY id",
    )?;
    let rows = stmt.query_map([], |r| {
        Ok(DetailRow {
            id: r.get(0)?,
            book_id: r.get(1)?,
            detail_type: r.get(2)?,
            from_src: r.get(3)?,
            time_ms: r.get(4)?,
            amount_cents: r.get(5)?,
            currency_id: r.get(6)?,
            currency_amount_cents: r.get(7)?,
            account_id: r.get(8)?,
            target_account_id: r.get(9)?,
            group_id: r.get(10)?,
            category_id: r.get(11)?,
            combo_group_id: r.get(12)?,
            combo_name: r.get(13)?,
            deleted: r.get::<_, i64>(14)? != 0,
            remark: r.get(15)?,
            img_json: r.get(16)?,
            member_amount_json: r.get(17)?,
            cycle_id: r.get(18)?,
            shop_id: r.get(19)?,
            shop_name: r.get(20)?,
        })
    })?;
    Ok(rows.collect::<Result<Vec<_>, _>>()?)
}

fn load_relations(conn: &Connection) -> Result<HashMap<i64, Vec<RelRow>>, StorageError> {
    let mut out: HashMap<i64, Vec<RelRow>> = HashMap::new();
    let mut stmt = conn.prepare(
        "SELECT detail_id, member_id, amount_cents FROM detail_members
         ORDER BY detail_id, member_id",
    )?;
    for row in stmt.query_map([], |r| {
        Ok((
            r.get::<_, i64>(0)?,
            RelRow {
                member_id: r.get(1)?,
                amount_cents: r.get(2)?,
            },
        ))
    })? {
        let (detail_id, rel) = row?;
        out.entry(detail_id).or_default().push(rel);
    }
    Ok(out)
}

/// 读取当前 `PRAGMA user_version`（分类器只在 v11 形状上运行）。
fn pragma_version(conn: &Connection) -> Result<i32, StorageError> {
    Ok(conn.query_row("PRAGMA user_version", [], |r| r.get(0))?)
}

fn member_is_default_same_book(
    members: &HashMap<i64, MemberRow>,
    member_id: i64,
    book_id: i64,
) -> Option<&MemberRow> {
    members
        .get(&member_id)
        .filter(|m| m.book_id == book_id && m.is_default)
}

/// 规则 A（非 BORROW）分类。
enum NonBorrowAction {
    KeepNormal,
    SingleDefault,
    Delete(&'static str),
}

fn classify_non_borrow(
    d: &DetailRow,
    rels: &[RelRow],
    members: &HashMap<i64, MemberRow>,
) -> NonBorrowAction {
    let legacy = parse_legacy_member_json(d.member_amount_json.as_deref());
    if rels.is_empty() && legacy.is_empty() {
        return NonBorrowAction::KeepNormal;
    }
    // A.2a：relation 恰 1 行默认成员，金额 = 父金额或 0 占位；legacy 为空或单默认全额
    if rels.len() == 1 {
        let rel = &rels[0];
        let rel_ok = rel.amount_cents >= 0
            && (rel.amount_cents == d.amount_cents || rel.amount_cents == 0)
            && member_is_default_same_book(members, rel.member_id, d.book_id).is_some();
        if rel_ok {
            let legacy_ok = match &legacy {
                LegacyParsed::Empty => true,
                LegacyParsed::Data(entries) | LegacyParsed::Map(entries) => {
                    entries.len() == 1
                        && match &entries[0] {
                            Some((member_id, amount)) => {
                                *amount >= 0
                                    && *amount == d.amount_cents
                                    && member_is_default_same_book(members, *member_id, d.book_id)
                                        .is_some()
                            }
                            None => false,
                        }
                }
                LegacyParsed::Corrupt => false,
            };
            if legacy_ok {
                return NonBorrowAction::SingleDefault;
            }
        }
    }
    // A.2b：relation 0 行 + legacy-only 单默认全额（条目总数恰为 1）
    if rels.is_empty() {
        if let LegacyParsed::Data(entries) | LegacyParsed::Map(entries) = &legacy {
            if entries.len() == 1 {
                if let Some((member_id, amount)) = &entries[0] {
                    if *amount >= 0
                        && *amount == d.amount_cents
                        && member_is_default_same_book(members, *member_id, d.book_id).is_some()
                    {
                        return NonBorrowAction::SingleDefault;
                    }
                }
            }
        }
        // 其余 legacy-only 带成员数据 → 删除
        let reason = if legacy.is_dirty() {
            "corrupt_share"
        } else {
            "legacy_split"
        };
        return NonBorrowAction::Delete(reason);
    }
    // 其余带 relation 的非 BORROW → 删除
    let corrupt = legacy.is_dirty()
        || rels.iter().any(|r| r.amount_cents < 0)
        || rels.iter().any(|r| {
            !members
                .get(&r.member_id)
                .map(|m| m.book_id == d.book_id)
                .unwrap_or(false)
        });
    NonBorrowAction::Delete(if corrupt {
        "corrupt_share"
    } else {
        "legacy_split"
    })
}

/// 规则 B（BORROW）归一：返回写入新 `detail_members` 的唯一有效同账本成员 id。
fn classify_borrow(
    d: &DetailRow,
    rels: &[RelRow],
    members: &HashMap<i64, MemberRow>,
) -> (Option<i64>, bool) {
    let legacy = parse_legacy_member_json(d.member_amount_json.as_deref());
    let mut r_set: BTreeSet<i64> = BTreeSet::new();
    let mut dirty_relation = false;
    for rel in rels {
        match members.get(&rel.member_id) {
            Some(m) if m.book_id == d.book_id => {
                r_set.insert(rel.member_id);
            }
            _ => dirty_relation = true,
        }
    }
    let mut l_set: BTreeSet<i64> = BTreeSet::new();
    if let LegacyParsed::Data(entries) | LegacyParsed::Map(entries) = &legacy {
        for &(member_id, amount) in entries.iter().flatten() {
            if amount >= 0 {
                if let Some(m) = members.get(&member_id) {
                    if m.book_id == d.book_id {
                        l_set.insert(member_id);
                    }
                }
            }
        }
    }
    let legacy_dirty = legacy.is_dirty();
    if r_set.len() > 1 {
        return (None, true);
    }
    if r_set.len() == 1 {
        return (r_set.iter().next().copied(), false);
    }
    if l_set.len() == 1 {
        return (l_set.iter().next().copied(), false);
    }
    if l_set.len() > 1 {
        return (None, true);
    }
    // R 空、L 空：脏 relation / 损坏 legacy 计 cleared，纯干净无数据不计
    (None, dirty_relation || legacy_dirty)
}

/// 计算 v11 形状的分类结果（预览、expected 与迁移共用）。
pub fn classify_v11(conn: &Connection) -> Result<V11Classification, StorageError> {
    let version = pragma_version(conn)?;
    if version != 11 {
        return Err(StorageError::Invalid(format!(
            "MIGRATION_ERR:invalid_target: 分类器只接受 v11 形状，当前 user_version={version}"
        )));
    }
    let maps = load_maps(conn)?;
    let members = load_members(conn)?;
    let details = load_details(conn)?;
    let relations = load_relations(conn)?;

    let mut deleted: BTreeMap<i64, &'static str> = BTreeMap::new();
    let mut borrow_links: BTreeMap<i64, i64> = BTreeMap::new();
    let mut single_default_count: i64 = 0;
    let mut loan_cleared_count: i64 = 0;

    for d in &details {
        let rels = relations.get(&d.id).map(Vec::as_slice).unwrap_or(&[]);
        if d.detail_type == 3 {
            let (link, cleared) = classify_borrow(d, rels, &members);
            if let Some(mid) = link {
                borrow_links.insert(d.id, mid);
            }
            if cleared {
                loan_cleared_count += 1;
            }
            continue;
        }
        match classify_non_borrow(d, rels, &members) {
            NonBorrowAction::KeepNormal => {}
            NonBorrowAction::SingleDefault => {
                single_default_count += 1;
            }
            NonBorrowAction::Delete(reason) => {
                deleted.insert(d.id, reason);
            }
        }
    }

    // 规则 D：组合展开 ↔ 退款闭包迭代到不动点
    let mut groups: HashMap<i64, Vec<i64>> = HashMap::new();
    for d in &details {
        if let Some(gid) = d.combo_group_id {
            groups.entry(gid).or_default().push(d.id);
        }
    }
    let by_id: HashMap<i64, &DetailRow> = details.iter().map(|d| (d.id, d)).collect();
    loop {
        let mut changed = false;
        for group_ids in groups.values() {
            let rows: Vec<&DetailRow> = group_ids
                .iter()
                .filter_map(|id| by_id.get(id).copied())
                .collect();
            let has_borrow = rows.iter().any(|r| r.detail_type == 3);
            let non_borrow: Vec<&DetailRow> = rows
                .iter()
                .copied()
                .filter(|r| r.detail_type != 3)
                .collect();
            if has_borrow {
                if non_borrow.iter().any(|r| deleted.contains_key(&r.id)) {
                    for r in non_borrow {
                        if r.detail_type != 3 {
                            if let std::collections::btree_map::Entry::Vacant(slot) =
                                deleted.entry(r.id)
                            {
                                slot.insert("combo_cascade");
                                changed = true;
                            }
                        }
                    }
                }
            } else if rows.iter().any(|r| deleted.contains_key(&r.id)) {
                for r in &rows {
                    if let std::collections::btree_map::Entry::Vacant(slot) = deleted.entry(r.id) {
                        slot.insert("combo_cascade");
                        changed = true;
                    }
                }
            }
        }
        // 退款闭包：对 D 中每行 p，from_src=5 AND cycle_id=p.id AND detail_type<>3
        let current_d: BTreeSet<i64> = deleted.keys().copied().collect();
        for d in &details {
            if d.from_src == 5
                && d.detail_type != 3
                && !deleted.contains_key(&d.id)
                && d.cycle_id.map(|c| current_d.contains(&c)).unwrap_or(false)
            {
                deleted.insert(d.id, "refund_cascade");
                changed = true;
            }
        }
        if !changed {
            break;
        }
    }

    // 幸存且被拆单（组内含 BORROW）的记录
    let combo_split_ids: BTreeSet<i64> = details
        .iter()
        .filter(|d| !deleted.contains_key(&d.id))
        .filter(|d| {
            d.combo_group_id
                .map(|gid| {
                    groups
                        .get(&gid)
                        .map(|ids| {
                            ids.iter().any(|id| {
                                by_id.get(id).map(|r| r.detail_type == 3).unwrap_or(false)
                            })
                        })
                        .unwrap_or(false)
                })
                .unwrap_or(false)
        })
        .map(|d| d.id)
        .collect();

    let deleted_ids: Vec<i64> = deleted.keys().copied().collect();

    // 旧表统计（seed 默认空分组不计）
    let mut tag_groups_names: Vec<String> = Vec::new();
    {
        let mut stmt = conn.prepare("SELECT id, book_id, name FROM tag_groups ORDER BY id")?;
        let rows: Vec<(i64, i64, String)> = stmt
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
            .collect::<Result<Vec<_>, _>>()?;
        for (id, book_id, name) in rows {
            if is_seed_default_group(conn, "tag_groups", "tags", id, book_id, &name)? {
                continue;
            }
            tag_groups_names.push(name);
        }
    }
    let mut shop_groups_names: Vec<String> = Vec::new();
    {
        let mut stmt = conn.prepare("SELECT id, book_id, name FROM shop_groups ORDER BY id")?;
        let rows: Vec<(i64, i64, String)> = stmt
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
            .collect::<Result<Vec<_>, _>>()?;
        for (id, book_id, name) in rows {
            if is_seed_default_group(conn, "shop_groups", "shops", id, book_id, &name)? {
                continue;
            }
            shop_groups_names.push(name);
        }
    }
    let tags_names: Vec<String> = conn
        .prepare("SELECT name FROM tags ORDER BY id")?
        .query_map([], |r| r.get::<_, String>(0))?
        .collect::<Result<Vec<_>, _>>()?;
    let shops_names: Vec<String> = conn
        .prepare("SELECT name FROM shops ORDER BY id")?
        .query_map([], |r| r.get::<_, String>(0))?
        .collect::<Result<Vec<_>, _>>()?;
    let detail_tags_count: i64 =
        conn.query_row("SELECT COUNT(*) FROM detail_tags", [], |r| r.get(0))?;
    let details_with_shop_cleared_count: i64 = details
        .iter()
        .filter(|d| {
            d.shop_id.is_some()
                || d.shop_name
                    .as_deref()
                    .map(|s| !s.trim().is_empty())
                    .unwrap_or(false)
        })
        .count() as i64;

    // 预算范围清理
    let mut budget_items_cleaned: Vec<String> = Vec::new();
    {
        let mut stmt = conn.prepare("SELECT name, scope_json FROM budget_items ORDER BY id")?;
        let rows: Vec<(String, Option<String>)> = stmt
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect::<Result<Vec<_>, _>>()?;
        for (name, scope) in rows {
            let (_, changed) = clean_budget_scope(scope.as_deref());
            if changed {
                budget_items_cleaned.push(name);
            }
        }
    }

    // 保存的筛选
    let mut saved_filters_cleaned_count: i64 = 0;
    let mut saved_filter_names: Vec<String> = Vec::new();
    {
        let mut stmt = conn.prepare(
            "SELECT key, value FROM configs WHERE key LIKE 'saved_filters_%' ORDER BY key",
        )?;
        let rows: Vec<(String, String)> = stmt
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect::<Result<Vec<_>, _>>()?;
        for (key, value) in rows {
            let (_, changed, mut names) = clean_saved_filters(&value);
            if changed {
                saved_filters_cleaned_count += 1;
                if names.is_empty() {
                    names.push(key);
                }
                saved_filter_names.extend(names);
            }
        }
    }

    // 模板
    let mut templates_cleaned_count: i64 = 0;
    let mut template_names: Vec<String> = Vec::new();
    {
        let mut stmt = conn.prepare("SELECT name, detail_json FROM templates ORDER BY id")?;
        let rows: Vec<(String, Option<String>)> = stmt
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect::<Result<Vec<_>, _>>()?;
        for (name, detail_json) in rows {
            let Some(raw) = detail_json.as_deref() else {
                continue;
            };
            let (_, changed) = clean_template_json(raw);
            if changed {
                templates_cleaned_count += 1;
                template_names.push(name);
            }
        }
    }

    let auto_maps_removed_count: i64 = conn.query_row(
        "SELECT COUNT(*) FROM auto_maps WHERE map_kind IN ('shop','tag','member')",
        [],
        |r| r.get(0),
    )?;

    // 预览明细
    let book_name = |id: i64| maps.books.get(&id).cloned().unwrap_or_default();
    let currency_name = |id: i64| maps.currencies.get(&id).cloned().unwrap_or_default();
    let account_name = |id: Option<i64>| {
        id.and_then(|v| maps.accounts.get(&v).cloned())
            .unwrap_or_default()
    };
    let group_name = |id: Option<i64>| {
        id.and_then(|v| maps.groups.get(&v).cloned())
            .unwrap_or_default()
    };
    let category_name = |id: Option<i64>| {
        id.and_then(|v| maps.categories.get(&v).cloned())
            .unwrap_or_default()
    };

    let source_details_count = details.len() as i64;
    let source_amount_sum: i64 = details.iter().map(|d| d.amount_cents).sum();
    let mut deleted_live_count = 0i64;
    let mut deleted_recycle_count = 0i64;
    let mut deleted_sum = 0i64;
    let mut deleted_with_photos_count = 0i64;
    let mut deleted_details: Vec<DeletedDetailInfo> = Vec::new();
    for d in &details {
        let Some(reason) = deleted.get(&d.id) else {
            continue;
        };
        if d.deleted {
            deleted_recycle_count += 1;
        } else {
            deleted_live_count += 1;
        }
        deleted_sum = deleted_sum.wrapping_add(d.amount_cents);
        if has_photo(d.img_json.as_deref()) {
            deleted_with_photos_count += 1;
        }
        let rels = relations.get(&d.id).map(Vec::as_slice).unwrap_or(&[]);
        let share_summary = build_share_summary(d, rels, &members, detail_decimals(d, &maps));
        deleted_details.push(DeletedDetailInfo {
            id: d.id,
            book_name: book_name(d.book_id),
            time_ms: d.time_ms,
            detail_type: d.detail_type,
            amount_cents: d.amount_cents,
            currency_id: d.currency_id,
            currency_name: currency_name(d.currency_id),
            currency_amount_cents: d.currency_amount_cents.unwrap_or(0),
            account_name: account_name(d.account_id),
            target_account_name: account_name(d.target_account_id),
            group_name: group_name(d.group_id),
            category_name: category_name(d.category_id),
            remark: d.remark.clone().unwrap_or_default(),
            share_summary,
            reason_code: (*reason).to_string(),
        });
    }

    let mut combo_split_details: Vec<ComboSplitDetailInfo> = Vec::new();
    let mut combo_split_names: Vec<String> = Vec::new();
    for d in &details {
        if !combo_split_ids.contains(&d.id) {
            continue;
        }
        let (cp_id, cp_name, cp_deleted) = match borrow_links.get(&d.id) {
            Some(mid) => match members.get(mid) {
                Some(m) => (m.id, m.name.clone(), m.deleted),
                None => (0, String::new(), false),
            },
            None => (0, String::new(), false),
        };
        let combo_name = d.combo_name.clone().unwrap_or_default();
        if !combo_name.trim().is_empty() {
            combo_split_names.push(combo_name.clone());
        }
        combo_split_details.push(ComboSplitDetailInfo {
            id: d.id,
            book_name: book_name(d.book_id),
            time_ms: d.time_ms,
            detail_type: d.detail_type,
            amount_cents: d.amount_cents,
            currency_id: d.currency_id,
            currency_name: currency_name(d.currency_id),
            currency_amount_cents: d.currency_amount_cents.unwrap_or(0),
            account_name: account_name(d.account_id),
            target_account_name: account_name(d.target_account_id),
            group_name: group_name(d.group_id),
            category_name: category_name(d.category_id),
            remark: d.remark.clone().unwrap_or_default(),
            combo_group_id: d.combo_group_id.unwrap_or(0),
            combo_name,
            counterparty_member_id: cp_id,
            counterparty_member_name: cp_name,
            counterparty_member_deleted: cp_deleted,
        });
    }
    combo_split_names.sort();
    combo_split_names.dedup();

    let combo_groups_split_cleared_count = combo_split_details.len() as i64;
    let tags_removed_count = tags_names.len() as i64;
    let shops_removed_count = shops_names.len() as i64;
    let tag_groups_removed_count = tag_groups_names.len() as i64;
    let shop_groups_removed_count = shop_groups_names.len() as i64;

    let mut cleanup_items: Vec<MigrationCleanupItem> = Vec::new();
    let mut push_item = |kind: &str, count: i64, amount_cents: Option<i64>, names: Vec<String>| {
        if count > 0 {
            cleanup_items.push(MigrationCleanupItem {
                kind: kind.to_string(),
                count,
                amount_cents,
                names,
            });
        }
    };
    if !deleted_details.is_empty() {
        push_item(
            "non_borrow_split_records_deleted",
            deleted_details.len() as i64,
            Some(deleted_sum),
            Vec::new(),
        );
    }
    push_item(
        "member_split_links_cleaned",
        single_default_count,
        None,
        Vec::new(),
    );
    push_item(
        "loan_counterparties_cleared",
        loan_cleared_count,
        None,
        Vec::new(),
    );
    push_item("tags_removed", tags_removed_count, None, tags_names);
    push_item(
        "tag_groups_removed",
        tag_groups_removed_count,
        None,
        tag_groups_names,
    );
    push_item(
        "detail_tag_links_removed",
        detail_tags_count,
        None,
        Vec::new(),
    );
    push_item("shops_removed", shops_removed_count, None, shops_names);
    push_item(
        "shop_groups_removed",
        shop_groups_removed_count,
        None,
        shop_groups_names,
    );
    push_item(
        "detail_shop_fields_cleared",
        details_with_shop_cleared_count,
        None,
        Vec::new(),
    );
    push_item(
        "budget_items_scope_cleaned",
        budget_items_cleaned.len() as i64,
        None,
        budget_items_cleaned.clone(),
    );
    push_item(
        "saved_filter_fields_cleaned",
        saved_filters_cleaned_count,
        None,
        saved_filter_names,
    );
    push_item(
        "template_fields_cleaned",
        templates_cleaned_count,
        None,
        template_names,
    );
    push_item(
        "auto_maps_removed",
        auto_maps_removed_count,
        None,
        Vec::new(),
    );
    push_item(
        "combo_groups_split_cleared",
        combo_groups_split_cleared_count,
        None,
        combo_split_names,
    );

    let has_changes = !deleted_details.is_empty() || !cleanup_items.is_empty();
    let preview = MigrationPreview {
        source_schema_version: version,
        source_digest: String::new(),
        deleted_details,
        deleted_live_count,
        deleted_recycle_count,
        remaining_details_count: source_details_count - deleted_ids.len() as i64,
        remaining_amount_sum: source_amount_sum - deleted_sum,
        source_details_count,
        source_amount_sum,
        tags_removed_count,
        shops_removed_count,
        tag_groups_removed_count,
        shop_groups_removed_count,
        detail_tags_removed_count: detail_tags_count,
        details_with_shop_cleared_count,
        budget_items_cleaned,
        saved_filters_cleaned_count,
        templates_cleaned_count,
        auto_maps_removed_count,
        loan_counterparties_normalized_count: borrow_links.len() as i64,
        loan_counterparties_cleared_count: loan_cleared_count,
        single_default_normalized_count: single_default_count,
        combo_groups_split_cleared_count,
        deleted_with_photos_count,
        combo_split_details,
        cleanup_items,
        has_changes,
        announcement_required: has_changes,
        refund_rows_count: 0,
        orphan_count: 0,
    };
    let logical_state_digest = logical_state_digest_v11(conn)?;
    Ok(V11Classification {
        preview,
        logical_state_digest,
        deleted_ids,
        borrow_links,
    })
}

fn has_photo(img_json: Option<&str>) -> bool {
    matches!(img_json.map(str::trim), Some(text) if !text.is_empty() && text != "[]")
}

fn is_seed_default_group(
    conn: &Connection,
    group_table: &str,
    item_table: &str,
    group_id: i64,
    book_id: i64,
    name: &str,
) -> Result<bool, StorageError> {
    if book_id != DEFAULT_BOOK_ID || name != SEED_DEFAULT_GROUP_NAME {
        return Ok(false);
    }
    let refs: i64 = conn.query_row(
        &format!("SELECT COUNT(*) FROM {item_table} WHERE group_id = ?1"),
        [group_id],
        |r| r.get(0),
    )?;
    if refs > 0 {
        return Ok(false);
    }
    let same_name: i64 = conn.query_row(
        &format!("SELECT COUNT(*) FROM {group_table} WHERE book_id = ?1 AND name = ?2"),
        rusqlite::params![book_id, name],
        |r| r.get(0),
    )?;
    Ok(same_name == 1)
}

/// 解析成员分摊展示金额应使用的小数位。
///
/// v12 预览来自旧 v11 库：账本主币由 `books.currency_id` 指定，明细 `currency_id = 0`
/// 表示跟随账本主币；其余取该币种的 `decimals`。旧库缺列/未知/非法值时先回退账本
/// 主币，再回退两位，避免把 0 位币种误当两位小数展示。ADR-0077 下分摊金额本体按
/// 账本主币存储；按明细币种解析也覆盖历史/合成数据里分摊跟随明细币种的 0 位场景。
fn detail_decimals(d: &DetailRow, maps: &Maps) -> i64 {
    let valid = |value: i64| value == 0 || value == 2;
    let book_main = maps.book_currencies.get(&d.book_id).copied().unwrap_or(0);
    let currency_id = if d.currency_id == 0 {
        book_main
    } else {
        d.currency_id
    };
    maps.currency_decimals
        .get(&currency_id)
        .copied()
        .filter(|v| valid(*v))
        .or_else(|| {
            maps.currency_decimals
                .get(&book_main)
                .copied()
                .filter(|v| valid(*v))
        })
        .unwrap_or(2)
}

fn build_share_summary(
    d: &DetailRow,
    rels: &[RelRow],
    members: &HashMap<i64, MemberRow>,
    decimals: i64,
) -> String {
    let mut parts: Vec<String> = Vec::new();
    if !rels.is_empty() {
        for rel in rels {
            let name = members
                .get(&rel.member_id)
                .map(|m| m.name.clone())
                .unwrap_or_else(|| format!("#{}", rel.member_id));
            parts.push(format!(
                "{name}:{}",
                format_amount_by_decimals(rel.amount_cents, decimals)
            ));
        }
        return parts.join(", ");
    }
    match parse_legacy_member_json(d.member_amount_json.as_deref()) {
        LegacyParsed::Data(entries) | LegacyParsed::Map(entries) => {
            for entry in entries {
                match entry {
                    Some((member_id, amount)) => {
                        let name = members
                            .get(&member_id)
                            .map(|m| m.name.clone())
                            .unwrap_or_else(|| format!("#{member_id}"));
                        parts.push(format!(
                            "{name}:{}",
                            format_amount_by_decimals(amount, decimals)
                        ));
                    }
                    None => parts.push("?".to_string()),
                }
            }
        }
        _ => {}
    }
    parts.join(", ")
}

// ---------------------------------------------------------------------------
// 逻辑状态摘要（冻结字段集，流式长度前缀 SHA-256）
// ---------------------------------------------------------------------------

fn hash_bytes(hasher: &mut Sha256, tag: u8, bytes: &[u8]) {
    hasher.update([tag]);
    hasher.update((bytes.len() as u64).to_le_bytes());
    hasher.update(bytes);
}

fn hash_value_ref(hasher: &mut Sha256, value: ValueRef<'_>) {
    match value {
        ValueRef::Null => hash_bytes(hasher, 0, b""),
        ValueRef::Integer(n) => hash_bytes(hasher, 1, n.to_string().as_bytes()),
        ValueRef::Real(f) => hash_bytes(hasher, 2, f.to_bits().to_le_bytes().as_slice()),
        ValueRef::Text(bytes) => hash_bytes(hasher, 3, bytes),
        ValueRef::Blob(bytes) => hash_bytes(hasher, 4, bytes),
    }
}

fn hash_table(
    hasher: &mut Sha256,
    conn: &Connection,
    label: &str,
    sql: &str,
) -> Result<(), StorageError> {
    hash_bytes(hasher, 0x10, label.as_bytes());
    let mut stmt = conn.prepare(sql)?;
    let column_count = stmt.column_count();
    let mut rows = stmt.query([])?;
    while let Some(row) = rows.next()? {
        hash_bytes(hasher, 0x20, b"");
        for i in 0..column_count {
            hash_value_ref(hasher, row.get_ref(i)?);
        }
    }
    hash_bytes(hasher, 0x30, b"");
    Ok(())
}

/// 计算 v11 形状的逻辑状态摘要（hex）。冻结字段集见 ADR-0081 / 规则 C。
pub fn logical_state_digest_v11(conn: &Connection) -> Result<String, StorageError> {
    let mut hasher = Sha256::new();
    hash_table(
        &mut hasher,
        conn,
        "details",
        "SELECT id, book_id, detail_type, from_src, time_ms, amount_cents, currency_id,
                currency_amount_cents, currency_rate_x1000, group_id, category_id, account_id,
                target_account_id, target_amount_cents, loan_role, shop_id, shop_name, remark,
                img_json, member_amount_json, refund_account_id, refund_amount_cents, bx_state,
                is_reimburse, not_include, is_pre, installment, cycle_id, borrow_date,
                last_update_ms, deleted, paid, due_date_ms, preferential_cents, fee_cents,
                fee_included, combo_group_id, link_id, checked, address, split_parent_id,
                merged_into_id, combo_name, import_batch_id, import_row_key, budget_exclude,
                currency_rate_e8, currency_rate_date, currency_rate_source, currency_rate_est
         FROM details ORDER BY id",
    )?;
    hash_table(
        &mut hasher,
        conn,
        "detail_members",
        "SELECT detail_id, member_id, amount_cents, is_custom FROM detail_members
         ORDER BY detail_id, member_id",
    )?;
    hash_table(
        &mut hasher,
        conn,
        "members",
        "SELECT id, book_id, name, is_default, deleted, avatar_path FROM members ORDER BY id",
    )?;
    hash_table(
        &mut hasher,
        conn,
        "tags",
        "SELECT id, book_id, group_id, name, sort, deleted, color FROM tags ORDER BY id",
    )?;
    hash_table(
        &mut hasher,
        conn,
        "tag_groups",
        "SELECT id, book_id, name, deleted FROM tag_groups ORDER BY id",
    )?;
    hash_table(
        &mut hasher,
        conn,
        "detail_tags",
        "SELECT detail_id, tag_id FROM detail_tags ORDER BY detail_id, tag_id",
    )?;
    hash_table(
        &mut hasher,
        conn,
        "shops",
        "SELECT id, book_id, group_id, name, sort, deleted, address FROM shops ORDER BY id",
    )?;
    hash_table(
        &mut hasher,
        conn,
        "shop_groups",
        "SELECT id, book_id, name, deleted FROM shop_groups ORDER BY id",
    )?;
    hash_table(
        &mut hasher,
        conn,
        "budget_items",
        "SELECT id, scope_json FROM budget_items ORDER BY id",
    )?;
    hash_table(
        &mut hasher,
        conn,
        "templates",
        "SELECT id, detail_json FROM templates ORDER BY id",
    )?;
    hash_table(
        &mut hasher,
        conn,
        "configs",
        "SELECT key, value FROM configs WHERE key LIKE 'saved_filters_%' ORDER BY key",
    )?;
    hash_table(
        &mut hasher,
        conn,
        "auto_maps",
        "SELECT id, map_kind, app_package, text, target_id, updated_ms FROM auto_maps ORDER BY id",
    )?;
    Ok(hasher
        .finalize()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect())
}
