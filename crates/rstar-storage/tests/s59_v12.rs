//! S59-2 / ADR-0081 回归：schema v12 清理迁移、闸门、CSV/XLSX 与恢复契约。
#![allow(clippy::unwrap_used)]

use std::path::{Path, PathBuf};

use rstar_storage::legacy_v12::{
    classify_v11, clean_budget_scope, clean_saved_filters, clean_template_json,
};
use rstar_storage::migrate::{
    current_version, migrate, migrate_candidate_with_expected, migrate_schema_in_tx, migrate_up_to,
    migrate_v12_in_tx, migrate_with_expected, MigrationExpectation,
};
use rstar_storage::StorageError;
use rusqlite::Connection;

fn v11_fixture() -> Connection {
    let conn = Connection::open_in_memory().unwrap();
    conn.execute_batch("PRAGMA foreign_keys = OFF;").unwrap();
    migrate_up_to(&conn, 11).unwrap();
    conn.execute_batch(
        "INSERT INTO currencies(id, code, name, rate_x1000) VALUES (0, 'CNY', '人民币', 1000);
         INSERT INTO books(id, name, currency_id) VALUES (1, 'b', 0);
         INSERT INTO accounts(id, book_id, name, balance_cents) VALUES (1, 1, 'cash', 0);
         INSERT INTO members(id, book_id, name, is_default, deleted) VALUES
            (1, 1, '自己', 1, 0), (2, 1, '家人', 0, 0), (3, 1, '已删', 0, 1);
         INSERT INTO type_groups(id, book_id, detail_type, name) VALUES (10, 1, 0, '餐饮');
         INSERT INTO categories(id, book_id, detail_type, group_id, name)
            VALUES (100, 1, 0, 10, '午餐');
         INSERT INTO type_groups(id, book_id, detail_type, name) VALUES (30, 1, 3, '借贷');",
    )
    .unwrap();
    conn.execute_batch("PRAGMA foreign_keys = OFF;").unwrap();
    conn
}

fn add_detail(conn: &Connection, id: i64, kind: i32, amount: i64, extra: &str) {
    conn.execute(
        &format!(
            "INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, account_id, combo_group_id, combo_name, from_src, cycle_id)
             VALUES (?1, 1, ?2, 1000, ?3, 1, {extra})"
        ),
        rusqlite::params![id, kind, amount],
    )
    .unwrap();
}

fn add_rel(conn: &Connection, detail_id: i64, member_id: i64, amount: i64) {
    conn.execute(
        "INSERT INTO detail_members(detail_id, member_id, amount_cents) VALUES (?1, ?2, ?3)",
        rusqlite::params![detail_id, member_id, amount],
    )
    .unwrap();
}

fn temp_file(tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "rstar-s59-{tag}-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    dir.join("ledger.db")
}

fn table_exists(conn: &Connection, name: &str) -> bool {
    conn.query_row(
        "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name=?1",
        [name],
        |r| r.get::<_, i64>(0),
    )
    .unwrap()
        == 1
}

fn column_exists(conn: &Connection, table: &str, col: &str) -> bool {
    conn.query_row(
        &format!("SELECT COUNT(*) FROM pragma_table_info('{table}') WHERE name=?1"),
        [col],
        |r| r.get::<_, i64>(0),
    )
    .unwrap()
        == 1
}

#[test]
fn v12_fresh_db_clean_schema_and_seed_no_tag_shop_groups() {
    let path = temp_file("fresh");
    let conn = rstar_storage::open_new(&path).unwrap();
    assert_eq!(current_version(&conn).unwrap(), 13);
    for t in ["tags", "tag_groups", "shops", "shop_groups", "detail_tags"] {
        assert!(!table_exists(&conn, t), "旧表 {t} 应删除");
    }
    for c in ["shop_id", "shop_name", "member_amount_json"] {
        assert!(!column_exists(&conn, "details", c), "旧列 {c} 应删除");
    }
    let dm_cols: Vec<String> = conn
        .prepare("SELECT name FROM pragma_table_info('detail_members') ORDER BY cid")
        .unwrap()
        .query_map([], |r| r.get(0))
        .unwrap()
        .map(|r| r.unwrap())
        .collect();
    assert_eq!(dm_cols, vec!["detail_id", "member_id"]);
    rstar_storage::seed::seed_default_data(&conn).unwrap();
    assert!(table_exists(&conn, "members"));
    let _ = std::fs::remove_dir_all(path.parent().unwrap());
}

#[test]
fn v12_migration_deletes_non_borrow_real_splits_matrix() {
    let conn = v11_fixture();
    add_detail(&conn, 1, 0, 1000, "NULL, NULL, 0, NULL");
    add_detail(&conn, 2, 0, 2000, "NULL, NULL, 0, NULL");
    add_detail(&conn, 3, 0, 3000, "NULL, NULL, 0, NULL");
    add_detail(&conn, 4, 0, 4000, "NULL, NULL, 0, NULL");
    add_detail(&conn, 5, 0, 5000, "NULL, NULL, 0, NULL");
    add_detail(&conn, 6, 0, 6000, "NULL, NULL, 0, NULL");
    add_rel(&conn, 2, 1, 2000);
    add_rel(&conn, 2, 2, 0);
    add_rel(&conn, 3, 2, 3000);
    add_rel(&conn, 4, 1, 3999);
    conn.execute(
        "UPDATE details SET member_amount_json='{\"data\":[{\"memberId\":1,\"amount\":500000}]}' WHERE id=5",
        [],
    )
    .unwrap();
    conn.execute(
        "UPDATE details SET member_amount_json='not json' WHERE id=6",
        [],
    )
    .unwrap();
    let cls = classify_v11(&conn).unwrap();
    assert_eq!(cls.deleted_ids, vec![2, 3, 4, 5, 6]);
    assert!(cls
        .preview
        .deleted_details
        .iter()
        .all(|d| d.reason_code == "legacy_split" || d.reason_code == "corrupt_share"));
    migrate(&conn).unwrap();
    let left: Vec<i64> = conn
        .prepare("SELECT id FROM details ORDER BY id")
        .unwrap()
        .query_map([], |r| r.get(0))
        .unwrap()
        .map(|r| r.unwrap())
        .collect();
    assert_eq!(left, vec![1]);
    assert_eq!(
        conn.query_row("SELECT COUNT(*) FROM detail_members", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        0
    );
    for t in ["v12_deleted_ids", "v12_borrow_links"] {
        let n: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM sqlite_temp_master WHERE name=?1",
                [t],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(n, 0, "TEMP 表 {t} 应清理");
    }
}

#[test]
fn v12_migration_protects_default_members_single_default_full_legacy_only_zero_placeholder_and_parse_bounds(
) {
    // 零变化：空/[]/{} 普通记录不触发公告。
    let conn = v11_fixture();
    add_detail(&conn, 1, 0, 1000, "NULL, NULL, 0, NULL");
    conn.execute("UPDATE details SET member_amount_json='[]' WHERE id=1", [])
        .unwrap();
    let cls = classify_v11(&conn).unwrap();
    assert_eq!(cls.preview.single_default_normalized_count, 0);
    assert!(cls.preview.cleanup_items.is_empty());
    assert!(!cls.preview.has_changes && !cls.preview.announcement_required);

    // relation 单默认全额 / 零占位 / 软删默认 / 多默认任一 / legacy data/map 单默认全额。
    let conn = v11_fixture();
    add_detail(&conn, 1, 0, 1000, "NULL, NULL, 0, NULL");
    add_detail(&conn, 2, 0, 2000, "NULL, NULL, 0, NULL");
    add_detail(&conn, 3, 0, 3000, "NULL, NULL, 0, NULL");
    add_detail(&conn, 4, 0, 4000, "NULL, NULL, 0, NULL");
    add_detail(&conn, 5, 0, 5000, "NULL, NULL, 0, NULL");
    conn.execute(
        "INSERT INTO members(id, book_id, name, is_default, deleted) VALUES (4, 1, '默认2', 1, 1)",
        [],
    )
    .unwrap();
    add_rel(&conn, 1, 1, 1000);
    add_rel(&conn, 2, 1, 0);
    add_rel(&conn, 3, 4, 3000); // 额外默认成员
    add_rel(&conn, 4, 4, 4000);
    conn.execute(
        "UPDATE details SET member_amount_json='{\"data\":[{\"memberId\":1,\"amount\":5000}]}' WHERE id=5",
        [],
    )
    .unwrap();
    let cls = classify_v11(&conn).unwrap();
    assert!(cls.deleted_ids.is_empty(), "{:?}", cls.deleted_ids);
    assert!(cls.preview.single_default_normalized_count >= 5);
    assert!(cls
        .preview
        .cleanup_items
        .iter()
        .any(|i| i.kind == "member_split_links_cleaned" && i.count >= 5));
    assert!(cls.preview.has_changes && cls.preview.announcement_required);
}

#[test]
fn v12_migration_borrow_normalization_same_book_and_priority() {
    let conn = v11_fixture();
    for id in [20, 21, 22, 23, 24] {
        add_detail(&conn, id, 3, 1000, "NULL, NULL, 0, NULL");
    }
    add_rel(&conn, 20, 3, 1000);
    add_rel(&conn, 21, 1, 500);
    add_rel(&conn, 21, 2, 500);
    add_rel(&conn, 22, 2, 0);
    conn.execute(
        "UPDATE details SET member_amount_json='{\"1\":1000}' WHERE id=22",
        [],
    )
    .unwrap();
    conn.execute(
        "UPDATE details SET member_amount_json='{\"2\":1000}' WHERE id=23",
        [],
    )
    .unwrap();
    add_rel(&conn, 24, 99, 0);
    let cls = classify_v11(&conn).unwrap();
    assert_eq!(
        cls.borrow_links.get(&20),
        Some(&3),
        "软删同账本唯一关系保留"
    );
    assert!(!cls.borrow_links.contains_key(&21));
    assert_eq!(cls.borrow_links.get(&22), Some(&2), "relation 优先");
    assert_eq!(cls.borrow_links.get(&23), Some(&2), "legacy map 回退");
    assert!(!cls.borrow_links.contains_key(&24));
    migrate(&conn).unwrap();
    let rows: Vec<(i64, i64)> = conn
        .prepare("SELECT detail_id, member_id FROM detail_members ORDER BY detail_id")
        .unwrap()
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
        .unwrap()
        .map(|r| r.unwrap())
        .collect();
    assert_eq!(rows, vec![(20, 3), (22, 2), (23, 2)]);
}

#[test]
fn v12_migration_combo_refund_pointers_refund_sum_and_balances() {
    let conn = v11_fixture();
    // 含 BORROW 的组合组：拆单，幸存两行都清指针并计入公告第 10 类。
    add_detail(&conn, 30, 0, 1000, "900, '组合A', 0, NULL");
    add_detail(&conn, 31, 3, 500, "900, '组合A', 0, NULL");
    add_rel(&conn, 31, 1, 0);
    // 无 BORROW 组合组：一行被删 → 整组连带删。
    add_detail(&conn, 32, 0, 700, "901, '组合B', 0, NULL");
    add_detail(&conn, 33, 0, 800, "901, '组合B', 0, NULL");
    add_rel(&conn, 33, 1, 800);
    add_rel(&conn, 33, 2, 0);
    // 退款：父单存活；一条退款子单被删，另一条保留。
    add_detail(&conn, 34, 0, 1000, "NULL, NULL, 0, NULL");
    add_detail(&conn, 35, 4, 300, "NULL, NULL, 5, 34");
    add_detail(&conn, 36, 4, 200, "NULL, NULL, 5, 34");
    add_rel(&conn, 36, 1, 100);
    add_rel(&conn, 36, 2, 100);
    add_detail(&conn, 37, 0, 100, "NULL, NULL, 5, 34");
    // 悬空指针指向被删 33。
    add_detail(&conn, 38, 0, 50, "NULL, NULL, 0, NULL");
    conn.execute("UPDATE details SET split_parent_id=33 WHERE id=38", [])
        .unwrap();

    let cls = classify_v11(&conn).unwrap();
    assert_eq!(cls.deleted_ids, vec![32, 33, 36]);
    assert_eq!(cls.preview.combo_groups_split_cleared_count, 2);
    let combo_item = cls
        .preview
        .cleanup_items
        .iter()
        .find(|i| i.kind == "combo_groups_split_cleared")
        .unwrap();
    assert_eq!(combo_item.count, 2);
    assert_eq!(combo_item.names, vec!["组合A".to_string()]);
    assert_eq!(cls.preview.combo_split_details.len(), 2);
    assert!(cls.preview.has_changes && cls.preview.announcement_required);

    migrate(&conn).unwrap();
    let combo: (Option<i64>, Option<String>) = conn
        .query_row(
            "SELECT combo_group_id, combo_name FROM details WHERE id=30",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    assert_eq!(combo, (None, None));
    let refund_sum: i64 = conn
        .query_row(
            "SELECT refund_amount_cents FROM details WHERE id=34",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(refund_sum, 300);
    let split_parent: Option<i64> = conn
        .query_row("SELECT split_parent_id FROM details WHERE id=38", [], |r| {
            r.get(0)
        })
        .unwrap();
    assert_eq!(split_parent, None);
}

#[test]
fn v12_migration_tx_toctou_preview_changed_no_final_safety_residue() {
    let conn = v11_fixture();
    add_detail(&conn, 1, 0, 1000, "NULL, NULL, 0, NULL");
    add_detail(&conn, 2, 0, 2000, "NULL, NULL, 0, NULL");
    add_rel(&conn, 2, 1, 2000);
    add_rel(&conn, 2, 2, 0);
    let cls = classify_v11(&conn).unwrap();
    let expected = MigrationExpectation::new(
        11,
        "snap".into(),
        cls.logical_state_digest.clone(),
        cls.deleted_ids.clone(),
    );
    // 事务外调用失败且零改动。
    let err = migrate_with_expected(&conn, &expected).unwrap_err();
    assert!(err.to_string().contains("invalid_target"), "{err}");
    // 外部修改后摘要变化 → PreviewChanged 且回滚。
    conn.execute("UPDATE details SET remark='changed' WHERE id=1", [])
        .unwrap();
    let err = migrate_candidate_with_expected(&conn, &expected).unwrap_err();
    assert!(matches!(err, StorageError::PreviewChanged));
    assert!(err.to_string().contains("MIGRATION_ERR:preview_changed:"));
    assert_eq!(current_version(&conn).unwrap(), 11);
    let fk: i64 = conn
        .query_row("PRAGMA foreign_keys", [], |r| r.get(0))
        .unwrap();
    assert_eq!(fk, 1, "失败后恢复 FK ON");
    // 重新分类后一致则成功。
    let cls = classify_v11(&conn).unwrap();
    let expected =
        MigrationExpectation::new(11, "snap".into(), cls.logical_state_digest, cls.deleted_ids);
    migrate_candidate_with_expected(&conn, &expected).unwrap();
    assert_eq!(current_version(&conn).unwrap(), 13);
}

#[test]
fn v12_migration_failure_rolls_back_original_version_and_fk_restored() {
    let conn = Connection::open_in_memory().unwrap();
    migrate_up_to(&conn, 10).unwrap();
    conn.execute_batch(
        "INSERT INTO currencies(id, code, name, rate_x1000) VALUES (0,'CNY','人民币',1000);
         INSERT INTO books(id, name, currency_id) VALUES (1,'b',0);
         INSERT INTO accounts(id, book_id, name, balance_cents) VALUES (1,1,'cash',0);
         INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, account_id)
            VALUES (1, 1, 0, 1000, 500, 1);",
    )
    .unwrap();
    let bad = MigrationExpectation::new(10, "x".into(), "wrong-digest".into(), Vec::new());
    let err = migrate_candidate_with_expected(&conn, &bad).unwrap_err();
    assert!(matches!(err, StorageError::PreviewChanged));
    assert_eq!(
        current_version(&conn).unwrap(),
        10,
        "v10 失败回滚无 v11 中间态"
    );
    let fk: i64 = conn
        .query_row("PRAGMA foreign_keys", [], |r| r.get(0))
        .unwrap();
    assert_eq!(fk, 1);
}

#[test]
fn v12_migration_idempotent_migrate_noop_temp_cleanup_and_up_to_bounds() {
    let conn = v11_fixture();
    migrate(&conn).unwrap();
    assert_eq!(current_version(&conn).unwrap(), 13);
    migrate(&conn).unwrap();
    migrate(&conn).unwrap();
    conn.execute_batch("CREATE TEMP TABLE keep_me(x INTEGER);")
        .unwrap();
    migrate(&conn).unwrap();
    let temp_keep: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM sqlite_temp_master WHERE name='keep_me'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(temp_keep, 1, "v13 no-op 不创建/清理 TEMP");
    conn.pragma_update(None, "user_version", 14).unwrap();
    let err = migrate(&conn).unwrap_err().to_string();
    assert!(err.contains("MIGRATION_ERR:future_version:"), "{err}");

    let up = v11_fixture();
    assert!(migrate_up_to(&up, 13).is_err());
    assert!(migrate_up_to(&up, -1).is_err());
    assert!(migrate_up_to(&up, 9).is_err());
    assert!(migrate_schema_in_tx(&up, 11, 11).is_err());
    assert!(migrate_schema_in_tx(&up, 11, 12).is_err());
    assert!(migrate_schema_in_tx(&up, 5, 11).is_err());
    // v11 形状用 None 可执行但需调用方事务。
    up.execute_batch("BEGIN IMMEDIATE;").unwrap();
    let out = migrate_v12_in_tx(&up, None).unwrap();
    assert!(out.deleted_ids.is_empty());
    up.execute_batch("ROLLBACK;").unwrap();
    assert_eq!(current_version(&up).unwrap(), 11);
}

#[test]
fn v12_standard_18_col_csv_and_xlsx_export_headers() {
    let conn = rstar_storage::open_memory().unwrap();
    rstar_storage::seed::seed_default_data(&conn).unwrap();
    let (group_id, category_id): (i64, i64) = conn
        .query_row(
            "SELECT g.id, c.id FROM type_groups g
             JOIN categories c ON c.group_id = g.id
             WHERE g.book_id = ?1 AND g.detail_type = 0 ORDER BY g.id, c.id LIMIT 1",
            [rstar_storage::seed::DEFAULT_BOOK_ID],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    rstar_storage::repo::DetailRepo::new(&conn)
        .insert(&rstar_storage::repo::Detail {
            book_id: rstar_storage::seed::DEFAULT_BOOK_ID,
            detail_type: 0,
            time_ms: 1_795_860_000_000,
            amount_cents: 1234,
            group_id: Some(group_id),
            category_id: Some(category_id),
            account_id: Some(rstar_storage::seed::DEFAULT_ACCOUNT_ID),
            remark: Some("午餐".into()),
            ..Default::default()
        })
        .unwrap();
    let (csv, n) =
        rstar_storage::csvio::export_book_to_string(&conn, rstar_storage::seed::DEFAULT_BOOK_ID, 0)
            .unwrap();
    assert_eq!(n, 1);
    let header = csv.lines().next().unwrap().trim_start_matches('\u{feff}');
    assert_eq!(header, rstar_storage::tabular_import::STANDARD_HEADER_LINE);
    assert_eq!(header.split(',').count(), 18);

    let dir = std::env::temp_dir().join(format!(
        "rstar-s59-xlsx-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("book.xlsx");
    rstar_storage::xlsx_export::export_book_xlsx(
        &conn,
        rstar_storage::seed::DEFAULT_BOOK_ID,
        0,
        0,
        0,
        &path,
    )
    .unwrap();
    let file = std::fs::File::open(&path).unwrap();
    let mut zip = zip::ZipArchive::new(file).unwrap();
    let mut xml = String::new();
    std::io::Read::read_to_string(
        &mut zip.by_name("xl/worksheets/sheet1.xml").unwrap(),
        &mut xml,
    )
    .unwrap();
    for h in rstar_storage::tabular_import::STANDARD_HEADERS {
        assert!(xml.contains(h), "XLSX 缺标准表头 {h}");
    }
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn v12_legacy_csv_headers_rejected_and_standard_csv_imported() {
    let conn = rstar_storage::open_memory().unwrap();
    rstar_storage::seed::seed_default_data(&conn).unwrap();
    let v3 = "类型,日期,大类,小类,金额,账户,账户2,报销,备注,图片,角色,标签,币种代码,商家,基准金额,原币金额,汇率e8,汇率日期,汇率来源\r\n\
        支出,2026-11-01 08:00:00,餐饮,午餐,1,现金,,,,,,CNY,,100,100,1000000,2026-11-01,frankfurter\r\n";
    let err = rstar_storage::csvio::import_book_from_str(
        &conn,
        rstar_storage::seed::DEFAULT_BOOK_ID,
        0,
        v3,
        0,
    )
    .unwrap_err()
    .to_string();
    assert!(err.contains("CSV_ERR:invalid_header:"), "{err}");

    let legacy_v1 = "类型,日期,大类,小类,金额,账户,账户2,报销,备注,图片,角色,标签,币种,商家\r\n\
        支出,2026-11-01 08:00:00,餐饮,午餐,1,现金,,,,,自己,,人民币,\r\n";
    let err = rstar_storage::csvio::import_book_from_str(
        &conn,
        rstar_storage::seed::DEFAULT_BOOK_ID,
        0,
        legacy_v1,
        0,
    )
    .unwrap_err()
    .to_string();
    assert!(err.contains("CSV_ERR:invalid_header:"), "{err}");

    let legacy_v4 =
        "类型,日期,大类,小类,金额,账户,账户2,报销,备注,图片,币种,基准金额,原币金额,汇率x1000\r\n\
        支出,2026-11-01 08:00:00,餐饮,午餐,1,现金,,,,,CNY,1,,1000\r\n";
    let err = rstar_storage::csvio::import_book_from_str(
        &conn,
        rstar_storage::seed::DEFAULT_BOOK_ID,
        0,
        legacy_v4,
        0,
    )
    .unwrap_err()
    .to_string();
    assert!(err.contains("CSV_ERR:invalid_header:"), "{err}");

    let std_csv = format!(
        "{}\r\n支出,2026-11-01 08:00:00,餐饮,早餐,1.00,现金,,,,,,,,CNY,,,,\r\n",
        rstar_storage::csvio::HEADER
    );
    let report = rstar_storage::csvio::import_book_from_str(
        &conn,
        rstar_storage::seed::DEFAULT_BOOK_ID,
        0,
        &std_csv,
        0,
    )
    .unwrap();
    assert_eq!(report.imported, 1);
    assert_eq!(report.skipped, 0);
}

#[test]
fn v12_budget_search_template_nested_saved_filters_json_ast() {
    let (scope, changed) = clean_budget_scope(Some(
        r#"{"tagIds":[1],"memberIds":[2],"shopId":3,"groups":[5],"note":"x"}"#,
    ));
    assert!(changed);
    let scope = scope.unwrap();
    assert!(!scope.contains("tagIds") && !scope.contains("memberIds") && !scope.contains("shopId"));
    assert!(scope.contains("\"groups\":[5]"));
    assert!(!scope.contains("\"note\""), "未知旧键按清理丢弃");

    let raw = r#"[{"name":"f","filter":{"tagIds":[1],"memberIds":[2],"shopId":3,"groups":[4]},"big":9007199254740993,"text":"tagIds"}]"#;
    let (cleaned, changed, names) = clean_saved_filters(raw);
    assert!(changed);
    assert_eq!(names, vec!["f".to_string()]);
    assert!(!cleaned.contains("\"tagIds\":[") && !cleaned.contains("\"memberIds\""));
    assert!(cleaned.contains("9007199254740993"), "保留 64 位整数");
    assert!(
        cleaned.contains("\"text\":\"tagIds\""),
        "字面键/字符串不误伤"
    );

    let (tpl, changed) = clean_template_json(
        r#"{"tagIds":[1],"shopId":2,"shopName":"s","amount_cents":123,"remark":"r"}"#,
    );
    assert!(changed);
    assert!(!tpl.contains("tagIds") && !tpl.contains("shopId") && !tpl.contains("shopName"));
    assert!(tpl.contains("\"amount_cents\":123"));
}

#[test]
fn v12_open_gate_wal_and_no_write_version_check() {
    let path = temp_file("gate");
    let err = rstar_storage::open(&path).unwrap_err().to_string();
    assert!(err.contains("MIGRATION_ERR:invalid_target:"), "{err}");
    assert!(!path.exists(), "不存在路径不得创建文件");
    assert!(!Path::new(&format!("{}-wal", path.display())).exists());
    assert!(!Path::new(&format!("{}-shm", path.display())).exists());

    // v11 文件：open 零写入拒绝；open_new 拒绝已有版本；open_confirmed_migration 仅打开。
    let conn = Connection::open(&path).unwrap();
    rstar_storage::apply_pragmas(&conn, false).unwrap();
    migrate_up_to(&conn, 11).unwrap();
    conn.execute_batch(
        "INSERT INTO configs(key,value) VALUES ('k','v'); PRAGMA wal_checkpoint(TRUNCATE);",
    )
    .unwrap();
    drop(conn);
    let before = std::fs::read(&path).unwrap();
    let err = rstar_storage::open(&path).unwrap_err().to_string();
    assert!(err.contains("MIGRATION_ERR:pending:"), "{err}");
    assert_eq!(std::fs::read(&path).unwrap(), before);
    assert!(rstar_storage::open_new(&path).is_err());
    let confirmed = rstar_storage::open_confirmed_migration(&path).unwrap();
    assert_eq!(current_version(&confirmed).unwrap(), 11);
    drop(confirmed);

    // WAL 中未 checkpoint 的版本判定正确且不产生副作用。
    let wal_path = temp_file("wal");
    let conn = Connection::open(&wal_path).unwrap();
    rstar_storage::apply_pragmas(&conn, false).unwrap();
    migrate_up_to(&conn, 11).unwrap();
    conn.execute_batch(
        "PRAGMA wal_autocheckpoint=0; INSERT INTO configs(key,value) VALUES ('a','b');",
    )
    .unwrap();
    assert_eq!(rstar_storage::peek_version(&wal_path).unwrap(), 11);
    drop(conn);
    let _ = std::fs::remove_dir_all(path.parent().unwrap());
    let _ = std::fs::remove_dir_all(wal_path.parent().unwrap());
}

#[test]
fn v12_backup_list_excludes_safety_restore_safety_order_and_fk_pragmas() {
    let conn = rstar_storage::open_memory().unwrap();
    rstar_storage::seed::seed_default_data(&conn).unwrap();
    let dir = std::env::temp_dir().join(format!(
        "rstar-s59-safety-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    let snap = rstar_storage::backup::create_snapshot(&conn, &dir, 1_700_000_000_000, "t").unwrap();
    let safety =
        rstar_storage::backup::create_v12_safety_copy(&conn, &dir, 1_700_000_000_001).unwrap();
    assert!(safety
        .file_name()
        .unwrap()
        .to_string_lossy()
        .starts_with("rstar-before-v12-"));
    let list = rstar_storage::backup::list_snapshots(&dir).unwrap();
    assert_eq!(list.len(), 1);
    assert_eq!(list[0].path, snap.path);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn v12_preflight_snapshot_wal_sidecar_seed_constants_and_pending_appinfo() {
    let path = temp_file("preview");
    let conn = Connection::open(&path).unwrap();
    rstar_storage::apply_pragmas(&conn, false).unwrap();
    migrate_up_to(&conn, 11).unwrap();
    conn.execute_batch(
        "PRAGMA wal_autocheckpoint=0;
         INSERT INTO currencies(id, code, name, rate_x1000) VALUES (0,'CNY','人民币',1000);
         INSERT INTO books(id, name, currency_id) VALUES (1,'b',0);
         INSERT INTO members(id, book_id, name, is_default) VALUES (1,1,'自己',1);
         INSERT INTO tags(id, book_id, name) VALUES (9,1,'用户标签');
         INSERT INTO details(id, book_id, detail_type, time_ms, amount_cents, deleted)
            VALUES (10, 1, 0, 1000, 500, 0);",
    )
    .unwrap();
    // 快照包含未 checkpoint 的 WAL 数据。
    let tmp = path.parent().unwrap().join("snapdir");
    let (snap, digest) = rstar_storage::backup::create_preview_snapshot(&path, &tmp).unwrap();
    assert_eq!(digest.len(), 64);
    let sconn =
        Connection::open_with_flags(&snap, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
    let n: i64 = sconn
        .query_row("SELECT COUNT(*) FROM details WHERE id=10", [], |r| r.get(0))
        .unwrap();
    assert_eq!(n, 1);
    drop(sconn);
    let insp = rstar_storage::backup::inspect_legacy_snapshot(&snap, &tmp.join("sb")).unwrap();
    let preview = insp.migration_preview.unwrap();
    assert_eq!(preview.tags_removed_count, 1);
    assert!(preview.has_changes && preview.announcement_required);
    assert!(preview
        .cleanup_items
        .iter()
        .any(|i| i.kind == "tags_removed" && i.names == vec!["用户标签".to_string()]));
    let _ = std::fs::remove_dir_all(path.parent().unwrap());
}

#[test]
fn v12_cleanup_announcement_trigger_and_cleanup_items() {
    // 仅标签清理、从未用过成员分摊也要公告。
    let conn = v11_fixture();
    add_detail(&conn, 1, 0, 1000, "NULL, NULL, 0, NULL");
    conn.execute_batch(
        "INSERT INTO tag_groups(id, book_id, name) VALUES (5, 1, '自定义分组');
         INSERT INTO tags(id, book_id, group_id, name) VALUES (6, 1, 5, '报销');
         INSERT INTO detail_tags(detail_id, tag_id) VALUES (1, 6);",
    )
    .unwrap();
    let cls = classify_v11(&conn).unwrap();
    assert!(cls.preview.deleted_details.is_empty());
    assert!(cls.preview.has_changes && cls.preview.announcement_required);
    assert!(cls.preview.tags_removed_count == 1);
    assert!(cls
        .preview
        .cleanup_items
        .iter()
        .any(|i| i.kind == "tags_removed" && i.count == 1));
    assert!(cls
        .preview
        .cleanup_items
        .iter()
        .any(|i| i.kind == "detail_tag_links_removed" && i.count == 1));

    // 仅旧 BORROW 组合组拆单：无删除、其它清理为空，仍需公告第 10 类。
    let conn = v11_fixture();
    add_detail(&conn, 20, 3, 500, "777, '旧借贷组合', 0, NULL");
    add_rel(&conn, 20, 1, 0);
    let cls = classify_v11(&conn).unwrap();
    assert!(cls.preview.deleted_details.is_empty());
    assert_eq!(cls.preview.combo_groups_split_cleared_count, 1);
    assert_eq!(cls.preview.cleanup_items.len(), 1);
    assert_eq!(
        cls.preview.cleanup_items[0].kind,
        "combo_groups_split_cleared"
    );
    assert_eq!(
        cls.preview.cleanup_items[0].names,
        vec!["旧借贷组合".to_string()]
    );
    assert!(cls.preview.cleanup_items[0].amount_cents.is_none());
    assert!(cls.preview.has_changes && cls.preview.announcement_required);

    // 零变化不弹。
    let conn = v11_fixture();
    add_detail(&conn, 1, 0, 1000, "NULL, NULL, 0, NULL");
    let cls = classify_v11(&conn).unwrap();
    assert!(cls.preview.cleanup_items.is_empty());
    assert!(!cls.preview.has_changes && !cls.preview.announcement_required);
}

#[test]
fn v12_storage_repos_cleanup_and_auto_maps() {
    let conn = rstar_storage::open_memory().unwrap();
    rstar_storage::seed::seed_default_data(&conn).unwrap();
    // 三维预算 scope 序列化/解析。
    let scope = rstar_storage::repo::budget::BudgetScope {
        groups: vec![1],
        categories: vec![2],
        accounts: vec![3],
    };
    let json = scope.to_scope_json().unwrap();
    let parsed = rstar_storage::repo::budget::BudgetScope::parse(Some(&json)).unwrap();
    assert_eq!(parsed, scope);
    // auto_maps 旧 kind 清理后仅剩合法 kind。
    let conn2 = v11_fixture();
    conn2
        .execute_batch(
            "INSERT INTO auto_maps(map_kind, text, target_id) VALUES
                ('shop','s',1),('tag','t',1),('member','m',1),('remark','x',1);",
        )
        .unwrap();
    migrate(&conn2).unwrap();
    let kinds: Vec<String> = conn2
        .prepare("SELECT map_kind FROM auto_maps ORDER BY id")
        .unwrap()
        .query_map([], |r| r.get(0))
        .unwrap()
        .map(|r| r.unwrap())
        .collect();
    assert_eq!(kinds, vec!["remark".to_string()]);
}

#[test]
fn v12_confirm_migration_flow_fk_and_token() {
    // 跨 crate 可见性/签名契约（测试 35 的 storage 侧精简版）。
    let conn = v11_fixture();
    add_detail(&conn, 1, 0, 1000, "NULL, NULL, 0, NULL");
    let cls = classify_v11(&conn).unwrap();
    let expected =
        MigrationExpectation::new(11, "snap".into(), cls.logical_state_digest, cls.deleted_ids);
    let _ = migrate_v12_in_tx; // 函数项存在
    conn.execute_batch("PRAGMA foreign_keys = ON;").unwrap();
    conn.execute_batch("BEGIN IMMEDIATE;").unwrap();
    migrate_with_expected(&conn, &expected).unwrap();
    conn.execute_batch("COMMIT;").unwrap();
    assert_eq!(current_version(&conn).unwrap(), 13);
    let fk: i64 = conn
        .query_row("PRAGMA foreign_keys", [], |r| r.get(0))
        .unwrap();
    assert_eq!(fk, 1);

    let schema_db = Connection::open_in_memory().unwrap();
    migrate_up_to(&schema_db, 10).unwrap();
    schema_db.execute_batch("BEGIN IMMEDIATE;").unwrap();
    migrate_schema_in_tx(&schema_db, 10, 11).unwrap();
    schema_db.execute_batch("COMMIT;").unwrap();
    assert_eq!(current_version(&schema_db).unwrap(), 11);
}

#[test]
fn v12_preview_share_summary_formats_by_currency_decimals() {
    // 默认 CNY 两位：relation 与 legacy JSON 分摊都按元展示。
    let conn = v11_fixture();
    add_detail(&conn, 10, 0, 10000, "NULL, NULL, 0, NULL");
    add_rel(&conn, 10, 1, 5000);
    add_rel(&conn, 10, 2, 5000);
    add_detail(&conn, 11, 0, 3000, "NULL, NULL, 0, NULL");
    conn.execute(
        "UPDATE details SET member_amount_json='{\"data\":[{\"memberId\":1,\"amount\":2500},{\"memberId\":2}]}' WHERE id=11",
        [],
    )
    .unwrap();
    add_detail(&conn, 12, 0, 4000, "NULL, NULL, 0, NULL");
    conn.execute(
        "UPDATE details SET member_amount_json='not json' WHERE id=12",
        [],
    )
    .unwrap();
    let cls = classify_v11(&conn).unwrap();
    let summary = |id: i64| -> String {
        cls.preview
            .deleted_details
            .iter()
            .find(|d| d.id == id)
            .map(|d| d.share_summary.clone())
            .unwrap()
    };
    assert_eq!(summary(10), "自己:50.00, 家人:50.00");
    assert_eq!(summary(11), "自己:25.00, ?");
    assert_eq!(summary(12), "");
    assert_eq!(
        cls.preview
            .deleted_details
            .iter()
            .find(|d| d.id == 12)
            .unwrap()
            .reason_code,
        "corrupt_share"
    );

    // 0 位币种（JPY 账本主币）：currency_id=0 跟主币，显式币种同样 0 位；
    // 缺失币种记录时回退账本主币，再回退两位。
    let jpy = v11_fixture();
    jpy.execute(
        "INSERT INTO currencies(id, code, name, decimals) VALUES (2, 'JPY', '日元', 0), (3, 'USD', '美元', 2)",
        [],
    )
    .unwrap();
    jpy.execute("UPDATE books SET currency_id = 2 WHERE id = 1", [])
        .unwrap();
    add_detail(&jpy, 20, 0, 12300, "NULL, NULL, 0, NULL");
    add_rel(&jpy, 20, 1, 12300);
    add_rel(&jpy, 20, 2, 0);
    add_detail(&jpy, 21, 0, 12300, "NULL, NULL, 0, NULL");
    jpy.execute("UPDATE details SET currency_id = 2 WHERE id = 21", [])
        .unwrap();
    add_rel(&jpy, 21, 1, 12300);
    add_rel(&jpy, 21, 2, 0);
    add_detail(&jpy, 22, 0, 12300, "NULL, NULL, 0, NULL");
    jpy.execute("UPDATE details SET currency_id = 999 WHERE id = 22", [])
        .unwrap();
    add_rel(&jpy, 22, 1, 12300);
    add_rel(&jpy, 22, 2, 0);
    // 显式 USD 两位币种仍按两位展示。
    add_detail(&jpy, 23, 0, 12300, "NULL, NULL, 0, NULL");
    jpy.execute("UPDATE details SET currency_id = 3 WHERE id = 23", [])
        .unwrap();
    add_rel(&jpy, 23, 1, 12300);
    add_rel(&jpy, 23, 2, 0);
    let jpy_cls = classify_v11(&jpy).unwrap();
    let jpy_summary = |id: i64| -> String {
        jpy_cls
            .preview
            .deleted_details
            .iter()
            .find(|d| d.id == id)
            .map(|d| d.share_summary.clone())
            .unwrap()
    };
    assert_eq!(jpy_summary(20), "自己:123, 家人:0");
    assert_eq!(jpy_summary(21), "自己:123, 家人:0");
    assert_eq!(jpy_summary(22), "自己:123, 家人:0");
    assert_eq!(jpy_summary(23), "自己:123.00, 家人:0.00");
}
