//! 版本迁移：基于 `PRAGMA user_version` 的单版本迁移框架。
//!
//! 每个迁移是一条幂等的 SQL 批处理；`v1` = 初始 schema（见 [`crate::schema::SCHEMA_SQL`]）。
//! 新增表结构变更时在 [`migrations`] 末尾追加，并在本文件内补对应单测。

use rusqlite::Connection;

use crate::schema::SCHEMA_SQL;
use crate::seed;
use crate::StorageError;

pub use crate::migrate_v12::{migrate_v12_in_tx, MigrationExpectation, V12Outcome};
pub use crate::migrate_v13::{
    inspect_v12_refund_stats, migrate_v13_in_tx, migrate_v13_in_tx_with_expected,
    v12_logical_state_digest, V13Outcome, V13Stats,
};

/// 当前 schema 版本（v13 `details.refund_parent_id` 物理拆列，ADR-0086）。
pub const SCHEMA_VERSION: i32 = 13;

/// 带图片账单包补图/撤销审计表（ADR-0092，幂等增量，不改变 `user_version`）。
///
/// 只在既有 v13 形状上追加两张表与三个索引；已有数据库在首次补图/撤销（或
/// 重新迁移）时幂等补齐，不改任何既有表结构与数据。
const PHOTO_SUPPLEMENT_SCHEMA_SQL: &str = r#"
CREATE TABLE IF NOT EXISTS photo_supplement_ops(
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  batch_id INTEGER NOT NULL REFERENCES import_batches(id) ON DELETE CASCADE,
  book_id INTEGER NOT NULL REFERENCES books(id) ON DELETE CASCADE,
  created_at_ms INTEGER NOT NULL,
  affected_rows INTEGER NOT NULL DEFAULT 0,
  source_file_name TEXT NOT NULL DEFAULT '',
  undone_at_ms INTEGER
);
CREATE TABLE IF NOT EXISTS photo_supplement_items(
  supplement_id INTEGER NOT NULL REFERENCES photo_supplement_ops(id) ON DELETE CASCADE,
  detail_id INTEGER NOT NULL REFERENCES details(id) ON DELETE CASCADE,
  photo_key TEXT NOT NULL,
  PRIMARY KEY(supplement_id, detail_id, photo_key)
);
CREATE INDEX IF NOT EXISTS idx_photo_supplement_ops_batch
  ON photo_supplement_ops(batch_id, id);
CREATE INDEX IF NOT EXISTS idx_photo_supplement_items_supplement
  ON photo_supplement_items(supplement_id, detail_id, photo_key);
CREATE INDEX IF NOT EXISTS idx_photo_supplement_items_detail
  ON photo_supplement_items(detail_id, photo_key, supplement_id);
"#;

/// 幂等确保补图审计表/索引存在（v13 增量；不推进 `user_version`，不触碰既有表）。
pub fn ensure_photo_supplement_schema(conn: &Connection) -> Result<(), StorageError> {
    conn.execute_batch(PHOTO_SUPPLEMENT_SCHEMA_SQL)?;
    Ok(())
}

/// 迁移清单：下标 i 的迁移把库从 `user_version = i` 升到 `i + 1`。
///
/// v2（RP-01 / ADR-0026）：新增 `accounts.opening_balance_cents` 作为期初基线，
/// 并把升级时的余额反推成 `opening = 当前余额 - 明细净额`，保证升级瞬间余额不突变。
fn migrations() -> Vec<String> {
    let backfill = format!(
        "UPDATE accounts SET opening_balance_cents = balance_cents - (
            SELECT COALESCE(SUM(CASE d.detail_type
                WHEN 0 THEN -d.amount_cents
                WHEN 1 THEN d.amount_cents
                WHEN 2 THEN (CASE WHEN d.account_id = accounts.id
                                  THEN -d.amount_cents ELSE d.amount_cents END)
                WHEN 3 THEN (CASE c.name
                                  WHEN '{borrow_in}' THEN d.amount_cents
                                  WHEN '{collect}'  THEN d.amount_cents
                                  WHEN '{lend_out}' THEN -d.amount_cents
                                  WHEN '{repay}'    THEN -d.amount_cents
                                  ELSE 0 END)
                WHEN 4 THEN d.amount_cents
                ELSE 0 END), 0)
            FROM details d
            LEFT JOIN categories c ON c.id = d.category_id
            WHERE d.deleted = 0 AND d.not_include = 0
              AND (d.account_id = accounts.id OR d.target_account_id = accounts.id)
        );",
        borrow_in = seed::BORROW_IN,
        collect = seed::COLLECT,
        lend_out = seed::LEND_OUT,
        repay = seed::REPAY,
    );
    // v9（ADR-0061）：统一余额口径。用与 recalc_sql 完全相同的净额表达式重设
    // `opening = balance - 净额`，让下一次重算成为恒等操作；当前余额不变，已发生
    // 的跳变被固化为新基线（不回溯）。谓词只排软删与显式未结算预记（paid=0）；
    // paid IS NULL 按 ADR-0033/0046 的「已付」计入。不要在这里改 v2 的历史公式。
    let v9 = format!(
        "UPDATE accounts SET opening_balance_cents = balance_cents - (
            SELECT COALESCE(SUM(CASE d.detail_type
                WHEN 0 THEN CASE WHEN d.account_id = accounts.id
                                 THEN -d.amount_cents ELSE 0 END
                WHEN 1 THEN CASE WHEN d.account_id = accounts.id
                                 THEN d.amount_cents ELSE 0 END
                WHEN 2 THEN (CASE
                                  WHEN d.account_id = accounts.id
                                       AND d.target_account_id = accounts.id THEN 0
                                  WHEN d.account_id = accounts.id THEN -d.amount_cents
                                  WHEN d.target_account_id = accounts.id
                                       THEN COALESCE(d.target_amount_cents, d.amount_cents)
                                  ELSE 0 END)
                WHEN 3 THEN (CASE
                                  WHEN d.account_id = accounts.id
                                       AND d.target_account_id = accounts.id THEN 0
                                  WHEN d.account_id = accounts.id THEN
                                      CASE d.loan_role
                                          WHEN 'borrow_in' THEN d.amount_cents
                                          WHEN 'collect'   THEN d.amount_cents
                                          WHEN 'lend_out'  THEN -d.amount_cents
                                          WHEN 'repay'     THEN -d.amount_cents
                                          ELSE (CASE c.name
                                              WHEN '{borrow_in}' THEN d.amount_cents
                                              WHEN '{collect}'  THEN d.amount_cents
                                              WHEN '{lend_out}' THEN -d.amount_cents
                                              WHEN '{repay}'    THEN -d.amount_cents
                                              ELSE 0 END)
                                      END
                                  WHEN d.target_account_id = accounts.id THEN
                                      CASE d.loan_role
                                          WHEN 'borrow_in' THEN -COALESCE(d.target_amount_cents, d.amount_cents)
                                          WHEN 'collect'   THEN -COALESCE(d.target_amount_cents, d.amount_cents)
                                          WHEN 'lend_out'  THEN COALESCE(d.target_amount_cents, d.amount_cents)
                                          WHEN 'repay'     THEN COALESCE(d.target_amount_cents, d.amount_cents)
                                          ELSE (CASE c.name
                                              WHEN '{borrow_in}' THEN d.amount_cents
                                              WHEN '{collect}'  THEN d.amount_cents
                                              WHEN '{lend_out}' THEN -d.amount_cents
                                              WHEN '{repay}'    THEN -d.amount_cents
                                              ELSE 0 END)
                                      END
                                  ELSE 0 END)
                WHEN 4 THEN CASE WHEN d.account_id = accounts.id
                                 THEN d.amount_cents ELSE 0 END
                ELSE 0 END), 0)
            FROM details d
            LEFT JOIN categories c ON c.id = d.category_id
            WHERE d.deleted = 0
              AND NOT (d.is_pre = 1 AND COALESCE(d.paid, 1) = 0)
              AND (d.account_id = accounts.id OR d.target_account_id = accounts.id)
        );",
        borrow_in = seed::BORROW_IN,
        collect = seed::COLLECT,
        lend_out = seed::LEND_OUT,
        repay = seed::REPAY,
    );
    // v11（ADR-0077）：多币种数据层。加列/建汇率表/回填高精度快照与审计标记；
    // 回填阈值 92233720368547 = floor(i64::MAX/100000)，避免 SQLite 整数乘法溢出
    // 被提升为 REAL；越界/非正值落 rate_e8=0 + legacy_invalid，由审计门拦截。
    // 不在此插预置币种（由调用方显式 ensure_preset_currencies），迁移保持纯结构升级。
    let v11 = r#"
ALTER TABLE currencies ADD COLUMN symbol TEXT NOT NULL DEFAULT '';
ALTER TABLE currencies ADD COLUMN decimals INTEGER NOT NULL DEFAULT 2
    CHECK (decimals IN (0, 2));
ALTER TABLE currencies ADD COLUMN decimals_unknown INTEGER NOT NULL DEFAULT 0
    CHECK (decimals_unknown IN (0, 1));
ALTER TABLE currencies ADD COLUMN rate_e8 INTEGER NOT NULL DEFAULT 0;
ALTER TABLE currencies ADD COLUMN rate_source TEXT NOT NULL DEFAULT '';
ALTER TABLE currencies ADD COLUMN rate_date TEXT NOT NULL DEFAULT '';
ALTER TABLE currencies ADD COLUMN rate_updated_ms INTEGER NOT NULL DEFAULT 0;

CREATE TABLE IF NOT EXISTS exchange_rates (
    rate_date  TEXT    NOT NULL,
    base_code  TEXT    NOT NULL,
    quote_code TEXT    NOT NULL,
    rate_e8    INTEGER NOT NULL CHECK (rate_e8 > 0),
    source     TEXT    NOT NULL CHECK (source IN ('frankfurter', 'ecb')),
    fetched_ms INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (base_code, quote_code, rate_date, source)
);

ALTER TABLE details ADD COLUMN currency_rate_e8 INTEGER NOT NULL DEFAULT 0;
ALTER TABLE details ADD COLUMN currency_rate_date TEXT NOT NULL DEFAULT '';
ALTER TABLE details ADD COLUMN currency_rate_source TEXT NOT NULL DEFAULT '';
ALTER TABLE details ADD COLUMN currency_rate_est INTEGER NOT NULL DEFAULT 0;

ALTER TABLE books ADD COLUMN currency_audit INTEGER NOT NULL DEFAULT 0
    CHECK (currency_audit IN (0, 1, 2));
ALTER TABLE books ADD COLUMN currency_audit_ms INTEGER NOT NULL DEFAULT 0;
CREATE INDEX IF NOT EXISTS idx_books_currency_audit
    ON books(currency_audit) WHERE currency_audit = 1;
CREATE INDEX IF NOT EXISTS idx_details_currency
    ON details(currency_id, deleted);

UPDATE currencies
SET symbol = CASE WHEN id = 0 OR UPPER(code) = 'CNY' THEN '¥' ELSE symbol END,
    decimals = 2,
    decimals_unknown = CASE WHEN id = 0 OR UPPER(code) = 'CNY' THEN 0 ELSE 1 END,
    rate_e8 = CASE
        WHEN id = 0 OR UPPER(code) = 'CNY' THEN 100000000
        WHEN rate_x1000 > 0 AND rate_x1000 <= 92233720368547 THEN rate_x1000 * 100000
        ELSE 0
    END,
    rate_source = CASE
        WHEN id = 0 OR UPPER(code) = 'CNY' THEN 'base'
        WHEN rate_x1000 > 0 AND rate_x1000 <= 92233720368547 THEN 'legacy_x1000'
        ELSE 'legacy_invalid'
    END,
    rate_date = '',
    rate_updated_ms = 0;

UPDATE details
SET currency_rate_e8 = CASE
        WHEN currency_id = 0 THEN 100000000
        WHEN currency_rate_x1000 > 0 AND currency_rate_x1000 <= 92233720368547
            THEN currency_rate_x1000 * 100000
        ELSE 0
    END,
    currency_rate_date = '',
    currency_rate_source = CASE
        WHEN currency_id = 0 THEN 'identity'
        WHEN currency_rate_x1000 > 0 AND currency_rate_x1000 <= 92233720368547
            THEN 'legacy_x1000'
        ELSE 'legacy_invalid'
    END,
    currency_rate_est = CASE WHEN currency_id = 0 THEN 0 ELSE 1 END;

UPDATE books
SET currency_audit = CASE
      WHEN currency_id <> 0 THEN 1
      WHEN EXISTS (SELECT 1 FROM accounts a
                   WHERE a.book_id = books.id AND a.currency_id <> books.currency_id) THEN 1
      WHEN EXISTS (SELECT 1 FROM details d
                   WHERE d.book_id = books.id
                     AND d.currency_id <> 0
                     AND d.currency_id <> books.currency_id) THEN 1
      WHEN EXISTS (SELECT 1 FROM details d
                   WHERE d.book_id = books.id AND d.currency_rate_source = 'legacy_invalid') THEN 1
      WHEN EXISTS (SELECT 1 FROM details d JOIN currencies c ON c.id = d.currency_id
                   WHERE d.book_id = books.id AND c.rate_source = 'legacy_invalid') THEN 1
      WHEN EXISTS (SELECT 1 FROM details d JOIN currencies c ON c.id = d.currency_id
                   WHERE d.book_id = books.id AND c.decimals_unknown = 1) THEN 1
      ELSE 0
    END,
    currency_audit_ms = 0;

INSERT OR IGNORE INTO configs(key, value)
SELECT 'mc_v11_upgrade_notice', '1' WHERE EXISTS (SELECT 1 FROM books);
"#
    .to_string();
    vec![
        SCHEMA_SQL.to_string(),
        format!(
            "ALTER TABLE accounts ADD COLUMN opening_balance_cents INTEGER NOT NULL DEFAULT 0;\n{backfill}"
        ),
        // v3（RP-31）：记一笔选项真实落库。`paid` 可空：NULL = 历史/内部写入视为已付；
        // `due_date_ms` 可空 = 无还款日。
        "ALTER TABLE details ADD COLUMN paid INTEGER;\n\
         ALTER TABLE details ADD COLUMN due_date_ms INTEGER;"
            .to_string(),
        // v4（ADR-0039 D1/D4）：旧 type=3 借贷方向与双边金额。
        // 两列均可空：历史行不回填、不重写金额；NULL = 方向未知/无双端金额，
        // 由 S2 预检而不是按 0 或分类名猜测。SQLite 的 ADD COLUMN 支持 CHECK，
        // 历史行（NULL）自动满足约束。
        "ALTER TABLE details ADD COLUMN loan_role TEXT
             CHECK (loan_role IS NULL OR loan_role IN
                    ('borrow_in', 'collect', 'lend_out', 'repay'));\n\
         ALTER TABLE details ADD COLUMN target_amount_cents INTEGER;\n\
         CREATE INDEX idx_details_loan_role ON details(loan_role)
             WHERE loan_role IS NOT NULL;"
            .to_string(),
        // v5（ADR-0045）：优惠/手续费/组合账户承载列。
        // 全部可空或带默认值，历史行不重写；组合组 id = 组合首行明细 id。
        "ALTER TABLE details ADD COLUMN preferential_cents INTEGER NOT NULL DEFAULT 0;\n\
         ALTER TABLE details ADD COLUMN fee_cents INTEGER NOT NULL DEFAULT 0;\n\
         ALTER TABLE details ADD COLUMN fee_included INTEGER NOT NULL DEFAULT 0;\n\
         ALTER TABLE details ADD COLUMN combo_group_id INTEGER;\n\
         CREATE INDEX idx_details_combo_group ON details(combo_group_id)
             WHERE combo_group_id IS NOT NULL;\n\
         CREATE INDEX idx_details_refund_children ON details(cycle_id)
             WHERE from_src = 5;"
            .to_string(),
        // v6（ADR-0047）：只加不删。关联/对账/预算转移/年费/标签颜色/地址/照片。
        // 历史行全部走默认值，不重写金额与关系。
        "CREATE TABLE detail_links (
             id       INTEGER PRIMARY KEY,
             book_id  INTEGER NOT NULL REFERENCES books(id),
             name     TEXT    NOT NULL,
             deleted  INTEGER NOT NULL DEFAULT 0
         );\n\
         ALTER TABLE details ADD COLUMN link_id INTEGER REFERENCES detail_links(id);\n\
         ALTER TABLE details ADD COLUMN checked INTEGER NOT NULL DEFAULT 0;\n\
         ALTER TABLE details ADD COLUMN address TEXT;\n\
         CREATE INDEX idx_details_link ON details(link_id)
             WHERE link_id IS NOT NULL;\n\
         ALTER TABLE accounts ADD COLUMN checked INTEGER NOT NULL DEFAULT 0;\n\
         ALTER TABLE budget_items ADD COLUMN transfer_amount_cents INTEGER NOT NULL DEFAULT 0;\n\
         ALTER TABLE tags ADD COLUMN color TEXT;\n\
         ALTER TABLE shops ADD COLUMN address TEXT;\n\
         CREATE TABLE credit_fees (
             id          INTEGER PRIMARY KEY,
             account_id  INTEGER NOT NULL REFERENCES accounts(id),
             type        INTEGER NOT NULL DEFAULT 0,
             value_count INTEGER NOT NULL DEFAULT 0,
             value_cents INTEGER NOT NULL DEFAULT 0,
             start_ms    INTEGER,
             deleted     INTEGER NOT NULL DEFAULT 0
         );\n\
         CREATE UNIQUE INDEX idx_credit_fees_account ON credit_fees(account_id)
             WHERE deleted = 0;"
            .to_string(),
        // v7（ADR-0048）：只加不删。预算范围/拆分合并/组合组名/导入批次/共享额度/头像。
        // 自引用关系只存 id，不加 FK：导入器逐条 INSERT OR REPLACE，加 FK 会因父/子
        // 顺序失败；回收站与 purge 由应用层守卫。
        "ALTER TABLE budget_items ADD COLUMN sort INTEGER NOT NULL DEFAULT 0;\n\
         ALTER TABLE budget_items ADD COLUMN scope_json TEXT;\n\
         ALTER TABLE budget_items ADD COLUMN period_num INTEGER NOT NULL DEFAULT 0;\n\
         ALTER TABLE details ADD COLUMN split_parent_id INTEGER;\n\
         ALTER TABLE details ADD COLUMN merged_into_id INTEGER;\n\
         ALTER TABLE details ADD COLUMN combo_name TEXT;\n\
         ALTER TABLE details ADD COLUMN import_batch_id INTEGER;\n\
         CREATE INDEX idx_details_split_parent ON details(split_parent_id)\n\
             WHERE split_parent_id IS NOT NULL;\n\
         CREATE INDEX idx_details_merged_into ON details(merged_into_id)\n\
             WHERE merged_into_id IS NOT NULL;\n\
         CREATE INDEX idx_details_import_batch ON details(import_batch_id)\n\
             WHERE import_batch_id IS NOT NULL;\n\
         ALTER TABLE accounts ADD COLUMN shared_limit_group TEXT;\n\
         ALTER TABLE accounts ADD COLUMN billing_day_mode INTEGER NOT NULL DEFAULT 0;\n\
         ALTER TABLE members ADD COLUMN avatar_path TEXT;\n\
         CREATE TABLE import_batches (\n\
             id          INTEGER PRIMARY KEY,\n\
             book_id     INTEGER NOT NULL REFERENCES books(id),\n\
             source      TEXT    NOT NULL DEFAULT '',\n\
             file_name   TEXT    NOT NULL DEFAULT '',\n\
             created_ms  INTEGER NOT NULL DEFAULT 0,\n\
             total       INTEGER NOT NULL DEFAULT 0,\n\
             imported    INTEGER NOT NULL DEFAULT 0,\n\
             skipped     INTEGER NOT NULL DEFAULT 0,\n\
             status      INTEGER NOT NULL DEFAULT 0,\n\
             deleted     INTEGER NOT NULL DEFAULT 0\n\
         );"
            .to_string(),
        // v8（ADR-0060）：只加不删。导入行唯一键（支付宝订单号等）。
        // 部分唯一索引只约束未删除行：撤销导入后同一订单号可重新导入。
        "ALTER TABLE details ADD COLUMN import_row_key TEXT;\n\
         CREATE UNIQUE INDEX idx_details_import_row_key\n\
             ON details(book_id, import_row_key)\n\
             WHERE import_row_key IS NOT NULL AND deleted = 0;"
            .to_string(),
        v9,
        // v10（小星六表全量导入）：逐笔预算排除。只加列、不回填、不改历史行；
        // 0 = 计入预算。与 `not_include` 语义分开：后者同时排除普通收支。
        "ALTER TABLE details ADD COLUMN budget_exclude INTEGER NOT NULL DEFAULT 0;"
            .to_string(),
        v11,
    ]
}

/// 读取库当前版本（`PRAGMA user_version`）。
pub fn current_version(conn: &Connection) -> Result<i32, StorageError> {
    let v: i32 = conn.query_row("PRAGMA user_version", [], |row| row.get(0))?;
    Ok(v)
}

/// 按 v11 审计谓词重算单个账本的 `currency_audit`（旧数据导入/修复共用）。
///
/// 谓词与 v11 回填 SQL 保持一致（含软删明细）：非 RMB 书币种、账户/明细币种
/// 不一致、明细 `legacy_invalid`、引用 `legacy_invalid` 币种、引用小数位未知币种
/// 任一命中即 1，否则 0。多步导入在全部实体落库后调用。
pub fn recompute_book_currency_audit(conn: &Connection, book_id: i64) -> Result<(), StorageError> {
    conn.execute(
        "UPDATE books
         SET currency_audit = CASE
           WHEN currency_id <> 0 THEN 1
           WHEN EXISTS (SELECT 1 FROM accounts a
                        WHERE a.book_id = books.id AND a.currency_id <> books.currency_id) THEN 1
           WHEN EXISTS (SELECT 1 FROM details d
                        WHERE d.book_id = books.id
                          AND d.currency_id <> 0
                          AND d.currency_id <> books.currency_id) THEN 1
           WHEN EXISTS (SELECT 1 FROM details d
                        WHERE d.book_id = books.id
                          AND d.currency_rate_source = 'legacy_invalid') THEN 1
           WHEN EXISTS (SELECT 1 FROM details d JOIN currencies c ON c.id = d.currency_id
                        WHERE d.book_id = books.id AND c.rate_source = 'legacy_invalid') THEN 1
           WHEN EXISTS (SELECT 1 FROM details d JOIN currencies c ON c.id = d.currency_id
                        WHERE d.book_id = books.id AND c.decimals_unknown = 1) THEN 1
           ELSE 0
         END
         WHERE id = ?1",
        [book_id],
    )?;
    Ok(())
}

/// 在调用方事务内把 `from..to` 的迁移批处理逐条执行并更新 `user_version`。
///
/// 入参校验：`0 <= from < to <= 11` 且当前 `PRAGMA user_version == from`；
/// 任一不满足返回 `MIGRATION_ERR:invalid_target:` 且零 DML。
fn apply_prefix_in_tx(conn: &Connection, from: i32, to: i32) -> Result<(), StorageError> {
    if from < 0 || from >= to || to > 11 {
        return Err(StorageError::Invalid(format!(
            "MIGRATION_ERR:invalid_target: 非法迁移区间 {from}..{to}（仅支持 0<=from<to<=11）"
        )));
    }
    let current = current_version(conn)?;
    if current != from {
        return Err(StorageError::Invalid(format!(
            "MIGRATION_ERR:invalid_target: 当前 user_version={current} 与请求起点 {from} 不一致"
        )));
    }
    let migrations = migrations();
    for i in from..to {
        let Some(sql) = migrations.get(i as usize) else {
            return Err(StorageError::Invalid(format!(
                "MIGRATION_ERR:invalid_target: 缺少迁移步骤 {i}"
            )));
        };
        conn.execute_batch(sql)?;
        conn.pragma_update(None, "user_version", i + 1)?;
    }
    Ok(())
}

/// 事务内前缀迁移入口（公开给 workspace 内 storage/bridge 使用）。
///
/// 仅支持前缀到 11：要求 `0 <= from < to`、`to == 11`、当前
/// `PRAGMA user_version == from`，否则 `MIGRATION_ERR:invalid_target:` 零 DML。
/// 不自开事务、不碰 `PRAGMA foreign_keys`、不提交。
pub fn migrate_schema_in_tx(conn: &Connection, from: i32, to: i32) -> Result<(), StorageError> {
    if to != 11 {
        return Err(StorageError::Invalid(format!(
            "MIGRATION_ERR:invalid_target: migrate_schema_in_tx 仅支持迁移到 11，收到 {to}"
        )));
    }
    apply_prefix_in_tx(conn, from, to)
}

fn set_foreign_keys(conn: &Connection, on: bool) {
    let _ = conn.execute_batch(if on {
        "PRAGMA foreign_keys = ON;"
    } else {
        "PRAGMA foreign_keys = OFF;"
    });
}

/// 仅用于临时副本、旧备份/恢复沙箱、新库初始化与测试夹具：把库迁移到最新 v13。
///
/// v13 外层不升版本、不开事务、不碰既有数据/TEMP/FK，仅幂等补齐补图审计表；
/// 未来版本拒绝；`<= 11` 先前缀到 11 再 v12→v13；`== 12` 直接 v12→v13；
/// finally 恢复 FK ON。
pub fn migrate(conn: &Connection) -> Result<(), StorageError> {
    let from = current_version(conn)?;
    if from == SCHEMA_VERSION {
        // 增量表不推进 user_version：已处于 v13 的库也幂等补齐（ADR-0092）。
        ensure_photo_supplement_schema(conn)?;
        return Ok(());
    }
    if from > SCHEMA_VERSION {
        return Err(StorageError::Invalid(format!(
            "MIGRATION_ERR:future_version: user_version {from} 高于当前支持的 {SCHEMA_VERSION}"
        )));
    }
    if from < 0 {
        return Err(StorageError::Invalid(format!(
            "MIGRATION_ERR:invalid_target: 非法 user_version {from}"
        )));
    }
    set_foreign_keys(conn, false);
    let result = (|| -> Result<(), StorageError> {
        conn.execute_batch("BEGIN IMMEDIATE;")?;
        let inner = (|| -> Result<(), StorageError> {
            if from < 11 {
                migrate_schema_in_tx(conn, from, 11)?;
            }
            if from <= 11 {
                migrate_v12_in_tx(conn, None)?;
            }
            migrate_v13_in_tx(conn)?;
            ensure_photo_supplement_schema(conn)?;
            Ok(())
        })();
        match inner {
            Ok(()) => {
                if let Err(e) = conn.execute_batch("COMMIT;") {
                    let _ = conn.execute_batch("ROLLBACK;");
                    let _ = crate::migrate_v12::drop_v12_temp_tables(conn);
                    return Err(e.into());
                }
                Ok(())
            }
            Err(e) => {
                let _ = conn.execute_batch("ROLLBACK;");
                let _ = crate::migrate_v12::drop_v12_temp_tables(conn);
                Err(e)
            }
        }
    })();
    set_foreign_keys(conn, true);
    result
}

/// 事务内迁移入口：要求调用方已 `BEGIN IMMEDIATE`。
///
/// 不负责目录、不做安全备份、不自开事务/不提交、不碰 `PRAGMA foreign_keys`。
/// 按 `expected.migrated_shape_version` 分派：
/// - `11`：断言 `user_version == 11`，比对 v11 摘要/删除集合后执行 v12 + v13；
/// - `12`：断言 `user_version == 12`，比对 v12 零删除摘要后执行 v13。
///
/// 不一致返回 [`StorageError::PreviewChanged`] 零 DML。
pub fn migrate_with_expected(
    conn: &Connection,
    expected: &MigrationExpectation,
) -> Result<V12Outcome, StorageError> {
    if conn.is_autocommit() {
        return Err(StorageError::Invalid(
            "MIGRATION_ERR:invalid_target: migrate_with_expected 必须在调用方事务内调用".into(),
        ));
    }
    let version = current_version(conn)?;
    match expected.migrated_shape_version {
        11 => {
            if version != 11 {
                return Err(StorageError::PreviewChanged);
            }
            let outcome = migrate_v12_in_tx(conn, Some(expected))?;
            migrate_v13_in_tx(conn)?;
            Ok(outcome)
        }
        12 => {
            if version != 12 {
                return Err(StorageError::PreviewChanged);
            }
            migrate_v13_in_tx_with_expected(conn, expected)
        }
        _ => Err(StorageError::PreviewChanged),
    }
}

/// 独立事务把 v12 库带预期校验迁移到 v13（含完整性/外键校验，失败回滚）。
pub fn migrate_v12_to_v13_with_expected(
    conn: &Connection,
    expected: &MigrationExpectation,
) -> Result<V12Outcome, StorageError> {
    if expected.original_schema_version != 12 || expected.migrated_shape_version != 12 {
        return Err(StorageError::PreviewChanged);
    }
    set_foreign_keys(conn, false);
    let result = (|| -> Result<V12Outcome, StorageError> {
        conn.execute_batch("BEGIN IMMEDIATE;")?;
        let inner = (|| -> Result<V12Outcome, StorageError> {
            let from = current_version(conn)?;
            if from > SCHEMA_VERSION {
                return Err(StorageError::Invalid(format!(
                    "MIGRATION_ERR:future_version: user_version {from} 高于当前支持的 {SCHEMA_VERSION}"
                )));
            }
            if from != 12 {
                return Err(StorageError::PreviewChanged);
            }
            let outcome = migrate_v13_in_tx_with_expected(conn, expected)?;
            crate::migrate_v12::verify_v12_integrity(conn)?;
            Ok(outcome)
        })();
        match inner {
            Ok(outcome) => {
                if let Err(e) = conn.execute_batch("COMMIT;") {
                    let _ = conn.execute_batch("ROLLBACK;");
                    return Err(e.into());
                }
                Ok(outcome)
            }
            Err(e) => {
                let _ = conn.execute_batch("ROLLBACK;");
                Err(e)
            }
        }
    })();
    set_foreign_keys(conn, true);
    result
}

/// 候选迁移公共 helper（三路旧备份恢复共用）：不负责目录/安全备份/换库。
///
/// 唯一事务顺序：`PRAGMA foreign_keys=OFF`（事务外）→ `BEGIN IMMEDIATE` →
/// 读 `from` 与 `expected.original_schema_version` 比对（不符 ROLLBACK→PreviewChanged）
/// → `from <= 11` 同事务前缀到 11 → `migrate_with_expected`（v12+v13）；
/// `from == 12` 直接走 `migrate_v12_to_v13_with_expected` →
/// `integrity_check`/`foreign_key_check` → COMMIT；任一步失败 ROLLBACK 并恢复 FK ON。
pub fn migrate_candidate_with_expected(
    conn: &Connection,
    expected: &MigrationExpectation,
) -> Result<V12Outcome, StorageError> {
    let cur = current_version(conn)?;
    if cur > SCHEMA_VERSION {
        return Err(StorageError::Invalid(format!(
            "MIGRATION_ERR:future_version: user_version {cur} 高于当前支持的 {SCHEMA_VERSION}"
        )));
    }
    if cur == 12 && expected.original_schema_version == 12 {
        return migrate_v12_to_v13_with_expected(conn, expected);
    }
    set_foreign_keys(conn, false);
    let result = (|| -> Result<V12Outcome, StorageError> {
        conn.execute_batch("BEGIN IMMEDIATE;")?;
        let inner = (|| -> Result<V12Outcome, StorageError> {
            let from = current_version(conn)?;
            if from != expected.original_schema_version {
                return Err(StorageError::PreviewChanged);
            }
            if from < 11 {
                migrate_schema_in_tx(conn, from, 11)?;
            }
            let outcome = migrate_with_expected(conn, expected)?;
            crate::migrate_v12::verify_v12_integrity(conn)?;
            Ok(outcome)
        })();
        match inner {
            Ok(outcome) => {
                if let Err(e) = conn.execute_batch("COMMIT;") {
                    let _ = conn.execute_batch("ROLLBACK;");
                    let _ = crate::migrate_v12::drop_v12_temp_tables(conn);
                    return Err(e.into());
                }
                Ok(outcome)
            }
            Err(e) => {
                let _ = conn.execute_batch("ROLLBACK;");
                let _ = crate::migrate_v12::drop_v12_temp_tables(conn);
                Err(e)
            }
        }
    })();
    set_foreign_keys(conn, true);
    result
}

/// 把库升到指定历史版本（`0..=12`），仅供临时快照/旧备份沙箱生成 v11/v12 形状预览。
///
/// `target < 0`、`target > 12` 或 `target < current_version` 返回
/// `MIGRATION_ERR:invalid_target:`；FK OFF（事务外）→ BEGIN IMMEDIATE → 步进 →
/// commit/rollback → finally FK ON。
pub fn migrate_up_to(conn: &Connection, target: i32) -> Result<(), StorageError> {
    if !(0..=12).contains(&target) {
        return Err(StorageError::Invalid(format!(
            "MIGRATION_ERR:invalid_target: migrate_up_to 仅支持 0..=12，收到 {target}"
        )));
    }
    let from = current_version(conn)?;
    if target < from {
        return Err(StorageError::Invalid(format!(
            "MIGRATION_ERR:invalid_target: 目标版本 {target} 低于当前版本 {from}"
        )));
    }
    if target == from {
        return Ok(());
    }
    set_foreign_keys(conn, false);
    let result = (|| -> Result<(), StorageError> {
        conn.execute_batch("BEGIN IMMEDIATE;")?;
        let inner = (|| -> Result<(), StorageError> {
            if target <= 11 {
                apply_prefix_in_tx(conn, from, target)?;
            } else {
                if from < 11 {
                    apply_prefix_in_tx(conn, from, 11)?;
                }
                migrate_v12_in_tx(conn, None)?;
            }
            Ok(())
        })();
        match inner {
            Ok(()) => {
                if let Err(e) = conn.execute_batch("COMMIT;") {
                    let _ = conn.execute_batch("ROLLBACK;");
                    let _ = crate::migrate_v12::drop_v12_temp_tables(conn);
                    return Err(e.into());
                }
                Ok(())
            }
            Err(e) => {
                let _ = conn.execute_batch("ROLLBACK;");
                let _ = crate::migrate_v12::drop_v12_temp_tables(conn);
                Err(e)
            }
        }
    })();
    set_foreign_keys(conn, true);
    result
}

/// 仅测试用：把库升到指定历史版本（上限 11），供升级夹具从真实迁移链构造起点。
#[cfg(test)]
pub(crate) fn migrate_to(conn: &Connection, target: i32) -> Result<(), StorageError> {
    let migrations = migrations();
    let from = current_version(conn)?;
    let target = target.clamp(0, 11);
    if from > target {
        return Err(StorageError::Invalid(format!(
            "当前版本 {from} 高于目标 {target}"
        )));
    }
    for (i, sql) in migrations
        .iter()
        .enumerate()
        .skip(from as usize)
        .take((target - from) as usize)
    {
        let tx = conn.unchecked_transaction()?;
        tx.execute_batch(sql)?;
        tx.pragma_update(None, "user_version", (i + 1) as i32)?;
        tx.commit()?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use super::*;
    use crate::schema::SCHEMA_SQL;
    use rusqlite::Connection;

    #[test]
    fn fresh_db_migrates_to_latest_and_is_idempotent() {
        let conn = Connection::open_in_memory().unwrap();
        assert_eq!(current_version(&conn).unwrap(), 0);
        migrate(&conn).unwrap();
        assert_eq!(current_version(&conn).unwrap(), SCHEMA_VERSION);
        // 幂等：再跑一遍版本不变
        migrate(&conn).unwrap();
        assert_eq!(current_version(&conn).unwrap(), SCHEMA_VERSION);
    }

    #[test]
    fn all_core_tables_exist_after_migrate() {
        let conn = Connection::open_in_memory().unwrap();
        migrate(&conn).unwrap();
        let expected = [
            "books",
            "currencies",
            "type_groups",
            "categories",
            "accounts",
            "details",
            "detail_members",
            "members",
            "cycles",
            "templates",
            "budget_groups",
            "budgets",
            "budget_items",
            "auto_maps",
            "configs",
            "exchange_rates",
        ];
        for table in expected {
            let n: i64 = conn
                .query_row(
                    "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = ?1",
                    [table],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!(n, 1, "缺表 {table}");
        }
        for table in ["detail_tags", "tags", "tag_groups", "shops", "shop_groups"] {
            let n: i64 = conn
                .query_row(
                    "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = ?1",
                    [table],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!(n, 0, "v12 应删除旧表 {table}");
        }
    }

    #[test]
    fn foreign_keys_enforced_after_open() {
        let conn = Connection::open_in_memory().unwrap();
        crate::apply_pragmas(&conn, false).unwrap();
        migrate(&conn).unwrap();
        // books 引用 currencies(id)：currency 0 尚不存在时应被外键拒绝
        let err = conn.execute("INSERT INTO books(name) VALUES ('x')", []);
        assert!(err.is_err(), "外键未生效：currency_id=0 不存在也应能插入");
        // 插入人民币后即可成功
        conn.execute(
            "INSERT INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币')",
            [],
        )
        .unwrap();
        conn.execute("INSERT INTO books(name) VALUES ('x')", [])
            .unwrap();
        let _ = SCHEMA_SQL;
    }

    /// RP-01：v1 库升级到 v2 时反推期初，升级前后余额不突变，且后续重算以期初为准。
    #[test]
    fn v1_to_v2_backfills_opening_balance_without_jump() {
        let conn = Connection::open_in_memory().unwrap();
        conn.execute_batch(SCHEMA_SQL).unwrap();
        conn.pragma_update(None, "user_version", 1).unwrap();
        conn.execute(
            "INSERT INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币')",
            [],
        )
        .unwrap();
        conn.execute("INSERT INTO books(id, name) VALUES (1, 'b')", [])
            .unwrap();
        // v1 语义：账户余额已被上一次重算覆盖为「明细净额」（初始 50000 被吞）
        conn.execute(
            "INSERT INTO accounts(id, book_id, name, balance_cents) VALUES (1, 1, 'cash', 45000)",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO details(book_id, detail_type, time_ms, amount_cents, account_id)
             VALUES (1, 0, 1000, 5000, 1)",
            [],
        )
        .unwrap();

        migrate(&conn).unwrap();
        assert_eq!(current_version(&conn).unwrap(), SCHEMA_VERSION);
        // 历史断言：本用例写于 SCHEMA_VERSION == 3 时代，用于锁定 v1→v2 的期初
        // 回填；链尾已到 v12（v9 会按当前口径重设期初，本用例无 not_include/pre，
        // 结果仍为 50000）。这里用 v3 列仍存在保留“至少升到 v3”的含义，再用当前
        // 版本断言锁定链尾。
        assert_eq!(SCHEMA_VERSION, 13);
        let v3_cols: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM pragma_table_info('details')
                 WHERE name IN ('paid', 'due_date_ms')",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(v3_cols, 2, "v3 的 paid/due_date_ms 必须仍在");

        let (opening, balance): (i64, i64) = conn
            .query_row(
                "SELECT opening_balance_cents, balance_cents FROM accounts WHERE id = 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(opening, 50_000, "期初反推 = 余额 - 明细净额");
        assert_eq!(balance, 45_000, "升级瞬间余额不突变");

        // 后续新增支出从期初继续累加
        conn.execute(
            "INSERT INTO details(book_id, detail_type, time_ms, amount_cents, account_id)
             VALUES (1, 0, 2000, 1000, 1)",
            [],
        )
        .unwrap();
        let after = crate::repo::AccountRepo::new(&conn)
            .recalc_balance(1)
            .unwrap();
        assert_eq!(after, 44_000);
        // 幂等：再次重算不叠加
        assert_eq!(
            crate::repo::AccountRepo::new(&conn)
                .recalc_balance(1)
                .unwrap(),
            44_000
        );
    }

    /// RP-31：v2 → v3 新增 paid / due_date_ms；历史行保持 NULL（按已付/无还款日解释）。
    #[test]
    fn v2_to_v3_adds_detail_option_columns() {
        let conn = Connection::open_in_memory().unwrap();
        conn.execute_batch(SCHEMA_SQL).unwrap();
        conn.pragma_update(None, "user_version", 1).unwrap();
        // 手工跑到 v2（与旧库结构一致）
        conn.execute_batch(
            "ALTER TABLE accounts ADD COLUMN opening_balance_cents INTEGER NOT NULL DEFAULT 0;",
        )
        .unwrap();
        conn.pragma_update(None, "user_version", 2).unwrap();
        conn.execute(
            "INSERT INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币')",
            [],
        )
        .unwrap();
        conn.execute("INSERT INTO books(id, name) VALUES (1, 'b')", [])
            .unwrap();
        conn.execute(
            "INSERT INTO details(book_id, detail_type, time_ms, amount_cents)
             VALUES (1, 0, 1000, 500)",
            [],
        )
        .unwrap();

        migrate(&conn).unwrap();
        assert_eq!(current_version(&conn).unwrap(), SCHEMA_VERSION);
        let (paid, due): (Option<bool>, Option<i64>) = conn
            .query_row(
                "SELECT paid, due_date_ms FROM details WHERE id = 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(paid, None, "历史行 paid = NULL（按已付解释）");
        assert_eq!(due, None);
        // 新列可写
        conn.execute(
            "UPDATE details SET paid = 0, due_date_ms = 123 WHERE id = 1",
            [],
        )
        .unwrap();
    }

    // ---------- S1：v4（ADR-0039 D1/D4）迁移链 ----------

    /// 合成 v1 数据：两个账户、支出/收入/转账/软删/不计收支、标签与成员关系。
    /// 金额与关系都是合成值；用于验证迁移前后行数、余额与关系不丢。
    fn seed_v1(conn: &Connection) {
        conn.execute(
            "INSERT INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币')",
            [],
        )
        .unwrap();
        conn.execute("INSERT INTO books(id, name) VALUES (1, 'b')", [])
            .unwrap();
        conn.execute(
            "INSERT INTO accounts(id, book_id, name, balance_cents)
             VALUES (1, 1, 'cash', 45000), (2, 1, 'bank', 10000)",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO tag_groups(id, book_id, name) VALUES (1, 1, 'g')",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO tags(id, book_id, group_id, name) VALUES (1, 1, 1, 't')",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO members(id, book_id, name) VALUES (1, 1, 'm')",
            [],
        )
        .unwrap();
        conn.execute_batch(
            "INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, account_id)
                 VALUES (1, 1, 0, 1000, 5000, 1),
                        (2, 1, 1, 1000, 2000, 1),
                        (3, 1, 2, 1000, 3000, 1);
             UPDATE details SET target_account_id = 2 WHERE id = 3;
             INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, account_id, deleted)
                 VALUES (4, 1, 0, 1000, 700, 1, 1);
             INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, account_id, not_include)
                 VALUES (5, 1, 0, 1000, 400, 1, 1);
             INSERT INTO detail_tags(detail_id, tag_id) VALUES (1, 1);
             INSERT INTO detail_members(detail_id, member_id, amount_cents) VALUES (1, 1, 1000);",
        )
        .unwrap();
    }

    /// 造一个指定历史版本的合成库；v2 起显式写期初，v3 起带 paid/due。
    fn make_db(version: i32) -> Connection {
        let conn = Connection::open_in_memory().unwrap();
        conn.execute_batch(SCHEMA_SQL).unwrap();
        if version >= 2 {
            conn.execute_batch(
                "ALTER TABLE accounts ADD COLUMN opening_balance_cents INTEGER NOT NULL DEFAULT 0;",
            )
            .unwrap();
        }
        if version >= 3 {
            conn.execute_batch(
                "ALTER TABLE details ADD COLUMN paid INTEGER;
                 ALTER TABLE details ADD COLUMN due_date_ms INTEGER;",
            )
            .unwrap();
        }
        seed_v1(&conn);
        if version >= 2 {
            conn.execute_batch(
                "UPDATE accounts SET opening_balance_cents = 51000 WHERE id = 1;
                 UPDATE accounts SET opening_balance_cents = 7000 WHERE id = 2;",
            )
            .unwrap();
        }
        if version >= 3 {
            conn.execute(
                "UPDATE details SET paid = 0, due_date_ms = 123 WHERE id = 1",
                [],
            )
            .unwrap();
        }
        conn.pragma_update(None, "user_version", version).unwrap();
        conn
    }

    fn detail_columns(conn: &Connection) -> Vec<String> {
        let mut stmt = conn
            .prepare("SELECT name FROM pragma_table_info('details')")
            .unwrap();
        stmt.query_map([], |r| r.get::<_, String>(0))
            .unwrap()
            .map(|r| r.unwrap())
            .collect()
    }

    /// v1/v2/v3 各一个非空合成库升到 v4：行数、金额、期初、软删/不计收支、
    /// 标签/成员关系、v3 列全部保留；新列历史行为 NULL。
    #[test]
    fn v1_v2_v3_to_latest_preserves_synthetic_data() {
        for from in [1, 2, 3] {
            let conn = make_db(from);
            if from >= 3 {
                conn.execute(
                    "UPDATE details SET paid = 0, due_date_ms = 123 WHERE id = 2",
                    [],
                )
                .unwrap();
            }
            let before: (i64, i64, i64) = conn
                .query_row(
                    "SELECT COUNT(*), COALESCE(SUM(amount_cents), 0),
                            COALESCE(SUM(deleted), 0) FROM details",
                    [],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
                )
                .unwrap();
            assert_eq!(before, (5, 11_100, 1), "v{from} 前置数据");

            migrate(&conn).unwrap();
            assert_eq!(
                current_version(&conn).unwrap(),
                SCHEMA_VERSION,
                "v{from} → v{SCHEMA_VERSION}"
            );

            let cols = detail_columns(&conn);
            for c in [
                "loan_role",
                "target_amount_cents",
                "preferential_cents",
                "fee_cents",
                "fee_included",
                "combo_group_id",
            ] {
                assert!(cols.iter().any(|x| x == c), "v{from} 升 v5 缺列 {c}");
            }

            let after: (i64, i64, i64, i64) = conn
                .query_row(
                    "SELECT COUNT(*), COALESCE(SUM(amount_cents), 0),
                            COALESCE(SUM(deleted), 0), COALESCE(SUM(not_include), 0)
                     FROM details",
                    [],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
                )
                .unwrap();
            // v12 分类器删除带非默认成员分摊的明细 1（legacy_split），其余保留。
            assert_eq!(after, (4, 6_100, 1, 1), "v{from} 合法行/金额/标志保留");

            let (o1, b1, o2, b2): (i64, i64, i64, i64) = conn
                .query_row(
                    "SELECT
                        (SELECT opening_balance_cents FROM accounts WHERE id = 1),
                        (SELECT balance_cents FROM accounts WHERE id = 1),
                        (SELECT opening_balance_cents FROM accounts WHERE id = 2),
                        (SELECT balance_cents FROM accounts WHERE id = 2)",
                    [],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
                )
                .unwrap();
            // v9 按当前口径把 not_include 的 400 元计入净额：
            // opening = 45000 - (-5000 + 2000 - 3000 - 400) = 51400，余额保持 45000。
            assert_eq!((o1, b1), (51_400, 50_000), "v{from} 账户 1 期初/余额");
            assert_eq!((o2, b2), (7_000, 10_000), "v{from} 账户 2 期初/余额");

            let members: i64 = conn
                .query_row("SELECT COUNT(*) FROM detail_members", [], |r| r.get(0))
                .unwrap();
            assert_eq!(members, 0, "v{from} 删除明细的旧成员关系清理");

            let deleted_gone: i64 = conn
                .query_row("SELECT COUNT(*) FROM details WHERE id = 1", [], |r| {
                    r.get(0)
                })
                .unwrap();
            assert_eq!(deleted_gone, 0, "v12 物理删除旧成员分摊明细 1");
            let (paid, due): (Option<bool>, Option<i64>) = conn
                .query_row(
                    "SELECT paid, due_date_ms FROM details WHERE id = 2",
                    [],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .unwrap();
            if from >= 3 {
                assert_eq!((paid, due), (Some(false), Some(123)), "v3 列保留");
            } else {
                assert_eq!((paid, due), (None, None), "历史行 v3 列为 NULL");
            }

            let (lr, ta): (Option<String>, Option<i64>) = conn
                .query_row(
                    "SELECT loan_role, target_amount_cents FROM details WHERE id = 2",
                    [],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .unwrap();
            assert_eq!((lr, ta), (None, None), "历史行 v4 列不回填");

            let integrity: String = conn
                .query_row("PRAGMA integrity_check", [], |r| r.get(0))
                .unwrap();
            assert_eq!(integrity, "ok", "v{from} integrity_check");
            let fk_bad: i64 = conn
                .query_row("SELECT COUNT(*) FROM pragma_foreign_key_check", [], |r| {
                    r.get(0)
                })
                .unwrap();
            assert_eq!(fk_bad, 0, "v{from} foreign_key_check 空");
        }
    }

    /// v5 → v6：只加不删。历史明细/账户/标签/商家/预算行保留，新列走默认值；
    /// 新增表与部分唯一索引可用。
    #[test]
    fn v5_to_v6_is_additive_and_preserves_rows() {
        let conn = Connection::open_in_memory().unwrap();
        let migrations = migrations();
        for sql in &migrations[..5] {
            conn.execute_batch(sql).unwrap();
        }
        conn.pragma_update(None, "user_version", 5).unwrap();
        conn.execute_batch(
            "INSERT INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币');
             INSERT INTO books(id, name) VALUES (1, 'b');
             INSERT INTO accounts(id, book_id, name, balance_cents)
                 VALUES (1, 1, 'a', 1234);
             INSERT INTO details(book_id, detail_type, time_ms, amount_cents, account_id)
                 VALUES (1, 0, 1000, 500, 1);
             INSERT INTO tags(book_id, name) VALUES (1, 't');
             INSERT INTO shops(book_id, name) VALUES (1, 's');
             INSERT INTO budget_items(book_id, name) VALUES (1, 'bi');",
        )
        .unwrap();
        assert_eq!(current_version(&conn).unwrap(), 5, "前置 v5");

        migrate(&conn).unwrap();
        assert_eq!(current_version(&conn).unwrap(), SCHEMA_VERSION);

        let (checked, link_id, address): (i64, Option<i64>, Option<String>) = conn
            .query_row(
                "SELECT checked, link_id, address FROM details WHERE id = 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap();
        assert_eq!(
            (checked, link_id, address),
            (0, None, None),
            "明细历史行默认值"
        );

        let (amount, checked): (i64, i64) = conn
            .query_row(
                "SELECT balance_cents, checked FROM accounts WHERE id = 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(
            (amount, checked),
            (1234, 0),
            "账户余额保留且 checked 默认 0"
        );

        let legacy_tables: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master
                 WHERE type = 'table' AND name IN ('tags', 'shops', 'detail_tags', 'shop_groups')",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(legacy_tables, 0, "v12 删除标签/商家表");
        let transfer: i64 = conn
            .query_row(
                "SELECT transfer_amount_cents FROM budget_items WHERE id = 1",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(transfer, 0);

        // 关联：可建链接并把明细挂进去，明细金额不变。
        conn.execute(
            "INSERT INTO detail_links(id, book_id, name) VALUES (1, 1, '关联')",
            [],
        )
        .unwrap();
        conn.execute("UPDATE details SET link_id = 1 WHERE id = 1", [])
            .unwrap();
        let amount: i64 = conn
            .query_row("SELECT amount_cents FROM details WHERE id = 1", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(amount, 500);

        // 年费：每账户最多一条未删记录；软删后可再建。
        conn.execute(
            "INSERT INTO credit_fees(account_id, type, value_count)
             VALUES (1, 0, 1)",
            [],
        )
        .unwrap();
        assert!(conn
            .execute(
                "INSERT INTO credit_fees(account_id, type, value_count) VALUES (1, 0, 2)",
                [],
            )
            .is_err());
        conn.execute(
            "UPDATE credit_fees SET deleted = 1 WHERE account_id = 1",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO credit_fees(account_id, type, value_count)
             VALUES (1, 1, 2)",
            [],
        )
        .unwrap();
    }

    /// v6 → v7：只加不删。历史明细/账户/成员/预算行保留，新列默认值；
    /// budget_items 的 sort 列真正可排序，导入批次表可用。
    #[test]
    fn v6_to_v7_is_additive_and_preserves_rows() {
        let conn = Connection::open_in_memory().unwrap();
        let migrations = migrations();
        for sql in &migrations[..6] {
            conn.execute_batch(sql).unwrap();
        }
        conn.pragma_update(None, "user_version", 6).unwrap();
        conn.execute_batch(
            "INSERT INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币');
             INSERT INTO books(id, name) VALUES (1, 'b');
             INSERT INTO accounts(id, book_id, name, balance_cents, opening_balance_cents)
                 VALUES (1, 1, 'a', 1234, 1000);
             INSERT INTO details(book_id, detail_type, time_ms, amount_cents, account_id)
                 VALUES (1, 0, 1000, 500, 1);
             INSERT INTO members(book_id, name) VALUES (1, 'm');
             INSERT INTO budget_groups(book_id, name) VALUES (1, 'g');
             INSERT INTO budget_items(book_id, group_id, name, amount_cents)
                 VALUES (1, 1, 'z', 300), (1, 1, 'a', 100);",
        )
        .unwrap();
        let before: (i64, i64) = conn
            .query_row(
                "SELECT COUNT(*), COALESCE(SUM(amount_cents), 0) FROM details",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(before, (1, 500));

        migrate(&conn).unwrap();
        assert_eq!(current_version(&conn).unwrap(), SCHEMA_VERSION);

        let (balance, opening): (i64, i64) = conn
            .query_row(
                "SELECT balance_cents, opening_balance_cents FROM accounts WHERE id = 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(
            (balance, opening),
            (1234, 1734),
            "余额保持，期初按 v9 口径重设"
        );

        let (split, merged, combo, batch): (Option<i64>, Option<i64>, Option<String>, Option<i64>) =
            conn.query_row(
                "SELECT split_parent_id, merged_into_id, combo_name, import_batch_id
                 FROM details WHERE id = 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .unwrap();
        assert_eq!((split, merged, combo, batch), (None, None, None, None));

        let (shared, billing): (Option<String>, i64) = conn
            .query_row(
                "SELECT shared_limit_group, billing_day_mode FROM accounts WHERE id = 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!((shared.as_deref(), billing), (None, 0));

        let avatar: Option<String> = conn
            .query_row("SELECT avatar_path FROM members WHERE id = 1", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(avatar, None);

        // 新列默认 0；按 sort 排序不再报错（v6 里该查询会因列不存在失败）。
        let items = crate::repo::budget::BudgetRepo::new(&conn)
            .list_items_by_book(1)
            .unwrap();
        assert_eq!(items.len(), 2);
        assert!(items.iter().all(|i| i.sort == 0 && i.scope_json.is_none()));

        conn.execute(
            "INSERT INTO import_batches(book_id, source, file_name, total, imported)
             VALUES (1, 'csv', 'x.csv', 2, 1)",
            [],
        )
        .unwrap();
        let (total, imported): (i64, i64) = conn
            .query_row(
                "SELECT total, imported FROM import_batches WHERE id = 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!((total, imported), (2, 1));

        let integrity: String = conn
            .query_row("PRAGMA integrity_check", [], |r| r.get(0))
            .unwrap();
        assert_eq!(integrity, "ok");
        let fk_bad: i64 = conn
            .query_row("SELECT COUNT(*) FROM pragma_foreign_key_check", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(fk_bad, 0);
    }

    /// 新列的约束与部分索引：非法角色被 CHECK 拒绝，NULL/显式 0 允许。
    #[test]
    fn v4_loan_columns_accept_documented_values() {
        let conn = Connection::open_in_memory().unwrap();
        migrate(&conn).unwrap();
        conn.execute(
            "INSERT INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币')",
            [],
        )
        .unwrap();
        conn.execute("INSERT INTO books(id, name) VALUES (1, 'b')", [])
            .unwrap();
        conn.execute(
            "INSERT INTO details(book_id, detail_type, time_ms, amount_cents)
             VALUES (1, 3, 1000, 500)",
            [],
        )
        .unwrap();
        // 非法角色
        assert!(conn
            .execute("UPDATE details SET loan_role = 'loan' WHERE id = 1", [],)
            .is_err());
        // 合法四类角色与显式 0 的双端金额
        for role in ["borrow_in", "collect", "lend_out", "repay"] {
            conn.execute(
                "UPDATE details SET loan_role = ?1, target_amount_cents = 0 WHERE id = 1",
                [role],
            )
            .unwrap();
        }
        conn.execute(
            "UPDATE details SET loan_role = NULL, target_amount_cents = NULL WHERE id = 1",
            [],
        )
        .unwrap();
        let idx: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master
                 WHERE type = 'index' AND name = 'idx_details_loan_role'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(idx, 1);
    }

    #[test]
    fn v8_import_row_key_unique_only_among_live_rows() {
        let conn = make_real(7);
        migrate(&conn).unwrap();
        assert_eq!(current_version(&conn).unwrap(), SCHEMA_VERSION);
        let has_col: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM pragma_table_info('details')
                 WHERE name = 'import_row_key'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(has_col, 1);
        let insert = |key: &str, deleted: i64| {
            conn.execute(
                "INSERT INTO details(book_id, detail_type, time_ms, amount_cents,
                     import_row_key, deleted)
                 VALUES (1, 0, 1000, 100, ?1, ?2)",
                rusqlite::params![key, deleted],
            )
        };
        insert("alipay:1", 0).unwrap();
        // 未删除行同键 → 唯一索引拒绝（同一账单重复导入的兜底）
        assert!(insert("alipay:1", 0).is_err());
        // 已删除行不占用键：撤销导入后可重新导入同一订单
        insert("alipay:1", 1).unwrap();
        insert("alipay:2", 0).unwrap();
    }

    #[test]
    fn migrate_is_idempotent_and_rejects_future_version() {
        let conn = make_db(1);
        migrate(&conn).unwrap();
        assert_eq!(current_version(&conn).unwrap(), SCHEMA_VERSION);
        migrate(&conn).unwrap();
        assert_eq!(current_version(&conn).unwrap(), SCHEMA_VERSION);
        let rows: i64 = conn
            .query_row("SELECT COUNT(*) FROM details", [], |r| r.get(0))
            .unwrap();
        assert_eq!(rows, 4, "v12 删除一条非默认成员分摊明细后保留 4 行");

        conn.pragma_update(None, "user_version", SCHEMA_VERSION + 1)
            .unwrap();
        assert!(migrate(&conn).is_err(), "未来版本必须拒绝");
    }

    /// 故障注入：v4 的 ALTER 失败时，本步整体回滚，数据和版本停在 v3。
    #[test]
    fn failed_v4_step_rolls_back_to_v3() {
        let conn = make_db(3);
        // 预置同名列，使 v4 第一条 ALTER 失败；模拟中断/冲突。
        conn.execute_batch("ALTER TABLE details ADD COLUMN loan_role TEXT;")
            .unwrap();
        let before: (i64, i64) = conn
            .query_row(
                "SELECT COUNT(*), COALESCE(SUM(amount_cents), 0) FROM details",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();

        assert!(migrate(&conn).is_err());
        assert_eq!(current_version(&conn).unwrap(), 3, "版本必须停在 v3");
        assert!(
            !detail_columns(&conn)
                .iter()
                .any(|c| c == "target_amount_cents"),
            "失败步骤不得留下半套列"
        );
        let after: (i64, i64) = conn
            .query_row(
                "SELECT COUNT(*), COALESCE(SUM(amount_cents), 0) FROM details",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(after, before, "失败注入不得改数据");
    }

    /// 建一个停在 v8 的空库，供 v9 用例自行插数据后直接跑最后一条迁移。
    fn make_v8(conn: &Connection) {
        conn.execute_batch(SCHEMA_SQL).unwrap();
        let ms = migrations();
        for sql in &ms[1..8] {
            conn.execute_batch(sql).unwrap();
        }
        conn.pragma_update(None, "user_version", 8).unwrap();
    }

    /// 用真实迁移链建一个停在指定版本的合成库（含 seed_v1 数据）。
    /// 旧 `make_db` 只手工补到 v3 列却标更高版本，不适合作为 v4+ 迁移的起点。
    fn make_real(version: i32) -> Connection {
        let conn = Connection::open_in_memory().unwrap();
        conn.execute_batch(SCHEMA_SQL).unwrap();
        seed_v1(&conn);
        let ms = migrations();
        for sql in &ms[1..version as usize] {
            conn.execute_batch(sql).unwrap();
        }
        conn.pragma_update(None, "user_version", version).unwrap();
        conn
    }

    /// ADR-0061：v9 让 `opening + 当前口径净额 = 当前余额`，之后 recalc 恒等。
    /// 覆盖 not_include、paid=NULL/paid=0 预记、同账户转账、软删行。
    #[test]
    fn v9_keeps_balance_and_recalc_is_identity() {
        let conn = Connection::open_in_memory().unwrap();
        make_v8(&conn);
        conn.execute_batch(
            "INSERT INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币');
             INSERT INTO books(id, name) VALUES (1, 'b');
             INSERT INTO accounts(id, book_id, name, balance_cents) VALUES
                 (1, 1, 'a', 10000), (2, 1, 'b', 0);
             INSERT INTO details(book_id, detail_type, time_ms, amount_cents, account_id)
                 VALUES (1, 0, 1000, 1000, 1);
             INSERT INTO details(book_id, detail_type, time_ms, amount_cents, account_id, not_include)
                 VALUES (1, 0, 1000, 500, 1, 1);
             INSERT INTO details(book_id, detail_type, time_ms, amount_cents, account_id, is_pre, paid)
                 VALUES (1, 0, 1000, 300, 1, 1, NULL);
             INSERT INTO details(book_id, detail_type, time_ms, amount_cents, account_id, is_pre, paid)
                 VALUES (1, 0, 1000, 200, 1, 1, 0);
             INSERT INTO details(book_id, detail_type, time_ms, amount_cents, account_id, target_account_id)
                 VALUES (1, 2, 1000, 400, 1, 1);
             -- 借贷：首端 loan_role=lend_out 记 -700；第二端按 target_amount_cents 记 +650
             INSERT INTO details(book_id, detail_type, time_ms, amount_cents, account_id,
                                 target_account_id, loan_role, target_amount_cents)
                 VALUES (1, 3, 1000, 700, 1, 2, 'lend_out', 650);
             INSERT INTO details(book_id, detail_type, time_ms, amount_cents, account_id, deleted)
                 VALUES (1, 0, 1000, 999, 1, 1);",
        )
        .unwrap();

        migrate(&conn).unwrap();

        let (opening, balance): (i64, i64) = conn
            .query_row(
                "SELECT opening_balance_cents, balance_cents FROM accounts WHERE id = 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        // 账户 1 净额 = -1000 -500 -300 -700 = -2500；opening = 10000 - (-2500) = 12500。
        assert_eq!(
            (opening, balance),
            (12_500, 10_000),
            "余额不变，期初按 v9 重设"
        );
        let repo = crate::repo::AccountRepo::new(&conn);
        assert_eq!(repo.recalc_balance(1).unwrap(), 10_000, "重算恒等");
        assert_eq!(repo.recalc_balance(1).unwrap(), 10_000, "重复重算幂等");
        // 借贷第二端：+650 进账户 2。
        assert_eq!(repo.recalc_balance(2).unwrap(), 0, "第二端净额与期初自洽");
        let mut fk = conn.prepare("PRAGMA foreign_key_check").unwrap();
        assert_eq!(
            fk.query_map([], |_| Ok(())).unwrap().count(),
            0,
            "v9 后不得残留悬挂外键"
        );
    }

    /// ADR-0061：真正的 v1→v9 路径——v1 的 is_pre 行在 v3 变 `paid=NULL`，
    /// v9 必须把它计入净额并保持余额。
    #[test]
    fn v1_to_v9_with_pre_and_not_include_keeps_balance() {
        let conn = Connection::open_in_memory().unwrap();
        conn.execute_batch(SCHEMA_SQL).unwrap();
        conn.pragma_update(None, "user_version", 1).unwrap();
        conn.execute_batch(
            "INSERT INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币');
             INSERT INTO books(id, name) VALUES (1, 'b');
             INSERT INTO accounts(id, book_id, name, balance_cents) VALUES (1, 1, 'a', 10000);
             INSERT INTO details(book_id, detail_type, time_ms, amount_cents, account_id)
                 VALUES (1, 0, 1000, 1000, 1);
             INSERT INTO details(book_id, detail_type, time_ms, amount_cents, account_id, not_include)
                 VALUES (1, 0, 1000, 500, 1, 1);
             INSERT INTO details(book_id, detail_type, time_ms, amount_cents, account_id, is_pre)
                 VALUES (1, 0, 1000, 300, 1, 1);",
        )
        .unwrap();

        migrate(&conn).unwrap();

        let (opening, balance): (i64, i64) = conn
            .query_row(
                "SELECT opening_balance_cents, balance_cents FROM accounts WHERE id = 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        // v1 的 pre 行没有 paid，v3 落 NULL（按已付），v9 计入：净额 -1800。
        assert_eq!((opening, balance), (11_800, 10_000));
        let repo = crate::repo::AccountRepo::new(&conn);
        assert_eq!(repo.recalc_balance(1).unwrap(), 10_000);
        let mut fk = conn.prepare("PRAGMA foreign_key_check").unwrap();
        assert_eq!(fk.query_map([], |_| Ok(())).unwrap().count(), 0);
    }

    /// ADR-0061：已跳变的余额被固化为新基线，v9 后不再继续跳。
    #[test]
    fn v9_freezes_already_jumped_balance() {
        let conn = Connection::open_in_memory().unwrap();
        make_v8(&conn);
        conn.execute_batch(
            "INSERT INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币');
             INSERT INTO books(id, name) VALUES (1, 'b');
             INSERT INTO accounts(id, book_id, name, balance_cents) VALUES (1, 1, 'a', 7777);
             INSERT INTO details(book_id, detail_type, time_ms, amount_cents, account_id)
                 VALUES (1, 0, 1000, 1000, 1);",
        )
        .unwrap();

        migrate(&conn).unwrap();

        let (opening, balance): (i64, i64) = conn
            .query_row(
                "SELECT opening_balance_cents, balance_cents FROM accounts WHERE id = 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!((opening, balance), (8_777, 7_777));
        let repo = crate::repo::AccountRepo::new(&conn);
        assert_eq!(repo.recalc_balance(1).unwrap(), 7_777);
        assert_eq!(repo.recalc_balance(1).unwrap(), 7_777);
    }

    /// v9 → v10：只加 `details.budget_exclude`，历史行默认 0、金额与标记不变。
    #[test]
    fn v9_to_v10_adds_budget_exclude_without_backfill() {
        let conn = Connection::open_in_memory().unwrap();
        let migrations = migrations();
        for sql in &migrations[..9] {
            conn.execute_batch(sql).unwrap();
        }
        conn.pragma_update(None, "user_version", 9).unwrap();
        conn.execute_batch(
            "INSERT INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币');
             INSERT INTO books(id, name) VALUES (1, 'b');
             INSERT INTO accounts(id, book_id, name) VALUES (1, 1, 'a');
             INSERT INTO details(book_id, detail_type, time_ms, amount_cents, account_id,
                                 not_include, is_pre, paid)
                 VALUES (1, 0, 1000, 500, 1, 1, 1, 0);",
        )
        .unwrap();
        assert_eq!(current_version(&conn).unwrap(), 9);

        migrate(&conn).unwrap();
        assert_eq!(current_version(&conn).unwrap(), SCHEMA_VERSION);
        let (amount, not_include, budget_exclude, is_pre): (i64, bool, bool, bool) = conn
            .query_row(
                "SELECT amount_cents, not_include, budget_exclude, is_pre FROM details WHERE id = 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .unwrap();
        assert_eq!(
            (amount, not_include, budget_exclude, is_pre),
            (500, true, false, true),
            "历史行保留，新列默认 0"
        );
        let mut fk = conn.prepare("PRAGMA foreign_key_check").unwrap();
        assert_eq!(fk.query_map([], |_| Ok(())).unwrap().count(), 0);
    }

    /// 新库直建：跨全部迁移后 `budget_exclude` 列可用且默认 0。
    #[test]
    fn fresh_db_has_budget_exclude_column() {
        let conn = Connection::open_in_memory().unwrap();
        migrate(&conn).unwrap();
        let n: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM pragma_table_info('details')
                 WHERE name = 'budget_exclude' AND type = 'INTEGER' AND \"notnull\" = 1
                   AND dflt_value = '0'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(n, 1);
    }

    /// ADR-0061：`paid=NULL` 的预记按已付计入余额与月报；`paid=0` 才是未结算。
    #[test]
    fn paid_null_pre_counts_in_balance_and_month_summary() {
        let conn = crate::open_memory().unwrap();
        crate::seed::seed_default_data(&conn).unwrap();
        let book = crate::seed::DEFAULT_BOOK_ID;
        let acc = crate::seed::DEFAULT_ACCOUNT_ID;
        let accounts = crate::repo::AccountRepo::new(&conn);
        let details = crate::repo::DetailRepo::new(&conn);
        let before_balance = accounts.recalc_balance(acc).unwrap();
        let before_sum = details.month_summary(book, 0, 10_000).unwrap();

        details
            .insert(&crate::repo::Detail {
                book_id: book,
                detail_type: 0,
                time_ms: 1_000,
                amount_cents: 500,
                account_id: Some(acc),
                is_pre: true,
                paid: None,
                last_update_ms: 1_000,
                ..Default::default()
            })
            .unwrap();
        let after_null = accounts.recalc_balance(acc).unwrap();
        assert_eq!(after_null, before_balance - 500, "paid=NULL 应计入余额");
        let sum_null = details.month_summary(book, 0, 10_000).unwrap();
        assert_eq!(
            sum_null.expense_cents,
            before_sum.expense_cents + 500,
            "paid=NULL 应计入月报"
        );

        details
            .insert(&crate::repo::Detail {
                book_id: book,
                detail_type: 0,
                time_ms: 1_000,
                amount_cents: 300,
                account_id: Some(acc),
                is_pre: true,
                paid: Some(false),
                last_update_ms: 1_000,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(
            accounts.recalc_balance(acc).unwrap(),
            after_null,
            "paid=0 未结算不计入余额"
        );
        assert_eq!(
            details
                .month_summary(book, 0, 10_000)
                .unwrap()
                .expense_cents,
            sum_null.expense_cents,
            "paid=0 未结算不计入月报"
        );
    }

    // ---------- C1：v11（ADR-0077）迁移链 ----------

    fn make_v10() -> Connection {
        let conn = Connection::open_in_memory().unwrap();
        migrate_to(&conn, 10).unwrap();
        assert_eq!(current_version(&conn).unwrap(), 10);
        conn
    }

    fn scalar_i64(conn: &Connection, sql: &str) -> i64 {
        conn.query_row(sql, [], |r| r.get(0)).unwrap()
    }

    #[test]
    fn v10_to_v11_migrates_and_backfill_is_exact() {
        let conn = make_v10();
        conn.execute_batch(
            "INSERT INTO currencies(id, code, name, rate_x1000, use, auto, custom, sort)
             VALUES (0, 'CNY', '人民币', 1000, 1, 0, 0, 0),
                    (1, 'USD', '美元', 7250, 1, 0, 0, 1),
                    (2, 'EUR', '欧元', 0, 1, 0, 0, 2);
             INSERT INTO books(id, name, currency_id) VALUES
                    (1, 'cny-clean', 0), (2, 'cny-foreign-detail', 0), (3, 'legacy-usd', 1);
             INSERT INTO accounts(id, book_id, name, currency_id) VALUES
                    (1, 1, 'a1', 0), (2, 2, 'a2', 0), (3, 3, 'a3', 1);
             INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents,
                                 currency_id, currency_rate_x1000)
             VALUES (1, 1, 0, 1000, 12345, 0, 1000),
                    (2, 2, 0, 1000, 999, 1, 7250),
                    (3, 3, 0, 1000, 5000, 1, 7250);",
        )
        .unwrap();

        migrate(&conn).unwrap();
        assert_eq!(current_version(&conn).unwrap(), SCHEMA_VERSION);

        let cny: (String, i64, i64, i64, String, String, i64) = conn
            .query_row(
                "SELECT symbol, decimals, decimals_unknown, rate_e8, rate_source, rate_date,
                        rate_updated_ms
                 FROM currencies WHERE id = 0",
                [],
                |r| {
                    Ok((
                        r.get(0)?,
                        r.get(1)?,
                        r.get(2)?,
                        r.get(3)?,
                        r.get(4)?,
                        r.get(5)?,
                        r.get(6)?,
                    ))
                },
            )
            .unwrap();
        assert_eq!(
            cny,
            (
                "¥".to_string(),
                2,
                0,
                100_000_000,
                "base".to_string(),
                String::new(),
                0
            )
        );
        let usd: (String, i64, i64, i64, String, String, i64) = conn
            .query_row(
                "SELECT symbol, decimals, decimals_unknown, rate_e8, rate_source, rate_date,
                        rate_updated_ms
                 FROM currencies WHERE id = 1",
                [],
                |r| {
                    Ok((
                        r.get(0)?,
                        r.get(1)?,
                        r.get(2)?,
                        r.get(3)?,
                        r.get(4)?,
                        r.get(5)?,
                        r.get(6)?,
                    ))
                },
            )
            .unwrap();
        assert_eq!(
            usd,
            (
                String::new(),
                2,
                1,
                725_000_000,
                "legacy_x1000".to_string(),
                String::new(),
                0
            )
        );
        let eur: (i64, String, i64) = conn
            .query_row(
                "SELECT rate_e8, rate_source, decimals_unknown FROM currencies WHERE id = 2",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap();
        assert_eq!(eur, (0, "legacy_invalid".to_string(), 1));

        let d1: (i64, String, String, i64) = conn
            .query_row(
                "SELECT currency_rate_e8, currency_rate_source, currency_rate_date,
                        currency_rate_est FROM details WHERE id = 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .unwrap();
        assert_eq!(d1, (100_000_000, "identity".to_string(), String::new(), 0));
        for id in [2, 3] {
            let row: (i64, String, i64) = conn
                .query_row(
                    "SELECT currency_rate_e8, currency_rate_source, currency_rate_est
                     FROM details WHERE id = ?1",
                    [id],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
                )
                .unwrap();
            assert_eq!(row, (725_000_000, "legacy_x1000".to_string(), 1));
        }

        let audits: Vec<(i64, i64, i64)> = {
            let mut stmt = conn
                .prepare("SELECT id, currency_audit, currency_audit_ms FROM books ORDER BY id")
                .unwrap();
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
                .unwrap()
                .map(|r| r.unwrap())
                .collect()
        };
        assert_eq!(audits, vec![(1, 0, 0), (2, 1, 0), (3, 1, 0)]);
    }

    #[test]
    fn v10_to_v11_backfill_types_are_integer() {
        let conn = make_v10();
        conn.execute_batch(
            "INSERT INTO currencies(id, code, name, rate_x1000) VALUES
                (0, 'CNY', '人民币', 1000),
                (1, 'USD', '美元', 1),
                (2, 'EUR', '欧元', 0),
                (3, 'GBP', '英镑', 92233720368547),
                (4, 'JPY', '日元', 92233720368548),
                (5, 'KRW', '韩元', 9223372036854775807),
                (6, 'THB', '泰铢', -7);
             INSERT INTO books(id, name, currency_id) VALUES (1, 'b', 0);
             INSERT INTO details(book_id, detail_type, time_ms, amount_cents,
                                 currency_id, currency_rate_x1000)
             VALUES (1, 0, 1000, 100, 0, 1000),
                    (1, 0, 1000, 100, 1, 1),
                    (1, 0, 1000, 100, 2, 0),
                    (1, 0, 1000, 100, 3, 92233720368547),
                    (1, 0, 1000, 100, 4, 92233720368548),
                    (1, 0, 1000, 100, 5, 9223372036854775807),
                    (1, 0, 1000, 100, 6, -7);",
        )
        .unwrap();
        migrate(&conn).unwrap();

        let mut stmt = conn
            .prepare(
                "SELECT typeof(decimals), typeof(decimals_unknown), typeof(rate_e8),
                        typeof(rate_updated_ms), typeof(symbol)
                 FROM currencies",
            )
            .unwrap();
        let rows: Vec<(String, String, String, String, String)> = stmt
            .query_map([], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?))
            })
            .unwrap()
            .map(|r| r.unwrap())
            .collect();
        assert_eq!(rows.len(), 7);
        for row in rows {
            assert_eq!(
                row,
                (
                    "integer".to_string(),
                    "integer".to_string(),
                    "integer".to_string(),
                    "integer".to_string(),
                    "text".to_string()
                ),
                "currencies 回填列必须保持整数/文本类型，不得被提升为 REAL"
            );
        }

        let mut stmt = conn
            .prepare(
                "SELECT typeof(currency_rate_e8), typeof(currency_rate_est),
                        typeof(currency_rate_date), typeof(currency_rate_source)
                 FROM details",
            )
            .unwrap();
        let drow: Vec<(String, String, String, String)> = stmt
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))
            .unwrap()
            .map(|r| r.unwrap())
            .collect();
        assert_eq!(drow.len(), 7);
        for row in drow {
            assert_eq!(
                row,
                (
                    "integer".to_string(),
                    "integer".to_string(),
                    "text".to_string(),
                    "text".to_string()
                ),
                "details 回填列类型"
            );
        }

        let brow: (String, String, String) = conn
            .query_row(
                "SELECT typeof(currency_audit), typeof(currency_audit_ms),
                        typeof(currency_id) FROM books WHERE id = 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap();
        assert_eq!(brow, ("integer".into(), "integer".into(), "integer".into()));
    }

    #[test]
    fn v10_to_v11_backfill_overflow_boundaries() {
        let conn = make_v10();
        conn.execute_batch(
            "INSERT INTO currencies(id, code, name, rate_x1000) VALUES
                (0, 'CNY', '人民币', 1000),
                (1, 'USD', '美元', 1),
                (2, 'EUR', '欧元', 0),
                (3, 'GBP', '英镑', -7),
                (4, 'JPY', '日元', 92233720368547),
                (5, 'KRW', '韩元', 92233720368548),
                (6, 'THB', '泰铢', 9223372036854775807),
                (7, 'cny', '小写人民币', 0);
             INSERT INTO books(id, name, currency_id) VALUES (1, 'b', 0);
             INSERT INTO details(book_id, detail_type, time_ms, amount_cents,
                                 currency_id, currency_rate_x1000)
             VALUES (1, 0, 1000, 100, 0, 9223372036854775807),
                    (1, 0, 1000, 100, 1, 1),
                    (1, 0, 1000, 100, 1, 0),
                    (1, 0, 1000, 100, 1, -1),
                    (1, 0, 1000, 100, 1, 92233720368547),
                    (1, 0, 1000, 100, 1, 92233720368548);",
        )
        .unwrap();
        migrate(&conn).unwrap();

        let rate = |id: i64| -> (i64, String) {
            conn.query_row(
                "SELECT rate_e8, rate_source FROM currencies WHERE id = ?1",
                [id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap()
        };
        assert_eq!(rate(1), (100_000, "legacy_x1000".into()));
        assert_eq!(rate(2), (0, "legacy_invalid".into()));
        assert_eq!(rate(3), (0, "legacy_invalid".into()));
        assert_eq!(rate(4), (9_223_372_036_854_700_000, "legacy_x1000".into()));
        assert_eq!(rate(5), (0, "legacy_invalid".into()));
        assert_eq!(rate(6), (0, "legacy_invalid".into()));
        // UPPER(code) = CNY 即使 id 非 0 也按基准币回填
        assert_eq!(rate(7), (100_000_000, "base".into()));
        let cny_symbol: (String, i64) = conn
            .query_row(
                "SELECT symbol, decimals_unknown FROM currencies WHERE id = 7",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(cny_symbol, ("¥".to_string(), 0));

        let detail = |id: i64| -> (i64, String, i64) {
            conn.query_row(
                "SELECT currency_rate_e8, currency_rate_source, currency_rate_est
                 FROM details WHERE id = ?1",
                [id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap()
        };
        assert_eq!(
            detail(1),
            (100_000_000, "identity".to_string(), 0),
            "currency_id=0 恒为 identity，忽略旧汇率"
        );
        assert_eq!(detail(2), (100_000, "legacy_x1000".into(), 1));
        assert_eq!(detail(3), (0, "legacy_invalid".into(), 1));
        assert_eq!(detail(4), (0, "legacy_invalid".into(), 1));
        assert_eq!(
            detail(5),
            (9_223_372_036_854_700_000, "legacy_x1000".into(), 1)
        );
        assert_eq!(detail(6), (0, "legacy_invalid".into(), 1));
    }

    #[test]
    fn v10_to_v11_audit_predicate_matrix() {
        let conn = make_v10();
        conn.execute_batch(
            "INSERT INTO currencies(id, code, name, rate_x1000) VALUES
                (0, 'CNY', '人民币', 1000),
                (1, 'USD', '美元', 7250),
                (2, 'EUR', '欧元', 0),
                (3, 'GBP', '英镑', 8000);
             INSERT INTO books(id, name, currency_id) VALUES
                (1, 'cny-clean', 0),
                (2, 'cny-foreign-detail', 0),
                (3, 'legacy-non-rmb', 1),
                (4, 'cny-account-mismatch', 0),
                (5, 'cny-soft-deleted-foreign', 0),
                (6, 'cny-legacy-invalid-currency', 0),
                (7, 'cny-decimals-unknown', 0);
             INSERT INTO accounts(id, book_id, name, currency_id) VALUES
                (1, 1, 'a1', 0),
                (2, 2, 'a2', 0),
                (3, 3, 'a3', 1),
                (4, 4, 'a4', 1),
                (5, 5, 'a5', 0),
                (6, 6, 'a6', 0),
                (7, 7, 'a7', 0);
             INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents,
                                 currency_id, currency_rate_x1000, deleted)
             VALUES (1, 1, 0, 1000, 100, 0, 1000, 0),
                    (2, 2, 0, 1000, 100, 1, 7250, 0),
                    (3, 3, 0, 1000, 100, 1, 7250, 0),
                    (4, 4, 0, 1000, 100, 0, 1000, 0),
                    (5, 5, 0, 1000, 100, 1, 7250, 1),
                    (6, 6, 0, 1000, 100, 2, 0, 0),
                    (7, 7, 0, 1000, 100, 3, 8000, 0);",
        )
        .unwrap();
        migrate(&conn).unwrap();

        let audit = |id: i64| -> i64 {
            conn.query_row(
                "SELECT currency_audit FROM books WHERE id = ?1",
                [id],
                |r| r.get(0),
            )
            .unwrap()
        };
        assert_eq!(audit(1), 0, "CNY 无外币明细 audit=0");
        assert_eq!(audit(2), 1, "CNY 有外币明细 audit=1（仍可按 CNY 规则写）");
        assert_eq!(audit(3), 1, "旧非 RMB 账本 audit=1 只读");
        assert_eq!(audit(4), 1, "账户币种与账本不一致 audit=1");
        assert_eq!(audit(5), 1, "软删外币明细也计入审计");
        assert_eq!(
            audit(6),
            1,
            "引用 c.rate_source='legacy_invalid' 与明细 legacy_invalid 时 audit=1"
        );
        assert_eq!(audit(7), 1, "引用 currencies.decimals_unknown=1 时 audit=1");

        // 只读谓词：仅「非 0 书币种 && audit=1」不可写；CNY audit=1 可写。
        let read_only = |id: i64| -> bool {
            let (cid, a): (i64, i64) = conn
                .query_row(
                    "SELECT currency_id, currency_audit FROM books WHERE id = ?1",
                    [id],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .unwrap();
            cid != 0 && a == 1
        };
        assert!(!read_only(2), "CNY 账本即使 audit=1 也可写");
        assert!(read_only(3), "旧非 RMB audit=1 只读");

        // 迁移后新建的非 RMB 账本默认 audit=0，可按书币种写。
        conn.execute(
            "INSERT INTO books(id, name, currency_id) VALUES (8, 'new-usd', 1)",
            [],
        )
        .unwrap();
        assert_eq!(audit(8), 0);
        assert!(!read_only(8));
    }

    #[test]
    fn v10_to_v11_preserves_amount_columns() {
        let conn = make_v10();
        conn.execute_batch(
            "INSERT INTO currencies(id, code, name, rate_x1000) VALUES
                (0, 'CNY', '人民币', 1000), (1, 'USD', '美元', 7250);
             INSERT INTO books(id, name, currency_id) VALUES (1, 'b', 0);
             INSERT INTO accounts(id, book_id, name, balance_cents, opening_balance_cents)
                VALUES (1, 1, 'a', 50000, 40000);
             INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents,
                                 currency_id, currency_amount_cents, currency_rate_x1000, deleted)
             VALUES (1, 1, 0, 1000, 12345, 0, NULL, 1000, 0),
                    (2, 1, 0, 2000, 6789, 1, 1000, 6500, 0),
                    (3, 1, 0, 3000, 555, 1, 80, 6800, 1);",
        )
        .unwrap();
        type LegacyRow = (i64, i64, Option<i64>, i64, i64, i64, i64);
        let snapshot = |conn: &Connection| -> Vec<LegacyRow> {
            let mut stmt = conn
                .prepare(
                    "SELECT id, amount_cents, currency_amount_cents, currency_id,
                            currency_rate_x1000, deleted, from_src FROM details ORDER BY id",
                )
                .unwrap();
            stmt.query_map([], |r| {
                Ok((
                    r.get(0)?,
                    r.get(1)?,
                    r.get(2)?,
                    r.get(3)?,
                    r.get(4)?,
                    r.get(5)?,
                    r.get(6)?,
                ))
            })
            .unwrap()
            .map(|r| r.unwrap())
            .collect()
        };
        let before: Vec<LegacyRow> = snapshot(&conn);
        let before_account: (i64, i64) = conn
            .query_row(
                "SELECT balance_cents, opening_balance_cents FROM accounts WHERE id = 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();

        migrate(&conn).unwrap();

        let after: Vec<LegacyRow> = snapshot(&conn);
        assert_eq!(after, before, "v12 不得改写既有金额/币种/汇率/软删列");
        let after_account: (i64, i64) = conn
            .query_row(
                "SELECT balance_cents, opening_balance_cents FROM accounts WHERE id = 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        // 夹具明细未挂账户；v12 按明细重算余额后回到期初。
        assert_eq!(after_account, (before_account.1, before_account.1));
    }

    #[test]
    fn fresh_v12_schema_matches_expected_columns() {
        let conn = crate::open_memory().unwrap();
        assert_eq!(SCHEMA_VERSION, 13);

        let cols = |table: &str| -> Vec<String> {
            let mut stmt = conn
                .prepare(&format!("SELECT name FROM pragma_table_info('{table}')"))
                .unwrap();
            stmt.query_map([], |r| r.get::<_, String>(0))
                .unwrap()
                .map(|r| r.unwrap())
                .collect()
        };
        for c in [
            "symbol",
            "decimals",
            "decimals_unknown",
            "rate_e8",
            "rate_source",
            "rate_date",
            "rate_updated_ms",
        ] {
            assert!(
                cols("currencies").iter().any(|x| x == c),
                "缺 currencies.{c}"
            );
        }
        for c in [
            "currency_rate_e8",
            "currency_rate_date",
            "currency_rate_source",
            "currency_rate_est",
        ] {
            assert!(cols("details").iter().any(|x| x == c), "缺 details.{c}");
        }
        for c in ["currency_audit", "currency_audit_ms"] {
            assert!(cols("books").iter().any(|x| x == c), "缺 books.{c}");
        }
        assert_eq!(
            cols("exchange_rates"),
            vec![
                "rate_date",
                "base_code",
                "quote_code",
                "rate_e8",
                "source",
                "fetched_ms"
            ]
        );
        let er_sql: String = conn
            .query_row(
                "SELECT sql FROM sqlite_master WHERE type='table' AND name='exchange_rates'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert!(er_sql.contains("PRIMARY KEY (base_code, quote_code, rate_date, source)"));
        assert!(er_sql.contains("CHECK (rate_e8 > 0)"));
        assert!(er_sql.contains("CHECK (source IN ('frankfurter', 'ecb'))"));

        let idx: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master
                 WHERE type='index' AND name IN ('idx_books_currency_audit', 'idx_details_currency')",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(idx, 2);
        let audit_idx_sql: String = conn
            .query_row(
                "SELECT sql FROM sqlite_master
                 WHERE type='index' AND name='idx_books_currency_audit'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert!(audit_idx_sql.to_lowercase().contains("where"));
        assert!(audit_idx_sql.contains("currency_audit = 1"));

        // CHECK 约束生效
        assert!(conn
            .execute(
                "INSERT INTO currencies(code, name, decimals) VALUES ('TST', 't', 1)",
                [],
            )
            .is_err());
        assert!(conn
            .execute(
                "INSERT INTO currencies(code, name, decimals_unknown) VALUES ('TST', 't', 2)",
                [],
            )
            .is_err());
        conn.execute(
            "INSERT OR IGNORE INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币')",
            [],
        )
        .unwrap();
        conn.execute("INSERT INTO books(id, name) VALUES (99, 'x')", [])
            .unwrap();
        assert!(conn
            .execute("UPDATE books SET currency_audit = 3 WHERE id = 99", [])
            .is_err());
        for v in [0, 1, 2] {
            conn.execute("UPDATE books SET currency_audit = ?1 WHERE id = 99", [v])
                .unwrap();
        }
        assert!(conn
            .execute(
                "INSERT INTO exchange_rates(rate_date, base_code, quote_code, rate_e8, source)
                 VALUES ('2026-12-15', 'CNY', 'USD', 0, 'frankfurter')",
                [],
            )
            .is_err());
        assert!(conn
            .execute(
                "INSERT INTO exchange_rates(rate_date, base_code, quote_code, rate_e8, source)
                 VALUES ('2026-12-15', 'CNY', 'USD', 100, 'manual')",
                [],
            )
            .is_err());
        conn.execute(
            "INSERT INTO exchange_rates(rate_date, base_code, quote_code, rate_e8, source)
             VALUES ('2026-12-15', 'CNY', 'USD', 100, 'frankfurter')",
            [],
        )
        .unwrap();
    }

    #[test]
    fn v11_upgrade_notice_only_for_existing_books() {
        // 空库升级不写升级提示
        let empty = make_v10();
        migrate(&empty).unwrap();
        assert_eq!(
            scalar_i64(
                &empty,
                "SELECT COUNT(*) FROM configs WHERE key = 'mc_v11_upgrade_notice'"
            ),
            0
        );

        // 已有账本的库升级写一次性提示
        let with_book = make_v10();
        with_book
            .execute_batch(
                "INSERT INTO currencies(id, code, name) VALUES (0, 'CNY', '人民币');
                 INSERT INTO books(id, name) VALUES (1, 'b');",
            )
            .unwrap();
        migrate(&with_book).unwrap();
        let notice: String = with_book
            .query_row(
                "SELECT value FROM configs WHERE key = 'mc_v11_upgrade_notice'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(notice, "1");
        migrate(&with_book).unwrap();
        assert_eq!(
            scalar_i64(
                &with_book,
                "SELECT COUNT(*) FROM configs WHERE key = 'mc_v11_upgrade_notice'"
            ),
            1,
            "重复迁移不得重复写提示"
        );
    }

    #[test]
    fn migrate_twice_is_idempotent() {
        let unique = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let path =
            std::env::temp_dir().join(format!("rstar-v11-open-{}-{unique}.db", std::process::id()));
        {
            let conn = Connection::open(&path).unwrap();
            crate::apply_pragmas(&conn, false).unwrap();
            migrate_to(&conn, 10).unwrap();
            conn.execute_batch(
                "INSERT INTO currencies(id, code, name, rate_x1000) VALUES
                    (0, 'CNY', '人民币', 1000), (1, 'USD', '美元', 7250);
                 INSERT INTO books(id, name, currency_id) VALUES (1, 'b', 0);
                 INSERT INTO details(book_id, detail_type, time_ms, amount_cents,
                                     currency_id, currency_rate_x1000)
                 VALUES (1, 0, 1000, 500, 1, 7250);",
            )
            .unwrap();
        }
        // 安全 open 对 v10 拒绝且不改写；显式迁移后到 v12
        let err = crate::open(&path).unwrap_err().to_string();
        assert!(err.contains("MIGRATION_ERR:pending:"), "{err}");
        let conn = crate::open_confirmed_migration(&path).unwrap();
        migrate(&conn).unwrap();
        assert_eq!(current_version(&conn).unwrap(), SCHEMA_VERSION);
        assert_eq!(scalar_i64(&conn, "SELECT COUNT(*) FROM details"), 1);
        assert_eq!(
            scalar_i64(&conn, "SELECT rate_e8 FROM currencies WHERE id = 1"),
            725_000_000
        );
        migrate(&conn).unwrap();
        migrate(&conn).unwrap();
        drop(conn);
        // 第二次 open：版本/数据/升级提示都不重复
        let conn = crate::testutil::test_open(&path).unwrap();
        assert_eq!(current_version(&conn).unwrap(), SCHEMA_VERSION);
        assert_eq!(scalar_i64(&conn, "SELECT COUNT(*) FROM details"), 1);
        assert_eq!(
            scalar_i64(
                &conn,
                "SELECT COUNT(*) FROM configs WHERE key = 'mc_v11_upgrade_notice'"
            ),
            1
        );
        assert_eq!(
            scalar_i64(&conn, "SELECT currency_rate_e8 FROM details WHERE id = 1"),
            725_000_000
        );
        drop(conn);
        for suffix in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", path.display()));
        }
    }

    #[test]
    fn photo_supplement_schema_is_idempotent_with_fks_and_indexes() {
        let conn = crate::open_memory().unwrap();
        crate::seed::seed_default_data(&conn).unwrap();
        migrate(&conn).unwrap();
        assert_eq!(current_version(&conn).unwrap(), SCHEMA_VERSION);

        let tables: Vec<String> = {
            let mut stmt = conn
                .prepare(
                    "SELECT name FROM sqlite_master WHERE type = 'table'
                     AND name IN ('photo_supplement_ops', 'photo_supplement_items')
                     ORDER BY name",
                )
                .unwrap();
            stmt.query_map([], |row| row.get(0))
                .unwrap()
                .map(Result::unwrap)
                .collect()
        };
        assert_eq!(
            tables,
            vec!["photo_supplement_items", "photo_supplement_ops"]
        );
        let indexes: Vec<String> = {
            let mut stmt = conn
                .prepare(
                    "SELECT name FROM sqlite_master WHERE type = 'index'
                     AND name LIKE 'idx_photo_supplement_%' ORDER BY name",
                )
                .unwrap();
            stmt.query_map([], |row| row.get(0))
                .unwrap()
                .map(Result::unwrap)
                .collect()
        };
        assert_eq!(
            indexes,
            vec![
                "idx_photo_supplement_items_detail",
                "idx_photo_supplement_items_supplement",
                "idx_photo_supplement_ops_batch",
            ]
        );
        // 幂等重跑不推进版本、不报错。
        migrate(&conn).unwrap();
        ensure_photo_supplement_schema(&conn).unwrap();
        assert_eq!(current_version(&conn).unwrap(), 13);

        // 外键声明与 ON DELETE CASCADE。
        let fk_rows = |table: &str| -> Vec<(String, String)> {
            let sql = format!(
                "SELECT \"table\", on_delete FROM pragma_foreign_key_list('{table}') ORDER BY seq"
            );
            let mut stmt = conn.prepare(&sql).unwrap();
            stmt.query_map([], |row| Ok((row.get(0)?, row.get(1)?)))
                .unwrap()
                .map(Result::unwrap)
                .collect()
        };
        let mut ops_fks = fk_rows("photo_supplement_ops");
        ops_fks.sort();
        assert_eq!(
            ops_fks,
            vec![
                ("books".to_string(), "CASCADE".to_string()),
                ("import_batches".to_string(), "CASCADE".to_string()),
            ]
        );
        let mut item_fks = fk_rows("photo_supplement_items");
        item_fks.sort();
        assert_eq!(
            item_fks,
            vec![
                ("details".to_string(), "CASCADE".to_string()),
                ("photo_supplement_ops".to_string(), "CASCADE".to_string()),
            ]
        );

        // 父行物理删除级联清理从属记录；软删/撤销不触发级联（由业务只改业务列）。
        assert_eq!(scalar_i64(&conn, "PRAGMA foreign_keys"), 1);
        conn.execute(
            "INSERT INTO import_batches(book_id, source, file_name, created_ms, total, imported, skipped, status, deleted)
             VALUES (1, 'csv', 'base.csv', 1, 1, 1, 0, 1, 0)",
            [],
        )
        .unwrap();
        let batch_id = conn.last_insert_rowid();
        conn.execute(
            "INSERT INTO details(book_id, detail_type, from_src, time_ms, amount_cents, currency_id, currency_rate_x1000, last_update_ms)
             VALUES (1, 0, 4, 1, 100, 0, 1000, 1)",
            [],
        )
        .unwrap();
        let detail_id = conn.last_insert_rowid();
        conn.execute(
            "INSERT INTO photo_supplement_ops(batch_id, book_id, created_at_ms, affected_rows, source_file_name)
             VALUES (?1, 1, 1000, 1, 'x.zip')",
            [batch_id],
        )
        .unwrap();
        let op_id = conn.last_insert_rowid();
        conn.execute(
            "INSERT INTO photo_supplement_items(supplement_id, detail_id, photo_key)
             VALUES (?1, ?2, 'book_1/import_a.jpg')",
            rusqlite::params![op_id, detail_id],
        )
        .unwrap();
        conn.execute("DELETE FROM photo_supplement_ops WHERE id = ?1", [op_id])
            .unwrap();
        assert_eq!(
            scalar_i64(&conn, "SELECT COUNT(*) FROM photo_supplement_items"),
            0
        );

        // 已在 v13 的旧库：缺表时 migrate() 也幂等补齐且不推进版本。
        conn.execute_batch(
            "DROP TABLE photo_supplement_items;
             DROP TABLE photo_supplement_ops;",
        )
        .unwrap();
        assert_eq!(
            scalar_i64(
                &conn,
                "SELECT COUNT(*) FROM sqlite_master WHERE name LIKE 'photo_supplement_%'"
            ),
            0
        );
        migrate(&conn).unwrap();
        assert_eq!(current_version(&conn).unwrap(), 13);
        assert_eq!(
            scalar_i64(
                &conn,
                "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table'
                 AND name IN ('photo_supplement_ops', 'photo_supplement_items')"
            ),
            2
        );
    }
}
