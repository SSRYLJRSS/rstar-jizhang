//! Item 93-P2-6：导入预检缺项清单、Q2 确认建项/映射 Bridge API 与 Q4 边界回归。
//!
//! 全部使用合成临时文件与临时库数据，不触碰真实账单或外部文件。

#![allow(clippy::unwrap_used, clippy::expect_used)]

use super::*;

use rstar_storage::seed::DEFAULT_BOOK_ID;
use rstar_storage::tabular_v2::{STANDARD_V2_HEADER_LINE, STANDARD_V2_MARKER};

const BOOK: i64 = DEFAULT_BOOK_ID;
const TZ_CN: i64 = 8 * 3_600_000;
const NOW_MS: i64 = 1_786_761_000_000;

fn tmp_dir(tag: &str) -> std::path::PathBuf {
    let dir = unique_temp_dir(&format!("item93-p2-6-{tag}"));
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

fn live_count(table: &str) -> i64 {
    with_conn_test(|conn| {
        conn.query_row(
            &format!("SELECT COUNT(*) FROM {table} WHERE deleted = 0"),
            [],
            |r| r.get(0),
        )
        .unwrap()
    })
}

fn account_id(name: &str) -> i64 {
    with_conn_test(|conn| {
        conn.query_row(
            "SELECT id FROM accounts WHERE book_id = ?1 AND name = ?2 AND deleted = 0",
            rusqlite::params![BOOK, name],
            |r| r.get(0),
        )
        .unwrap()
    })
}

fn category_id(name: &str) -> i64 {
    with_conn_test(|conn| {
        conn.query_row(
            "SELECT id FROM categories WHERE book_id = ?1 AND name = ?2 AND deleted = 0",
            rusqlite::params![BOOK, name],
            |r| r.get(0),
        )
        .unwrap()
    })
}

#[allow(clippy::too_many_arguments)]
fn v1_row(
    type_: &str,
    date: &str,
    group: &str,
    category: &str,
    amount: &str,
    account: &str,
    target: &str,
    member: &str,
    currency: &str,
    orig: &str,
    rate: &str,
    remark: &str,
) -> Vec<String> {
    [
        type_, date, group, category, amount, account, target, "", "", "", "", member, remark,
        currency, "", "", orig, rate,
    ]
    .into_iter()
    .map(str::to_string)
    .collect()
}

fn expense(date: &str, amount: &str, account: &str, remark: &str) -> Vec<String> {
    v1_row(
        "支出", date, "餐饮", "早餐", amount, account, "", "", "CNY", "", "", remark,
    )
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

fn v2_row(date: &str, group: &str, category: &str, amount: &str, account: &str) -> [String; 29] {
    let mut r: [String; 29] = std::array::from_fn(|_| String::new());
    r[0] = "支出".to_string();
    r[1] = date.to_string();
    r[2] = group.to_string();
    r[3] = category.to_string();
    r[4] = amount.to_string();
    r[5] = account.to_string();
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

fn create_res(
    kind: &str,
    name: &str,
    detail_type: i64,
    parent: &str,
    create_name: &str,
) -> ImportItemResolutionDto {
    ImportItemResolutionDto {
        kind: kind.to_string(),
        name: name.to_string(),
        detail_type,
        parent_group_name: parent.to_string(),
        action: "create".to_string(),
        existing_id: 0,
        create_name: create_name.to_string(),
        create_account_type: 0,
        create_icon: String::new(),
    }
}

fn map_res(
    kind: &str,
    name: &str,
    detail_type: i64,
    parent: &str,
    existing_id: i64,
) -> ImportItemResolutionDto {
    ImportItemResolutionDto {
        kind: kind.to_string(),
        name: name.to_string(),
        detail_type,
        parent_group_name: parent.to_string(),
        action: "map_existing".to_string(),
        existing_id,
        create_name: String::new(),
        create_account_type: 0,
        create_icon: String::new(),
    }
}

fn find_missing<'a>(
    pre: &'a ImportPreflightDto,
    kind: &str,
    name: &str,
    parent: &str,
) -> &'a ImportMissingItemDto {
    pre.missing_items
        .iter()
        .find(|m| m.kind == kind && m.name == name && m.parent_group_name == parent)
        .unwrap_or_else(|| {
            panic!(
                "missing item {kind}/{name}/{parent} in {:?}",
                pre.missing_items
            )
        })
}

fn assert_plan_conserved(pre: &ImportPreflightDto) {
    assert_eq!(
        pre.total,
        pre.valid_rows + pre.needs_mapping_rows + pre.invalid_rows,
        "counts must conserve: {pre:?}"
    );
    assert!(pre.missing_items.len() <= 200);
    assert!(pre.issues.len() <= 200);
}

#[test]
fn import_preflight_q2_missing_items_plan_creates_and_maps_in_one_transaction() {
    let dir = tmp_dir("plan");
    let _guard = bridge_guard_with_dir(dir.clone());

    let rows = [
        v1_row(
            "支出",
            "2026-11-01 08:00:00",
            "Q2大类",
            "Q2小类",
            "10.00",
            "Q2缺账户",
            "",
            "",
            "CNY",
            "",
            "",
            "敏感订单号 123456",
        ),
        v1_row(
            "借贷",
            "2026-11-02 08:00:00",
            "Q2借贷大类",
            "Q2借贷小类",
            "40.00",
            "现金",
            "Q2缺对方",
            "Q2缺成员",
            "CNY",
            "",
            "",
            "敏感借贷备注",
        ),
    ];
    let path = write_file(&dir, "plan.csv", &v1_csv(&rows));

    let before = (
        table_count("accounts"),
        table_count("type_groups"),
        table_count("categories"),
        table_count("members"),
        table_count("details"),
        table_count("import_batches"),
        table_count("configs"),
    );
    let pre = import_preflight(path.clone(), NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            pre.total,
            pre.valid_rows,
            pre.needs_mapping_rows,
            pre.invalid_rows
        ),
        (2, 0, 2, 0)
    );
    assert_plan_conserved(&pre);
    assert!(pre.issues.is_empty());
    assert!(!pre.issues_truncated);
    assert!(!pre.missing_items_truncated);
    assert_eq!(pre.missing_items.len(), 7);
    assert_eq!(pre.book_id, BOOK);
    assert_eq!(pre.book_name, "日常账本");
    let acc = find_missing(&pre, "account", "Q2缺账户", "");
    assert!(!acc.ambiguous);
    assert!(acc.candidates.is_empty());
    assert!(!acc.name_conflict);
    assert_eq!(acc.detail_type, 0);
    let grp = find_missing(&pre, "group", "Q2大类", "");
    assert_eq!(grp.detail_type, 0);
    let cat = find_missing(&pre, "category", "Q2小类", "Q2大类");
    assert_eq!(cat.detail_type, 0);
    let grp_loan = find_missing(&pre, "group", "Q2借贷大类", "");
    assert_eq!(grp_loan.detail_type, 3);
    let cat_loan = find_missing(&pre, "category", "Q2借贷小类", "Q2借贷大类");
    assert_eq!(cat_loan.detail_type, 3);
    assert_eq!(
        find_missing(&pre, "account", "Q2缺对方", "").kind,
        "account"
    );
    assert_eq!(find_missing(&pre, "member", "Q2缺成员", "").kind, "member");
    assert!(!format!("{:?}", pre.missing_items).contains("敏感"));
    // 预检只读。
    assert_eq!(
        (
            table_count("accounts"),
            table_count("type_groups"),
            table_count("categories"),
            table_count("members"),
            table_count("details"),
            table_count("import_batches"),
            table_count("configs"),
        ),
        before
    );

    // 无 resolution 的跳过入口整单拒且零写入。
    let skip_err = import_commit_skipping(
        path.clone(),
        NOW_MS,
        TZ_CN,
        Some(false),
        pre.source_sha256.clone(),
        vec![],
    )
    .unwrap_err();
    assert!(
        skip_err
            .message
            .starts_with("CSV_ERR:missing_item_unresolved:"),
        "{}",
        skip_err.message
    );
    // 不完整 resolution 同样整单拒且零写入。
    let mut partial = vec![
        create_res("account", "Q2缺账户", 0, "", ""),
        create_res("group", "Q2大类", 0, "", ""),
        create_res("category", "Q2小类", 0, "Q2大类", ""),
    ];
    let partial_err = import_commit_with_plan(
        path.clone(),
        NOW_MS,
        TZ_CN,
        Some(false),
        pre.source_sha256.clone(),
        partial.clone(),
        vec![],
    )
    .unwrap_err();
    assert!(partial_err
        .message
        .starts_with("CSV_ERR:missing_item_unresolved:"));
    assert_eq!(table_count("details"), before.4);
    assert_eq!(table_count("import_batches"), before.5);

    // 完整 resolution：两行在同一事务内建项/映射并导入。
    let mut resolutions = vec![
        create_res("account", "Q2缺账户", 0, "", ""),
        create_res("group", "Q2大类", 0, "", ""),
        create_res("category", "Q2小类", 0, "Q2大类", ""),
        create_res("group", "Q2借贷大类", 3, "", ""),
        create_res("category", "Q2借贷小类", 3, "Q2借贷大类", ""),
        create_res("account", "Q2缺对方", 0, "", ""),
        create_res("member", "Q2缺成员", 0, "", ""),
    ];
    resolutions[0].create_account_type = 1;
    resolutions[0].create_icon = "wallet".to_string();
    partial.push(create_res("group", "Q2借贷大类", 3, "", ""));
    let commit = import_commit_with_plan(
        path.clone(),
        NOW_MS,
        TZ_CN,
        Some(false),
        pre.source_sha256.clone(),
        resolutions,
        vec![],
    )
    .unwrap();
    assert_eq!(
        (
            commit.report.total,
            commit.report.imported,
            commit.report.skipped
        ),
        (2, 2, 0)
    );
    assert_eq!(
        commit.report.imported,
        commit.report.total - commit.report.skipped
    );
    assert!(commit.report.batch_id > 0);
    assert!(commit.report.issues.is_empty());
    assert_eq!(
        (
            commit.created_accounts,
            commit.created_groups,
            commit.created_categories,
            commit.created_members
        ),
        (2, 2, 2, 1)
    );
    assert_eq!(table_count("details") - before.4, 2, "two rows imported");
    assert_eq!(table_count("import_batches") - before.5, 1);
    assert_eq!(live_count("details"), 2);
    let detail_batch_rows: Vec<(i64, Option<i64>)> = with_conn_test(|conn| {
        let mut stmt = conn
            .prepare("SELECT from_src, import_batch_id FROM details WHERE deleted = 0 ORDER BY id")
            .unwrap();
        stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
            .unwrap()
            .map(Result::unwrap)
            .collect()
    });
    assert_eq!(detail_batch_rows.len(), 2);
    for (from_src, batch) in detail_batch_rows {
        assert_eq!(from_src, i64::from(rstar_core::source::IMPORT));
        assert_eq!(batch, Some(commit.report.batch_id));
    }
    let new_acc_id = account_id("Q2缺账户");
    let acc_row: (i32, Option<String>, i64, i64) = with_conn_test(|conn| {
        conn.query_row(
            "SELECT type, icon, opening_balance_cents, balance_cents
             FROM accounts WHERE id = ?1",
            [new_acc_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )
        .unwrap()
    });
    assert_eq!(acc_row.0, 1);
    assert_eq!(acc_row.1.as_deref(), Some("wallet"));
    assert_eq!(acc_row.2, 0);
    assert_eq!(acc_row.3, -1000);
    assert!(account_id("Q2缺对方") > 0);
    let cat_parent: String = with_conn_test(|conn| {
        conn.query_row(
            "SELECT g.name FROM categories c JOIN type_groups g ON g.id = c.group_id
             WHERE c.book_id = ?1 AND c.name = ?2 AND c.deleted = 0",
            rusqlite::params![BOOK, "Q2小类"],
            |r| r.get(0),
        )
        .unwrap()
    });
    assert_eq!(cat_parent, "Q2大类");

    // 导入后再次预检：缺项清空且复用指纹批次。
    let pre_after = import_preflight(path.clone(), NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            pre_after.total,
            pre_after.valid_rows,
            pre_after.needs_mapping_rows,
            pre_after.invalid_rows
        ),
        (2, 2, 0, 0)
    );
    assert!(pre_after.missing_items.is_empty());
    assert_eq!(pre_after.duplicate_batch_id, commit.report.batch_id);
    // 显式允许重复时复用新建项，不重复建。
    let reimport = import_commit_with_plan(
        path,
        NOW_MS + 1000,
        TZ_CN,
        Some(true),
        pre.source_sha256.clone(),
        vec![],
        vec![],
    )
    .unwrap();
    assert_eq!(reimport.report.imported, 2);
    assert_eq!(
        (
            reimport.created_accounts,
            reimport.created_groups,
            reimport.created_categories,
            reimport.created_members
        ),
        (0, 0, 0, 0)
    );
    assert_eq!(live_count("details"), 4);
}

#[test]
fn import_preflight_q2_mixed_rows_and_forced_group_priority() {
    let dir = tmp_dir("mixed");
    let _guard = bridge_guard_with_dir(dir.clone());

    // A：v1 混合行（坏日期 + 缺账户）整行归 Q4；纯缺项行进 missing_items/needs_mapping。
    let rows = [
        expense("2026-11-01 08:00:00", "10.00", "现金", "正常"),
        v1_row(
            "支出",
            "坏日期",
            "餐饮",
            "早餐",
            "20.00",
            "Q2混合缺账户",
            "",
            "",
            "CNY",
            "",
            "",
            "敏感混合备注",
        ),
        expense("2026-11-03 08:00:00", "30.00", "Q2纯缺账户", "敏感纯缺备注"),
    ];
    let path = write_file(&dir, "mixed.csv", &v1_csv(&rows));
    let pre = import_preflight(path.clone(), NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            pre.total,
            pre.valid_rows,
            pre.needs_mapping_rows,
            pre.invalid_rows
        ),
        (3, 1, 1, 1)
    );
    assert_plan_conserved(&pre);
    assert_eq!(pre.issues.len(), 1);
    assert_eq!(
        (pre.issues[0].line, pre.issues[0].code.as_str()),
        (3, "date_invalid")
    );
    assert!(!format!("{:?}", pre.issues).contains("敏感"));
    assert_eq!(pre.missing_items.len(), 1);
    assert_eq!(pre.missing_items[0].kind, "account");
    assert_eq!(pre.missing_items[0].name, "Q2纯缺账户");
    assert!(!format!("{:?}", pre.missing_items).contains("Q2混合缺账户"));
    let cash = account_id("现金");
    let resolution = vec![map_res("account", "Q2纯缺账户", 0, "", cash)];

    let skip_err = import_commit_skipping(
        path.clone(),
        NOW_MS,
        TZ_CN,
        Some(false),
        pre.source_sha256.clone(),
        vec![3],
    )
    .unwrap_err();
    assert!(
        skip_err
            .message
            .starts_with("CSV_ERR:missing_item_unresolved:"),
        "{}",
        skip_err.message
    );
    // 为混合行缺项提交 resolution：不属于 missing_items -> unresolved 零写入。
    let mut extra = resolution.clone();
    extra.push(map_res("account", "Q2混合缺账户", 0, "", cash));
    let extra_err = import_commit_with_plan(
        path.clone(),
        NOW_MS,
        TZ_CN,
        Some(false),
        pre.source_sha256.clone(),
        extra,
        vec![3],
    )
    .unwrap_err();
    assert!(extra_err
        .message
        .starts_with("CSV_ERR:missing_item_unresolved:"));
    // 不属于必跳整组的纯缺项行不得列入 skipped_lines。
    let skip_missing_err = import_commit_with_plan(
        path.clone(),
        NOW_MS,
        TZ_CN,
        Some(false),
        pre.source_sha256.clone(),
        resolution.clone(),
        vec![4],
    )
    .unwrap_err();
    assert!(skip_missing_err
        .message
        .starts_with("CSV_ERR:skip_line_not_invalid:"));
    // 未跳混合行：返回零导入拒绝报告、不建项/批次/明细。
    let rejected = import_commit_with_plan(
        path.clone(),
        NOW_MS,
        TZ_CN,
        Some(false),
        pre.source_sha256.clone(),
        resolution.clone(),
        vec![],
    )
    .unwrap();
    assert_eq!(
        (
            rejected.report.total,
            rejected.report.imported,
            rejected.report.skipped,
            rejected.report.batch_id
        ),
        (3, 0, 1, 0)
    );
    assert_eq!(rejected.report.issues.len(), 1);
    assert_eq!(
        (
            rejected.created_accounts,
            rejected.created_groups,
            rejected.created_categories,
            rejected.created_members
        ),
        (0, 0, 0, 0)
    );
    assert_eq!(table_count("details"), 0);
    assert_eq!(table_count("import_batches"), 0);
    // 跳过混合行 + 解析纯缺项 -> 成功且 imported = total - skipped。
    let commit = import_commit_with_plan(
        path.clone(),
        NOW_MS,
        TZ_CN,
        Some(false),
        pre.source_sha256.clone(),
        resolution,
        vec![3],
    )
    .unwrap();
    assert_eq!(
        (
            commit.report.total,
            commit.report.imported,
            commit.report.skipped
        ),
        (3, 2, 1)
    );
    assert_eq!(
        commit.report.imported,
        commit.report.total - commit.report.skipped
    );
    assert_eq!(commit.report.issues.len(), 1);
    assert_eq!(commit.report.issues[0].line, 3);
    assert_eq!(table_count("details"), 2);

    // B：v2 必跳整组（A 坏日期 + B 仅缺账户）全部成员归 invalid_rows，B 不进 missing_items。
    let make_group_file = |name: &str, base: u64| -> String {
        let mut a = v2_row("坏日期", "餐饮", "早餐", "50.00", "现金");
        a[18] = "普通".to_string();
        a[19] = row_key(base);
        a[12] = "敏感父单备注".to_string();
        let mut b = v2_row("2026-11-05 08:00:00", "", "", "3.00", "Q2组缺账户");
        b[18] = "退款子单".to_string();
        b[19] = row_key(base + 1);
        b[20] = row_key(base);
        let mut c = v2_row("2026-11-06 08:00:00", "餐饮", "早餐", "20.00", "现金");
        c[18] = "普通".to_string();
        c[19] = row_key(base + 2);
        write_file(&dir, name, &v2_csv(&[a, b, c]))
    };
    let group_path = make_group_file("group_skip.csv", 10);
    let group_pre = import_preflight(group_path.clone(), NOW_MS, TZ_CN).unwrap();
    assert_eq!(group_pre.format_version, "v2");
    assert_eq!(
        (
            group_pre.total,
            group_pre.valid_rows,
            group_pre.needs_mapping_rows,
            group_pre.invalid_rows
        ),
        (3, 1, 0, 2)
    );
    assert_plan_conserved(&group_pre);
    assert_eq!(group_pre.groups.len(), 1);
    assert_eq!(group_pre.groups[0].kind, "refund");
    assert_eq!(group_pre.groups[0].lines, vec![3, 4]);
    assert_eq!(group_pre.groups[0].parent_line, 3);
    assert!(group_pre.groups[0].has_invalid_line);
    assert!(group_pre.missing_items.is_empty());
    assert_eq!(group_pre.issues.len(), 1);
    assert_eq!(
        (group_pre.issues[0].line, group_pre.issues[0].code.as_str()),
        (3, "date_invalid")
    );

    let skip_report = import_commit_skipping(
        group_path,
        NOW_MS,
        TZ_CN,
        Some(false),
        group_pre.source_sha256.clone(),
        vec![3, 4],
    )
    .unwrap();
    assert_eq!(
        (skip_report.total, skip_report.imported, skip_report.skipped),
        (3, 1, 2)
    );
    assert_eq!(
        skip_report
            .issues
            .iter()
            .map(|i| (i.line, i.code.as_str()))
            .collect::<Vec<_>>(),
        vec![(3, "date_invalid"), (4, "skip_group_member")]
    );
    let details_before_plan = table_count("details");

    let plan_path = make_group_file("group_plan.csv", 30);
    let plan_pre = import_preflight(plan_path.clone(), NOW_MS, TZ_CN).unwrap();
    assert!(plan_pre.missing_items.is_empty());
    let partial = import_commit_with_plan(
        plan_path.clone(),
        NOW_MS,
        TZ_CN,
        Some(false),
        plan_pre.source_sha256.clone(),
        vec![],
        vec![3],
    )
    .unwrap_err();
    assert!(partial
        .message
        .starts_with("CSV_ERR:skip_group_incomplete:"));
    let partial_b = import_commit_with_plan(
        plan_path.clone(),
        NOW_MS,
        TZ_CN,
        Some(false),
        plan_pre.source_sha256.clone(),
        vec![],
        vec![4],
    )
    .unwrap_err();
    assert!(partial_b
        .message
        .starts_with("CSV_ERR:skip_group_incomplete:"));
    let group_res = import_commit_with_plan(
        plan_path.clone(),
        NOW_MS,
        TZ_CN,
        Some(false),
        plan_pre.source_sha256.clone(),
        vec![create_res("account", "Q2组缺账户", 0, "", "")],
        vec![3, 4],
    )
    .unwrap_err();
    assert!(group_res
        .message
        .starts_with("CSV_ERR:missing_item_unresolved:"));
    assert_eq!(table_count("details"), details_before_plan);
    let plan_commit = import_commit_with_plan(
        plan_path,
        NOW_MS,
        TZ_CN,
        Some(false),
        plan_pre.source_sha256.clone(),
        vec![],
        vec![3, 4],
    )
    .unwrap();
    assert_eq!(
        (
            plan_commit.report.total,
            plan_commit.report.imported,
            plan_commit.report.skipped
        ),
        (3, 1, 2)
    );
    assert_eq!(
        (
            plan_commit.created_accounts,
            plan_commit.created_groups,
            plan_commit.created_categories,
            plan_commit.created_members
        ),
        (0, 0, 0, 0)
    );
    assert_eq!(
        plan_commit
            .report
            .issues
            .iter()
            .map(|i| (i.line, i.code.as_str()))
            .collect::<Vec<_>>(),
        vec![(3, "date_invalid"), (4, "skip_group_member")]
    );
    assert_eq!(table_count("details"), details_before_plan + 1);
    let existed_missing: i64 = with_conn_test(|conn| {
        conn.query_row(
            "SELECT COUNT(*) FROM accounts WHERE book_id = ?1 AND name = 'Q2组缺账户' AND deleted = 0",
            [BOOK],
            |r| r.get(0),
        )
        .unwrap()
    });
    assert_eq!(existed_missing, 0);

    // C：全文件仅必跳整组 -> no_valid_rows 零写入（计划与跳过入口均拒）。
    let mut a = v2_row("坏日期", "餐饮", "早餐", "50.00", "现金");
    a[18] = "普通".to_string();
    a[19] = row_key(50);
    let mut b = v2_row("2026-11-05 08:00:00", "", "", "3.00", "Q2组缺账户");
    b[18] = "退款子单".to_string();
    b[19] = row_key(51);
    b[20] = row_key(50);
    let only_group = write_file(&dir, "only_group.csv", &v2_csv(&[a, b]));
    let only_pre = import_preflight(only_group.clone(), NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            only_pre.total,
            only_pre.valid_rows,
            only_pre.needs_mapping_rows,
            only_pre.invalid_rows
        ),
        (2, 0, 0, 2)
    );
    assert!(only_pre.missing_items.is_empty());
    let only_details = table_count("details");
    let only_batches = table_count("import_batches");
    for err in [
        import_commit_with_plan(
            only_group.clone(),
            NOW_MS,
            TZ_CN,
            Some(false),
            only_pre.source_sha256.clone(),
            vec![],
            vec![3, 4],
        )
        .unwrap_err(),
        import_commit_skipping(
            only_group,
            NOW_MS,
            TZ_CN,
            Some(false),
            only_pre.source_sha256.clone(),
            vec![3, 4],
        )
        .unwrap_err(),
    ] {
        assert!(
            err.message.starts_with("CSV_ERR:no_valid_rows:"),
            "{}",
            err.message
        );
    }
    assert_eq!(table_count("details"), only_details);
    assert_eq!(table_count("import_batches"), only_batches);
}

#[test]
fn import_preflight_q2_cross_parent_category_conflict_and_currency_map_only() {
    let dir = tmp_dir("conflict");
    let _guard = bridge_guard_with_dir(dir.clone());

    // A：跨父组同名小类（餐饮/交通均为支出大类），预检标冲突并给父组名。
    let rows = [
        v1_row(
            "支出",
            "2026-11-01 08:00:00",
            "餐饮",
            "Q2同名小类",
            "10.00",
            "现金",
            "",
            "",
            "CNY",
            "",
            "",
            "敏感冲突备注",
        ),
        v1_row(
            "支出",
            "2026-11-02 08:00:00",
            "交通",
            "Q2同名小类",
            "20.00",
            "现金",
            "",
            "",
            "CNY",
            "",
            "",
            "",
        ),
    ];
    let path = write_file(&dir, "conflict.csv", &v1_csv(&rows));
    let pre = import_preflight(path.clone(), NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            pre.total,
            pre.valid_rows,
            pre.needs_mapping_rows,
            pre.invalid_rows
        ),
        (2, 0, 2, 0)
    );
    assert_plan_conserved(&pre);
    assert!(pre.issues.is_empty());
    assert_eq!(pre.missing_items.len(), 2);
    let expected_parents = vec!["交通".to_string(), "餐饮".to_string()];
    for parent in ["餐饮", "交通"] {
        let item = find_missing(&pre, "category", "Q2同名小类", parent);
        assert!(item.name_conflict, "{item:?}");
        assert_eq!(item.conflicting_parent_groups, expected_parents);
        assert!(!item.ambiguous);
    }
    let before = (
        table_count("categories"),
        table_count("details"),
        table_count("import_batches"),
    );
    // 两个 create 都沿用原名 -> missing_item_conflict 零写入。
    let both_same = vec![
        create_res("category", "Q2同名小类", 0, "餐饮", ""),
        create_res("category", "Q2同名小类", 0, "交通", ""),
    ];
    let conflict_err = import_commit_with_plan(
        path.clone(),
        NOW_MS,
        TZ_CN,
        Some(false),
        pre.source_sha256.clone(),
        both_same,
        vec![],
    )
    .unwrap_err();
    assert!(
        conflict_err
            .message
            .starts_with("CSV_ERR:missing_item_conflict:"),
        "{}",
        conflict_err.message
    );
    assert!(!conflict_err.message.contains("Q2同名小类"));
    assert!(!conflict_err.message.contains("餐饮"));
    assert!(!conflict_err.message.contains("敏感"));
    // 映射到另一父组既有小类 -> choice_invalid。
    let dining_other = category_id("餐饮其它");
    let bad_parent_map = import_commit_with_plan(
        path.clone(),
        NOW_MS,
        TZ_CN,
        Some(false),
        pre.source_sha256.clone(),
        vec![
            create_res("category", "Q2同名小类", 0, "餐饮", ""),
            map_res("category", "Q2同名小类", 0, "交通", dining_other),
        ],
        vec![],
    )
    .unwrap_err();
    assert!(bad_parent_map
        .message
        .starts_with("CSV_ERR:missing_item_choice_invalid:"));
    assert_eq!(
        (
            table_count("categories"),
            table_count("details"),
            table_count("import_batches")
        ),
        before
    );
    // 为其中一个改不同 create_name -> 一次成功分别挂到各自父组。
    let good = vec![
        create_res("category", "Q2同名小类", 0, "餐饮", ""),
        create_res("category", "Q2同名小类", 0, "交通", "Q2同名小类B"),
    ];
    let commit = import_commit_with_plan(
        path,
        NOW_MS,
        TZ_CN,
        Some(false),
        pre.source_sha256.clone(),
        good,
        vec![],
    )
    .unwrap();
    assert_eq!(commit.report.imported, 2);
    assert_eq!(commit.created_categories, 2);
    let parent_of = |name: &str| -> String {
        with_conn_test(|conn| {
            conn.query_row(
                "SELECT g.name FROM categories c JOIN type_groups g ON g.id = c.group_id
                 WHERE c.book_id = ?1 AND c.name = ?2 AND c.deleted = 0",
                rusqlite::params![BOOK, name],
                |r| r.get(0),
            )
            .unwrap()
        })
    };
    assert_eq!(parent_of("Q2同名小类"), "餐饮");
    assert_eq!(parent_of("Q2同名小类B"), "交通");

    // B：与当前账本存活小类跨父组同名 -> name_conflict + create_name_duplicate。
    let existing_path = write_file(
        &dir,
        "existing_conflict.csv",
        &v1_csv(&[v1_row(
            "支出",
            "2026-11-03 08:00:00",
            "交通",
            "餐饮其它",
            "10.00",
            "现金",
            "",
            "",
            "CNY",
            "",
            "",
            "",
        )]),
    );
    let existing_pre = import_preflight(existing_path.clone(), NOW_MS, TZ_CN).unwrap();
    assert_eq!(existing_pre.needs_mapping_rows, 1);
    let existing_item = find_missing(&existing_pre, "category", "餐饮其它", "交通");
    assert!(existing_item.name_conflict);
    assert!(existing_item
        .conflicting_parent_groups
        .contains(&"餐饮".to_string()));
    assert!(existing_item
        .conflicting_parent_groups
        .contains(&"交通".to_string()));
    let before_existing = (
        table_count("categories"),
        table_count("details"),
        table_count("import_batches"),
    );
    let dup_err = import_commit_with_plan(
        existing_path.clone(),
        NOW_MS,
        TZ_CN,
        Some(false),
        existing_pre.source_sha256.clone(),
        vec![create_res("category", "餐饮其它", 0, "交通", "")],
        vec![],
    )
    .unwrap_err();
    assert!(
        dup_err
            .message
            .starts_with("CSV_ERR:create_name_duplicate:"),
        "{}",
        dup_err.message
    );
    let mismatch_err = import_commit_with_plan(
        existing_path.clone(),
        NOW_MS,
        TZ_CN,
        Some(false),
        existing_pre.source_sha256.clone(),
        vec![map_res("category", "餐饮其它", 0, "交通", dining_other)],
        vec![],
    )
    .unwrap_err();
    assert!(mismatch_err
        .message
        .starts_with("CSV_ERR:missing_item_choice_invalid:"));
    assert_eq!(
        (
            table_count("categories"),
            table_count("details"),
            table_count("import_batches")
        ),
        before_existing
    );
    let created = import_commit_with_plan(
        existing_path,
        NOW_MS,
        TZ_CN,
        Some(false),
        existing_pre.source_sha256.clone(),
        vec![create_res(
            "category",
            "餐饮其它",
            0,
            "交通",
            "Q2交通新增类",
        )],
        vec![],
    )
    .unwrap();
    assert_eq!(created.report.imported, 1);
    assert_eq!(created.created_categories, 1);
    assert_eq!(parent_of("Q2交通新增类"), "交通");

    // C：币种只能 map_existing，create 拒 choice_invalid。
    let fx_currency_id = with_conn_test(|conn| {
        conn.execute(
            "INSERT INTO currencies(code, name, rate_x1000, use, auto, custom, sort, deleted,
                 symbol, decimals, decimals_unknown, rate_e8, rate_source, rate_date, rate_updated_ms)
             VALUES ('Q2FX', 'Q2测试币', 7123, 1, 0, 0, 1, 0, '$', 2, 0, 712340000, 'manual', '', 0)",
            [],
        )
        .unwrap();
        conn.last_insert_rowid()
    });
    let cur_path = write_file(
        &dir,
        "currency.csv",
        &v1_csv(&[v1_row(
            "支出",
            "2026-11-04 08:00:00",
            "餐饮",
            "早餐",
            "71.23",
            "现金",
            "",
            "",
            "Q2币",
            "10.00",
            "7123",
            "敏感币种备注",
        )]),
    );
    let cur_pre = import_preflight(cur_path.clone(), NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            cur_pre.total,
            cur_pre.valid_rows,
            cur_pre.needs_mapping_rows,
            cur_pre.invalid_rows
        ),
        (1, 0, 1, 0)
    );
    assert_eq!(cur_pre.missing_items.len(), 1);
    let cur_item = find_missing(&cur_pre, "currency", "Q2币", "");
    assert_eq!(cur_item.kind, "currency");
    assert_eq!(cur_item.detail_type, 0);
    assert!(!cur_item.ambiguous);
    let cur_before = (
        table_count("details"),
        table_count("import_batches"),
        table_count("configs"),
    );
    let skip_err = import_commit_skipping(
        cur_path.clone(),
        NOW_MS,
        TZ_CN,
        Some(false),
        cur_pre.source_sha256.clone(),
        vec![],
    )
    .unwrap_err();
    assert!(skip_err
        .message
        .starts_with("CSV_ERR:missing_item_unresolved:"));
    let create_cur_err = import_commit_with_plan(
        cur_path.clone(),
        NOW_MS,
        TZ_CN,
        Some(false),
        cur_pre.source_sha256.clone(),
        vec![create_res("currency", "Q2币", 0, "", "")],
        vec![],
    )
    .unwrap_err();
    assert!(create_cur_err
        .message
        .starts_with("CSV_ERR:missing_item_choice_invalid:"));
    assert!(!create_cur_err.message.contains("Q2币"));
    assert_eq!(
        (
            table_count("details"),
            table_count("import_batches"),
            table_count("configs")
        ),
        cur_before
    );
    let cur_commit = import_commit_with_plan(
        cur_path,
        NOW_MS,
        TZ_CN,
        Some(false),
        cur_pre.source_sha256.clone(),
        vec![map_res("currency", "Q2币", 0, "", fx_currency_id)],
        vec![],
    )
    .unwrap();
    assert_eq!(cur_commit.report.imported, 1);
    assert_eq!(
        (
            cur_commit.created_accounts,
            cur_commit.created_groups,
            cur_commit.created_categories,
            cur_commit.created_members
        ),
        (0, 0, 0, 0)
    );
    let row: (i64, Option<i64>, i64) = with_conn_test(|conn| {
        conn.query_row(
            "SELECT currency_id, currency_amount_cents, currency_rate_x1000
             FROM details WHERE deleted = 0 ORDER BY id DESC LIMIT 1",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .unwrap()
    });
    assert_eq!(row, (fx_currency_id, Some(1000), 7123));
    assert_eq!(table_count("details"), cur_before.0 + 1);
}

#[test]
fn import_preflight_q2_ambiguous_candidates_errors_sanitized() {
    let dir = tmp_dir("ambiguous");
    let _guard = bridge_guard_with_dir(dir.clone());
    with_conn_test(|conn| {
        for _ in 0..2 {
            conn.execute(
                "INSERT INTO accounts(book_id, type, name, currency_id)
                 VALUES (?1, 0, 'Q2重名账户', 0)",
                [BOOK],
            )
            .unwrap();
        }
    });
    let ids: Vec<i64> = with_conn_test(|conn| {
        let mut stmt = conn
            .prepare(
                "SELECT id FROM accounts
                 WHERE book_id = ?1 AND name = 'Q2重名账户' AND deleted = 0 ORDER BY id",
            )
            .unwrap();
        stmt.query_map([BOOK], |r| r.get(0))
            .unwrap()
            .map(Result::unwrap)
            .collect()
    });
    assert_eq!(ids.len(), 2);
    let cash = account_id("现金");
    let path = write_file(
        &dir,
        "ambiguous.csv",
        &v1_csv(&[expense(
            "2026-11-01 08:00:00",
            "10.00",
            "Q2重名账户",
            "敏感重名备注",
        )]),
    );
    let pre = import_preflight(path.clone(), NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            pre.total,
            pre.valid_rows,
            pre.needs_mapping_rows,
            pre.invalid_rows
        ),
        (1, 0, 1, 0)
    );
    assert_eq!(pre.missing_items.len(), 1);
    let item = &pre.missing_items[0];
    assert_eq!(item.kind, "account");
    assert_eq!(item.name, "Q2重名账户");
    assert!(item.ambiguous);
    assert_eq!(item.candidates.len(), 2);
    let cand_ids: Vec<i64> = item.candidates.iter().map(|c| c.id).collect();
    assert_eq!(cand_ids, ids);
    for cand in &item.candidates {
        assert_eq!(cand.name, "Q2重名账户");
        assert_eq!(cand.kind, "account");
        assert_eq!(cand.detail_type, 0);
        assert!(cand.parent_group_name.is_empty());
    }
    assert!(!format!("{:?}", pre.missing_items).contains("敏感"));
    let before = (
        table_count("accounts"),
        table_count("details"),
        table_count("import_batches"),
        table_count("configs"),
    );

    let mut errors = vec![import_commit_with_plan(
        path.clone(),
        NOW_MS,
        TZ_CN,
        Some(false),
        pre.source_sha256.clone(),
        vec![],
        vec![],
    )
    .unwrap_err()];
    errors.push(
        import_commit_skipping(
            path.clone(),
            NOW_MS,
            TZ_CN,
            Some(false),
            pre.source_sha256.clone(),
            vec![],
        )
        .unwrap_err(),
    );
    errors.push(
        import_commit_with_plan(
            path.clone(),
            NOW_MS,
            TZ_CN,
            Some(false),
            pre.source_sha256.clone(),
            vec![map_res("account", "Q2重名账户", 0, "", cash)],
            vec![],
        )
        .unwrap_err(),
    );
    errors.push(
        import_commit_with_plan(
            path.clone(),
            NOW_MS,
            TZ_CN,
            Some(false),
            pre.source_sha256.clone(),
            vec![create_res("account", "Q2重名账户", 0, "", "")],
            vec![],
        )
        .unwrap_err(),
    );
    let mut bad_action = create_res("account", "Q2重名账户", 0, "", "Q2新名");
    bad_action.action = "bogus".to_string();
    errors.push(
        import_commit_with_plan(
            path.clone(),
            NOW_MS,
            TZ_CN,
            Some(false),
            pre.source_sha256.clone(),
            vec![bad_action],
            vec![],
        )
        .unwrap_err(),
    );
    let mut bad_kind = create_res("account", "Q2重名账户", 0, "", "Q2新名");
    bad_kind.create_account_type = 99;
    errors.push(
        import_commit_with_plan(
            path.clone(),
            NOW_MS,
            TZ_CN,
            Some(false),
            pre.source_sha256.clone(),
            vec![bad_kind],
            vec![],
        )
        .unwrap_err(),
    );
    let codes: Vec<&str> = errors
        .iter()
        .map(|e| e.message.split(':').nth(1).unwrap_or(""))
        .collect();
    assert_eq!(
        codes,
        vec![
            "missing_item_unresolved",
            "missing_item_unresolved",
            "missing_item_ambiguous",
            "create_name_duplicate",
            "missing_item_choice_invalid",
            "missing_item_choice_invalid",
        ]
    );
    for err in &errors {
        assert!(err.message.starts_with("CSV_ERR:"), "{}", err.message);
        assert!(!err.message.contains("Q2重名账户"), "{}", err.message);
        assert!(!err.message.contains("敏感"), "{}", err.message);
    }
    assert_eq!(
        (
            table_count("accounts"),
            table_count("details"),
            table_count("import_batches"),
            table_count("configs")
        ),
        before
    );

    // 重名歧义时用不同 create_name 新建成功，陌生名字只写库不落错误。
    let created = import_commit_with_plan(
        path,
        NOW_MS,
        TZ_CN,
        Some(false),
        pre.source_sha256.clone(),
        vec![create_res("account", "Q2重名账户", 0, "", "Q2重名新账户")],
        vec![],
    )
    .unwrap();
    assert_eq!(created.report.imported, 1);
    assert_eq!(created.created_accounts, 1);
    let new_id = account_id("Q2重名新账户");
    assert!(new_id > 0);
    let detail_acc: i64 = with_conn_test(|conn| {
        conn.query_row(
            "SELECT account_id FROM details WHERE deleted = 0 ORDER BY id DESC LIMIT 1",
            [],
            |r| r.get(0),
        )
        .unwrap()
    });
    assert_eq!(detail_acc, new_id);
    let existing_dups: i64 = with_conn_test(|conn| {
        conn.query_row(
            "SELECT COUNT(*) FROM accounts
             WHERE book_id = ?1 AND name = 'Q2重名账户' AND deleted = 0",
            [BOOK],
            |r| r.get(0),
        )
        .unwrap()
    });
    assert_eq!(existing_dups, 2);
}

#[test]
fn import_preflight_q2_no_valid_rows_limits_and_stale() {
    let dir = tmp_dir("limits");
    let _guard = bridge_guard_with_dir(dir.clone());

    // ① 全坏行：计划提交与跳过提交均 no_valid_rows 零写入。
    let all_bad = v1_csv(&[
        expense("坏日期1", "10.00", "现金", ""),
        expense("坏日期2", "20.00", "现金", ""),
    ]);
    let bad_path = write_file(&dir, "all_bad.csv", &all_bad);
    let bad_pre = import_preflight(bad_path.clone(), NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            bad_pre.total,
            bad_pre.valid_rows,
            bad_pre.needs_mapping_rows,
            bad_pre.invalid_rows
        ),
        (2, 0, 0, 2)
    );
    assert!(bad_pre.missing_items.is_empty());
    let before = (
        table_count("details"),
        table_count("import_batches"),
        table_count("configs"),
    );
    for err in [
        import_commit_with_plan(
            bad_path.clone(),
            NOW_MS,
            TZ_CN,
            Some(false),
            bad_pre.source_sha256.clone(),
            vec![],
            vec![2, 3],
        )
        .unwrap_err(),
        import_commit_skipping(
            bad_path,
            NOW_MS,
            TZ_CN,
            Some(false),
            bad_pre.source_sha256.clone(),
            vec![2, 3],
        )
        .unwrap_err(),
    ] {
        assert!(
            err.message.starts_with("CSV_ERR:no_valid_rows:"),
            "{}",
            err.message
        );
    }
    assert_eq!(
        (
            table_count("details"),
            table_count("import_batches"),
            table_count("configs")
        ),
        before
    );

    // 超过 200 个唯一缺项：missing_items 截断为 200 并拒 too_many_missing_items。
    let many_rows: Vec<Vec<String>> = (0..201)
        .map(|i| expense("2026-11-01 08:00:00", "10.00", &format!("Q2批缺{i}"), ""))
        .collect();
    let many_path = write_file(&dir, "many_missing.csv", &v1_csv(&many_rows));
    let many_pre = import_preflight(many_path.clone(), NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            many_pre.total,
            many_pre.valid_rows,
            many_pre.needs_mapping_rows,
            many_pre.invalid_rows
        ),
        (201, 0, 201, 0)
    );
    assert_eq!(many_pre.missing_items.len(), 200);
    assert!(many_pre.missing_items_truncated);
    assert!(!many_pre.issues_truncated);
    assert!(many_pre.issues.is_empty());
    assert_plan_conserved(&many_pre);
    let resolutions: Vec<ImportItemResolutionDto> = (0..200)
        .map(|i| create_res("account", &format!("Q2批缺{i}"), 0, "", ""))
        .collect();
    let many_err = import_commit_with_plan(
        many_path.clone(),
        NOW_MS,
        TZ_CN,
        Some(false),
        many_pre.source_sha256.clone(),
        resolutions,
        vec![],
    )
    .unwrap_err();
    assert!(
        many_err
            .message
            .starts_with("CSV_ERR:too_many_missing_items:"),
        "{}",
        many_err.message
    );
    let skip_err = import_commit_skipping(
        many_path,
        NOW_MS,
        TZ_CN,
        Some(false),
        many_pre.source_sha256.clone(),
        vec![],
    )
    .unwrap_err();
    assert!(skip_err
        .message
        .starts_with("CSV_ERR:missing_item_unresolved:"));
    assert_eq!(
        (
            table_count("details"),
            table_count("import_batches"),
            table_count("configs")
        ),
        before
    );

    // 源绑定：改源字节后旧 SHA 提交 stale 零写入。
    let ok_path = write_file(
        &dir,
        "stale.csv",
        &v1_csv(&[expense("2026-11-02 08:00:00", "10.00", "现金", "")]),
    );
    let ok_pre = import_preflight(ok_path.clone(), NOW_MS, TZ_CN).unwrap();
    assert_eq!(
        (
            ok_pre.valid_rows,
            ok_pre.needs_mapping_rows,
            ok_pre.invalid_rows
        ),
        (1, 0, 0)
    );
    std::fs::write(
        dir.join("stale.csv"),
        format!(
            "{}\r\n",
            v1_csv(&[expense("2026-11-02 08:00:00", "10.00", "现金", "")])
        ),
    )
    .unwrap();
    let stale = import_commit_with_plan(
        ok_path,
        NOW_MS,
        TZ_CN,
        Some(false),
        ok_pre.source_sha256,
        vec![],
        vec![],
    )
    .unwrap_err();
    assert!(stale.message.starts_with("CSV_ERR:preflight_stale:"));
    assert_eq!(table_count("details"), before.0);
    assert_eq!(table_count("import_batches"), before.1);
}
