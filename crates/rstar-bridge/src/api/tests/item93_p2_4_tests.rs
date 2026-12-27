//! Item 93-P2-4：导入预检/跳过确认 Bridge API+DTO 与导出响应加法字段/`EXPORT_ERR:` 回归。
//!
//! 全部使用合成临时文件与临时库数据，不触碰真实账单或外部文件。

#![allow(clippy::unwrap_used, clippy::expect_used)]

use super::*;

use rstar_storage::seed::DEFAULT_BOOK_ID;
use rstar_storage::tabular_import::sha256_hex;
use rstar_storage::tabular_v2::{STANDARD_V2_HEADER_LINE, STANDARD_V2_MARKER};

const BOOK: i64 = DEFAULT_BOOK_ID;
const TZ_CN: i64 = 8 * 3_600_000;
const NOW_MS: i64 = 1_786_761_000_000;

fn tmp_dir(tag: &str) -> std::path::PathBuf {
    let dir = unique_temp_dir(&format!("item93-p2-4-{tag}"));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn with_conn_test<T>(f: impl FnOnce(&Connection) -> T) -> T {
    let guard = CONN.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    f(guard.as_ref().expect("test connection open"))
}

fn table_count(table: &str) -> i64 {
    with_conn_test(|conn| {
        conn.query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |r| r.get(0))
            .unwrap()
    })
}

fn live_detail_count() -> i64 {
    with_conn_test(|conn| {
        conn.query_row("SELECT COUNT(*) FROM details WHERE deleted = 0", [], |r| {
            r.get(0)
        })
        .unwrap()
    })
}

fn v1_row(date: &str, amount: &str, account: &str, remark: &str) -> Vec<String> {
    [
        "支出", date, "餐饮", "早餐", amount, account, "", "", "", "", "", "", remark, "CNY", "",
        "", "", "",
    ]
    .into_iter()
    .map(str::to_string)
    .collect()
}

fn v1_csv(rows: &[Vec<String>]) -> String {
    let mut out = format!("{}\r\n", rstar_storage::csvio::HEADER);
    for row in rows {
        assert_eq!(row.len(), 18);
        out.push_str(&row.join(","));
        out.push_str("\r\n");
    }
    out
}

fn row_key(n: u64) -> String {
    format!("h2:{n:064x}")
}

fn combo_key(n: u64) -> String {
    format!("c2:{n:064x}")
}

fn v2_row(n: u64) -> [String; 29] {
    let mut r: [String; 29] = std::array::from_fn(|_| String::new());
    r[0] = "支出".to_string();
    r[1] = "2026-11-01 08:00:00".to_string();
    r[2] = "餐饮".to_string();
    r[3] = "早餐".to_string();
    r[4] = "10.00".to_string();
    r[5] = "现金".to_string();
    r[18] = "普通".to_string();
    r[19] = row_key(n);
    r
}

fn v2_csv(rows: &[[String; 29]]) -> String {
    let mut s = format!("{STANDARD_V2_MARKER}\r\n{STANDARD_V2_HEADER_LINE}\r\n");
    for r in rows {
        assert_eq!(r.len(), 29);
        s.push_str(&r.join(","));
        s.push_str("\r\n");
    }
    s
}

fn write_file(dir: &std::path::Path, name: &str, text: &str) -> String {
    let path = dir.join(name);
    std::fs::write(&path, text.as_bytes()).unwrap();
    path.to_string_lossy().into_owned()
}

fn config_count() -> i64 {
    table_count("configs")
}

#[test]
fn import_preflight_dto_and_commit_skipping_contract() {
    let dir = tmp_dir("bridge-preflight");
    let _guard = bridge_guard_with_dir(dir.clone());
    let csv = v1_csv(&[
        v1_row("2026-11-01 08:00:00", "10.00", "现金", "敏感订单号 123456"),
        v1_row("坏日期", "20.00", "现金", "敏感坏行备注"),
        v1_row("2026-11-03 08:00:00", "30.00", "现金", "正常备注"),
    ]);
    let path = write_file(&dir, "mixed.csv", &csv);
    let bytes = csv.as_bytes();
    let sha = sha256_hex(bytes);

    let before_configs = config_count();
    let pre = import_preflight(path.clone(), NOW_MS, TZ_CN).unwrap();
    assert_eq!(pre.book_id, BOOK);
    assert_eq!(pre.book_name, "日常账本");
    assert_eq!(pre.format_version, "v1");
    assert_eq!(pre.source_sha256, sha);
    assert_eq!(
        (
            pre.total,
            pre.valid_rows,
            pre.needs_mapping_rows,
            pre.invalid_rows
        ),
        (3, 2, 0, 1)
    );
    assert_eq!(
        pre.total,
        pre.valid_rows + pre.needs_mapping_rows + pre.invalid_rows
    );
    assert_eq!(pre.duplicate_batch_id, 0);
    assert!(pre.groups.is_empty());
    assert_eq!(pre.issues.len(), 1);
    assert_eq!(pre.issues[0].line, 3);
    assert_eq!(pre.issues[0].code, "date_invalid");
    assert!(!pre.issues[0].reason.trim().is_empty());
    assert!(!format!("{:?}", pre.issues).contains("敏感"));
    assert!(!pre.issues_truncated);
    // 预检只读：不写明细、批次、指纹或 config。
    assert_eq!(table_count("details"), 0);
    assert_eq!(table_count("import_batches"), 0);
    assert_eq!(config_count(), before_configs);

    // 源绑定失败：零写入。
    let stale = import_commit_skipping(
        path.clone(),
        NOW_MS,
        TZ_CN,
        Some(false),
        "not-the-sha".to_string(),
        vec![3],
    )
    .unwrap_err();
    assert!(
        stale.message.starts_with("CSV_ERR:preflight_stale:"),
        "{}",
        stale.message
    );
    assert_eq!(table_count("details"), 0);
    assert_eq!(table_count("import_batches"), 0);

    // 行号选择非法 / 跳过好行：零写入。
    let dup = import_commit_skipping(
        path.clone(),
        NOW_MS,
        TZ_CN,
        Some(false),
        sha.clone(),
        vec![3, 3],
    )
    .unwrap_err();
    assert!(dup.message.starts_with("CSV_ERR:skip_selection_invalid:"));
    let out_of_range = import_commit_skipping(
        path.clone(),
        NOW_MS,
        TZ_CN,
        Some(false),
        sha.clone(),
        vec![99],
    )
    .unwrap_err();
    assert!(out_of_range
        .message
        .starts_with("CSV_ERR:skip_selection_invalid:"));
    let good_row = import_commit_skipping(
        path.clone(),
        NOW_MS,
        TZ_CN,
        Some(false),
        sha.clone(),
        vec![4],
    )
    .unwrap_err();
    assert!(good_row
        .message
        .starts_with("CSV_ERR:skip_line_not_invalid:"));
    assert_eq!(table_count("details"), 0);
    assert_eq!(table_count("import_batches"), 0);

    // 确认跳过成功：报告、批次计数与响应脱敏。
    let report = import_commit_skipping(
        path.clone(),
        NOW_MS,
        TZ_CN,
        Some(false),
        sha.clone(),
        vec![3],
    )
    .unwrap();
    assert_eq!((report.total, report.imported, report.skipped), (3, 2, 1));
    assert_eq!(report.imported, report.total - report.skipped);
    assert!(report.batch_id > 0);
    assert_eq!(report.skipped_member_split_count, 0);
    assert_eq!(report.dropped_tags_count, 0);
    assert_eq!(report.dropped_shops_count, 0);
    assert_eq!(report.issues.len(), 1);
    assert_eq!(report.issues[0].line, 3);
    assert_eq!(report.issues[0].code, "date_invalid");
    assert!(!format!("{:?}", report.issues).contains("敏感"));
    assert_eq!(table_count("details"), 2);
    assert_eq!(
        with_conn_test(|conn| conn
            .query_row(
                "SELECT total, imported, skipped, status FROM import_batches WHERE id = ?1",
                [report.batch_id],
                |r| Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, i64>(1)?,
                    r.get::<_, i64>(2)?,
                    r.get::<_, i64>(3)?,
                )),
            )
            .unwrap()),
        (3, 2, 1, 1)
    );
    assert_eq!(
        with_conn_test(|conn| conn
            .query_row(
                "SELECT value FROM configs WHERE key = ?1",
                [format!("import_fp:{BOOK}:{sha}")],
                |r| r.get::<_, String>(0),
            )
            .unwrap()),
        report.batch_id.to_string()
    );

    // 重复导入默认被拒；显式 allow_duplicate=true 可重新确认。
    let pre_after = import_preflight(path.clone(), NOW_MS, TZ_CN).unwrap();
    assert_eq!(pre_after.duplicate_batch_id, report.batch_id);
    assert_eq!(table_count("details"), 2);
    let duplicate = import_commit_skipping(
        path.clone(),
        NOW_MS,
        TZ_CN,
        Some(false),
        sha.clone(),
        vec![3],
    )
    .unwrap_err();
    assert!(
        duplicate.message.starts_with("CSV_ERR:duplicate:"),
        "{}",
        duplicate.message
    );
    let second = import_commit_skipping(
        path.clone(),
        NOW_MS + 1000,
        TZ_CN,
        Some(true),
        sha.clone(),
        vec![3],
    )
    .unwrap();
    assert!(second.batch_id > report.batch_id);
    assert_eq!((second.total, second.imported, second.skipped), (3, 2, 1));

    // 源文件被改：旧 SHA 提交 stale，且撤销重导沿用 Storage。
    std::fs::write(dir.join("mixed.csv"), format!("{csv}\r\n")).unwrap();
    let stale2 = import_commit_skipping(
        path.clone(),
        NOW_MS + 2000,
        TZ_CN,
        Some(true),
        sha.clone(),
        vec![3],
    )
    .unwrap_err();
    assert!(stale2.message.starts_with("CSV_ERR:preflight_stale:"));
    let removed = undo_import_batch(report.batch_id).unwrap();
    assert_eq!(removed, 2);
    assert_eq!(live_detail_count(), 2);
    let removed_second = undo_import_batch(second.batch_id).unwrap();
    assert_eq!(removed_second, 2);
    assert_eq!(live_detail_count(), 0);
}

#[test]
fn import_preflight_q4_missing_item_not_skippable_and_limits() {
    let dir = tmp_dir("bridge-preflight-limits");
    let _guard = bridge_guard_with_dir(dir.clone());

    // Q2 合并后：纯缺项行计入 needs_mapping_rows 与 missing_items，不进 invalid_rows/issues；
    // 无 resolution 的跳过入口整单拒 missing_item_unresolved 且零写入。
    let missing = v1_csv(&[v1_row("2026-11-01 08:00:00", "10.00", "无此账户", "x")]);
    let missing_path = write_file(&dir, "missing.csv", &missing);
    let pre = import_preflight(missing_path.clone(), NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            pre.total,
            pre.valid_rows,
            pre.needs_mapping_rows,
            pre.invalid_rows
        ),
        (1, 0, 1, 0)
    );
    assert!(pre.issues.is_empty());
    assert_eq!(pre.missing_items.len(), 1);
    assert_eq!(pre.missing_items[0].kind, "account");
    assert_eq!(pre.missing_items[0].name, "无此账户");
    assert!(!pre.missing_items[0].ambiguous);
    assert!(!pre.missing_items_truncated);
    let err = import_commit_skipping(
        missing_path.clone(),
        NOW_MS,
        TZ_CN,
        Some(false),
        pre.source_sha256.clone(),
        vec![2],
    )
    .unwrap_err();
    assert!(
        err.message.starts_with("CSV_ERR:missing_item_unresolved:"),
        "{}",
        err.message
    );
    // 不传 skipped_lines 也同样整单拒 missing_item_unresolved（不落入 no_valid_rows）。
    let err_no_skip = import_commit_skipping(
        missing_path,
        NOW_MS,
        TZ_CN,
        Some(false),
        pre.source_sha256.clone(),
        vec![],
    )
    .unwrap_err();
    assert!(err_no_skip
        .message
        .starts_with("CSV_ERR:missing_item_unresolved:"));
    assert_eq!(table_count("details"), 0);
    assert_eq!(table_count("import_batches"), 0);

    // >200 坏行：issues 截断为 200，issues_truncated=true，拒绝确认跳过。
    let bad_rows: Vec<Vec<String>> = (0..201)
        .map(|_| v1_row("坏日期", "10.00", "现金", ""))
        .collect();
    let bad_path = write_file(&dir, "bad201.csv", &v1_csv(&bad_rows));
    let bad_pre = import_preflight(bad_path.clone(), NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            bad_pre.total,
            bad_pre.valid_rows,
            bad_pre.needs_mapping_rows,
            bad_pre.invalid_rows
        ),
        (201, 0, 0, 201)
    );
    assert_eq!(bad_pre.issues.len(), 200);
    assert!(bad_pre.issues_truncated);
    let lines: Vec<i64> = (0..201).map(|i| i + 2).collect();
    let err = import_commit_skipping(
        bad_path,
        NOW_MS,
        TZ_CN,
        Some(false),
        bad_pre.source_sha256.clone(),
        lines,
    )
    .unwrap_err();
    assert!(err.message.starts_with("CSV_ERR:too_many_invalid_rows:"));
    assert_eq!(table_count("details"), 0);
    assert_eq!(table_count("import_batches"), 0);

    // 全坏无可写行：no_valid_rows 零写入、不建空批次。
    let all_bad = v1_csv(&[
        v1_row("坏日期1", "10.00", "现金", ""),
        v1_row("坏日期2", "20.00", "现金", ""),
    ]);
    let all_bad_path = write_file(&dir, "allbad.csv", &all_bad);
    let all_bad_pre = import_preflight(all_bad_path.clone(), NOW_MS, TZ_CN).unwrap();
    let err = import_commit_skipping(
        all_bad_path,
        NOW_MS,
        TZ_CN,
        Some(false),
        all_bad_pre.source_sha256.clone(),
        vec![2, 3],
    )
    .unwrap_err();
    assert!(err.message.starts_with("CSV_ERR:no_valid_rows:"));
    assert_eq!(table_count("details"), 0);
    assert_eq!(table_count("import_batches"), 0);

    // v2 结构错误整单稳定拒绝、不进入可跳列表（即使带 skipped_lines）。
    let r1 = v2_row(1);
    let mut r2 = v2_row(2);
    r2[19] = r1[19].clone();
    let dup_v2_path = write_file(&dir, "dup_row_key.csv", &v2_csv(&[r1, r2]));
    let v2_err = import_preflight(dup_v2_path.clone(), NOW_MS, TZ_CN).unwrap_err();
    assert!(
        v2_err.message.starts_with("CSV_ERR:v2_row_key_duplicate:"),
        "{}",
        v2_err.message
    );
    let v2_commit = import_commit_skipping(
        dup_v2_path,
        NOW_MS,
        TZ_CN,
        Some(false),
        "any".to_string(),
        vec![3],
    )
    .unwrap_err();
    assert!(v2_commit.message.starts_with("CSV_ERR:preflight_stale:"));
    let bytes = std::fs::read(dir.join("dup_row_key.csv")).unwrap();
    let v2_err2 = import_commit_skipping(
        dir.join("dup_row_key.csv").to_string_lossy().into_owned(),
        NOW_MS,
        TZ_CN,
        Some(false),
        sha256_hex(&bytes),
        vec![3],
    )
    .unwrap_err();
    assert!(v2_err2.message.starts_with("CSV_ERR:v2_row_key_duplicate:"));
    assert_eq!(table_count("details"), 0);
    assert_eq!(table_count("import_batches"), 0);

    // 文件级错误沿用既有稳定前缀。
    let bad_header_path = write_file(&dir, "bad_header.csv", "not,a,standard,header\r\n");
    let header_err = import_preflight(bad_header_path, NOW_MS, TZ_CN).unwrap_err();
    assert!(
        header_err.message.starts_with("CSV_ERR:invalid_header:"),
        "{}",
        header_err.message
    );
}

#[test]
fn import_preflight_v2_refund_group_and_skip_group_member() {
    let dir = tmp_dir("bridge-preflight-refund-group");
    let _guard = bridge_guard_with_dir(dir.clone());

    let mut parent = v2_row(10);
    parent[1] = "坏日期".to_string();
    parent[12] = "敏感父单备注".to_string();
    parent[4] = "50.00".to_string();
    let mut child = v2_row(11);
    child[18] = "退款子单".to_string();
    child[2].clear();
    child[3].clear();
    child[20] = row_key(10);
    child[4] = "3.00".to_string();
    let mut normal = v2_row(12);
    normal[1] = "2026-11-05 08:00:00".to_string();
    normal[4] = "20.00".to_string();
    let path = write_file(&dir, "refund.csv", &v2_csv(&[parent, child, normal]));

    let pre = import_preflight(path.clone(), NOW_MS, TZ_CN).unwrap();
    assert_eq!(pre.format_version, "v2");
    assert_eq!(
        (
            pre.total,
            pre.valid_rows,
            pre.needs_mapping_rows,
            pre.invalid_rows
        ),
        (3, 1, 0, 2)
    );
    assert_eq!(
        pre.total,
        pre.valid_rows + pre.needs_mapping_rows + pre.invalid_rows
    );
    assert_eq!(pre.groups.len(), 1);
    assert_eq!(pre.groups[0].kind, "refund");
    assert_eq!(pre.groups[0].lines, vec![3, 4]);
    assert_eq!(pre.groups[0].parent_line, 3);
    assert!(pre.groups[0].has_invalid_line);
    assert_eq!(pre.issues.len(), 1);
    assert_eq!(
        (pre.issues[0].line, pre.issues[0].code.as_str()),
        (3, "date_invalid")
    );
    assert!(!format!("{:?}", pre).contains("敏感父单备注"));
    assert!(!pre.issues_truncated);

    let incomplete = import_commit_skipping(
        path.clone(),
        NOW_MS,
        TZ_CN,
        Some(false),
        pre.source_sha256.clone(),
        vec![3],
    )
    .unwrap_err();
    assert!(incomplete
        .message
        .starts_with("CSV_ERR:skip_group_incomplete:"));
    assert_eq!(table_count("details"), 0);

    let report = import_commit_skipping(
        path,
        NOW_MS,
        TZ_CN,
        Some(false),
        pre.source_sha256.clone(),
        vec![3, 4],
    )
    .unwrap();
    assert_eq!((report.total, report.imported, report.skipped), (3, 1, 2));
    assert_eq!(report.imported, report.total - report.skipped);
    assert!(report.batch_id > 0);
    assert_eq!(
        report
            .issues
            .iter()
            .map(|i| (i.line, i.code.as_str()))
            .collect::<Vec<_>>(),
        vec![(3, "date_invalid"), (4, "skip_group_member")]
    );
    assert_eq!(table_count("details"), 1);
}

#[test]
fn import_preflight_v2_combo_group_and_truncated_group() {
    let dir = tmp_dir("bridge-preflight-combo-group");
    let _guard = bridge_guard_with_dir(dir.clone());

    let key = combo_key(7);
    let mut a = v2_row(20);
    a[21] = key.clone();
    a[22] = "组合A".to_string();
    a[1] = "坏日期".to_string();
    let mut b = v2_row(21);
    b[21] = key.clone();
    b[22] = "组合A".to_string();
    b[4] = "20.00".to_string();
    let mut normal = v2_row(22);
    normal[1] = "2026-11-06 08:00:00".to_string();
    let path = write_file(&dir, "combo.csv", &v2_csv(&[a, b, normal]));
    let pre = import_preflight(path.clone(), NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            pre.total,
            pre.valid_rows,
            pre.needs_mapping_rows,
            pre.invalid_rows
        ),
        (3, 1, 0, 2)
    );
    assert_eq!(pre.groups.len(), 1);
    assert_eq!(pre.groups[0].kind, "combo");
    assert_eq!(pre.groups[0].lines, vec![3, 4]);
    assert_eq!(pre.groups[0].parent_line, 0);
    assert!(pre.groups[0].has_invalid_line);
    assert_eq!(
        pre.issues
            .iter()
            .map(|i| (i.line, i.code.as_str()))
            .collect::<Vec<_>>(),
        vec![(3, "date_invalid")]
    );

    let report = import_commit_skipping(
        path,
        NOW_MS,
        TZ_CN,
        Some(false),
        pre.source_sha256.clone(),
        vec![3, 4],
    )
    .unwrap();
    assert_eq!((report.total, report.imported, report.skipped), (3, 1, 2));
    assert_eq!(
        report
            .issues
            .iter()
            .map(|i| (i.line, i.code.as_str()))
            .collect::<Vec<_>>(),
        vec![(3, "date_invalid"), (4, "skip_group_member")]
    );
    assert_eq!(table_count("details"), 1);

    // 201 成员组合组仅 1 条坏行：issues.len()=1 但 issues_truncated=true，仍拒确认。
    let before_batches = table_count("import_batches");
    let before_details = table_count("details");
    let big_key = combo_key(100);
    let mut rows = Vec::new();
    for i in 0..201u64 {
        let mut r = v2_row(1000 + i);
        r[21] = big_key.clone();
        r[22] = "大组".to_string();
        if i == 0 {
            r[1] = "坏日期".to_string();
        }
        rows.push(r);
    }
    let big_path = write_file(&dir, "combo201.csv", &v2_csv(&rows));
    let big_pre = import_preflight(big_path.clone(), NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            big_pre.total,
            big_pre.valid_rows,
            big_pre.needs_mapping_rows,
            big_pre.invalid_rows
        ),
        (201, 0, 0, 201)
    );
    assert_eq!(
        big_pre.total,
        big_pre.valid_rows + big_pre.needs_mapping_rows + big_pre.invalid_rows
    );
    assert_eq!(big_pre.issues.len(), 1);
    assert!(big_pre.issues_truncated);
    assert_eq!(big_pre.groups.len(), 1);
    assert_eq!(big_pre.groups[0].lines.len(), 201);
    assert!(big_pre.groups[0].has_invalid_line);
    let lines: Vec<i64> = (0..201).map(|i| i + 3).collect();
    let err = import_commit_skipping(
        big_path,
        NOW_MS,
        TZ_CN,
        Some(false),
        big_pre.source_sha256.clone(),
        lines,
    )
    .unwrap_err();
    assert!(err.message.starts_with("CSV_ERR:too_many_invalid_rows:"));
    assert_eq!(table_count("import_batches"), before_batches);
    assert_eq!(table_count("details"), before_details);
}

#[test]
fn export_additive_fields_warnings_and_blocking_zero_file() {
    let dir = tmp_dir("bridge-export-fields");
    let _guard = bridge_guard_with_dir(dir.clone());
    let csv = v1_csv(&[v1_row("2026-11-01 08:00:00", "12.50", "现金", "正常备注")]);
    let import_path = write_file(&dir, "seed.csv", &csv);
    import_csv(import_path, NOW_MS, TZ_CN, Some(false)).unwrap();
    let detail_id: i64 = with_conn_test(|conn| {
        conn.query_row("SELECT id FROM details ORDER BY id DESC LIMIT 1", [], |r| {
            r.get(0)
        })
        .unwrap()
    });

    // 无 warning：v1 成功路径只做字段加法。
    let out_clean = dir.join("out-clean");
    let clean = export_csv(out_clean.to_string_lossy().into_owned(), BOOK, 0, 0, TZ_CN).unwrap();
    assert_eq!(clean.rows, 1);
    assert_eq!(clean.format_version, "v1");
    assert!(!clean.needs_v2);
    assert!(clean.v2_reasons.is_empty());
    assert!(clean.reimportable);
    assert!(clean.issues.is_empty());
    assert!(!clean.issues_truncated);
    assert!(std::path::Path::new(&clean.path).exists());
    let clean_xlsx = export_xlsx(
        dir.join("out-clean-xlsx").to_string_lossy().into_owned(),
        BOOK,
        0,
        0,
        TZ_CN,
    )
    .unwrap();
    assert_eq!(clean_xlsx.rows, 1);
    assert_eq!(clean_xlsx.format_version, "v1");
    assert!(!clean_xlsx.needs_v2);
    assert!(clean_xlsx.v2_reasons.is_empty());
    assert!(clean_xlsx.reimportable);
    assert!(clean_xlsx.issues.is_empty());
    assert!(!clean_xlsx.issues_truncated);

    // warning 聚合：非转账行缺少二级分类。
    with_conn_test(|conn| {
        conn.execute(
            "UPDATE details SET category_id = NULL WHERE id = ?1",
            [detail_id],
        )
        .unwrap();
    });
    let warned = export_csv(
        dir.join("out-warn").to_string_lossy().into_owned(),
        BOOK,
        0,
        0,
        TZ_CN,
    )
    .unwrap();
    assert_eq!(warned.format_version, "v1");
    assert!(warned.reimportable);
    assert_eq!(warned.issues.len(), 1);
    assert_eq!(warned.issues[0].code, "export_category_missing");
    assert_eq!(warned.issues[0].severity, "warning");
    assert_eq!(warned.issues[0].count, 1);
    assert!(!warned.issues[0].reason.trim().is_empty());
    assert!(!warned.issues_truncated);
    let warned_xlsx = export_xlsx(
        dir.join("out-warn-xlsx").to_string_lossy().into_owned(),
        BOOK,
        0,
        0,
        TZ_CN,
    )
    .unwrap();
    assert_eq!(warned_xlsx.issues.len(), 1);
    assert_eq!(warned_xlsx.issues[0].code, "export_category_missing");
    assert_eq!(warned_xlsx.issues[0].severity, "warning");

    // 触发 v2：加法字段与写出的文件一致。
    with_conn_test(|conn| {
        conn.execute(
            "UPDATE details SET fee_included = 1 WHERE id = ?1",
            [detail_id],
        )
        .unwrap();
    });
    let v2_out = export_csv(
        dir.join("out-v2").to_string_lossy().into_owned(),
        BOOK,
        0,
        0,
        TZ_CN,
    )
    .unwrap();
    assert_eq!(v2_out.format_version, "v2");
    assert!(v2_out.needs_v2);
    assert_eq!(
        v2_out.v2_reasons,
        vec!["v2_trigger_fee_included".to_string()]
    );
    assert!(v2_out.reimportable);
    assert!(!v2_out.issues_truncated);
    let content = std::fs::read_to_string(&v2_out.path).unwrap();
    assert!(content.contains("#rstar-standard-ledger-v2"));
    let v2_xlsx = export_xlsx(
        dir.join("out-v2-xlsx").to_string_lossy().into_owned(),
        BOOK,
        0,
        0,
        TZ_CN,
    )
    .unwrap();
    assert_eq!(v2_xlsx.format_version, "v2");
    assert!(v2_xlsx.needs_v2);
    assert_eq!(
        v2_xlsx.v2_reasons,
        vec!["v2_trigger_fee_included".to_string()]
    );

    // blocking：外币缺快照（原币金额 NULL 与汇率非法两组）→ EXPORT_ERR: 零文件。
    let usd_id: i64 = with_conn_test(|conn| {
        conn.execute(
            "INSERT INTO currencies(code, name, rate_x1000, use, auto, custom, sort, deleted,
                 symbol, decimals, decimals_unknown, rate_e8, rate_source, rate_date, rate_updated_ms)
             VALUES ('USD', '美元', 7123, 1, 0, 0, 1, 0, '$', 2, 0, 712340000, 'manual', '', 0)",
            [],
        )
        .unwrap();
        conn.last_insert_rowid()
    });
    with_conn_test(|conn| {
        conn.execute(
            "UPDATE details SET currency_id = ?1, currency_amount_cents = NULL,
                    currency_rate_x1000 = 7123 WHERE id = ?2",
            rusqlite::params![usd_id, detail_id],
        )
        .unwrap();
    });
    for container in ["csv", "xlsx"] {
        let out = dir.join(format!("out-block-null-{container}"));
        std::fs::create_dir_all(&out).unwrap();
        let err = if container == "csv" {
            export_csv(out.to_string_lossy().into_owned(), BOOK, 0, 0, TZ_CN).unwrap_err()
        } else {
            export_xlsx(out.to_string_lossy().into_owned(), BOOK, 0, 0, TZ_CN).unwrap_err()
        };
        assert!(
            err.message
                .starts_with("EXPORT_ERR:export_currency_snapshot_missing"),
            "{}",
            err.message
        );
        assert!(!err.message.contains("非法数据:"));
        assert_eq!(std::fs::read_dir(&out).unwrap().count(), 0);
    }
    with_conn_test(|conn| {
        conn.execute(
            "UPDATE details SET currency_amount_cents = 100, currency_rate_x1000 = 0
             WHERE id = ?1",
            [detail_id],
        )
        .unwrap();
    });
    let out_bad_rate = dir.join("out-block-rate");
    std::fs::create_dir_all(&out_bad_rate).unwrap();
    let err = export_csv(
        out_bad_rate.to_string_lossy().into_owned(),
        BOOK,
        0,
        0,
        TZ_CN,
    )
    .unwrap_err();
    assert!(
        err.message
            .starts_with("EXPORT_ERR:export_currency_snapshot_missing"),
        "{}",
        err.message
    );
    assert_eq!(std::fs::read_dir(&out_bad_rate).unwrap().count(), 0);
}

#[test]
fn export_refund_combo_overlap_blocks_zero_file_then_fixes() {
    let dir = tmp_dir("bridge-export-overlap");
    let _guard = bridge_guard_with_dir(dir.clone());
    let csv = v1_csv(&[v1_row(
        "2026-11-01 08:00:00",
        "100.00",
        "现金",
        "敏感父单备注",
    )]);
    let import_path = write_file(&dir, "seed.csv", &csv);
    import_csv(import_path, NOW_MS, TZ_CN, Some(false)).unwrap();
    let parent_id: i64 = with_conn_test(|conn| {
        conn.query_row("SELECT id FROM details ORDER BY id DESC LIMIT 1", [], |r| {
            r.get(0)
        })
        .unwrap()
    });
    with_conn_test(|conn| {
        conn.execute(
            "UPDATE details SET combo_name = '组合A', refund_amount_cents = 1000 WHERE id = ?1",
            [parent_id],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO details(book_id, detail_type, from_src, time_ms, amount_cents,
                 account_id, refund_parent_id, remark, last_update_ms)
             VALUES (?1, 4, 5, ?2, 1000, 1, ?3, '敏感退款备注', 0)",
            rusqlite::params![BOOK, NOW_MS + 1000, parent_id],
        )
        .unwrap();
    });

    for container in ["csv", "xlsx"] {
        let out = dir.join(format!("out-overlap-{container}"));
        std::fs::create_dir_all(&out).unwrap();
        let err = if container == "csv" {
            export_csv(out.to_string_lossy().into_owned(), BOOK, 0, 0, TZ_CN).unwrap_err()
        } else {
            export_xlsx(out.to_string_lossy().into_owned(), BOOK, 0, 0, TZ_CN).unwrap_err()
        };
        assert!(
            err.message
                .starts_with("EXPORT_ERR:export_refund_combo_overlap"),
            "{}",
            err.message
        );
        assert!(!err.message.contains("非法数据:"));
        assert!(!err.message.contains("组合A"));
        assert!(!err.message.contains("敏感"));
        assert_eq!(std::fs::read_dir(&out).unwrap().count(), 0);
    }

    // 修复组合归属后导出成功：退款触发 v2，仍可重导。
    with_conn_test(|conn| {
        conn.execute(
            "UPDATE details SET combo_name = NULL, combo_group_id = NULL WHERE id = ?1",
            [parent_id],
        )
        .unwrap();
    });
    let fixed = export_csv(
        dir.join("out-fixed").to_string_lossy().into_owned(),
        BOOK,
        0,
        0,
        TZ_CN,
    )
    .unwrap();
    assert_eq!(fixed.format_version, "v2");
    assert!(fixed.needs_v2);
    assert!(fixed.v2_reasons.contains(&"v2_trigger_refund".to_string()));
    assert!(fixed.reimportable);
    assert!(std::path::Path::new(&fixed.path).exists());
}
