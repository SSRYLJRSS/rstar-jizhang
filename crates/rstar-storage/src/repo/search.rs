//! 明细搜索仓储（WP-22）：关键词 + 组合过滤 + 分页，以及备注历史。
//!
//! 口径：
//! - SQL 全部参数化（动态条件只拼接占位符，不拼接用户输入）；
//! - 金额一律 `i64` 分比较，关键词里的金额表达式（`>100`/`=88.5`/`<=50`）
//!   先在 Rust 侧解析成分，再作为绑定参数；
//! - 时间一律 `i64` 毫秒 UTC，日期区间左闭右开 `[start_ms, end_ms)`；
//! - 排序默认时间倒序，金额排序由 [`SearchSort`] 指定。

use rusqlite::types::Value;
use rusqlite::Connection;

use crate::repo::detail::{Detail, DetailRepo};
use crate::StorageError;

/// 关键词金额比较符（`>100` / `>=100` / `<50` / `<=50` / `=88.5`）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AmountOp {
    /// 大于
    Gt,
    /// 大于等于
    Ge,
    /// 小于
    Lt,
    /// 小于等于
    Le,
    /// 等于
    Eq,
}

impl AmountOp {
    /// SQL 比较符文本（仅返回固定常量，不拼接用户输入）。
    fn sql(self) -> &'static str {
        match self {
            AmountOp::Gt => ">",
            AmountOp::Ge => ">=",
            AmountOp::Lt => "<",
            AmountOp::Le => "<=",
            AmountOp::Eq => "=",
        }
    }
}

/// 搜索排序方式。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum SearchSort {
    /// 时间倒序（默认；id 倒序打破同毫秒并列）
    #[default]
    TimeDesc,
    /// 金额升序
    AmountAsc,
    /// 金额降序
    AmountDesc,
}

impl SearchSort {
    /// ORDER BY 片段（固定常量）。
    fn order_by(self) -> &'static str {
        match self {
            SearchSort::TimeDesc => " ORDER BY d.time_ms DESC, d.id DESC",
            SearchSort::AmountAsc => " ORDER BY d.amount_cents ASC, d.time_ms DESC, d.id DESC",
            SearchSort::AmountDesc => " ORDER BY d.amount_cents DESC, d.time_ms DESC, d.id DESC",
        }
    }
}

/// 明细搜索条件：`None` / 空集合 = 不限制。
#[derive(Debug, Clone, Default)]
pub struct SearchFilter {
    /// 账本 id（必填）
    pub book_id: i64,
    /// 关键词：文本按 备注/分类名/组名 模糊匹配；
    /// 以比较符开头（`>100` 等）时按金额精确比较
    pub keyword: String,
    /// 金额下限（分，含）
    pub min_cents: Option<i64>,
    /// 金额上限（分，含）
    pub max_cents: Option<i64>,
    /// 起始时间（毫秒，含）
    pub start_ms: Option<i64>,
    /// 结束时间（毫秒，不含）
    pub end_ms: Option<i64>,
    /// 一级分类 id
    pub group_id: Option<i64>,
    /// 二级分类 id
    pub category_id: Option<i64>,
    /// 账户 id（仅匹配出账账户 `details.account_id`）
    pub account_id: Option<i64>,
    /// 币种 id（0 = 人民币，可筛选）
    pub currency_id: Option<i64>,
    /// 报销状态（0无/1待报销/2已报销）
    pub bx_state: Option<i32>,
    /// 仅有图片（`img_json` 非空且非 `[]`）
    pub has_photo: bool,
    /// 有退款（`refund_amount_cents > 0`）
    pub has_refund: bool,
    /// 有优惠（`preferential_cents > 0`；ADR-0045）
    pub has_preferential: bool,
    /// 仅不计入收支
    pub not_include_only: bool,
    /// 隐藏系统明细（展示策略；系统行本就不计收支/余额）
    pub hide_system: bool,
    /// 排序方式
    pub sort: SearchSort,
    /// 返回条数上限（<=0 时取默认 20，超过 500 截断）
    pub limit: i64,
    /// 跳过条数（负数按 0 处理）
    pub offset: i64,
}

/// 明细搜索仓储。
pub struct SearchRepo<'a> {
    conn: &'a Connection,
}

/// 分页搜索全量合计（A05）：`expense_cents`/`income_cents` 与 `Detail::regular_stat_delta()` 同口径，
/// `matched_net_cents` 为全部非系统/非退款来源命中行（`detail_type IN (0,1,2,3) AND from_src <> 5`）
/// 扣退款净额（不排除 `bx_state <> 0` / `not_include`；退款子单与差额行贡献 0 防双计）。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct SearchPageTotals {
    /// 全量命中条数
    pub total_count: i64,
    /// 普通支出净额合计（分，复用 `regular_stat_delta`）
    pub expense_cents: i64,
    /// 普通收入净额合计（分，复用 `regular_stat_delta`）
    pub income_cents: i64,
    /// 全部命中行扣退款净额（分；不排除 `bx_state <> 0` / `not_include`）
    pub matched_net_cents: i64,
}

impl<'a> SearchRepo<'a> {
    /// 基于连接构造。
    pub fn new(conn: &'a Connection) -> Self {
        Self { conn }
    }

    /// 执行明细搜索，返回命中行（按 [`SearchFilter::sort`] 排序）。
    pub fn search(&self, f: &SearchFilter) -> Result<Vec<Detail>, StorageError> {
        Ok(self.search_page_with_totals(f)?.0)
    }

    /// 分页搜索：返回（当前页行, 全量命中数, 全量金额合计）。
    ///
    /// 合计由 SQL 对**全部匹配行**聚合，不是当前页求和（RP-33）。
    pub fn search_page(&self, f: &SearchFilter) -> Result<(Vec<Detail>, i64, i64), StorageError> {
        let (rows, totals) = self.search_page_with_totals(f)?;
        Ok((rows, totals.total_count, totals.matched_net_cents))
    }

    /// 分页搜索（A05 口径）：单条 SQL 聚合全量分项合计并返回当前页行。
    pub fn search_page_with_totals(
        &self,
        f: &SearchFilter,
    ) -> Result<(Vec<Detail>, SearchPageTotals), StorageError> {
        let (where_sql, base_args) = build_where(f);
        // 与 Detail::regular_stat_delta() 完全一致：排除 deleted / not_include / bx_state!=0 /
        // 未结算预记(is_pre=1 AND paid=0)；matched_net_cents 不排除 bx_state/not_include，
        // 但将退款子单/系统行/差额行(detail_type=4 OR from_src=5)贡献置 0 防父子双计。
        let totals_sql = format!(
            "SELECT
                COUNT(*),
                COALESCE(SUM(CASE
                    WHEN d.deleted = 0 AND d.not_include = 0 AND d.bx_state = 0
                         AND NOT (d.is_pre = 1 AND COALESCE(d.paid, 1) = 0)
                         AND d.detail_type = 1
                    THEN d.amount_cents - COALESCE(d.refund_amount_cents, 0)
                    ELSE 0
                END), 0),
                COALESCE(SUM(CASE
                    WHEN d.deleted = 0 AND d.not_include = 0 AND d.bx_state = 0
                         AND NOT (d.is_pre = 1 AND COALESCE(d.paid, 1) = 0)
                         AND d.detail_type = 0
                    THEN d.amount_cents - COALESCE(d.refund_amount_cents, 0)
                    ELSE 0
                END), 0),
                COALESCE(SUM(CASE
                    WHEN d.detail_type IN (0, 1, 2, 3) AND d.from_src <> 5
                    THEN d.amount_cents - COALESCE(d.refund_amount_cents, 0)
                    ELSE 0
                END), 0)
             FROM details d
             LEFT JOIN categories c ON c.id = d.category_id
             LEFT JOIN type_groups g ON g.id = d.group_id
             {where_sql}"
        );
        let totals = self.conn.query_row(
            &totals_sql,
            rusqlite::params_from_iter(base_args.clone()),
            |r| {
                Ok(SearchPageTotals {
                    total_count: r.get(0)?,
                    income_cents: r.get(1)?,
                    expense_cents: r.get(2)?,
                    matched_net_cents: r.get(3)?,
                })
            },
        )?;

        let mut sql = format!(
            "SELECT d.* FROM details d
             LEFT JOIN categories c ON c.id = d.category_id
             LEFT JOIN type_groups g ON g.id = d.group_id
             {where_sql}"
        );
        sql.push_str(f.sort.order_by());
        sql.push_str(" LIMIT ? OFFSET ?");
        let limit = if f.limit <= 0 { 20 } else { f.limit.min(500) };
        let mut args = base_args;
        args.push(Value::Integer(limit));
        args.push(Value::Integer(f.offset.max(0)));

        let mut stmt = self.conn.prepare(&sql)?;
        let rows = stmt.query_map(rusqlite::params_from_iter(args), DetailRepo::map)?;
        let rows = rows.collect::<Result<Vec<_>, _>>()?;
        Ok((rows, totals))
    }

    /// 最近使用的备注：非空去重，按最近一次使用时间（`MAX(time_ms)`）倒序。
    ///
    /// `limit <= 0` 时取默认 20，超过 200 截断。
    pub fn recent_remarks(&self, book_id: i64, limit: i64) -> Result<Vec<String>, StorageError> {
        let limit = if limit <= 0 { 20 } else { limit.min(200) };
        let mut stmt = self.conn.prepare(
            "SELECT remark FROM details
             WHERE book_id = ?1 AND deleted = 0
               AND remark IS NOT NULL AND TRIM(remark) <> ''
             GROUP BY remark
             ORDER BY MAX(time_ms) DESC, MAX(id) DESC
             LIMIT ?2",
        )?;
        let rows = stmt.query_map([book_id, limit], |r| r.get::<_, String>(0))?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }
}

/// 构造搜索 WHERE 片段与绑定参数（搜索与全量合计共用，保证口径一致）。
fn build_where(f: &SearchFilter) -> (String, Vec<Value>) {
    let mut sql = String::from(" WHERE d.book_id = ? AND d.deleted = 0");
    let mut args: Vec<Value> = vec![Value::Integer(f.book_id)];

    // 展示策略：隐藏系统明细（不影响其他行的统计/合计口径）。
    if f.hide_system {
        sql.push_str(" AND d.detail_type <> 4");
    }

    // 关键词：金额表达式优先，否则按备注/分类/分组文本模糊匹配
    let keyword = f.keyword.trim();
    if !keyword.is_empty() {
        if let Some((op, cents)) = parse_amount_expr(keyword) {
            sql.push_str(" AND d.amount_cents ");
            sql.push_str(op.sql());
            sql.push_str(" ?");
            args.push(Value::Integer(cents));
        } else {
            let pattern = format!("%{}%", escape_like(keyword));
            sql.push_str(
                " AND (d.remark LIKE ? ESCAPE '\\'
                    OR (c.name LIKE ? ESCAPE '\\' AND c.deleted = 0)
                    OR (g.name LIKE ? ESCAPE '\\' AND g.deleted = 0))",
            );
            for _ in 0..3 {
                args.push(Value::Text(pattern.clone()));
            }
        }
    }

    if let Some(v) = f.min_cents {
        sql.push_str(" AND d.amount_cents >= ?");
        args.push(Value::Integer(v));
    }
    if let Some(v) = f.max_cents {
        sql.push_str(" AND d.amount_cents <= ?");
        args.push(Value::Integer(v));
    }
    if let Some(v) = f.start_ms {
        sql.push_str(" AND d.time_ms >= ?");
        args.push(Value::Integer(v));
    }
    if let Some(v) = f.end_ms {
        sql.push_str(" AND d.time_ms < ?");
        args.push(Value::Integer(v));
    }
    if let Some(v) = f.group_id {
        sql.push_str(" AND d.group_id = ?");
        args.push(Value::Integer(v));
    }
    if let Some(v) = f.category_id {
        sql.push_str(" AND d.category_id = ?");
        args.push(Value::Integer(v));
    }
    if let Some(v) = f.account_id {
        sql.push_str(" AND (d.account_id = ? OR d.target_account_id = ?)");
        args.push(Value::Integer(v));
        args.push(Value::Integer(v));
    }
    if let Some(v) = f.currency_id {
        sql.push_str(" AND d.currency_id = ?");
        args.push(Value::Integer(v));
    }
    if let Some(v) = f.bx_state {
        sql.push_str(" AND d.bx_state = ?");
        args.push(Value::Integer(i64::from(v)));
    }
    if f.has_photo {
        sql.push_str(
            r#" AND d.img_json IS NOT NULL AND TRIM(d.img_json) NOT IN ('', '[]', '{"s":[]}')"#,
        );
    }
    if f.has_refund {
        sql.push_str(" AND d.refund_amount_cents IS NOT NULL AND d.refund_amount_cents > 0");
    }
    if f.not_include_only {
        sql.push_str(" AND d.not_include = 1");
    }
    if f.has_preferential {
        sql.push_str(" AND d.preferential_cents > 0");
    }
    (sql, args)
}

/// 把 `>100` / `>=100` / `<50` / `<=50` / `=88.5` 解析为 `(操作符, 分)`。
///
/// 非金额表达式（如普通文本）返回 `None`；`50元`、`约100` 等一律按文本处理。
pub fn parse_amount_expr(keyword: &str) -> Option<(AmountOp, i64)> {
    let s = keyword.trim();
    let (op, rest) = if let Some(r) = s.strip_prefix(">=") {
        (AmountOp::Ge, r)
    } else if let Some(r) = s.strip_prefix("<=") {
        (AmountOp::Le, r)
    } else if let Some(r) = s.strip_prefix('>') {
        (AmountOp::Gt, r)
    } else if let Some(r) = s.strip_prefix('<') {
        (AmountOp::Lt, r)
    } else {
        let r = s.strip_prefix('=')?;
        (AmountOp::Eq, r)
    };
    parse_cents(rest).map(|cents| (op, cents))
}

/// 元文本 → i64 分（至多两位小数；空/非法/负数 → None；整数字符串拼接，无浮点）。
fn parse_cents(text: &str) -> Option<i64> {
    let s = text.trim();
    if s.is_empty() {
        return None;
    }
    let (int_part, frac_part) = match s.split_once('.') {
        Some((i, f)) => (i, f),
        None => (s, ""),
    };
    if int_part.is_empty() && frac_part.is_empty() {
        return None;
    }
    if !int_part.is_empty() && !int_part.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    if frac_part.len() > 2 || !frac_part.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let whole: i64 = if int_part.is_empty() {
        0
    } else {
        int_part.parse().ok()?
    };
    let frac: i64 = match frac_part.len() {
        0 => 0,
        1 => frac_part.parse::<i64>().ok()? * 10,
        _ => frac_part.parse().ok()?,
    };
    whole.checked_mul(100)?.checked_add(frac)
}

/// 转义 LIKE 通配符（`\` `%` `_`），配合 `ESCAPE '\'` 使用。
fn escape_like(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for ch in text.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '%' => out.push_str("\\%"),
            '_' => out.push_str("\\_"),
            _ => out.push(ch),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;
    use crate::repo::detail::Detail;
    use crate::testutil::seeded_conn;
    use rstar_core::detail_type;

    /// 插入一条合成明细（支出、100 分、账户 1）。
    fn insert_detail(conn: &Connection, time_ms: i64, amount_cents: i64, remark: &str) {
        DetailRepo::new(conn)
            .insert(&Detail {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                from_src: 0,
                time_ms,
                amount_cents,
                currency_id: 0,
                currency_rate_x1000: 1000,
                account_id: Some(crate::seed::DEFAULT_ACCOUNT_ID),
                remark: (!remark.is_empty()).then(|| remark.to_string()),
                last_update_ms: time_ms,
                ..Default::default()
            })
            .unwrap();
    }

    #[test]
    fn amount_expression_parsing() {
        assert_eq!(parse_amount_expr(">100"), Some((AmountOp::Gt, 10_000)));
        assert_eq!(parse_amount_expr(" =88.5 "), Some((AmountOp::Eq, 8_850)));
        assert_eq!(parse_amount_expr("<=50"), Some((AmountOp::Le, 5_000)));
        assert_eq!(parse_amount_expr(">=0.01"), Some((AmountOp::Ge, 1)));
        assert_eq!(parse_amount_expr("<7"), Some((AmountOp::Lt, 700)));
        // 非金额表达式按文本处理
        assert_eq!(parse_amount_expr("午餐"), None);
        assert_eq!(parse_amount_expr("=abc"), None);
        assert_eq!(parse_amount_expr(">1.234"), None);
    }

    #[test]
    fn search_amount_keyword_and_paging() {
        let conn = seeded_conn();
        for (i, amount) in [5_000i64, 8_850, 15_000, 20_000].iter().enumerate() {
            insert_detail(&conn, 1_000 + i as i64, *amount, "");
        }
        let repo = SearchRepo::new(&conn);
        let base = SearchFilter {
            book_id: crate::seed::DEFAULT_BOOK_ID,
            ..Default::default()
        };
        // >100 元 → 15000 / 20000
        let hit = repo
            .search(&SearchFilter {
                keyword: ">100".into(),
                ..base.clone()
            })
            .unwrap();
        assert_eq!(hit.len(), 2);
        assert!(hit.iter().all(|d| d.amount_cents > 10_000));
        // =88.5 元 → 8850
        let hit = repo
            .search(&SearchFilter {
                keyword: "=88.5".into(),
                ..base.clone()
            })
            .unwrap();
        assert_eq!(hit.len(), 1);
        assert_eq!(hit[0].amount_cents, 8_850);
        // 分页：时间倒序，limit=1 offset=1 → 第二新（15000）
        let page = repo
            .search(&SearchFilter {
                limit: 1,
                offset: 1,
                ..base
            })
            .unwrap();
        assert_eq!(page.len(), 1);
        assert_eq!(page[0].amount_cents, 15_000);
    }

    #[test]
    fn soft_deleted_rows_are_excluded() {
        let conn = seeded_conn();
        let book = crate::seed::DEFAULT_BOOK_ID;
        insert_detail(&conn, 1_000, 8_800, "公交");
        insert_detail(&conn, 2_000, 6_600, "早餐");
        let repo = SearchRepo::new(&conn);
        let base = SearchFilter {
            book_id: book,
            ..Default::default()
        };
        let all = repo.search(&base).unwrap();
        assert_eq!(all.len(), 2);
        // 软删 88 元那条后，普通查询与金额表达式都不再命中。
        // 回归来源：WP-19 装机验收时「>50」返回 4 笔 320.00，其中两笔是回收站里的软删行。
        let doomed = all.iter().find(|d| d.amount_cents == 8_800).unwrap().id;
        crate::repo::detail::DetailRepo::new(&conn)
            .soft_delete(doomed)
            .unwrap();
        assert_eq!(repo.search(&base).unwrap().len(), 1);
        let hit = repo
            .search(&SearchFilter {
                keyword: ">50".into(),
                ..base
            })
            .unwrap();
        assert_eq!(hit.len(), 1);
        assert_eq!(hit[0].amount_cents, 6_600);
    }

    /// R1b 审 B10 反例：软删的一级/二级/商家名称不应再命中搜索。
    ///
    /// 现状（锁定反例）：`build_where` 对 categories/type_groups/shops 只做
    /// LEFT JOIN，未限制其 `deleted`，因此已删维度的旧名仍能命中可见明细。
    /// 修复口径属 S2，本用例先固定行为，不在此卡改 SQL。
    #[test]
    fn r1b_b10_soft_deleted_dimension_names_do_not_match() {
        let conn = seeded_conn();
        let book = crate::seed::DEFAULT_BOOK_ID;
        // 三个维度各建一条名称唯一的记录，稍后软删。
        conn.execute(
            "INSERT INTO type_groups (book_id, detail_type, name, deleted)
             VALUES (?1, 0, '已删组甲', 0)",
            [book],
        )
        .unwrap();
        let gid = conn.last_insert_rowid();
        conn.execute(
            "INSERT INTO categories (book_id, detail_type, group_id, name, deleted)
             VALUES (?1, 0, ?2, '已删类甲', 0)",
            rusqlite::params![book, gid],
        )
        .unwrap();
        let cid = conn.last_insert_rowid();
        // 一条可见明细引用分组/分类维度，备注保持普通文本。
        DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: book,
                detail_type: detail_type::EXPENSE,
                from_src: 0,
                time_ms: 1_000,
                amount_cents: 12_345,
                currency_id: 0,
                currency_rate_x1000: 1000,
                account_id: Some(crate::seed::DEFAULT_ACCOUNT_ID),
                group_id: Some(gid),
                category_id: Some(cid),
                remark: Some("普通备注乙".into()),
                last_update_ms: 1_000,
                ..Default::default()
            })
            .unwrap();
        for table in ["type_groups", "categories"] {
            conn.execute(
                &format!("UPDATE {table} SET deleted = 1 WHERE id IN (?1, ?2)"),
                rusqlite::params![gid, cid],
            )
            .unwrap();
        }
        let repo = SearchRepo::new(&conn);
        let base = SearchFilter {
            book_id: book,
            ..Default::default()
        };
        let mut leaked = Vec::new();
        for name in ["已删组甲", "已删类甲", "已删商家甲"] {
            let (rows, count, amount) = repo
                .search_page(&SearchFilter {
                    keyword: name.into(),
                    ..base.clone()
                })
                .unwrap();
            if !rows.is_empty() || count != 0 || amount != 0 {
                leaked.push(format!(
                    "{name}: rows={} count={count} amount={amount}",
                    rows.len()
                ));
            }
        }
        // 活名与账单自身备注仍可命中，且不因关联软删而丢掉整笔明细。
        let (rows, count, _) = repo
            .search_page(&SearchFilter {
                keyword: "普通备注乙".into(),
                ..base
            })
            .unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(count, 1);
        assert!(leaked.is_empty(), "软删维度名仍命中：{leaked:?}");
    }

    #[test]
    fn recent_remarks_dedups_and_orders_by_latest_use() {
        let conn = seeded_conn();
        let book = crate::seed::DEFAULT_BOOK_ID;
        insert_detail(&conn, 1_000, 100, "午餐");
        insert_detail(&conn, 2_000, 100, "");
        insert_detail(&conn, 3_000, 100, "午餐");
        insert_detail(&conn, 4_000, 100, "打车");
        let remarks = SearchRepo::new(&conn).recent_remarks(book, 10).unwrap();
        assert_eq!(remarks, vec!["打车".to_string(), "午餐".to_string()]);
    }

    #[test]
    fn has_photo_excludes_empty_object_json() {
        let conn = seeded_conn();
        let book = crate::seed::DEFAULT_BOOK_ID;
        let put = |img: &str, remark: &str| {
            conn.execute(
                "INSERT INTO details(book_id, detail_type, from_src, time_ms, amount_cents, account_id, img_json, remark, deleted)
                 VALUES (?1, 0, 0, 1000, 100, 1, ?2, ?3, 0)",
                rusqlite::params![book, img, remark],
            )
            .unwrap();
        };
        put("", "empty");
        put("[]", "empty_arr");
        put(r#"{"s":[]}"#, "empty_obj");
        put(r#"{"s":["book_1/a.jpg"]}"#, "real_photo");
        let (rows, count, _) = SearchRepo::new(&conn)
            .search_page(&SearchFilter {
                book_id: book,
                has_photo: true,
                limit: 20,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(count, 1);
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].remark.as_deref(), Some("real_photo"));
    }

    #[test]
    fn account_filter_matches_transfer_target_leg() {
        let conn = seeded_conn();
        let book = crate::seed::DEFAULT_BOOK_ID;
        let card = crate::repo::account::AccountRepo::new(&conn)
            .insert(&crate::repo::account::Account {
                book_id: book,
                kind: 1,
                name: "信用卡A".into(),
                ..Default::default()
            })
            .unwrap();
        // 普通支出在账户 1，还款转账从账户 1 -> card。
        DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: book,
                detail_type: detail_type::EXPENSE,
                time_ms: 1_000,
                amount_cents: 500,
                account_id: Some(crate::seed::DEFAULT_ACCOUNT_ID),
                ..Default::default()
            })
            .unwrap();
        DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: book,
                detail_type: detail_type::TRANSFER,
                time_ms: 2_000,
                amount_cents: 800,
                account_id: Some(crate::seed::DEFAULT_ACCOUNT_ID),
                target_account_id: Some(card),
                ..Default::default()
            })
            .unwrap();
        let (rows, totals) = SearchRepo::new(&conn)
            .search_page_with_totals(&SearchFilter {
                book_id: book,
                account_id: Some(card),
                limit: 20,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].detail_type, detail_type::TRANSFER);
        assert_eq!(rows[0].target_account_id, Some(card));
        assert_eq!(totals.total_count, 1);
        assert_eq!(totals.expense_cents, 0);
        assert_eq!(totals.income_cents, 0);
        assert_eq!(totals.matched_net_cents, 800);
    }

    #[test]
    fn search_totals_regular_vs_bx_state_matched_net() {
        let conn = seeded_conn();
        let book = crate::seed::DEFAULT_BOOK_ID;
        // 普通支出 1000 退 200 -> 净 800
        // 普通收入 600
        // 已报销支出(bx_state=2) 500 退 100 -> 净 400（不计入 regular，计入 matched_net）
        // 不计收支支出(not_include=1) 300（不计入 regular，计入 matched_net）
        let insert = |dt: i32, amt: i64, ref_amt: Option<i64>, bx: i32, ni: bool| {
            DetailRepo::new(&conn)
                .insert(&Detail {
                    book_id: book,
                    detail_type: dt,
                    time_ms: 1_000,
                    amount_cents: amt,
                    refund_amount_cents: ref_amt,
                    account_id: Some(crate::seed::DEFAULT_ACCOUNT_ID),
                    bx_state: bx,
                    not_include: ni,
                    ..Default::default()
                })
                .unwrap();
        };
        insert(detail_type::EXPENSE, 1_000, Some(200), 0, false);
        insert(detail_type::INCOME, 600, None, 0, false);
        insert(detail_type::EXPENSE, 500, Some(100), 2, false);
        insert(detail_type::EXPENSE, 300, None, 0, true);

        let (_, all_totals) = SearchRepo::new(&conn)
            .search_page_with_totals(&SearchFilter {
                book_id: book,
                limit: 20,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(all_totals.total_count, 4);
        assert_eq!(all_totals.expense_cents, 800);
        assert_eq!(all_totals.income_cents, 600);
        assert_eq!(all_totals.matched_net_cents, 800 + 600 + 400 + 300);

        let (_, bx_totals) = SearchRepo::new(&conn)
            .search_page_with_totals(&SearchFilter {
                book_id: book,
                bx_state: Some(2),
                limit: 20,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(bx_totals.total_count, 1);
        assert_eq!(bx_totals.expense_cents, 0);
        assert_eq!(bx_totals.income_cents, 0);
        assert_eq!(bx_totals.matched_net_cents, 400);
    }

    #[test]
    fn search_page_with_totals_excludes_refund_child_and_diff_from_matched_net() {
        let conn = seeded_conn();
        let book = crate::seed::DEFAULT_BOOK_ID;
        let repo = DetailRepo::new(&conn);
        // 父单 1000 退 300 -> 净额 700
        let parent_id = repo
            .insert(&Detail {
                book_id: book,
                detail_type: detail_type::EXPENSE,
                from_src: 0,
                time_ms: 1_000,
                amount_cents: 1_000,
                refund_amount_cents: Some(300),
                account_id: Some(crate::seed::DEFAULT_ACCOUNT_ID),
                bx_state: 2,
                ..Default::default()
            })
            .unwrap();
        // 退款子单 (detail_type = SYSTEM, from_src = 5)
        repo.insert(&Detail {
            book_id: book,
            detail_type: detail_type::SYSTEM,
            from_src: 5,
            refund_parent_id: Some(parent_id),
            time_ms: 1_001,
            amount_cents: 250,
            account_id: Some(crate::seed::DEFAULT_ACCOUNT_ID),
            bx_state: 2,
            ..Default::default()
        })
        .unwrap();
        // 退款差额行 (detail_type = EXPENSE, from_src = 5)
        repo.insert(&Detail {
            book_id: book,
            detail_type: detail_type::EXPENSE,
            from_src: 5,
            refund_parent_id: Some(parent_id),
            time_ms: 1_002,
            amount_cents: 50,
            account_id: Some(crate::seed::DEFAULT_ACCOUNT_ID),
            bx_state: 2,
            ..Default::default()
        })
        .unwrap();
        let (rows, totals) = SearchRepo::new(&conn)
            .search_page_with_totals(&SearchFilter {
                book_id: book,
                hide_system: false,
                bx_state: Some(2),
                limit: 20,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(rows.len(), 3);
        assert_eq!(totals.total_count, 3);
        assert_eq!(totals.expense_cents, 0);
        assert_eq!(totals.income_cents, 0);
        assert_eq!(totals.matched_net_cents, 700, "退款子单与差额行不得双计");
    }
}
