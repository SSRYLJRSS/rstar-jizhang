//! schema v12 → v13 物理拆列 `details.refund_parent_id`（ADR-0086）。
//!
//! 消除退款子单/差额行与周期账单对 `cycle_id` 的语义复用；遵守 v7
//! `split_parent_id`/`merged_into_id` 约定，不添加自引用 FK，以免历史孤儿行
//! 触发 `PRAGMA foreign_key_check` 阻断打开数据库。

use rusqlite::Connection;
use sha2::{Digest, Sha256};

use crate::migrate_v12::{MigrationExpectation, V12Outcome};
use crate::StorageError;

/// v12 → v13 预检/迁移统计（脱敏计数，不含备注/金额/路径）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct V13Stats {
    /// 待迁（或已迁）的退款子单与差额行总数（`from_src = 5` 且带父引用）。
    pub refund_rows_count: i64,
    /// `from_src = 5 AND cycle_id IS NULL`（且尚无 `refund_parent_id`）的异常行数。
    pub orphan_null_count: i64,
    /// `from_src = 5` 且父明细 ID 不存在于 `details` 的孤儿引用行数。
    pub orphan_missing_count: i64,
}

impl V13Stats {
    /// 异常/孤儿退款行总计（绝不自动删除，仅统计留日志）。
    pub fn total_orphan_count(&self) -> i64 {
        self.orphan_null_count
            .saturating_add(self.orphan_missing_count)
    }
}

/// v13 迁移执行结果。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct V13Outcome {
    /// 迁移前预检统计。
    pub stats: V13Stats,
    /// 是否已是目标版本（幂等重跑）。
    pub already_migrated: bool,
}

/// 检测 `details` 表是否已存在指定列。
fn details_has_column(conn: &Connection, col_name: &str) -> Result<bool, StorageError> {
    let mut stmt = conn.prepare("PRAGMA table_info('details')")?;
    let rows = stmt.query_map([], |r| r.get::<_, String>(1))?;
    for row in rows {
        if row?.eq_ignore_ascii_case(col_name) {
            return Ok(true);
        }
    }
    Ok(false)
}

/// 只读统计 v12/v13 库中的退款行与孤儿行计数（不修改数据库）。
pub fn inspect_v12_refund_stats(conn: &Connection) -> Result<V13Stats, StorageError> {
    let has_col = details_has_column(conn, "refund_parent_id")?;
    if has_col {
        let refund_rows_count: i64 = conn.query_row(
            "SELECT COUNT(*) FROM details
             WHERE from_src = 5 AND cycle_id IS NOT NULL AND refund_parent_id IS NULL",
            [],
            |r| r.get(0),
        )?;
        let orphan_null_count: i64 = conn.query_row(
            "SELECT COUNT(*) FROM details
             WHERE from_src = 5 AND cycle_id IS NULL AND refund_parent_id IS NULL",
            [],
            |r| r.get(0),
        )?;
        let orphan_missing_count: i64 = conn.query_row(
            "SELECT COUNT(*) FROM details
             WHERE from_src = 5 AND cycle_id IS NOT NULL AND refund_parent_id IS NULL
               AND cycle_id NOT IN (SELECT id FROM details)",
            [],
            |r| r.get(0),
        )?;
        Ok(V13Stats {
            refund_rows_count,
            orphan_null_count,
            orphan_missing_count,
        })
    } else {
        let refund_rows_count: i64 = conn.query_row(
            "SELECT COUNT(*) FROM details
             WHERE from_src = 5 AND cycle_id IS NOT NULL",
            [],
            |r| r.get(0),
        )?;
        let orphan_null_count: i64 = conn.query_row(
            "SELECT COUNT(*) FROM details
             WHERE from_src = 5 AND cycle_id IS NULL",
            [],
            |r| r.get(0),
        )?;
        let orphan_missing_count: i64 = conn.query_row(
            "SELECT COUNT(*) FROM details
             WHERE from_src = 5 AND cycle_id IS NOT NULL
               AND cycle_id NOT IN (SELECT id FROM details)",
            [],
            |r| r.get(0),
        )?;
        Ok(V13Stats {
            refund_rows_count,
            orphan_null_count,
            orphan_missing_count,
        })
    }
}

/// 计算 v12 形状上的逻辑状态摘要（绑定待迁退款行数、孤儿数与总明细计数/金额）。
pub fn v12_logical_state_digest(conn: &Connection) -> Result<String, StorageError> {
    let stats = inspect_v12_refund_stats(conn)?;
    let (detail_count, amount_sum): (i64, i64) = conn.query_row(
        "SELECT COUNT(*), COALESCE(SUM(amount_cents), 0) FROM details",
        [],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    let payload = format!(
        "v12:{}:{}:{}:{}:{}",
        stats.refund_rows_count,
        stats.orphan_null_count,
        stats.orphan_missing_count,
        detail_count,
        amount_sum
    );
    let mut hasher = Sha256::new();
    hasher.update(payload.as_bytes());
    let digest = hasher.finalize();
    let mut hex = String::with_capacity(64);
    for b in digest {
        use std::fmt::Write;
        let _ = write!(&mut hex, "{b:02x}");
    }
    Ok(hex)
}

/// 事务内核心：把 v12 形状的库幂等迁移到 v13（不自开事务、不碰 FK、不提交）。
///
/// 接受 `user_version == 12` 或已处于 `user_version == 13`（幂等补齐缺失列/索引与
/// 任何残留未迁行）；拒绝其它版本并返回 `MIGRATION_ERR:invalid_target:`。
pub fn migrate_v13_in_tx(conn: &Connection) -> Result<V13Outcome, StorageError> {
    let version: i32 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
    if version != 12 && version != 13 {
        return Err(StorageError::Invalid(format!(
            "MIGRATION_ERR:invalid_target: v13 核心只接受 user_version=12 或 13，当前 {version}"
        )));
    }
    let already_migrated = version == 13;
    let stats = inspect_v12_refund_stats(conn)?;

    // 1) 幂等新增 refund_parent_id 列（无自引用 FK，沿用 split_parent_id 约定）。
    if !details_has_column(conn, "refund_parent_id")? {
        conn.execute_batch("ALTER TABLE details ADD COLUMN refund_parent_id INTEGER;")?;
    }

    // 2) 脱敏记录迁移前统计与孤儿行（绝不删除用户历史）。
    if stats.orphan_null_count > 0 || stats.orphan_missing_count > 0 {
        eprintln!(
            "[rstar] v13 migration notice: refund_rows={} orphan_null={} orphan_missing={} (preserved)",
            stats.refund_rows_count, stats.orphan_null_count, stats.orphan_missing_count
        );
    }

    // 3) 幂等迁移所有 from_src = 5（退款子单 + 差额行）的父明细 ID。
    conn.execute(
        "UPDATE details
            SET refund_parent_id = cycle_id,
                cycle_id = NULL
          WHERE from_src = 5
            AND cycle_id IS NOT NULL
            AND refund_parent_id IS NULL",
        [],
    )?;

    // 4) 替换旧索引并推进 user_version = 13。
    conn.execute_batch(
        "DROP INDEX IF EXISTS idx_details_refund_children;
         CREATE INDEX IF NOT EXISTS idx_details_refund_parent
             ON details(refund_parent_id)
          WHERE refund_parent_id IS NOT NULL;
         PRAGMA user_version = 13;",
    )?;

    Ok(V13Outcome {
        stats,
        already_migrated,
    })
}

/// 事务内带预期校验的 v12 → v13 迁移（供 `migrate_with_expected` 与恢复路径共用）。
///
/// 零数据删除：断言 `original_schema_version == 12`、`migrated_shape_version == 12`、
/// `expected_deleted_ids` 为空，并校验 v12 逻辑状态摘要一致后执行 `migrate_v13_in_tx`。
pub fn migrate_v13_in_tx_with_expected(
    conn: &Connection,
    expected: &MigrationExpectation,
) -> Result<V12Outcome, StorageError> {
    let version: i32 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
    if version != 12 {
        return Err(StorageError::PreviewChanged);
    }
    if expected.original_schema_version != 12
        || expected.migrated_shape_version != 12
        || !expected.expected_deleted_ids.is_empty()
    {
        return Err(StorageError::PreviewChanged);
    }
    let current_digest = v12_logical_state_digest(conn)?;
    if current_digest != expected.logical_state_digest {
        return Err(StorageError::PreviewChanged);
    }
    let _ = migrate_v13_in_tx(conn)?;
    let (remaining_details_count, remaining_amount_sum): (i64, i64) = conn.query_row(
        "SELECT COUNT(*), COALESCE(SUM(amount_cents), 0) FROM details",
        [],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    Ok(V12Outcome {
        deleted_ids: Vec::new(),
        deleted_live_count: 0,
        deleted_recycle_count: 0,
        remaining_details_count,
        remaining_amount_sum,
    })
}
