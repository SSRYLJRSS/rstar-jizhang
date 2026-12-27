//! 模板账单仓储（原 TemplateEntity）与模板快照 JSON。
//!
//! 模板只保存「可复用字段」，不保存已发生的业务状态：退款、实际支付、
//! 对账/报销状态、来源主键（明细 id/周期 id）一律不进入快照。导入器写入的
//! 历史模板使用源字段名（`itemTypeId`/`account2Id`/`currencyAmountCents`），
//! 读取时兼容两者；本模块写入统一用 R星字段名并额外带 `groupId`/`tagIds`。

use rusqlite::Connection;

use crate::repo::{map_no_row, not_found};
use crate::StorageError;

/// 模板行（`templates` 表原样）。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Template {
    /// 主键；插入时忽略
    pub id: i64,
    /// 所属账本
    pub book_id: i64,
    /// 模板名
    pub name: String,
    /// 快照 JSON
    pub detail_json: String,
    /// 排序
    pub sort: i64,
    /// 软删标记
    pub deleted: bool,
}

/// 模板快照的可用字段（全部为记账表单能直接回填的值）。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TemplateFields {
    /// 账单类型 0支出/1收入/2转账/3借贷
    pub detail_type: i32,
    /// 金额（分；UI 新模板与提取模板为主币金额，旧外部调用保存外币模板时保留所选币种原币金额）
    pub amount_cents: i64,
    /// 原币金额（分；`None` = 主币直记；兼容旧快照字段与旧外部调用）
    pub currency_amount_cents: Option<i64>,
    /// 币种 id（0 = 账本主币直记；历史模板/旧外部调用可带非零值）
    pub currency_id: i64,
    /// 兼容旧快照的汇率 ×1000；仅保留读写兼容，不作为换算权威
    pub currency_rate_x1000: i64,
    /// 一级分类 id（导入模板可能缺失，0 = 由二级分类反查）
    pub group_id: i64,
    /// 二级分类 id
    pub category_id: i64,
    /// 账户 id
    pub account_id: i64,
    /// 转账对方/借贷对方账户 id
    pub target_account_id: i64,
    /// 备注
    pub remark: String,
    /// 不计预算（A13；旧快照缺省为 `false`）
    pub budget_exclude: bool,
}

impl TemplateFields {
    /// 序列化为扁平 JSON（字段名稳定，供 Dart/历史读取）。
    fn to_json(&self) -> String {
        let currency_amount = match self.currency_amount_cents {
            Some(v) => v.to_string(),
            None => "null".into(),
        };
        format!(
            "{{\"detailType\":{},\"amountCents\":{},\"currencyAmountCents\":{},\
             \"currencyId\":{},\"currencyRateX1000\":{},\"groupId\":{},\"categoryId\":{},\
             \"accountId\":{},\"targetAccountId\":{},\"remark\":\"{}\",\"budgetExclude\":{}}}",
            self.detail_type,
            self.amount_cents,
            currency_amount,
            self.currency_id,
            self.currency_rate_x1000,
            self.group_id,
            self.category_id,
            self.account_id,
            self.target_account_id,
            json_escape(&self.remark),
            self.budget_exclude,
        )
    }

    /// 从扁平 JSON 解析；未知/缺失字段取默认值（兼容导入器历史模板）。
    fn from_json(src: &str) -> Self {
        let currency_id = json_i64(src, "currencyId").unwrap_or(0);
        let raw_amount = json_i64(src, "amountCents");
        let raw_currency_amount = json_i64(src, "currencyAmountCents");
        // 旧外币模板的 amountCents 是基准币金额、原币金额在 currencyAmountCents；
        // 读取旧 JSON 时非零币种优先取原币金额（UI 新模板与明细提取固定主币
        // identity；外部 save_template_on 非零币种调用仍保留旧形态）。
        let amount_cents = if currency_id != 0 {
            raw_currency_amount.or(raw_amount)
        } else {
            raw_amount.or(raw_currency_amount)
        }
        .unwrap_or(0)
        .max(0);
        Self {
            detail_type: json_i64(src, "detailType").unwrap_or(0).clamp(0, 3) as i32,
            amount_cents,
            currency_amount_cents: raw_currency_amount,
            currency_id,
            currency_rate_x1000: json_i64(src, "currencyRateX1000")
                .filter(|v| *v > 0)
                .unwrap_or(1000),
            group_id: json_i64(src, "groupId").unwrap_or(0),
            // 导入模板的二级分类字段名是 itemTypeId
            category_id: json_i64(src, "categoryId")
                .or_else(|| json_i64(src, "itemTypeId"))
                .unwrap_or(0),
            account_id: json_i64(src, "accountId").unwrap_or(0),
            target_account_id: json_i64(src, "targetAccountId")
                .or_else(|| json_i64(src, "account2Id"))
                .unwrap_or(0),
            remark: json_str(src, "remark").unwrap_or_default(),
            budget_exclude: json_bool(src, "budgetExclude").unwrap_or(false),
        }
    }
}

/// 模板仓储。
pub struct TemplateRepo<'a> {
    conn: &'a Connection,
}

impl<'a> TemplateRepo<'a> {
    /// 基于连接构造。
    pub fn new(conn: &'a Connection) -> Self {
        Self { conn }
    }

    fn map(row: &rusqlite::Row) -> rusqlite::Result<Template> {
        Ok(Template {
            id: row.get("id")?,
            book_id: row.get("book_id")?,
            name: row.get("name")?,
            detail_json: row.get("detail_json")?,
            sort: row.get("sort")?,
            deleted: row.get("deleted")?,
        })
    }

    /// 插入模板，返回新 id。
    pub fn insert(&self, t: &Template) -> Result<i64, StorageError> {
        let name = t.name.trim();
        if name.is_empty() {
            return Err(StorageError::Invalid("模板名不能为空".into()));
        }
        self.conn.execute(
            "INSERT INTO templates(book_id, name, detail_json, sort, deleted)
             VALUES (?1, ?2, ?3, ?4, ?5)",
            rusqlite::params![t.book_id, name, t.detail_json, t.sort, t.deleted],
        )?;
        Ok(self.conn.last_insert_rowid())
    }

    /// 按主键更新（名称/快照/排序；不改账本归属）。
    pub fn update(&self, t: &Template) -> Result<(), StorageError> {
        let name = t.name.trim();
        if name.is_empty() {
            return Err(StorageError::Invalid("模板名不能为空".into()));
        }
        let n = self.conn.execute(
            "UPDATE templates SET name = ?1, detail_json = ?2, sort = ?3, deleted = ?4
             WHERE id = ?5",
            rusqlite::params![name, t.detail_json, t.sort, t.deleted, t.id],
        )?;
        if n == 0 {
            return Err(not_found(t.id, "templates"));
        }
        Ok(())
    }

    /// 软删模板。
    pub fn soft_delete(&self, id: i64) -> Result<(), StorageError> {
        let n = self
            .conn
            .execute("UPDATE templates SET deleted = 1 WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "templates"));
        }
        Ok(())
    }

    /// 取模板。
    pub fn get(&self, id: i64) -> Result<Template, StorageError> {
        self.conn
            .query_row("SELECT * FROM templates WHERE id = ?1", [id], Self::map)
            .map_err(|e| map_no_row(e, id, "templates"))
    }

    /// 某账本下未删模板（按 sort、id）。
    pub fn list_by_book(&self, book_id: i64) -> Result<Vec<Template>, StorageError> {
        let mut stmt = self.conn.prepare(
            "SELECT * FROM templates WHERE book_id = ?1 AND deleted = 0
             ORDER BY sort, id",
        )?;
        let rows = stmt.query_map([book_id], Self::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }
}

/// 明细 → 模板快照（只取白名单字段）。
///
/// 模板按账本主币解释：旧外币明细的原币快照不复制，模板固定主币 identity 并取
/// 主币金额（ADR-0083），避免把旧原币数值当作主币金额或继续携带外币币种。
/// 退款/报销/支付/来源等字段不在入参里，天然不会被复制；标签/商家已退场。
pub fn fields_from_detail(d: &crate::repo::Detail) -> TemplateFields {
    TemplateFields {
        detail_type: d.detail_type,
        amount_cents: d.amount_cents,
        currency_amount_cents: None,
        currency_id: 0,
        currency_rate_x1000: 1000,
        group_id: d.group_id.unwrap_or(0),
        category_id: d.category_id.unwrap_or(0),
        account_id: d.account_id.unwrap_or(0),
        target_account_id: d.target_account_id.unwrap_or(0),
        remark: d.remark.clone().unwrap_or_default(),
        budget_exclude: d.budget_exclude,
    }
}

/// 模板快照 → 存储 JSON（bridge 写入前调用）。
pub fn fields_to_json(f: &TemplateFields) -> String {
    f.to_json()
}

/// 存储 JSON → 模板快照（bridge 读取时调用）。
pub fn fields_from_json(src: &str) -> TemplateFields {
    TemplateFields::from_json(src)
}

/// JSON 字符串转义（与导入器的平面格式一致）。
fn json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out
}

/// 找到 `"key":` 之后的值起点。
fn value_start(src: &str, key: &str) -> Option<usize> {
    let pat = format!("\"{key}\":");
    let idx = src.find(&pat)? + pat.len();
    Some(idx)
}

/// 读整数（`null`/缺失/非法 → None）。
fn json_i64(src: &str, key: &str) -> Option<i64> {
    let idx = value_start(src, key)?;
    let rest = src[idx..].trim_start();
    if rest.starts_with("null") {
        return None;
    }
    let end = rest
        .find(|c: char| !(c.is_ascii_digit() || c == '-'))
        .unwrap_or(rest.len());
    rest[..end].parse().ok()
}

/// 读布尔（缺失/非法 → None）。
fn json_bool(src: &str, key: &str) -> Option<bool> {
    let idx = value_start(src, key)?;
    let rest = src[idx..].trim_start();
    if rest.starts_with("true") {
        Some(true)
    } else if rest.starts_with("false") {
        Some(false)
    } else {
        None
    }
}

/// 读字符串（支持 \\" \\\\ \\n \\r \\t \\uXXXX 反转义）。
fn json_str(src: &str, key: &str) -> Option<String> {
    let idx = value_start(src, key)?;
    let rest = src[idx..].trim_start();
    let mut chars = rest.strip_prefix('"')?.chars();
    let mut out = String::new();
    while let Some(c) = chars.next() {
        match c {
            '"' => return Some(out),
            '\\' => match chars.next()? {
                '"' => out.push('"'),
                '\\' => out.push('\\'),
                'n' => out.push('\n'),
                'r' => out.push('\r'),
                't' => out.push('\t'),
                'u' => {
                    let hex: String = chars.by_ref().take(4).collect();
                    if let Ok(code) = u32::from_str_radix(&hex, 16) {
                        if let Some(ch) = char::from_u32(code) {
                            out.push(ch);
                        }
                    }
                }
                other => out.push(other),
            },
            c => out.push(c),
        }
    }
    None
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;
    use crate::testutil::seeded_conn;

    #[test]
    fn fields_roundtrip_preserves_values() {
        let f = TemplateFields {
            detail_type: 2,
            amount_cents: 12_500,
            currency_amount_cents: Some(12_500),
            currency_id: 3,
            currency_rate_x1000: 7200,
            group_id: 11,
            category_id: 22,
            account_id: 33,
            target_account_id: 44,
            remark: "line1\nline2\ttab".into(),
            budget_exclude: true,
        };
        let json = f.to_json();
        assert_eq!(TemplateFields::from_json(&json), f);
    }

    #[test]
    fn parses_imported_legacy_template_json() {
        // 导入器历史格式：itemTypeId/account2Id，无 groupId/tagIds/rate。
        let json = r#"{"detailType":0,"amountCents":null,"currencyAmountCents":12345,
            "currencyId":0,"remark":"旧模板","itemTypeId":17,"accountId":5,
            "account2Id":6,"shopId":null,"isReimburse":true,"bxState":2,
            "isPre":false,"isNotInclude":false,"isAuto":true,"interestCents":0,
            "handlingFeeCents":0,"outIncludeHandlingFee":false,"preferentialCents":0}"#;
        let f = TemplateFields::from_json(json);
        assert_eq!(f.amount_cents, 12_345);
        assert_eq!(f.category_id, 17);
        assert_eq!(f.account_id, 5);
        assert_eq!(f.target_account_id, 6);
        assert_eq!(f.currency_rate_x1000, 1000);
        assert_eq!(f.remark, "旧模板");
        // 已发生状态不进入快照结构
        assert_eq!(f.group_id, 0);
    }

    #[test]
    fn fields_from_detail_normalizes_to_main_currency_identity() {
        let detail = crate::repo::Detail {
            book_id: crate::seed::DEFAULT_BOOK_ID,
            detail_type: 0,
            amount_cents: 712,
            currency_amount_cents: Some(100),
            currency_id: 9,
            currency_rate_x1000: 7123,
            group_id: Some(11),
            category_id: Some(22),
            account_id: Some(33),
            target_account_id: Some(44),
            remark: Some("旧外币明细".into()),
            ..Default::default()
        };
        let f = fields_from_detail(&detail);
        assert_eq!(f.amount_cents, 712, "提取模板取主币金额而非旧原币金额");
        assert_eq!(f.currency_amount_cents, None);
        assert_eq!(f.currency_id, 0);
        assert_eq!(f.currency_rate_x1000, 1000);
        assert_eq!(f.detail_type, 0);
        assert_eq!(f.group_id, 11);
        assert_eq!(f.category_id, 22);
        assert_eq!(f.account_id, 33);
        assert_eq!(f.target_account_id, 44);
        assert_eq!(f.remark, "旧外币明细");

        // 经 JSON 读取链仍保持主币 identity 与主币金额。
        let roundtrip = fields_from_json(&fields_to_json(&f));
        assert_eq!(roundtrip, f);
        assert_eq!(roundtrip.amount_cents, 712);
        assert_eq!(roundtrip.currency_id, 0);
        assert_eq!(roundtrip.currency_amount_cents, None);
    }

    #[test]
    fn template_crud_soft_delete_and_book_filter() {
        let conn = seeded_conn();
        let repo = TemplateRepo::new(&conn);
        let id = repo
            .insert(&Template {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                name: "早餐模板".into(),
                detail_json: fields_to_json(&TemplateFields {
                    detail_type: 0,
                    amount_cents: 900,
                    ..Default::default()
                }),
                ..Default::default()
            })
            .unwrap();
        let list = repo.list_by_book(crate::seed::DEFAULT_BOOK_ID).unwrap();
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].name, "早餐模板");
        assert_eq!(fields_from_json(&list[0].detail_json).amount_cents, 900);

        // 改名 + 改金额
        let mut t = repo.get(id).unwrap();
        t.name = "早餐 901".into();
        t.detail_json = fields_to_json(&TemplateFields {
            detail_type: 0,
            amount_cents: 901,
            ..Default::default()
        });
        repo.update(&t).unwrap();
        assert_eq!(repo.get(id).unwrap().name, "早餐 901");
        assert_eq!(
            fields_from_json(&repo.get(id).unwrap().detail_json).amount_cents,
            901
        );

        repo.soft_delete(id).unwrap();
        assert!(repo
            .list_by_book(crate::seed::DEFAULT_BOOK_ID)
            .unwrap()
            .is_empty());
        // 空名拒绝
        assert!(repo
            .insert(&Template {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                name: "  ".into(),
                ..Default::default()
            })
            .is_err());
    }
}
