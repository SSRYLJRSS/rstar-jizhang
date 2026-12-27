//! schema v11 → v12 清理式迁移的事务内实现与公开契约（SCOPE59 / ADR-0081）。
//!
//! 公开类型与函数仅 workspace 内 storage / bridge 使用（非外部稳定 API）：
//! - [`MigrationExpectation`] / [`V12Outcome`]：公开字段；
//! - [`migrate_v12_in_tx`]：事务内执行；不自开事务、不碰 FK、不提交；
//! - 事务内/候选 helper 的其余包装见 [`crate::migrate`]。

use std::collections::{BTreeMap, BTreeSet, HashMap};

use rusqlite::Connection;

use crate::legacy_v12::{
    classify_v11, clean_budget_scope, clean_saved_filters, clean_template_json,
};
use crate::repo::AccountRepo;
use crate::StorageError;

/// 迁移预期（预览/令牌/恢复包来源校验；冻结字段，供 workspace 内 bridge 构造）。
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct MigrationExpectation {
    /// 预览/令牌对应的原库版本（0..=12；v10/v9 即 10/9，v12 升 v13 即 12）
    pub original_schema_version: i32,
    /// 预览校验形状版本：`11`（v1..v11 经 v11 清理→v12→v13）或 `12`（v12 零删除→v13）
    pub migrated_shape_version: i32,
    /// 预览/恢复包快照文件 sha；仅临时快照/恢复包来源校验
    pub source_snapshot_digest: String,
    /// v11/v12 形状上的逻辑状态摘要
    pub logical_state_digest: String,
    /// 形状上排序后的删除集合 D（v12 → v13 恒为空）
    pub expected_deleted_ids: Vec<i64>,
}

impl MigrationExpectation {
    /// 构造 v1..v11 → v12 → v13 迁移预期（`migrated_shape_version = 11`）。
    pub fn new(
        original_schema_version: i32,
        source_snapshot_digest: String,
        logical_state_digest: String,
        expected_deleted_ids: Vec<i64>,
    ) -> Self {
        Self {
            original_schema_version,
            migrated_shape_version: 11,
            source_snapshot_digest,
            logical_state_digest,
            expected_deleted_ids,
        }
    }

    /// 构造 v12 → v13 零删除结构升级预期（`migrated_shape_version = 12`）。
    pub fn new_v12_to_v13(source_snapshot_digest: String, logical_state_digest: String) -> Self {
        Self {
            original_schema_version: 12,
            migrated_shape_version: 12,
            source_snapshot_digest,
            logical_state_digest,
            expected_deleted_ids: Vec::new(),
        }
    }
}

/// v12 迁移结果（公开字段，供 bridge/测试读取）。
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct V12Outcome {
    /// 实际删除的明细 id（升序）
    pub deleted_ids: Vec<i64>,
    /// 删除的未软删记录数
    pub deleted_live_count: i64,
    /// 删除的回收站记录数
    pub deleted_recycle_count: i64,
    /// 迁移后剩余明细数
    pub remaining_details_count: i64,
    /// 迁移后剩余明细金额合计（分）
    pub remaining_amount_sum: i64,
}

const DETAILS_V12_COLUMNS: &str = "id, book_id, detail_type, from_src, time_ms, amount_cents,
    currency_id, currency_amount_cents, currency_rate_x1000, group_id, category_id, account_id,
    target_account_id, target_amount_cents, loan_role, remark, img_json, refund_account_id,
    refund_amount_cents, bx_state, is_reimburse, not_include, is_pre, installment, cycle_id,
    borrow_date, last_update_ms, deleted, paid, due_date_ms, preferential_cents, fee_cents,
    fee_included, combo_group_id, link_id, checked, address, split_parent_id, merged_into_id,
    combo_name, import_batch_id, import_row_key, budget_exclude, currency_rate_e8,
    currency_rate_date, currency_rate_source, currency_rate_est";

const CREATE_DETAILS_V12: &str = r#"
CREATE TABLE details_v12 (
    id                    INTEGER PRIMARY KEY,
    book_id               INTEGER NOT NULL REFERENCES books(id),
    detail_type           INTEGER NOT NULL,
    from_src              INTEGER NOT NULL DEFAULT 0,
    time_ms               INTEGER NOT NULL,
    amount_cents          INTEGER NOT NULL,
    currency_id           INTEGER NOT NULL DEFAULT 0,
    currency_amount_cents INTEGER,
    currency_rate_x1000   INTEGER NOT NULL DEFAULT 1000,
    group_id              INTEGER REFERENCES type_groups(id),
    category_id           INTEGER REFERENCES categories(id),
    account_id            INTEGER REFERENCES accounts(id),
    target_account_id     INTEGER REFERENCES accounts(id),
    target_amount_cents   INTEGER,
    loan_role             TEXT CHECK (loan_role IS NULL OR loan_role IN
                            ('borrow_in', 'collect', 'lend_out', 'repay')),
    remark                TEXT,
    img_json              TEXT,
    refund_account_id     INTEGER,
    refund_amount_cents   INTEGER,
    bx_state              INTEGER NOT NULL DEFAULT 0,
    is_reimburse          INTEGER NOT NULL DEFAULT 0,
    not_include           INTEGER NOT NULL DEFAULT 0,
    is_pre                INTEGER NOT NULL DEFAULT 0,
    installment           INTEGER,
    cycle_id              INTEGER,
    borrow_date           INTEGER,
    last_update_ms        INTEGER NOT NULL DEFAULT 0,
    deleted               INTEGER NOT NULL DEFAULT 0,
    paid                  INTEGER,
    due_date_ms           INTEGER,
    preferential_cents    INTEGER NOT NULL DEFAULT 0,
    fee_cents             INTEGER NOT NULL DEFAULT 0,
    fee_included          INTEGER NOT NULL DEFAULT 0,
    combo_group_id        INTEGER,
    link_id               INTEGER REFERENCES detail_links(id),
    checked               INTEGER NOT NULL DEFAULT 0,
    address               TEXT,
    split_parent_id       INTEGER,
    merged_into_id        INTEGER,
    combo_name            TEXT,
    import_batch_id       INTEGER,
    import_row_key        TEXT,
    budget_exclude        INTEGER NOT NULL DEFAULT 0,
    currency_rate_e8      INTEGER NOT NULL DEFAULT 0,
    currency_rate_date    TEXT NOT NULL DEFAULT '',
    currency_rate_source  TEXT NOT NULL DEFAULT '',
    currency_rate_est     INTEGER NOT NULL DEFAULT 0
);
"#;

const CREATE_DETAILS_V12_INDEXES: &str = r#"
CREATE INDEX idx_details_book_time ON details(book_id, time_ms);
CREATE INDEX idx_details_account ON details(account_id);
CREATE INDEX idx_details_target ON details(target_account_id);
CREATE INDEX idx_details_category ON details(category_id);
CREATE INDEX idx_details_loan_role ON details(loan_role) WHERE loan_role IS NOT NULL;
CREATE INDEX idx_details_combo_group ON details(combo_group_id)
    WHERE combo_group_id IS NOT NULL;
CREATE INDEX idx_details_refund_children ON details(cycle_id) WHERE from_src = 5;
CREATE INDEX idx_details_link ON details(link_id) WHERE link_id IS NOT NULL;
CREATE INDEX idx_details_split_parent ON details(split_parent_id)
    WHERE split_parent_id IS NOT NULL;
CREATE INDEX idx_details_merged_into ON details(merged_into_id)
    WHERE merged_into_id IS NOT NULL;
CREATE INDEX idx_details_import_batch ON details(import_batch_id)
    WHERE import_batch_id IS NOT NULL;
CREATE UNIQUE INDEX idx_details_import_row_key ON details(book_id, import_row_key)
    WHERE import_row_key IS NOT NULL AND deleted = 0;
CREATE INDEX idx_details_currency ON details(currency_id, deleted);
"#;

/// 清理同连接上 v12 迁移用的 TEMP 表（正常/失败重试后无残留）。
pub(crate) fn drop_v12_temp_tables(conn: &Connection) -> Result<(), StorageError> {
    conn.execute_batch(
        "DROP TABLE IF EXISTS temp.v12_deleted_ids;
         DROP TABLE IF EXISTS temp.v12_borrow_links;",
    )?;
    Ok(())
}

/// 校验 v12 迁移后的完整性：`foreign_key_check` 空、`integrity_check` ok。
pub(crate) fn verify_v12_integrity(conn: &Connection) -> Result<(), StorageError> {
    {
        let mut stmt = conn.prepare("PRAGMA foreign_key_check")?;
        if stmt.exists([])? {
            return Err(StorageError::Invalid(
                "迁移后外键校验失败：存在悬空引用".into(),
            ));
        }
    }
    let integrity: String = conn.query_row("PRAGMA integrity_check", [], |r| r.get(0))?;
    if !integrity.eq_ignore_ascii_case("ok") {
        return Err(StorageError::Invalid(format!(
            "迁移后完整性校验失败：{integrity}"
        )));
    }
    Ok(())
}

/// 事务内核心：在调用方事务内把 v11 形状的库迁移到 v12。
///
/// 不自开 BEGIN/COMMIT、不碰 `PRAGMA foreign_keys`；调用方需先完成前缀迁移并负责
/// 提交/回滚。`expected = Some(e)` 时在 v11 形状重分类并比对摘要/删除集合，
/// 不一致立即返回 [`StorageError::PreviewChanged`] 且不做任何 DML。
pub fn migrate_v12_in_tx(
    conn: &Connection,
    expected: Option<&MigrationExpectation>,
) -> Result<V12Outcome, StorageError> {
    let version: i32 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
    if version != 11 {
        if expected.is_some() {
            return Err(StorageError::PreviewChanged);
        }
        return Err(StorageError::Invalid(format!(
            "MIGRATION_ERR:invalid_target: v12 核心只接受 user_version=11，当前 {version}"
        )));
    }
    let classification = classify_v11(conn)?;
    if let Some(e) = expected {
        if e.migrated_shape_version != 11 {
            return Err(StorageError::PreviewChanged);
        }
        if e.original_schema_version < 0
            || e.original_schema_version > 11
            || e.original_schema_version > e.migrated_shape_version
        {
            return Err(StorageError::PreviewChanged);
        }
        let mut expected_ids = e.expected_deleted_ids.clone();
        expected_ids.sort_unstable();
        expected_ids.dedup();
        if e.logical_state_digest != classification.logical_state_digest
            || expected_ids != classification.deleted_ids
        {
            return Err(StorageError::PreviewChanged);
        }
    }

    let deleted_ids = classification.deleted_ids.clone();
    let deleted_set: BTreeSet<i64> = deleted_ids.iter().copied().collect();
    let reasons: HashMap<i64, String> = classification
        .preview
        .deleted_details
        .iter()
        .map(|d| (d.id, d.reason_code.clone()))
        .collect();

    // 退款父单候选：删除前先找出被删 from_src=5 子单对应的存活父单
    let mut refund_parents: Vec<i64> = Vec::new();
    // TEMP 表：先建表并写入 D / BORROW 对方归一结果
    drop_v12_temp_tables(conn)?;
    conn.execute_batch(
        "CREATE TEMP TABLE v12_deleted_ids (id INTEGER PRIMARY KEY, reason_code TEXT NOT NULL);
         CREATE TEMP TABLE v12_borrow_links (detail_id INTEGER PRIMARY KEY, member_id INTEGER NOT NULL);",
    )?;
    {
        let mut insert_deleted =
            conn.prepare("INSERT INTO temp.v12_deleted_ids(id, reason_code) VALUES (?1, ?2)")?;
        for id in &deleted_ids {
            let reason = reasons
                .get(id)
                .map(String::as_str)
                .unwrap_or("legacy_split");
            insert_deleted.execute(rusqlite::params![id, reason])?;
        }
        let mut insert_link = conn
            .prepare("INSERT INTO temp.v12_borrow_links(detail_id, member_id) VALUES (?1, ?2)")?;
        for (detail_id, member_id) in &classification.borrow_links {
            insert_link.execute(rusqlite::params![detail_id, member_id])?;
        }
    }
    {
        let mut stmt = conn.prepare(
            "SELECT DISTINCT cycle_id FROM details
             WHERE from_src = 5 AND detail_type <> 3 AND cycle_id IS NOT NULL
               AND id IN (SELECT id FROM temp.v12_deleted_ids)",
        )?;
        let rows = stmt.query_map([], |r| r.get::<_, i64>(0))?;
        for row in rows {
            let pid = row?;
            if !deleted_set.contains(&pid) {
                refund_parents.push(pid);
            }
        }
    }

    // 2) 按 D 删除明细（含回收站）并清空五张旧表
    conn.execute(
        "DELETE FROM details WHERE id IN (SELECT id FROM temp.v12_deleted_ids)",
        [],
    )?;
    conn.execute_batch(
        "DELETE FROM detail_tags;
         DELETE FROM tags;
         DELETE FROM tag_groups;
         DELETE FROM shops;
         DELETE FROM shop_groups;",
    )?;

    // 3) 重建 details 一次（删 shop_id/shop_name/member_amount_json 三列）
    conn.execute_batch("DROP TABLE IF EXISTS details_v12;")?;
    conn.execute_batch(CREATE_DETAILS_V12)?;
    conn.execute_batch(&format!(
        "INSERT INTO details_v12({DETAILS_V12_COLUMNS}) SELECT {DETAILS_V12_COLUMNS} FROM details;"
    ))?;
    conn.execute_batch("DROP TABLE details; ALTER TABLE details_v12 RENAME TO details;")?;
    conn.execute_batch(CREATE_DETAILS_V12_INDEXES)?;

    // 4) 重建 detail_members 一次：detail_id 主键 + member_id 单行
    conn.execute_batch(
        "DROP TABLE detail_members;
         CREATE TABLE detail_members (
             detail_id INTEGER PRIMARY KEY REFERENCES details(id) ON DELETE CASCADE,
             member_id INTEGER NOT NULL REFERENCES members(id)
         );
         CREATE INDEX idx_detail_members_member ON detail_members(member_id);
         INSERT INTO detail_members(detail_id, member_id)
             SELECT detail_id, member_id FROM temp.v12_borrow_links;",
    )?;

    // 丢弃五张旧表（行已清空）
    conn.execute_batch(
        "DROP TABLE detail_tags;
         DROP TABLE tags;
         DROP TABLE tag_groups;
         DROP TABLE shops;
         DROP TABLE shop_groups;",
    )?;

    // 5) 幸存指针清理
    conn.execute_batch(
        "UPDATE details SET split_parent_id = NULL
             WHERE split_parent_id IN (SELECT id FROM temp.v12_deleted_ids);
         UPDATE details SET merged_into_id = NULL
             WHERE merged_into_id IN (SELECT id FROM temp.v12_deleted_ids);
         UPDATE details SET combo_group_id = NULL, combo_name = NULL
             WHERE combo_group_id IS NOT NULL AND combo_group_id IN (
                 SELECT combo_group_id FROM details
                 WHERE detail_type = 3 AND combo_group_id IS NOT NULL
             );",
    )?;

    // 6) 退款父单缓存：v12 形状仍用 cycle_id 关联退款子单（v13 才拆到 refund_parent_id）。
    for parent_id in &refund_parents {
        let sum: i64 = conn.query_row(
            "SELECT COALESCE(SUM(ABS(amount_cents)), 0) FROM details
             WHERE detail_type = 4 AND from_src = 5 AND cycle_id = ?1 AND deleted = 0",
            [parent_id],
            |r| r.get(0),
        )?;
        conn.execute(
            "UPDATE details SET refund_amount_cents = ?1 WHERE id = ?2",
            rusqlite::params![sum, parent_id],
        )?;
    }

    // 7) JSON / auto_maps 清理（结构感知 AST）
    {
        let mut stmt = conn.prepare("SELECT id, scope_json FROM budget_items ORDER BY id")?;
        let rows: Vec<(i64, Option<String>)> = stmt
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect::<Result<Vec<_>, _>>()?;
        for (id, scope) in rows {
            let (new_value, changed) = clean_budget_scope(scope.as_deref());
            if changed {
                conn.execute(
                    "UPDATE budget_items SET scope_json = ?1 WHERE id = ?2",
                    rusqlite::params![new_value, id],
                )?;
            }
        }
    }
    {
        let mut stmt = conn.prepare("SELECT id, detail_json FROM templates ORDER BY id")?;
        let rows: Vec<(i64, Option<String>)> = stmt
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect::<Result<Vec<_>, _>>()?;
        for (id, detail_json) in rows {
            let Some(raw) = detail_json.as_deref() else {
                continue;
            };
            let (new_value, changed) = clean_template_json(raw);
            if changed {
                conn.execute(
                    "UPDATE templates SET detail_json = ?1 WHERE id = ?2",
                    rusqlite::params![new_value, id],
                )?;
            }
        }
    }
    {
        let mut stmt = conn.prepare(
            "SELECT key, value FROM configs WHERE key LIKE 'saved_filters_%' ORDER BY key",
        )?;
        let rows: Vec<(String, String)> = stmt
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect::<Result<Vec<_>, _>>()?;
        for (key, value) in rows {
            let (new_value, changed, _) = clean_saved_filters(&value);
            if changed {
                conn.execute(
                    "UPDATE configs SET value = ?1 WHERE key = ?2",
                    rusqlite::params![new_value, key],
                )?;
            }
        }
    }
    conn.execute(
        "DELETE FROM auto_maps WHERE map_kind IN ('shop','tag','member')",
        [],
    )?;

    // 8) 全账户余额重算（opening 不变）
    {
        let mut stmt = conn.prepare("SELECT id FROM accounts ORDER BY id")?;
        let account_ids: Vec<i64> = stmt
            .query_map([], |r| r.get(0))?
            .collect::<Result<Vec<_>, _>>()?;
        let repo = AccountRepo::new(conn);
        for account_id in account_ids {
            repo.recalc_balance(account_id)?;
        }
    }

    // 9) 校验 + 写 user_version=12（不提交）+ 清理 TEMP
    verify_v12_integrity(conn)?;
    conn.pragma_update(None, "user_version", 12)?;
    drop_v12_temp_tables(conn)?;

    Ok(V12Outcome {
        deleted_ids,
        deleted_live_count: classification.preview.deleted_live_count,
        deleted_recycle_count: classification.preview.deleted_recycle_count,
        remaining_details_count: classification.preview.remaining_details_count,
        remaining_amount_sum: classification.preview.remaining_amount_sum,
    })
}

/// 删除集合 D 与 BORROW 链接（迁移测试/预览复用）。
#[allow(dead_code)]
pub(crate) fn deleted_reason_map(
    classification: &crate::legacy_v12::V11Classification,
) -> BTreeMap<i64, String> {
    classification
        .preview
        .deleted_details
        .iter()
        .map(|d| (d.id, d.reason_code.clone()))
        .collect()
}
