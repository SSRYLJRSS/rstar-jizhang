//! 账户初始化包（rstar-account-init-v1）解析、预检、单事务 upsert 与导出回归（ADR-0097）。

#![allow(clippy::unwrap_used, clippy::expect_used)]

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};

use rstar_storage::account_init::{
    account_init_commit, account_init_csv, account_init_preflight, FILE_MARKER, FORMAT_VERSION,
    HEADER_LINE,
};
use rstar_storage::repo::account::{Account, AccountRepo};
use rstar_storage::tabular_import::sha256_hex;
use rstar_storage::{open_memory, seed, StorageError};
use rusqlite::Connection;

static SEQ: AtomicUsize = AtomicUsize::new(0);

fn temp_dir(tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "rstar-account-init-{tag}-{}-{}",
        std::process::id(),
        SEQ.fetch_add(1, Ordering::Relaxed)
    ));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn seeded() -> Connection {
    let conn = open_memory().unwrap();
    seed::seed_default_data(&conn).unwrap();
    seed::ensure_preset_currencies(&conn).unwrap();
    conn
}

fn empty_book(conn: &Connection, name: &str, currency_id: i64) -> i64 {
    conn.execute(
        "INSERT INTO books(name, currency_id) VALUES (?1, ?2)",
        rusqlite::params![name, currency_id],
    )
    .unwrap();
    conn.last_insert_rowid()
}

fn write_file(dir: &Path, name: &str, bytes: &[u8]) -> PathBuf {
    let path = dir.join(name);
    std::fs::write(&path, bytes).unwrap();
    path
}

#[allow(clippy::too_many_arguments)]
fn row(
    name: &str,
    kind: &str,
    icon: &str,
    currency: &str,
    opening: &str,
    limit: &str,
    billing: &str,
    repay: &str,
    include: &str,
) -> Vec<String> {
    [
        name, kind, icon, currency, opening, limit, billing, repay, include,
    ]
    .into_iter()
    .map(str::to_string)
    .collect()
}

fn csv_escape(field: &str) -> String {
    if field.contains([',', '"', '\n', '\r']) {
        let mut out = String::from("\"");
        for ch in field.chars() {
            if ch == '"' {
                out.push('"');
            }
            out.push(ch);
        }
        out.push('"');
        out
    } else {
        field.to_string()
    }
}

fn init_csv(rows: &[Vec<String>]) -> String {
    let mut out = format!("\u{FEFF}{FILE_MARKER}\r\n{HEADER_LINE}\r\n");
    for row in rows {
        assert_eq!(row.len(), 9);
        out.push_str(
            &row.iter()
                .map(|cell| csv_escape(cell))
                .collect::<Vec<_>>()
                .join(","),
        );
        out.push_str("\r\n");
    }
    out
}

fn err_text<T: std::fmt::Debug>(result: Result<T, StorageError>) -> String {
    result.expect_err("expected error").to_string()
}

fn assert_err<T: std::fmt::Debug>(result: Result<T, StorageError>, code: &str) {
    let text = err_text(result);
    assert!(text.contains(code), "expected `{code}` in `{text}`");
}

fn live_accounts(conn: &Connection, book_id: i64) -> Vec<Account> {
    AccountRepo::new(conn).list_by_book(book_id).unwrap()
}

fn live_count(conn: &Connection, book_id: i64) -> i64 {
    conn.query_row(
        "SELECT COUNT(*) FROM accounts WHERE book_id = ?1 AND deleted = 0",
        [book_id],
        |r| r.get(0),
    )
    .unwrap()
}

fn find_account(conn: &Connection, book_id: i64, name: &str) -> Account {
    live_accounts(conn, book_id)
        .into_iter()
        .find(|a| a.name == name)
        .unwrap_or_else(|| panic!("account `{name}` not found"))
}

#[test]
fn preflight_is_read_only_and_commit_creates_all_eight_types() {
    let conn = seeded();
    let book_id = empty_book(&conn, "初始化空账本", 0);
    let dir = temp_dir("types");
    let rows = vec![
        row(
            "现金账户",
            "现金",
            "cash-icon",
            "CNY",
            "123.45",
            "",
            "",
            "",
            "",
        ),
        row(
            "储蓄卡账户",
            "储蓄卡",
            "",
            "人民币",
            "-50.00",
            "",
            "",
            "",
            "否",
        ),
        row(
            "信用卡账户",
            "信用卡",
            "card-icon",
            "cny",
            "0",
            "5000.00",
            "5",
            "20",
            "是",
        ),
        row("净资产账户", "净资产", "net", "", "100", "", "", "", "是"),
        row("投资账户", "投资", "inv", "CNY", "", "", "", "", "否"),
        row("储值卡账户", "储值卡", "", "CNY", "200.50", "", "", "", ""),
        row("虚拟账户", "虚拟", "", "", "0.00", "", "", "", "否"),
        row(
            "借款负债账户",
            "借款负债",
            "loan",
            "",
            "-999.99",
            "",
            "",
            "",
            "是",
        ),
    ];
    let csv = init_csv(&rows);
    let path = write_file(&dir, "accounts.csv", csv.as_bytes());
    let pre = account_init_preflight(&conn, book_id, &path).unwrap();
    assert_eq!(pre.book_id, book_id);
    assert_eq!(pre.book_name, "初始化空账本");
    assert_eq!(pre.format_version, FORMAT_VERSION);
    assert_eq!(pre.source_sha256, sha256_hex(csv.as_bytes()));
    assert_eq!(pre.total, 8);
    assert_eq!(pre.create_count, 8);
    assert_eq!(pre.keep_count, 0);
    assert_eq!(pre.update_candidate_count, 0);
    assert_eq!(pre.invalid_rows, 0);
    assert!(
        pre.create_count + pre.keep_count + pre.update_candidate_count + pre.invalid_rows
            == pre.total
    );
    assert!(pre.issues.is_empty());
    assert_eq!(pre.items.len(), 8);
    for (idx, item) in pre.items.iter().enumerate() {
        assert_eq!(item.line, idx as i64 + 3);
        assert_eq!(item.currency_code, "CNY");
        assert!(!item.opening_ignored);
    }
    assert_eq!(pre.items[0].name, "现金账户");
    assert_eq!(pre.items[0].kind, 0);
    assert_eq!(pre.items[0].icon, "cash-icon");
    assert_eq!(pre.items[0].opening_balance_cents, 12_345);
    assert!(pre.items[0].include_in_net);
    assert_eq!(pre.items[1].kind, 1);
    assert_eq!(pre.items[1].opening_balance_cents, -5_000);
    assert!(!pre.items[1].include_in_net);
    assert_eq!(pre.items[2].kind, 2);
    assert_eq!(pre.items[2].limit_cents, 500_000);
    assert_eq!(pre.items[2].billing_date, 5);
    assert_eq!(pre.items[2].repay_date, 20);
    assert_eq!(pre.items[7].kind, 7);
    assert_eq!(pre.items[7].opening_balance_cents, -99_999);

    // 预检只读：账户表无任何变化。
    assert_eq!(live_count(&conn, book_id), 0);

    let report =
        account_init_commit(&conn, book_id, &path, &sha256_hex(csv.as_bytes()), &[]).unwrap();
    assert_eq!(report.book_id, book_id);
    assert_eq!(report.total, 8);
    assert_eq!(report.created, 8);
    assert_eq!(report.updated, 0);
    assert_eq!(report.kept, 0);
    assert_eq!(report.invalid_rows, 0);
    assert!(report.issues.is_empty());

    let accounts = live_accounts(&conn, book_id);
    assert_eq!(accounts.len(), 8);
    assert_eq!(
        accounts.iter().map(|a| a.sort).collect::<Vec<_>>(),
        (1..=8).collect::<Vec<_>>()
    );
    for a in &accounts {
        assert_eq!(a.currency_id, 0);
        assert_eq!(a.balance_cents, a.opening_balance_cents);
        assert_eq!(a.repay_day_type, Some(0));
        assert_eq!(a.billing_day_mode, 0);
        assert_eq!(a.hide_type, 0);
        assert!(!a.deleted);
        assert!(a.card_num.is_none());
        assert!(a.remark.is_none());
        assert!(a.shared_limit_group.is_none());
        assert!(a.expire_date.is_none());
    }
    let cash = find_account(&conn, book_id, "现金账户");
    assert_eq!(cash.kind, 0);
    assert_eq!(cash.icon.as_deref(), Some("cash-icon"));
    assert_eq!(cash.opening_balance_cents, 12_345);
    assert_eq!(cash.balance_cents, 12_345);
    assert_eq!(cash.limit_cents, None);
    assert_eq!(cash.billing_date, None);
    assert_eq!(cash.repay_date, None);
    assert!(cash.include_in_net);

    let savings = find_account(&conn, book_id, "储蓄卡账户");
    assert_eq!(savings.kind, 1);
    assert_eq!(savings.icon, None);
    assert_eq!(savings.opening_balance_cents, -5_000);
    assert_eq!(savings.balance_cents, -5_000);
    assert!(!savings.include_in_net);

    let credit = find_account(&conn, book_id, "信用卡账户");
    assert_eq!(credit.kind, 2);
    assert_eq!(credit.icon.as_deref(), Some("card-icon"));
    assert_eq!(credit.limit_cents, Some(500_000));
    assert_eq!(credit.billing_date, Some(5));
    assert_eq!(credit.repay_date, Some(20));
    assert_eq!(credit.billing_day_mode, 0);
    assert_eq!(credit.repay_day_type, Some(0));
    assert!(credit.include_in_net);

    let loan = find_account(&conn, book_id, "借款负债账户");
    assert_eq!(loan.kind, 7);
    assert_eq!(loan.icon.as_deref(), Some("loan"));
    assert_eq!(loan.opening_balance_cents, -99_999);
    assert_eq!(loan.balance_cents, -99_999);
    assert!(loan.include_in_net);
}

#[test]
fn existing_kept_by_default_and_explicit_update_preserves_opening_and_balance() {
    let conn = seeded();
    let book_id = empty_book(&conn, "已有账户账本", 0);
    let existing_id = AccountRepo::new(&conn)
        .insert(&Account {
            book_id,
            kind: 1,
            name: " 已有账户 ".to_string(),
            icon: Some("old".to_string()),
            currency_id: 0,
            balance_cents: 60_000,
            opening_balance_cents: 50_000,
            limit_cents: Some(999),
            billing_date: Some(2),
            repay_date: Some(3),
            repay_day_type: Some(1),
            include_in_net: false,
            hide_type: 1,
            card_num: Some("6222000011112222".to_string()),
            remark: Some("保留备注".to_string()),
            shared_limit_group: Some("保留共享组".to_string()),
            sort: 7,
            expire_date: Some(123_456),
            billing_day_mode: 1,
            checked: true,
            ..Default::default()
        })
        .unwrap();
    let dir = temp_dir("existing");
    let rows = vec![row(
        "已有账户",
        "信用卡",
        "new-icon",
        "CNY",
        "1000.00",
        "5000.00",
        "10",
        "15",
        "是",
    )];
    let csv = init_csv(&rows);
    let path = write_file(&dir, "existing.csv", csv.as_bytes());
    let sha = sha256_hex(csv.as_bytes());

    let pre = account_init_preflight(&conn, book_id, &path).unwrap();
    assert_eq!(pre.total, 1);
    assert_eq!(pre.create_count, 0);
    assert_eq!(pre.keep_count, 0);
    assert_eq!(pre.update_candidate_count, 1);
    assert_eq!(pre.invalid_rows, 0);
    assert_eq!(pre.items.len(), 1);
    assert_eq!(pre.items[0].name, "已有账户");
    assert_eq!(
        pre.items[0].action,
        rstar_storage::account_init::AccountInitAction::UpdateCandidate
    );
    assert!(pre.items[0].opening_ignored);
    assert_eq!(pre.items[0].opening_balance_cents, 100_000);
    assert_eq!(
        find_account(&conn, book_id, " 已有账户 ").opening_balance_cents,
        50_000
    );

    let kept = account_init_commit(&conn, book_id, &path, &sha, &[]).unwrap();
    assert_eq!(kept.total, 1);
    assert_eq!((kept.created, kept.updated, kept.kept), (0, 0, 1));
    assert_eq!(kept.invalid_rows, 0);
    let after_keep = AccountRepo::new(&conn).get(existing_id).unwrap();
    assert_eq!(after_keep.opening_balance_cents, 50_000);
    assert_eq!(after_keep.balance_cents, 60_000);
    assert_eq!(after_keep.kind, 1);
    assert_eq!(after_keep.icon.as_deref(), Some("old"));
    assert_eq!(after_keep.limit_cents, Some(999));
    assert_eq!(after_keep.billing_date, Some(2));
    assert_eq!(after_keep.repay_date, Some(3));
    assert!(!after_keep.include_in_net);
    assert_eq!(after_keep.card_num.as_deref(), Some("6222000011112222"));
    assert_eq!(after_keep.remark.as_deref(), Some("保留备注"));
    assert_eq!(after_keep.shared_limit_group.as_deref(), Some("保留共享组"));
    assert_eq!(after_keep.sort, 7);
    assert_eq!(after_keep.hide_type, 1);
    assert_eq!(after_keep.repay_day_type, Some(1));
    assert_eq!(after_keep.billing_day_mode, 1);
    assert_eq!(after_keep.name, " 已有账户 ");

    let updated =
        account_init_commit(&conn, book_id, &path, &sha, &[" 已有账户 ".to_string()]).unwrap();
    assert_eq!((updated.created, updated.updated, updated.kept), (0, 1, 0));
    let after_update = AccountRepo::new(&conn).get(existing_id).unwrap();
    assert_eq!(after_update.name, " 已有账户 ");
    assert_eq!(after_update.kind, 2);
    assert_eq!(after_update.icon.as_deref(), Some("new-icon"));
    assert_eq!(after_update.limit_cents, Some(500_000));
    assert_eq!(after_update.billing_date, Some(10));
    assert_eq!(after_update.repay_date, Some(15));
    assert_eq!(after_update.repay_day_type, Some(0));
    assert_eq!(after_update.billing_day_mode, 0);
    assert!(after_update.include_in_net);
    assert_eq!(after_update.opening_balance_cents, 50_000);
    assert_eq!(after_update.balance_cents, 60_000);
    assert_eq!(after_update.currency_id, 0);
    assert_eq!(after_update.card_num.as_deref(), Some("6222000011112222"));
    assert_eq!(after_update.remark.as_deref(), Some("保留备注"));
    assert_eq!(
        after_update.shared_limit_group.as_deref(),
        Some("保留共享组")
    );
    assert_eq!(after_update.sort, 7);
    assert_eq!(after_update.expire_date, Some(123_456));
    assert_eq!(after_update.hide_type, 1);
    assert!(after_update.checked);

    let repeat_update =
        account_init_commit(&conn, book_id, &path, &sha, &["已有账户".to_string()]).unwrap();
    assert_eq!(
        (
            repeat_update.created,
            repeat_update.updated,
            repeat_update.kept
        ),
        (0, 1, 0)
    );
    let after_repeat = AccountRepo::new(&conn).get(existing_id).unwrap();
    assert_eq!(after_repeat, after_update);

    // 显式更新为非信用卡：额度/日期按类型清空，期初/余额/卡号仍保持。
    let non_credit_rows = vec![row(
        "已有账户",
        "投资",
        "",
        "CNY",
        "999.00",
        "0",
        "0",
        "0",
        "否",
    )];
    let non_credit_csv = init_csv(&non_credit_rows);
    let non_credit_path = write_file(&dir, "non-credit.csv", non_credit_csv.as_bytes());
    let non_credit_report = account_init_commit(
        &conn,
        book_id,
        &non_credit_path,
        &sha256_hex(non_credit_csv.as_bytes()),
        &["已有账户".to_string()],
    )
    .unwrap();
    assert_eq!(
        (
            non_credit_report.created,
            non_credit_report.updated,
            non_credit_report.kept
        ),
        (0, 1, 0)
    );
    let after_non_credit = AccountRepo::new(&conn).get(existing_id).unwrap();
    assert_eq!(after_non_credit.kind, 4);
    assert_eq!(after_non_credit.icon, None);
    assert_eq!(after_non_credit.limit_cents, None);
    assert_eq!(after_non_credit.billing_date, None);
    assert_eq!(after_non_credit.repay_date, None);
    assert!(!after_non_credit.include_in_net);
    assert_eq!(after_non_credit.opening_balance_cents, 50_000);
    assert_eq!(after_non_credit.balance_cents, 60_000);
    assert_eq!(after_non_credit.name, " 已有账户 ");
    assert_eq!(
        after_non_credit.card_num.as_deref(),
        Some("6222000011112222")
    );
    assert_eq!(after_non_credit.sort, 7);

    // 新建账户幂等重跑：第二次全部保持，不重复建、不叠加期初。
    let new_rows = vec![row(
        "幂等新建",
        "现金",
        "",
        "CNY",
        "12.34",
        "",
        "",
        "",
        "是",
    )];
    let new_csv = init_csv(&new_rows);
    let new_path = write_file(&dir, "new.csv", new_csv.as_bytes());
    let new_sha = sha256_hex(new_csv.as_bytes());
    let created = account_init_commit(&conn, book_id, &new_path, &new_sha, &[]).unwrap();
    assert_eq!((created.created, created.updated, created.kept), (1, 0, 0));
    let rerun = account_init_commit(&conn, book_id, &new_path, &new_sha, &[]).unwrap();
    assert_eq!((rerun.created, rerun.updated, rerun.kept), (0, 0, 1));
    assert_eq!(live_count(&conn, book_id), 2);
    let new_account = find_account(&conn, book_id, "幂等新建");
    assert_eq!(new_account.opening_balance_cents, 1_234);
    assert_eq!(new_account.balance_cents, 1_234);
}

#[test]
fn validation_negatives_block_package_with_zero_writes() {
    let conn = seeded();
    let book_id = empty_book(&conn, "负例账本", 0);
    let dir = temp_dir("negatives");
    let cases: Vec<(&str, Vec<String>, &str)> = vec![
        (
            "empty-name",
            row("   ", "现金", "", "", "", "", "", "", ""),
            "account_name_invalid",
        ),
        (
            "nul-name",
            row("坏\0名称", "现金", "", "", "", "", "", "", ""),
            "account_name_invalid",
        ),
        (
            "type",
            row("类型坏", "未知类型", "", "", "", "", "", "", ""),
            "account_type_invalid",
        ),
        (
            "icon",
            row("图标长", "现金", &"图".repeat(65), "", "", "", "", "", ""),
            "account_icon_too_long",
        ),
        (
            "currency",
            row("币种坏", "现金", "", "USD", "", "", "", "", ""),
            "FX_ERR:currency_invalid",
        ),
        (
            "opening-comma",
            row("期初坏1", "现金", "", "", "1,000.00", "", "", "", ""),
            "account_opening_invalid",
        ),
        (
            "opening-scale",
            row("期初坏2", "现金", "", "", "1.234", "", "", "", ""),
            "account_opening_invalid",
        ),
        (
            "opening-exp",
            row("期初坏3", "现金", "", "", "1e3", "", "", "", ""),
            "account_opening_invalid",
        ),
        (
            "opening-range",
            row("期初坏4", "现金", "", "", "100000000000.01", "", "", "", ""),
            "account_opening_invalid",
        ),
        (
            "limit",
            row("额度坏", "信用卡", "", "", "", "-1", "", "", ""),
            "account_limit_invalid",
        ),
        (
            "limit-not-allowed",
            row("额度不允许", "现金", "", "", "", "100", "", "", ""),
            "account_field_not_allowed",
        ),
        (
            "billing-not-allowed",
            row("账单日不允许", "储蓄卡", "", "", "", "", "5", "", ""),
            "account_field_not_allowed",
        ),
        (
            "repay-not-allowed",
            row("还款日不允许", "投资", "", "", "", "", "", "5", ""),
            "account_field_not_allowed",
        ),
        (
            "billing",
            row("账单日坏", "信用卡", "", "", "", "", "32", "", ""),
            "account_billing_date_invalid",
        ),
        (
            "repay",
            row("还款日坏", "信用卡", "", "", "", "", "", "32", ""),
            "account_repay_date_invalid",
        ),
        (
            "include",
            row("净资产坏", "现金", "", "", "", "", "", "", "yes"),
            "include_in_net_invalid",
        ),
    ];
    for (tag, invalid_row, expected_code) in cases {
        let csv = init_csv(&[invalid_row]);
        let path = write_file(&dir, &format!("{tag}.csv"), csv.as_bytes());
        let pre = account_init_preflight(&conn, book_id, &path).unwrap();
        assert_eq!(pre.total, 1, "{tag}");
        assert_eq!(pre.invalid_rows, 1, "{tag}");
        assert_eq!(pre.create_count, 0, "{tag}");
        assert!(pre.items.is_empty(), "{tag}");
        assert_eq!(pre.issues.len(), 1, "{tag}");
        assert_eq!(pre.issues[0].code, expected_code, "{tag}");
        assert!(
            !pre.issues[0].reason.contains("未知类型") && !pre.issues[0].reason.contains("1,000"),
            "reason must be sanitized: {tag}"
        );
        let report =
            account_init_commit(&conn, book_id, &path, &sha256_hex(csv.as_bytes()), &[]).unwrap();
        assert_eq!(report.total, 1, "{tag}");
        assert_eq!(
            (report.created, report.updated, report.kept),
            (0, 0, 0),
            "{tag}"
        );
        assert_eq!(report.invalid_rows, 1, "{tag}");
        assert_eq!(report.issues[0].code, expected_code, "{tag}");
        assert_eq!(live_count(&conn, book_id), 0, "{tag}");
    }

    let columns_csv = format!("{FILE_MARKER}\r\n{HEADER_LINE}\r\n少列,现金\r\n");
    let columns_path = write_file(&dir, "columns.csv", columns_csv.as_bytes());
    let columns_pre = account_init_preflight(&conn, book_id, &columns_path).unwrap();
    assert_eq!(columns_pre.invalid_rows, 1);
    assert_eq!(columns_pre.issues[0].code, "column_count");
    assert_eq!(columns_pre.items.len(), 0);
    let columns_report = account_init_commit(
        &conn,
        book_id,
        &columns_path,
        &sha256_hex(columns_csv.as_bytes()),
        &[],
    )
    .unwrap();
    assert_eq!(columns_report.invalid_rows, 1);
    assert_eq!(columns_report.issues[0].code, "column_count");
    assert_eq!(live_count(&conn, book_id), 0);

    // 非信用卡填空或 0 允许，不产生错误。
    let allowed = init_csv(&[row("非信用卡零值", "现金", "", "", "", "0", "0", "0", "")]);
    let allowed_path = write_file(&dir, "allowed.csv", allowed.as_bytes());
    let pre_allowed = account_init_preflight(&conn, book_id, &allowed_path).unwrap();
    assert_eq!(pre_allowed.invalid_rows, 0);
    assert_eq!(pre_allowed.items.len(), 1);

    // 文件内重复名：重复行报错，整包零写入。
    let dup_csv = init_csv(&[
        row("重复账户", "现金", "", "", "1", "", "", "", ""),
        row(" 重复账户 ", "现金", "", "", "2", "", "", "", ""),
    ]);
    let dup_path = write_file(&dir, "dup.csv", dup_csv.as_bytes());
    let pre_dup = account_init_preflight(&conn, book_id, &dup_path).unwrap();
    assert_eq!(pre_dup.total, 2);
    assert_eq!(pre_dup.create_count, 1);
    assert_eq!(pre_dup.invalid_rows, 1);
    assert_eq!(pre_dup.issues[0].line, 4);
    assert_eq!(pre_dup.issues[0].code, "account_dup_in_file");
    assert_eq!(pre_dup.items.len(), 1);
    let dup_report = account_init_commit(
        &conn,
        book_id,
        &dup_path,
        &sha256_hex(dup_csv.as_bytes()),
        &[],
    )
    .unwrap();
    assert_eq!(
        (dup_report.created, dup_report.updated, dup_report.kept),
        (0, 0, 0)
    );
    assert_eq!(dup_report.invalid_rows, 1);
    assert_eq!(live_count(&conn, book_id), 0);

    // 账本重名：account_ambiguous 阻塞，零写入。
    let amb_book = empty_book(&conn, "重名账本", 0);
    for idx in 0..2 {
        AccountRepo::new(&conn)
            .insert(&Account {
                book_id: amb_book,
                name: "重名账户".to_string(),
                sort: idx + 1,
                ..Default::default()
            })
            .unwrap();
    }
    let amb_csv = init_csv(&[row("重名账户", "现金", "", "", "", "", "", "", "")]);
    let amb_path = write_file(&dir, "amb.csv", amb_csv.as_bytes());
    let amb_pre = account_init_preflight(&conn, amb_book, &amb_path).unwrap();
    assert_eq!(amb_pre.invalid_rows, 1);
    assert_eq!(amb_pre.items.len(), 0);
    assert_eq!(amb_pre.issues[0].code, "account_ambiguous");
    let amb_report = account_init_commit(
        &conn,
        amb_book,
        &amb_path,
        &sha256_hex(amb_csv.as_bytes()),
        &[],
    )
    .unwrap();
    assert_eq!(amb_report.invalid_rows, 1);
    assert_eq!(amb_report.issues[0].code, "account_ambiguous");
    assert_eq!(live_count(&conn, amb_book), 2);

    // 已有账户非主币：FX_ERR:currency_invalid 阻塞，零写入。
    let fx_book = empty_book(&conn, "旧外币账本", 0);
    let fx_id = AccountRepo::new(&conn)
        .insert(&Account {
            book_id: fx_book,
            name: "旧外币账户".to_string(),
            currency_id: 99,
            opening_balance_cents: 123,
            balance_cents: 123,
            ..Default::default()
        })
        .unwrap();
    let fx_csv = init_csv(&[row(
        "旧外币账户",
        "现金",
        "",
        "CNY",
        "999.00",
        "",
        "",
        "",
        "",
    )]);
    let fx_path = write_file(&dir, "fx.csv", fx_csv.as_bytes());
    let fx_report = account_init_commit(
        &conn,
        fx_book,
        &fx_path,
        &sha256_hex(fx_csv.as_bytes()),
        &[],
    )
    .unwrap();
    assert_eq!(fx_report.invalid_rows, 1);
    assert_eq!(fx_report.issues[0].code, "FX_ERR:currency_invalid");
    let fx_after = AccountRepo::new(&conn).get(fx_id).unwrap();
    assert_eq!(fx_after.opening_balance_cents, 123);
    assert_eq!(fx_after.currency_id, 99);
}

#[test]
fn file_level_errors_stale_and_selection_failures_leave_zero_writes() {
    let conn = seeded();
    let book_id = empty_book(&conn, "文件错误账本", 0);
    let dir = temp_dir("file-errors");

    let bad_utf8 = write_file(&dir, "bad-utf8.csv", &[0xff, 0xfe, 0xfd]);
    let bad_utf8_sha = sha256_hex(&[0xff, 0xfe, 0xfd]);
    assert_err(
        account_init_preflight(&conn, book_id, &bad_utf8),
        "CSV_ERR:invalid_utf8",
    );
    assert_err(
        account_init_commit(&conn, book_id, &bad_utf8, &bad_utf8_sha, &[]),
        "CSV_ERR:invalid_utf8",
    );

    let v2 = write_file(&dir, "v2.csv", b"#rstar-account-init-v2\r\n");
    assert_err(
        account_init_preflight(&conn, book_id, &v2),
        "CSV_ERR:account_init_version_unsupported",
    );

    let wrong_marker = write_file(&dir, "wrong-marker.csv", b"#other\r\n");
    assert_err(
        account_init_preflight(&conn, book_id, &wrong_marker),
        "CSV_ERR:invalid_header",
    );

    let wrong_header = write_file(
        &dir,
        "wrong-header.csv",
        format!("{FILE_MARKER}\r\n名称,类型\r\n").as_bytes(),
    );
    assert_err(
        account_init_preflight(&conn, book_id, &wrong_header),
        "CSV_ERR:invalid_header",
    );

    let many_rows: Vec<Vec<String>> = (0..=2000)
        .map(|idx| row(&format!("行{idx}"), "现金", "", "", "1", "", "", "", ""))
        .collect();
    let many = init_csv(&many_rows);
    let many_path = write_file(&dir, "many.csv", many.as_bytes());
    assert_err(
        account_init_preflight(&conn, book_id, &many_path),
        "CSV_ERR:too_many_rows",
    );
    assert_eq!(live_count(&conn, book_id), 0);

    let existing_id = AccountRepo::new(&conn)
        .insert(&Account {
            book_id,
            name: "已有".to_string(),
            opening_balance_cents: 777,
            balance_cents: 777,
            ..Default::default()
        })
        .unwrap();
    let csv = init_csv(&[
        row("已有", "现金", "", "CNY", "100.00", "", "", "", ""),
        row("新账户", "现金", "", "CNY", "200.00", "", "", "", ""),
    ]);
    let path = write_file(&dir, "selection.csv", csv.as_bytes());
    let sha = sha256_hex(csv.as_bytes());
    let stale = account_init_commit(&conn, book_id, &path, "wrong-sha", &[]).unwrap_err();
    assert!(stale.to_string().contains("preflight_stale"), "{stale}");
    for bad in [
        vec!["未知".to_string()],
        vec!["新账户".to_string()],
        vec!["已有".to_string(), "已有".to_string()],
    ] {
        let err = account_init_commit(&conn, book_id, &path, &sha, &bad).unwrap_err();
        assert!(
            err.to_string().contains("update_selection_invalid"),
            "{err}"
        );
    }
    assert_eq!(live_count(&conn, book_id), 1);
    let unchanged = AccountRepo::new(&conn).get(existing_id).unwrap();
    assert_eq!(unchanged.opening_balance_cents, 777);
    assert_eq!(unchanged.balance_cents, 777);
}

#[test]
fn commit_rolls_back_when_insert_or_update_trigger_fails() {
    let conn = seeded();
    let book_id = empty_book(&conn, "回滚账本", 0);
    let existing_id = AccountRepo::new(&conn)
        .insert(&Account {
            book_id,
            name: "已有账户".to_string(),
            icon: Some("旧图标".to_string()),
            opening_balance_cents: 50_000,
            balance_cents: 60_000,
            ..Default::default()
        })
        .unwrap();
    let dir = temp_dir("rollback");
    conn.execute_batch(
        "CREATE TRIGGER fail_account_insert BEFORE INSERT ON accounts
         WHEN NEW.name = '触发失败'
         BEGIN SELECT RAISE(ABORT, 'injected insert'); END;",
    )
    .unwrap();
    let insert_csv = init_csv(&[
        row("正常新建", "现金", "", "CNY", "100.00", "", "", "", ""),
        row("触发失败", "现金", "", "CNY", "200.00", "", "", "", ""),
    ]);
    let insert_path = write_file(&dir, "insert-fail.csv", insert_csv.as_bytes());
    let err = account_init_commit(
        &conn,
        book_id,
        &insert_path,
        &sha256_hex(insert_csv.as_bytes()),
        &[],
    )
    .unwrap_err();
    assert!(err.to_string().contains("injected insert"), "{err}");
    assert_eq!(live_count(&conn, book_id), 1);
    assert!(live_accounts(&conn, book_id)
        .iter()
        .all(|a| a.name != "正常新建"));

    conn.execute_batch("DROP TRIGGER fail_account_insert;")
        .unwrap();
    conn.execute_batch(
        "CREATE TRIGGER fail_account_update BEFORE UPDATE ON accounts
         WHEN NEW.name = '已有账户' AND NEW.icon = '更新失败图标'
         BEGIN SELECT RAISE(ABORT, 'injected update'); END;",
    )
    .unwrap();
    let update_csv = init_csv(&[
        row("另一新建", "现金", "", "CNY", "300.00", "", "", "", ""),
        row(
            "已有账户",
            "现金",
            "更新失败图标",
            "CNY",
            "999.00",
            "",
            "",
            "",
            "",
        ),
    ]);
    let update_path = write_file(&dir, "update-fail.csv", update_csv.as_bytes());
    let err = account_init_commit(
        &conn,
        book_id,
        &update_path,
        &sha256_hex(update_csv.as_bytes()),
        &["已有账户".to_string()],
    )
    .unwrap_err();
    assert!(err.to_string().contains("injected update"), "{err}");
    assert_eq!(live_count(&conn, book_id), 1);
    let after = AccountRepo::new(&conn).get(existing_id).unwrap();
    assert_eq!(after.icon.as_deref(), Some("旧图标"));
    assert_eq!(after.opening_balance_cents, 50_000);
    assert_eq!(after.balance_cents, 60_000);
}

#[test]
fn export_roundtrip_privacy_and_duplicate_name_boundaries() {
    let conn = seeded();
    let book_a = empty_book(&conn, "导出源账本", 0);
    let first_id = AccountRepo::new(&conn)
        .insert(&Account {
            book_id: book_a,
            kind: 0,
            name: "餐饮,账户".to_string(),
            icon: Some("图标,甲".to_string()),
            currency_id: 0,
            balance_cents: 999_999,
            opening_balance_cents: 12_345,
            include_in_net: true,
            sort: 1,
            card_num: Some("6222000011112222".to_string()),
            remark: Some("秘密备注".to_string()),
            shared_limit_group: Some("秘密共享组".to_string()),
            expire_date: Some(999),
            max_limit_cents: Some(88_888),
            ..Default::default()
        })
        .unwrap();
    AccountRepo::new(&conn)
        .insert(&Account {
            book_id: book_a,
            kind: 2,
            name: "信用\"卡".to_string(),
            icon: Some("图标,乙".to_string()),
            currency_id: 0,
            balance_cents: -5_000,
            opening_balance_cents: -5_000,
            limit_cents: Some(500_000),
            billing_date: Some(5),
            repay_date: Some(25),
            include_in_net: false,
            sort: 2,
            ..Default::default()
        })
        .unwrap();
    let (content, accounts) = account_init_csv(&conn, book_a).unwrap();
    assert_eq!(accounts, 2);
    assert!(content.starts_with(&format!("\u{FEFF}{FILE_MARKER}\r\n{HEADER_LINE}\r\n")));
    assert!(content.contains("\"餐饮,账户\""));
    assert!(content.contains("\"信用\"\"卡\""));
    for secret in [
        "6222000011112222",
        "秘密备注",
        "秘密共享组",
        "9999.99",
        "888.88",
    ] {
        assert!(
            !content.contains(secret),
            "export leaked {secret}: {content}"
        );
    }

    let book_b = empty_book(&conn, "导出目标账本", 0);
    let dir = temp_dir("export");
    let path = write_file(&dir, "exported.csv", content.as_bytes());
    let sha = sha256_hex(content.as_bytes());
    let pre = account_init_preflight(&conn, book_b, &path).unwrap();
    assert_eq!(pre.total, 2);
    assert_eq!(pre.create_count, 2);
    assert_eq!(pre.invalid_rows, 0);
    let report = account_init_commit(&conn, book_b, &path, &sha, &[]).unwrap();
    assert_eq!((report.created, report.updated, report.kept), (2, 0, 0));
    let imported = live_accounts(&conn, book_b);
    assert_eq!(imported.len(), 2);
    let a = imported.iter().find(|a| a.name == "餐饮,账户").unwrap();
    assert_eq!(a.kind, 0);
    assert_eq!(a.icon.as_deref(), Some("图标,甲"));
    assert_eq!(a.opening_balance_cents, 12_345);
    assert_eq!(a.balance_cents, 12_345);
    assert!(a.include_in_net);
    assert_eq!(a.limit_cents, None);
    assert_eq!(a.billing_date, None);
    assert_eq!(a.repay_date, None);
    assert_eq!(a.card_num, None);
    assert_eq!(a.remark, None);
    assert_eq!(a.shared_limit_group, None);
    let b = imported.iter().find(|a| a.name == "信用\"卡").unwrap();
    assert_eq!(b.kind, 2);
    assert_eq!(b.icon.as_deref(), Some("图标,乙"));
    assert_eq!(b.opening_balance_cents, -5_000);
    assert_eq!(b.balance_cents, -5_000);
    assert_eq!(b.limit_cents, Some(500_000));
    assert_eq!(b.billing_date, Some(5));
    assert_eq!(b.repay_date, Some(25));
    assert!(!b.include_in_net);

    let rerun = account_init_commit(&conn, book_b, &path, &sha, &[]).unwrap();
    assert_eq!((rerun.created, rerun.updated, rerun.kept), (0, 0, 2));
    let after_rerun = live_accounts(&conn, book_b);
    assert_eq!(after_rerun.len(), 2);
    assert_eq!(
        after_rerun
            .iter()
            .find(|a| a.name == "餐饮,账户")
            .unwrap()
            .opening_balance_cents,
        12_345
    );

    // 同账本存活重名（含仅首尾空白差异 trim 相同）阻断导出。
    let dup_id = AccountRepo::new(&conn)
        .insert(&Account {
            book_id: book_a,
            name: " 餐饮,账户 ".to_string(),
            sort: 99,
            ..Default::default()
        })
        .unwrap();
    let dup_err = err_text(account_init_csv(&conn, book_a));
    assert!(
        dup_err.contains("account_export_duplicate_name"),
        "{dup_err}"
    );
    // 改名/处理后重新导出成功；软删同名不计。
    AccountRepo::new(&conn).soft_delete(dup_id).unwrap();
    let (after_fix, count) = account_init_csv(&conn, book_a).unwrap();
    assert_eq!(count, 2);
    assert!(after_fix.contains("\"餐饮,账户\""));
    let _ = first_id;
}

#[test]
fn soft_deleted_and_cross_book_same_name_do_not_match() {
    let conn = seeded();
    let book_a = empty_book(&conn, "账本A", 0);
    let book_b = empty_book(&conn, "账本B", 0);
    let deleted_id = AccountRepo::new(&conn)
        .insert(&Account {
            book_id: book_a,
            name: "软删同名".to_string(),
            opening_balance_cents: 123,
            balance_cents: 123,
            deleted: true,
            ..Default::default()
        })
        .unwrap();
    AccountRepo::new(&conn)
        .insert(&Account {
            book_id: book_b,
            name: "跨账本同名".to_string(),
            opening_balance_cents: 999,
            balance_cents: 999,
            ..Default::default()
        })
        .unwrap();
    let dir = temp_dir("isolation");
    let csv = init_csv(&[
        row("软删同名", "现金", "", "CNY", "456.78", "", "", "", ""),
        row("跨账本同名", "现金", "", "CNY", "12.34", "", "", "", ""),
    ]);
    let path = write_file(&dir, "isolation.csv", csv.as_bytes());
    let pre = account_init_preflight(&conn, book_a, &path).unwrap();
    assert_eq!(pre.create_count, 2);
    assert_eq!(pre.update_candidate_count, 0);
    let report =
        account_init_commit(&conn, book_a, &path, &sha256_hex(csv.as_bytes()), &[]).unwrap();
    assert_eq!((report.created, report.updated, report.kept), (2, 0, 0));
    let old_deleted = AccountRepo::new(&conn).get(deleted_id).unwrap();
    assert!(old_deleted.deleted);
    assert_eq!(old_deleted.opening_balance_cents, 123);
    let new_live = find_account(&conn, book_a, "软删同名");
    assert_ne!(new_live.id, deleted_id);
    assert_eq!(new_live.opening_balance_cents, 45_678);
    let cross = find_account(&conn, book_a, "跨账本同名");
    assert_eq!(cross.opening_balance_cents, 1_234);
    let other = find_account(&conn, book_b, "跨账本同名");
    assert_eq!(other.opening_balance_cents, 999);
}

#[test]
fn zero_decimal_book_currency_uses_strict_whole_units() {
    let conn = seeded();
    let jpy_id: i64 = conn
        .query_row(
            "SELECT id FROM currencies WHERE code = 'JPY' AND deleted = 0",
            [],
            |r| r.get(0),
        )
        .unwrap();
    let book_id = empty_book(&conn, "日元账本", jpy_id);
    let dir = temp_dir("jpy");
    let csv = init_csv(&[row("日元现金", "现金", "", "jpy", "123", "", "", "", "")]);
    let path = write_file(&dir, "jpy.csv", csv.as_bytes());
    let pre = account_init_preflight(&conn, book_id, &path).unwrap();
    assert_eq!(pre.invalid_rows, 0);
    assert_eq!(pre.items[0].currency_code, "JPY");
    assert_eq!(pre.items[0].opening_balance_cents, 12_300);
    let report =
        account_init_commit(&conn, book_id, &path, &sha256_hex(csv.as_bytes()), &[]).unwrap();
    assert_eq!(report.created, 1);
    let cash = find_account(&conn, book_id, "日元现金");
    assert_eq!(cash.currency_id, jpy_id);
    assert_eq!(cash.opening_balance_cents, 12_300);
    assert_eq!(cash.balance_cents, 12_300);

    let (content, count) = account_init_csv(&conn, book_id).unwrap();
    assert_eq!(count, 1);
    assert!(content.contains("日元现金,现金,,JPY,123,,,,"), "{content}");
    assert!(!content.contains("123.00"));

    let bad_csv = init_csv(&[row("日元小数", "现金", "", "JPY", "12.34", "", "", "", "")]);
    let bad_path = write_file(&dir, "jpy-bad.csv", bad_csv.as_bytes());
    let bad = account_init_commit(
        &conn,
        book_id,
        &bad_path,
        &sha256_hex(bad_csv.as_bytes()),
        &[],
    )
    .unwrap();
    assert_eq!(bad.invalid_rows, 1);
    assert_eq!(bad.issues[0].code, "account_opening_invalid");
    assert_eq!(live_count(&conn, book_id), 1);

    let target_book = empty_book(&conn, "日元目标账本", jpy_id);
    let exported_path = write_file(&dir, "jpy-export.csv", content.as_bytes());
    let report = account_init_commit(
        &conn,
        target_book,
        &exported_path,
        &sha256_hex(content.as_bytes()),
        &[],
    )
    .unwrap();
    assert_eq!(report.created, 1);
    let roundtrip = find_account(&conn, target_book, "日元现金");
    assert_eq!(roundtrip.currency_id, jpy_id);
    assert_eq!(roundtrip.opening_balance_cents, 12_300);
}

#[test]
fn export_blocks_live_foreign_currency_account_and_ignores_deleted_or_other_books() {
    let conn = seeded();
    let usd_id: i64 = conn
        .query_row(
            "SELECT id FROM currencies WHERE code = 'USD' AND deleted = 0",
            [],
            |r| r.get(0),
        )
        .unwrap();
    let book_a = empty_book(&conn, "主币账本", 0);
    let book_b = empty_book(&conn, "外币账本", 0);
    let home_id = AccountRepo::new(&conn)
        .insert(&Account {
            book_id: book_a,
            name: "同名".to_string(),
            currency_id: 0,
            ..Default::default()
        })
        .unwrap();
    // 跨账本的外币账户不影响 book_a。
    AccountRepo::new(&conn)
        .insert(&Account {
            book_id: book_b,
            name: "别账本美元".to_string(),
            currency_id: usd_id,
            ..Default::default()
        })
        .unwrap();
    let foreign_id = AccountRepo::new(&conn)
        .insert(&Account {
            book_id: book_a,
            name: "美元账户".to_string(),
            currency_id: usd_id,
            ..Default::default()
        })
        .unwrap();
    // 同时有同名存活账户时先报外币阻断（币种是格式前提）。
    AccountRepo::new(&conn)
        .insert(&Account {
            book_id: book_a,
            name: " 同名 ".to_string(),
            currency_id: 0,
            ..Default::default()
        })
        .unwrap();
    let err = err_text(account_init_csv(&conn, book_a));
    assert!(err.contains("account_export_foreign_currency"), "{err}");
    assert!(!err.contains("account_export_duplicate_name"), "{err}");

    // 软删外币与软删重名后，即便 currency_audit=1 也不阻断导出。
    AccountRepo::new(&conn).soft_delete(foreign_id).unwrap();
    conn.execute(
        "UPDATE accounts SET deleted = 1 WHERE book_id = ?1 AND name = ' 同名 '",
        [book_a],
    )
    .unwrap();
    conn.execute(
        "UPDATE books SET currency_audit = 1 WHERE id = ?1",
        [book_a],
    )
    .unwrap();
    let (content, count) = account_init_csv(&conn, book_a).unwrap();
    assert_eq!(count, 1);
    assert!(content.contains("同名,现金"), "{content}");
    assert_eq!(AccountRepo::new(&conn).get(home_id).unwrap().currency_id, 0);

    // 该外币账号仍存活时（仅 currency_audit=0）同样阻断，证明不依赖 audit 标记。
    let book_c = empty_book(&conn, "审计零账本", 0);
    AccountRepo::new(&conn)
        .insert(&Account {
            book_id: book_c,
            name: "美元账户C".to_string(),
            currency_id: usd_id,
            ..Default::default()
        })
        .unwrap();
    assert_err(
        account_init_csv(&conn, book_c),
        "account_export_foreign_currency",
    );
}
