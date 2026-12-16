//! 明细/账单仓储（原 DetailEntity）+ 月度区间查询与收支聚合 SQL。

use rusqlite::Connection;

use rstar_core::detail_type;

use crate::repo::{map_no_row, not_found};
use crate::StorageError;

/// 明细/账单。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Detail {
    /// 主键；插入时忽略
    pub id: i64,
    /// 所属账本
    pub book_id: i64,
    /// 账单类型（见 [`rstar_core::detail_type`]）
    pub detail_type: i32,
    /// 来源（0手动/1语音/2自动/3周期/4导入/5退款系统行/6小星导入）
    pub from_src: i32,
    /// 发生时间（毫秒 UTC）
    pub time_ms: i64,
    /// 基准币种金额（分）
    pub amount_cents: i64,
    /// 币种
    pub currency_id: i64,
    /// 原币种金额（分；多币种时）
    pub currency_amount_cents: Option<i64>,
    /// 原币种对基准币种汇率 ×1000
    pub currency_rate_x1000: i64,
    /// 一级分类
    pub group_id: Option<i64>,
    /// 二级分类
    pub category_id: Option<i64>,
    /// 账户
    pub account_id: Option<i64>,
    /// 转账对方账户
    pub target_account_id: Option<i64>,
    /// 对方账户币种的金额（分；ADR-0039 D4；`None` = 无双端金额/历史行）
    pub target_amount_cents: Option<i64>,
    /// 借贷角色（ADR-0039 D1；`None` = 未识别/非借贷）
    pub loan_role: Option<String>,
    /// 商家
    pub shop_id: Option<i64>,
    /// 商家名快照
    pub shop_name: Option<String>,
    /// 备注
    pub remark: Option<String>,
    /// 图片 JSON
    pub img_json: Option<String>,
    /// 成员分摊 JSON
    pub member_amount_json: Option<String>,
    /// 退款账户
    pub refund_account_id: Option<i64>,
    /// 退款金额（分）
    pub refund_amount_cents: Option<i64>,
    /// 优惠金额（分；ADR-0045：只记录/展示，不减余额与统计）
    pub preferential_cents: i64,
    /// 手续费金额（分；ADR-0045：本期只记录/展示）
    pub fee_cents: i64,
    /// 金额是否已含手续费（对应原版 outIncludeHandlingFee）
    pub fee_included: bool,
    /// 组合账户分组（`None` = 非组合；组 id = 组合首行明细 id）
    pub combo_group_id: Option<i64>,
    /// 组合组名（v7；非组合为空）
    pub combo_name: Option<String>,
    /// 拆分父单（v7；子单指向原单）
    pub split_parent_id: Option<i64>,
    /// 合并去向（v7；被合并的原单指向新单）
    pub merged_into_id: Option<i64>,
    /// 导入批次（v7）
    pub import_batch_id: Option<i64>,
    /// 导入行唯一键（v8；支付宝订单号等，跨账单重叠期去重）
    pub import_row_key: Option<String>,
    /// 关联分组（v6；`None` = 未关联）
    pub link_id: Option<i64>,
    /// 已核对（v6；仅标记，不改金额）
    pub checked: bool,
    /// 消费地址（v6；普通文本）
    pub address: Option<String>,
    /// 报销状态（0无/1等待/2完成）
    pub bx_state: i32,
    /// 是否报销单
    pub is_reimburse: bool,
    /// 不计入收支（原 isNotInclude）
    pub not_include: bool,
    /// 不计入预算（v10；只影响预算“已花”，不影响余额与普通收支）
    pub budget_exclude: bool,
    /// 已付款/已收款（`None` = 历史/内部写入，按已付处理；RP-31）
    pub paid: Option<bool>,
    /// 还款日（毫秒 UTC；`None` = 无；RP-31）
    pub due_date_ms: Option<i64>,
    /// 预付标记
    pub is_pre: bool,
    /// 期数
    pub installment: Option<i32>,
    /// 来源周期账单
    pub cycle_id: Option<i64>,
    /// 借款日（毫秒）
    pub borrow_date: Option<i64>,
    /// 最后更新时间（毫秒）
    pub last_update_ms: i64,
    /// 软删标记
    pub deleted: bool,
}

impl Detail {
    /// 待收付未结算：`is_pre` 且明确 `paid = false`。
    ///
    /// `paid = NULL` 是 RP-31 的历史/内部写入，按已付解释；不能因为历史行
    /// 没有 paid 就把它们全部排除。
    pub fn is_pre_pending(&self) -> bool {
        self.is_pre && self.paid == Some(false)
    }

    /// 是否计入普通收支统计（余额、日分组、月报同一口径；ADR-0039 D3/D5）。
    ///
    /// - 软删、`not_include`、`bx_state != 0` 排除；
    /// - 未结算 pre 排除，结算后只计一次；
    /// - `is_reimburse` 只影响预算，不影响普通收支。
    pub fn counts_in_regular_stats(&self) -> bool {
        !self.deleted && !self.not_include && self.bx_state == 0 && !self.is_pre_pending()
    }

    /// 普通收支贡献 `(收入, 支出)`，已按退款净额（`amount - refundAmount`）计算。
    ///
    /// 转账/借贷/系统行不进入普通收支；退款子单（系统行）也不在这里重复计。
    pub fn regular_stat_delta(&self) -> (i64, i64) {
        if !self.counts_in_regular_stats() {
            return (0, 0);
        }
        let net = self.amount_cents - self.refund_amount_cents.unwrap_or(0);
        match self.detail_type {
            detail_type::INCOME => (net, 0),
            detail_type::EXPENSE => (0, net),
            _ => (0, 0),
        }
    }

    /// 预算“已花”贡献（ADR-0039 D5 + I1.3 源证据 `q.h`）。
    ///
    /// 源 `q.h`（`G(..., true)`）**计入 `not_include`**，同时排软删、未结算
    /// pre、`bx_state != 0`、`is_reimburse` 与逐笔 `budget_exclude`；按退款净额。
    /// 只计支出。
    /// 这与普通收支口径不同，不能复用 [`Self::counts_in_regular_stats`]。
    pub fn budget_spent_delta(&self) -> i64 {
        if self.deleted
            || self.budget_exclude
            || self.is_reimburse
            || self.bx_state != 0
            || self.is_pre_pending()
            || self.detail_type != detail_type::EXPENSE
        {
            return 0;
        }
        self.amount_cents - self.refund_amount_cents.unwrap_or(0)
    }
}

/// 月度收支聚合结果。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct MonthSummary {
    /// 收入合计（分）
    pub income_cents: i64,
    /// 支出合计（分）
    pub expense_cents: i64,
    /// 转出合计（分，不含在收支内）
    pub transfer_cents: i64,
}

/// 明细仓储。
pub struct DetailRepo<'a> {
    conn: &'a Connection,
}

impl<'a> DetailRepo<'a> {
    /// 基于连接构造。
    pub fn new(conn: &'a Connection) -> Self {
        Self { conn }
    }

    /// 行 → 明细（crate 内搜索仓储复用，保证列映射单一来源）。
    pub(crate) fn map(row: &rusqlite::Row) -> rusqlite::Result<Detail> {
        Ok(Detail {
            id: row.get("id")?,
            book_id: row.get("book_id")?,
            detail_type: row.get("detail_type")?,
            from_src: row.get("from_src")?,
            time_ms: row.get("time_ms")?,
            amount_cents: row.get("amount_cents")?,
            currency_id: row.get("currency_id")?,
            currency_amount_cents: row.get("currency_amount_cents")?,
            currency_rate_x1000: row.get("currency_rate_x1000")?,
            group_id: row.get("group_id")?,
            category_id: row.get("category_id")?,
            account_id: row.get("account_id")?,
            target_account_id: row.get("target_account_id")?,
            target_amount_cents: row.get("target_amount_cents")?,
            loan_role: row.get("loan_role")?,
            shop_id: row.get("shop_id")?,
            shop_name: row.get("shop_name")?,
            remark: row.get("remark")?,
            img_json: row.get("img_json")?,
            member_amount_json: row.get("member_amount_json")?,
            refund_account_id: row.get("refund_account_id")?,
            refund_amount_cents: row.get("refund_amount_cents")?,
            preferential_cents: row.get("preferential_cents")?,
            fee_cents: row.get("fee_cents")?,
            fee_included: row.get("fee_included")?,
            combo_group_id: row.get("combo_group_id")?,
            combo_name: row.get("combo_name")?,
            split_parent_id: row.get("split_parent_id")?,
            merged_into_id: row.get("merged_into_id")?,
            import_batch_id: row.get("import_batch_id")?,
            import_row_key: row.get("import_row_key")?,
            link_id: row.get("link_id")?,
            checked: row.get("checked")?,
            address: row.get("address")?,
            bx_state: row.get("bx_state")?,
            is_reimburse: row.get("is_reimburse")?,
            not_include: row.get("not_include")?,
            budget_exclude: row.get("budget_exclude")?,
            paid: row.get("paid")?,
            due_date_ms: row.get("due_date_ms")?,
            is_pre: row.get("is_pre")?,
            installment: row.get("installment")?,
            cycle_id: row.get("cycle_id")?,
            borrow_date: row.get("borrow_date")?,
            last_update_ms: row.get("last_update_ms")?,
            deleted: row.get("deleted")?,
        })
    }

    /// 插入，返回新 id。
    ///
    /// 不变量：金额非负；转账必须有对方账户（与 [`rstar_core::DraftBill::validated`] 一致）。
    /// 例外（F1-02）：系统行允许负金额——退款子单用带符号金额表达方向
    /// （支出退款为正、收入退款为负；原 App 同语义），普通账单仍禁止负数。
    pub fn insert(&self, d: &Detail) -> Result<i64, StorageError> {
        let loan_role = self.resolved_loan_role(d)?;
        if d.amount_cents < 0 && d.detail_type != detail_type::SYSTEM {
            return Err(StorageError::Invalid(format!(
                "明细金额为负: {}",
                d.amount_cents
            )));
        }
        if d.detail_type == detail_type::TRANSFER && d.target_account_id.is_none() {
            return Err(StorageError::Invalid("转账缺少对方账户".into()));
        }
        self.conn.execute(
            "INSERT INTO details(book_id, detail_type, from_src, time_ms, amount_cents,
                 currency_id, currency_amount_cents, currency_rate_x1000, group_id, category_id,
                 account_id, target_account_id, target_amount_cents, loan_role, shop_id, shop_name,
                 remark, img_json, member_amount_json, refund_account_id, refund_amount_cents,
                 bx_state, is_reimburse, not_include, budget_exclude, paid, due_date_ms, is_pre,
                 installment, cycle_id, borrow_date, last_update_ms, preferential_cents, fee_cents,
                 fee_included, combo_group_id, combo_name, split_parent_id, merged_into_id,
                 import_batch_id, link_id, checked, address, deleted, import_row_key)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16,
                     ?17, ?18, ?19, ?20, ?21, ?22, ?23, ?24, ?25, ?26, ?27, ?28, ?29, ?30, ?31, ?32,
                     ?33, ?34, ?35, ?36, ?37, ?38, ?39, ?40, ?41, ?42, ?43, ?44, ?45)",
            rusqlite::params![
                d.book_id,
                d.detail_type,
                d.from_src,
                d.time_ms,
                d.amount_cents,
                d.currency_id,
                d.currency_amount_cents,
                d.currency_rate_x1000,
                d.group_id,
                d.category_id,
                d.account_id,
                d.target_account_id,
                d.target_amount_cents,
                loan_role,
                d.shop_id,
                d.shop_name,
                d.remark,
                d.img_json,
                d.member_amount_json,
                d.refund_account_id,
                d.refund_amount_cents,
                d.bx_state,
                d.is_reimburse,
                d.not_include,
                d.budget_exclude,
                d.paid,
                d.due_date_ms,
                d.is_pre,
                d.installment,
                d.cycle_id,
                d.borrow_date,
                d.last_update_ms,
                d.preferential_cents,
                d.fee_cents,
                d.fee_included,
                d.combo_group_id,
                d.combo_name,
                d.split_parent_id,
                d.merged_into_id,
                d.import_batch_id,
                d.link_id,
                d.checked,
                d.address,
                d.deleted,
                d.import_row_key
            ],
        )?;
        Ok(self.conn.last_insert_rowid())
    }

    /// 借贷方向在写入时固化：显式角色优先，缺省按分类名推断一次。
    ///
    /// 余额 SQL 的「按分类名回退」只服务未回填的历史行；新写入若不带角色，
    /// 之后分类改名/清空会让余额跳变（R1b B4b）。
    fn resolved_loan_role(&self, d: &Detail) -> Result<Option<String>, StorageError> {
        if d.loan_role.is_some() || d.detail_type != detail_type::BORROW {
            return Ok(d.loan_role.clone());
        }
        let Some(category_id) = d.category_id else {
            return Ok(None);
        };
        let name: Option<String> = self
            .conn
            .query_row(
                "SELECT name FROM categories WHERE id = ?1",
                [category_id],
                |r| r.get(0),
            )
            .ok();
        Ok(match name.as_deref() {
            Some(crate::seed::BORROW_IN) => Some("borrow_in".to_string()),
            Some(crate::seed::COLLECT) => Some("collect".to_string()),
            Some(crate::seed::LEND_OUT) => Some("lend_out".to_string()),
            Some(crate::seed::REPAY) => Some("repay".to_string()),
            _ => None,
        })
    }

    /// 按主键全量更新。
    pub fn update(&self, d: &Detail) -> Result<(), StorageError> {
        let loan_role = self.resolved_loan_role(d)?;
        let n = self.conn.execute(
            "UPDATE details SET book_id = ?1, detail_type = ?2, from_src = ?3, time_ms = ?4,
             amount_cents = ?5, currency_id = ?6, currency_amount_cents = ?7,
             currency_rate_x1000 = ?8, group_id = ?9, category_id = ?10, account_id = ?11,
             target_account_id = ?12, target_amount_cents = ?13, loan_role = ?14,
             shop_id = ?15, shop_name = ?16, remark = ?17, img_json = ?18,
             member_amount_json = ?19, refund_account_id = ?20, refund_amount_cents = ?21,
             bx_state = ?22, is_reimburse = ?23, not_include = ?24, budget_exclude = ?25,
             paid = ?26, due_date_ms = ?27, is_pre = ?28, installment = ?29, cycle_id = ?30,
             borrow_date = ?31, last_update_ms = ?32, deleted = ?33,
             preferential_cents = ?34, fee_cents = ?35, fee_included = ?36,
             combo_group_id = ?37, combo_name = ?38, split_parent_id = ?39,
             merged_into_id = ?40, import_batch_id = ?41, link_id = ?42,
             checked = ?43, address = ?44
             WHERE id = ?45",
            rusqlite::params![
                d.book_id,
                d.detail_type,
                d.from_src,
                d.time_ms,
                d.amount_cents,
                d.currency_id,
                d.currency_amount_cents,
                d.currency_rate_x1000,
                d.group_id,
                d.category_id,
                d.account_id,
                d.target_account_id,
                d.target_amount_cents,
                loan_role,
                d.shop_id,
                d.shop_name,
                d.remark,
                d.img_json,
                d.member_amount_json,
                d.refund_account_id,
                d.refund_amount_cents,
                d.bx_state,
                d.is_reimburse,
                d.not_include,
                d.budget_exclude,
                d.paid,
                d.due_date_ms,
                d.is_pre,
                d.installment,
                d.cycle_id,
                d.borrow_date,
                d.last_update_ms,
                d.deleted,
                d.preferential_cents,
                d.fee_cents,
                d.fee_included,
                d.combo_group_id,
                d.combo_name,
                d.split_parent_id,
                d.merged_into_id,
                d.import_batch_id,
                d.link_id,
                d.checked,
                d.address,
                d.id
            ],
        )?;
        if n == 0 {
            return Err(not_found(d.id, "details"));
        }
        Ok(())
    }

    /// 写入/覆盖汇率快照四列（`currency_rate_e8/date/source/est`）。
    ///
    /// `Detail` 结构体保持旧字段面；v11 新列统一走这里，调用方负责与主行同事务。
    pub fn set_currency_snapshot(
        &self,
        id: i64,
        rate_e8: i64,
        rate_date: &str,
        rate_source: &str,
        rate_est: bool,
    ) -> Result<(), StorageError> {
        let n = self.conn.execute(
            "UPDATE details SET currency_rate_e8 = ?1, currency_rate_date = ?2,
             currency_rate_source = ?3, currency_rate_est = ?4 WHERE id = ?5",
            rusqlite::params![
                rate_e8,
                rate_date,
                rate_source,
                if rate_est { 1 } else { 0 },
                id
            ],
        )?;
        if n == 0 {
            return Err(not_found(id, "details"));
        }
        Ok(())
    }

    /// 读取汇率快照四列（复制/合并等保持来源快照时用）。
    pub fn currency_snapshot(&self, id: i64) -> Result<(i64, String, String, bool), StorageError> {
        self.conn
            .query_row(
                "SELECT currency_rate_e8, currency_rate_date, currency_rate_source,
                        currency_rate_est
                 FROM details WHERE id = ?1",
                [id],
                |row| {
                    Ok((
                        row.get::<_, i64>(0)?,
                        row.get::<_, String>(1)?,
                        row.get::<_, String>(2)?,
                        row.get::<_, i64>(3).map(|v| v != 0)?,
                    ))
                },
            )
            .map_err(|e| map_no_row(e, id, "details"))
    }

    /// 软删。
    pub fn soft_delete(&self, id: i64) -> Result<(), StorageError> {
        let n = self
            .conn
            .execute("UPDATE details SET deleted = 1 WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "details"));
        }
        Ok(())
    }

    /// 合并后让原单退出有效账：同一条语句写 `deleted=1` 与结果指向。
    ///
    /// 不能用「先软删、再整行 update」：后者会把读取时的 `deleted=false`
    /// 写回，原单复活成第二笔有效支出（合并重记）。返回受影响行数是否恰为
    /// 1；false 表示原单已被改动，调用方应整体回滚。
    pub fn mark_merged_into(&self, id: i64, new_id: i64) -> Result<bool, StorageError> {
        let n = self.conn.execute(
            "UPDATE details SET deleted = 1, merged_into_id = ?2
             WHERE id = ?1 AND deleted = 0 AND merged_into_id IS NULL",
            rusqlite::params![id, new_id],
        )?;
        Ok(n == 1)
    }

    /// 合并结果的全部来源（含已软删原单），供撤销导入拆回。
    pub fn list_merge_sources(&self, result_id: i64) -> Result<Vec<Detail>, StorageError> {
        let mut stmt = self
            .conn
            .prepare("SELECT * FROM details WHERE merged_into_id = ?1 ORDER BY id")?;
        let rows = stmt.query_map([result_id], Self::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 批量软删（单事务，F1-04）。
    ///
    /// 任一行不存在即整体回滚，不会留下「删了一半」的选中集合。
    /// 余额重算由调用方在同一事务内完成（本层不依赖账户仓储）。
    pub fn soft_delete_many(&self, ids: &[i64]) -> Result<(), StorageError> {
        if ids.is_empty() {
            return Err(StorageError::Invalid("未选择要删除的明细".into()));
        }
        let tx = if self.conn.is_autocommit() {
            Some(self.conn.unchecked_transaction()?)
        } else {
            None
        };
        let conn: &Connection = match &tx {
            Some(t) => t,
            None => self.conn,
        };
        for id in ids {
            let n = conn.execute("UPDATE details SET deleted = 1 WHERE id = ?1", [id])?;
            if n == 0 {
                return Err(not_found(*id, "details"));
            }
        }
        if let Some(tx) = tx {
            tx.commit()?;
        }
        Ok(())
    }

    /// 某账本下全部软删明细（回收站；按时间倒序）。
    pub fn list_deleted(&self, book_id: i64) -> Result<Vec<Detail>, StorageError> {
        let mut stmt = self.conn.prepare(
            "SELECT * FROM details WHERE book_id = ?1 AND deleted = 1
             ORDER BY time_ms DESC, id DESC",
        )?;
        let rows = stmt.query_map([book_id], Self::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 恢复软删明细（deleted 置 0；WP-10a 回收站）。
    /// 调用方（UI 回收站）负责随后对关联账户做余额重算。
    pub fn restore(&self, id: i64) -> Result<(), StorageError> {
        let n = self
            .conn
            .execute("UPDATE details SET deleted = 0 WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "details"));
        }
        Ok(())
    }

    /// 彻底删除（物理 DELETE；WP-10a 仅回收站内允许）。
    /// `detail_tags` / `detail_members` 由外键 ON DELETE CASCADE 一并清理。
    pub fn purge(&self, id: i64) -> Result<(), StorageError> {
        let n = self
            .conn
            .execute("DELETE FROM details WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "details"));
        }
        Ok(())
    }

    /// 按主键取。
    pub fn get(&self, id: i64) -> Result<Detail, StorageError> {
        self.conn
            .query_row("SELECT * FROM details WHERE id = ?1", [id], Self::map)
            .map_err(|e| map_no_row(e, id, "details"))
    }

    /// 按自然时间区间取未删明细（`[start_ms, end_ms)`，按时间倒序）。
    ///
    /// 账单月窗口由 [`crate::timeutil`] 划定后传入。
    pub fn list_by_range(
        &self,
        book_id: i64,
        start_ms: i64,
        end_ms: i64,
    ) -> Result<Vec<Detail>, StorageError> {
        let mut stmt = self.conn.prepare(
            "SELECT * FROM details
             WHERE book_id = ?1 AND deleted = 0 AND time_ms >= ?2 AND time_ms < ?3
             ORDER BY time_ms DESC, id DESC",
        )?;
        let rows = stmt.query_map([book_id, start_ms, end_ms], Self::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 某账本下全部待报销支出明细（`bx_state = 1`、未删；按时间倒序；WP-10c 报销页）。
    ///
    /// 口径：仅支出（detail_type=0）——报销针对消费账单，收入/转账/借贷行无报销语义。
    /// 状态机切换（0无/1待报销/2已报销）由 UI 层 [`DetailRepo::update`] 完成，余额不受影响。
    pub fn list_wait_reimburse(&self, book_id: i64) -> Result<Vec<Detail>, StorageError> {
        let mut stmt = self.conn.prepare(
            "SELECT * FROM details
             WHERE book_id = ?1 AND deleted = 0 AND detail_type = 0 AND bx_state = 1
             ORDER BY time_ms DESC, id DESC",
        )?;
        let rows = stmt.query_map([book_id], Self::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 待报销明细分页 + 全量合计（RP-33）。
    ///
    /// 返回（当前页, 全量命中数, 全量金额合计）；排序时间倒序 + id 倒序，
    /// 同毫秒也不会因翻页重复/漏行。
    pub fn list_wait_reimburse_page(
        &self,
        book_id: i64,
        limit: i64,
        offset: i64,
    ) -> Result<(Vec<Detail>, i64, i64), StorageError> {
        let (total_count, total_cents): (i64, i64) = self.conn.query_row(
            "SELECT COUNT(*), COALESCE(SUM(amount_cents), 0) FROM details
             WHERE book_id = ?1 AND deleted = 0 AND detail_type = 0 AND bx_state = 1",
            [book_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )?;
        let limit = if limit <= 0 { 20 } else { limit.min(500) };
        let mut stmt = self.conn.prepare(
            "SELECT * FROM details
             WHERE book_id = ?1 AND deleted = 0 AND detail_type = 0 AND bx_state = 1
             ORDER BY time_ms DESC, id DESC
             LIMIT ?2 OFFSET ?3",
        )?;
        let rows = stmt.query_map([book_id, limit, offset.max(0)], Self::map)?;
        let rows = rows.collect::<Result<Vec<_>, _>>()?;
        Ok((rows, total_count, total_cents))
    }

    /// 某周期任务生成的有效明细（删除周期时可选连带清理；按时间/id 正序）。
    pub fn list_by_cycle(&self, cycle_id: i64) -> Result<Vec<Detail>, StorageError> {
        let mut stmt = self.conn.prepare(
            "SELECT * FROM details
             WHERE cycle_id = ?1 AND deleted = 0
             ORDER BY time_ms, id",
        )?;
        let rows = stmt.query_map([cycle_id], Self::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 某父账单下的有效退款子单（F1-02：`detail_type=4`、`from_src=5`、
    /// `cycle_id=父 id`；按时间正序）。
    pub fn list_refunds(&self, parent_id: i64) -> Result<Vec<Detail>, StorageError> {
        let mut stmt = self.conn.prepare(
            "SELECT * FROM details
             WHERE detail_type = 4 AND from_src = 5 AND cycle_id = ?1 AND deleted = 0
             ORDER BY time_ms, id",
        )?;
        let rows = stmt.query_map([parent_id], Self::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 父账单的有效退款累计（金额绝对值之和；无子单 = 0）。
    pub fn refund_sum(&self, parent_id: i64) -> Result<i64, StorageError> {
        let sum = self.conn.query_row(
            "SELECT COALESCE(SUM(ABS(amount_cents)), 0) FROM details
             WHERE detail_type = 4 AND from_src = 5 AND cycle_id = ?1 AND deleted = 0",
            [parent_id],
            |r| r.get(0),
        )?;
        Ok(sum)
    }

    /// 组合支付/收款/转出/还款的整组有效子单（ADR-0045 D3：`combo_group_id` =
    /// 首行 id；按 id 正序，首行即组根）。无成员 = 空。
    pub fn list_combo_group(&self, group_id: i64) -> Result<Vec<Detail>, StorageError> {
        if group_id <= 0 {
            return Ok(Vec::new());
        }
        let mut stmt = self.conn.prepare(
            "SELECT * FROM details
             WHERE combo_group_id = ?1 AND deleted = 0
             ORDER BY id",
        )?;
        let rows = stmt.query_map([group_id], Self::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 待确认的应收/应付（`is_pre = 1 AND paid = 0`；ADR-0039 D3），
    /// 按发生时间倒序。`detail_type` 0 = 应付（支出）、1 = 应收（收入）。
    pub fn list_pending_pre(
        &self,
        book_id: i64,
        detail_type: i32,
    ) -> Result<Vec<Detail>, StorageError> {
        let mut stmt = self.conn.prepare(
            "SELECT * FROM details
             WHERE book_id = ?1 AND deleted = 0 AND is_pre = 1 AND paid = 0
               AND detail_type = ?2
             ORDER BY time_ms DESC, id DESC",
        )?;
        let rows = stmt.query_map([book_id, i64::from(detail_type)], Self::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 某账本下按来源取未删明细（`from_src`，按时间倒序，最多 `limit` 条；WP-23a 自动记账明细）。    ///
    /// 口径：`deleted = 0`；`limit <= 0` 视为不限制（调用方传正数）。
    pub fn list_by_source(
        &self,
        book_id: i64,
        from_src: i64,
        limit: i64,
    ) -> Result<Vec<Detail>, StorageError> {
        let mut stmt = self.conn.prepare(
            "SELECT * FROM details
             WHERE book_id = ?1 AND deleted = 0 AND from_src = ?2
             ORDER BY time_ms DESC, id DESC
             LIMIT ?3",
        )?;
        let cap = if limit <= 0 { -1 } else { limit };
        let rows = stmt.query_map([book_id, from_src, cap], Self::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 某账本下按来源 + 时间区间统计未删笔数（`[start_ms, end_ms)`；WP-23a 今日/本月笔数）。
    pub fn count_by_source_range(
        &self,
        book_id: i64,
        from_src: i64,
        start_ms: i64,
        end_ms: i64,
    ) -> Result<i64, StorageError> {
        let n = self.conn.query_row(
            "SELECT COUNT(*) FROM details
             WHERE book_id = ?1 AND deleted = 0 AND from_src = ?2
               AND time_ms >= ?3 AND time_ms < ?4",
            [book_id, from_src, start_ms, end_ms],
            |r| r.get(0),
        )?;
        Ok(n)
    }

    /// 月度收支聚合（ADR-0039 D3/D5；与日分组共用同一谓词）。
    ///
    /// - 排软删、`not_include`、`bx_state != 0`、未结算 pre；
    /// - 收入/支出按退款净额 `amount - refundAmount`；
    /// - 转账单列，不计收支；退款子单（系统行）不重复计。
    pub fn month_summary(
        &self,
        book_id: i64,
        start_ms: i64,
        end_ms: i64,
    ) -> Result<MonthSummary, StorageError> {
        self.conn
            .query_row(
                "SELECT
                    COALESCE(SUM(CASE WHEN detail_type = 1
                                      THEN amount_cents - COALESCE(refund_amount_cents, 0) END), 0),
                    COALESCE(SUM(CASE WHEN detail_type = 0
                                      THEN amount_cents - COALESCE(refund_amount_cents, 0) END), 0),
                    COALESCE(SUM(CASE WHEN detail_type = 2 THEN amount_cents END), 0)
                 FROM details
                 WHERE book_id = ?1 AND deleted = 0 AND not_include = 0 AND bx_state = 0
                   AND NOT (is_pre = 1 AND COALESCE(paid, 1) = 0)
                   AND time_ms >= ?2 AND time_ms < ?3",
                [book_id, start_ms, end_ms],
                |row| {
                    Ok(MonthSummary {
                        income_cents: row.get(0)?,
                        expense_cents: row.get(1)?,
                        transfer_cents: row.get(2)?,
                    })
                },
            )
            .map_err(Into::into)
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;
    use crate::testutil::seeded_conn;

    /// 插入一条测试明细（支出 100 分、账户 1）。
    fn insert_one(conn: &Connection, time_ms: i64) -> i64 {
        let repo = DetailRepo::new(conn);
        repo.insert(&Detail {
            book_id: crate::seed::DEFAULT_BOOK_ID,
            detail_type: detail_type::EXPENSE,
            from_src: 0,
            time_ms,
            amount_cents: 100,
            currency_id: 0,
            currency_rate_x1000: 1000,
            account_id: Some(crate::seed::DEFAULT_ACCOUNT_ID),
            last_update_ms: time_ms,
            ..Default::default()
        })
        .unwrap()
    }

    #[test]
    fn list_by_source_filters_and_orders() {
        let conn = seeded_conn();
        let repo = DetailRepo::new(&conn);
        // 三条：手动(1_000) / 自动(2_000) / 自动已删(3_000)
        let manual = repo
            .insert(&Detail {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                from_src: 0,
                time_ms: 1_000,
                amount_cents: 100,
                currency_rate_x1000: 1000,
                last_update_ms: 1_000,
                ..Default::default()
            })
            .unwrap();
        let auto1 = repo
            .insert(&Detail {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                from_src: 2,
                time_ms: 2_000,
                amount_cents: 200,
                currency_rate_x1000: 1000,
                last_update_ms: 2_000,
                ..Default::default()
            })
            .unwrap();
        let auto2 = repo
            .insert(&Detail {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                from_src: 2,
                time_ms: 3_000,
                amount_cents: 300,
                currency_rate_x1000: 1000,
                last_update_ms: 3_000,
                ..Default::default()
            })
            .unwrap();
        repo.soft_delete(auto2).unwrap();

        // 仅自动来源、未删、时间倒序
        let list = repo.list_by_source(1, 2, 10).unwrap();
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].id, auto1);
        // limit 生效
        assert_eq!(repo.list_by_source(1, 0, 10).unwrap().len(), 1);
        assert_eq!(repo.list_by_source(1, 0, 10).unwrap()[0].id, manual);
        // 计数：区间 + 来源 + 未删
        assert_eq!(repo.count_by_source_range(1, 2, 0, 10_000).unwrap(), 1);
        assert_eq!(repo.count_by_source_range(1, 0, 0, 10_000).unwrap(), 1);
        assert_eq!(repo.count_by_source_range(1, 2, 0, 500).unwrap(), 0);
    }

    #[test]
    fn deleted_roundtrip_and_restore() {
        let conn = seeded_conn();
        let id = insert_one(&conn, 1_000);
        let repo = DetailRepo::new(&conn);
        repo.soft_delete(id).unwrap();
        // 软删后：正常区间查不到、回收站查得到
        assert!(repo.list_by_range(1, 0, 2_000).unwrap().is_empty());
        let deleted = repo.list_deleted(1).unwrap();
        assert_eq!(deleted.len(), 1);
        assert_eq!(deleted[0].id, id);
        assert!(deleted[0].deleted);
        // 恢复后回到正常列表
        repo.restore(id).unwrap();
        assert_eq!(repo.list_by_range(1, 0, 2_000).unwrap().len(), 1);
        assert!(repo.list_deleted(1).unwrap().is_empty());
    }

    #[test]
    fn purge_physically_removes() {
        let conn = seeded_conn();
        let id = insert_one(&conn, 1_000);
        DetailRepo::new(&conn).purge(id).unwrap();
        assert!(matches!(
            DetailRepo::new(&conn).get(id),
            Err(StorageError::NotFound(_, "details"))
        ));
        // 不存在的 id → NotFound
        assert!(matches!(
            DetailRepo::new(&conn).purge(id),
            Err(StorageError::NotFound(_, "details"))
        ));
    }

    /// 插入一条指定报销状态/类型/时间的测试明细。
    fn insert_with_bx(conn: &Connection, detail_type: i32, bx_state: i32, time_ms: i64) {
        DetailRepo::new(conn)
            .insert(&Detail {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                detail_type,
                from_src: 0,
                time_ms,
                amount_cents: 100,
                currency_id: 0,
                currency_rate_x1000: 1000,
                account_id: Some(crate::seed::DEFAULT_ACCOUNT_ID),
                bx_state,
                last_update_ms: time_ms,
                ..Default::default()
            })
            .unwrap();
    }

    /// v10：`budget_exclude` 随行读写；改金额/回收站恢复都必须保留原值。
    #[test]
    fn budget_exclude_roundtrips_and_survives_restore_and_update() {
        let conn = seeded_conn();
        let repo = DetailRepo::new(&conn);
        let id = repo
            .insert(&Detail {
                book_id: crate::seed::DEFAULT_BOOK_ID,
                detail_type: detail_type::EXPENSE,
                time_ms: 1_000,
                amount_cents: 500,
                account_id: Some(crate::seed::DEFAULT_ACCOUNT_ID),
                budget_exclude: true,
                last_update_ms: 1_000,
                ..Default::default()
            })
            .unwrap();
        assert!(repo.get(id).unwrap().budget_exclude);
        assert_eq!(repo.get(id).unwrap().budget_spent_delta(), 0);

        // 回收站：软删再恢复，值不变。
        repo.soft_delete(id).unwrap();
        repo.restore(id).unwrap();
        assert!(repo.get(id).unwrap().budget_exclude);

        // 编辑其它字段（金额）后值不变。
        let mut d = repo.get(id).unwrap();
        d.amount_cents = 800;
        repo.update(&d).unwrap();
        let d = repo.get(id).unwrap();
        assert_eq!(d.amount_cents, 800);
        assert!(d.budget_exclude);
        assert_eq!(d.budget_spent_delta(), 0);
    }

    #[test]
    fn list_wait_reimburse_filters_expense_state1() {
        let conn = seeded_conn();
        insert_with_bx(&conn, detail_type::EXPENSE, 1, 1_000); // 待报销支出 → 命中
        insert_with_bx(&conn, detail_type::EXPENSE, 2, 2_000); // 已报销 → 不命中
        insert_with_bx(&conn, detail_type::EXPENSE, 0, 3_000); // 无报销 → 不命中
        insert_with_bx(&conn, detail_type::INCOME, 1, 4_000); // 待报销收入 → 不命中（仅支出）
        insert_with_bx(&conn, detail_type::EXPENSE, 1, 5_000); // 待报销支出 → 命中
        let rows = DetailRepo::new(&conn).list_wait_reimburse(1).unwrap();
        assert_eq!(rows.len(), 2);
        // 按时间倒序
        assert_eq!(rows[0].time_ms, 5_000);
        assert_eq!(rows[1].time_ms, 1_000);
    }
}
