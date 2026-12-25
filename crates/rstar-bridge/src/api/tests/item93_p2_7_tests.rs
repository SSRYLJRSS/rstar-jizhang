//! Item 93-P2-7：账户初始化包 Bridge API/DTO、预检/提交、导出与顺序衔接回归。
//!
//! 全部使用合成临时文件与临时库数据，不触碰真实账单或外部文件。

#![allow(clippy::unwrap_used, clippy::expect_used)]

use super::*;

use rstar_storage::account_init::{FILE_MARKER, FORMAT_VERSION, HEADER_LINE};
use rstar_storage::repo::{AccountRepo, ConfigRepo};
use rstar_storage::seed::DEFAULT_BOOK_ID;
use rstar_storage::tabular_import::sha256_hex;

const BOOK: i64 = DEFAULT_BOOK_ID;
const TZ_CN: i64 = 8 * 3_600_000;
const NOW_MS: i64 = 1_786_761_000_000;

fn tmp_dir(tag: &str) -> std::path::PathBuf {
    let dir = unique_temp_dir(&format!("item93-p2-7-{tag}"));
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

fn book_account_count(book_id: i64) -> i64 {
    with_conn_test(|conn| {
        conn.query_row(
            "SELECT COUNT(*) FROM accounts WHERE book_id = ?1 AND deleted = 0",
            [book_id],
            |r| r.get(0),
        )
        .unwrap()
    })
}

fn account_name(id: i64) -> String {
    with_conn_test(|conn| {
        conn.query_row("SELECT name FROM accounts WHERE id = ?1", [id], |r| {
            r.get(0)
        })
        .unwrap()
    })
}

fn live_account_id(name: &str) -> i64 {
    with_conn_test(|conn| {
        conn.query_row(
            "SELECT id FROM accounts WHERE book_id = ?1 AND name = ?2 AND deleted = 0",
            rusqlite::params![BOOK, name],
            |r| r.get(0),
        )
        .unwrap()
    })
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

fn write_file(dir: &std::path::Path, name: &str, text: &str) -> String {
    let path = dir.join(name);
    std::fs::write(&path, text.as_bytes()).unwrap();
    path.to_string_lossy().into_owned()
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

#[test]
fn account_init_preflight_readonly_commit_and_rerun_contract() {
    let dir = tmp_dir("contract");
    let _guard = bridge_guard_with_dir(dir.clone());
    with_conn_test(|conn| {
        conn.execute(
            "UPDATE accounts SET opening_balance_cents = 50000, balance_cents = 60000 WHERE id = 1",
            [],
        )
        .unwrap();
    });
    let csv = init_csv(&[
        row(
            "现金",
            "现金",
            "现金图标",
            "CNY",
            "1000.00",
            "",
            "",
            "",
            "是",
        ),
        row(
            "桥接新账户",
            "信用卡",
            "新卡图标",
            "人民币",
            "0",
            "5000.00",
            "5",
            "20",
            "否",
        ),
    ]);
    let path = write_file(&dir, "contract.csv", &csv);
    let sha = sha256_hex(csv.as_bytes());
    let before_accounts = book_account_count(BOOK);
    let before_configs = table_count("configs");

    let pre = account_init_preflight(path.clone()).unwrap();
    assert_eq!(pre.book_id, BOOK);
    assert_eq!(pre.book_name, "日常账本");
    assert_eq!(pre.format_version, FORMAT_VERSION);
    assert_eq!(pre.source_sha256, sha);
    assert_eq!(pre.total, 2);
    assert_eq!(pre.create_count, 1);
    assert_eq!(pre.keep_count, 0);
    assert_eq!(pre.update_candidate_count, 1);
    assert_eq!(pre.invalid_rows, 0);
    assert_eq!(
        pre.create_count + pre.keep_count + pre.update_candidate_count + pre.invalid_rows,
        pre.total
    );
    assert!(pre.issues.is_empty());
    assert_eq!(pre.items.len(), 2);
    let existing = &pre.items[0];
    assert_eq!(existing.name, "现金");
    assert_eq!(existing.action, AccountInitActionDto::UpdateCandidate);
    assert!(existing.opening_ignored);
    assert_eq!(existing.opening_balance_cents, 100_000);
    assert_eq!(existing.currency_code, "CNY");
    let creating = &pre.items[1];
    assert_eq!(creating.name, "桥接新账户");
    assert_eq!(creating.kind, 2);
    assert_eq!(creating.icon, "新卡图标");
    assert_eq!(creating.currency_code, "CNY");
    assert_eq!(creating.opening_balance_cents, 0);
    assert_eq!(creating.limit_cents, 500_000);
    assert_eq!(creating.billing_date, 5);
    assert_eq!(creating.repay_date, 20);
    assert!(!creating.include_in_net);
    assert_eq!(creating.action, AccountInitActionDto::Create);
    assert!(!creating.opening_ignored);
    // 预检只读：账户与 config 不变。
    assert_eq!(book_account_count(BOOK), before_accounts);
    assert_eq!(table_count("configs"), before_configs);

    let stale = account_init_commit(path.clone(), "wrong-sha".to_string(), vec![]).unwrap_err();
    assert!(
        stale.message.contains("preflight_stale"),
        "{}",
        stale.message
    );
    assert_eq!(book_account_count(BOOK), before_accounts);

    let report = account_init_commit(path.clone(), sha.clone(), vec!["现金".to_string()]).unwrap();
    assert_eq!(report.book_id, BOOK);
    assert_eq!(report.total, 2);
    assert_eq!(report.created, 1);
    assert_eq!(report.updated, 1);
    assert_eq!(report.kept, 0);
    assert_eq!(report.invalid_rows, 0);
    assert!(report.issues.is_empty());
    with_conn_test(|conn| {
        let accounts = AccountRepo::new(conn).list_by_book(BOOK).unwrap();
        let cash = accounts.iter().find(|a| a.id == 1).unwrap();
        assert_eq!(
            (cash.opening_balance_cents, cash.balance_cents),
            (50_000, 60_000)
        );
        assert_eq!(cash.icon.as_deref(), Some("现金图标"));
        let created = accounts
            .iter()
            .find(|a| a.name == "桥接新账户" && !a.deleted)
            .unwrap();
        assert_eq!(created.kind, 2);
        assert_eq!(
            (created.opening_balance_cents, created.balance_cents),
            (0, 0)
        );
        assert_eq!(created.limit_cents, Some(500_000));
        assert_eq!(
            (created.billing_date, created.repay_date),
            (Some(5), Some(20))
        );
        assert!(!created.include_in_net);
        assert_eq!(created.currency_id, 0);
    });
    let new_id = live_account_id("桥接新账户");
    assert_eq!(account_name(new_id), "桥接新账户");

    let rerun = account_init_commit(path, sha, vec![]).unwrap();
    assert_eq!(
        (rerun.created, rerun.updated, rerun.kept, rerun.invalid_rows),
        (0, 0, 2, 0)
    );
    assert_eq!(book_account_count(BOOK), before_accounts + 1);
}

#[test]
fn account_init_invalid_rows_and_selection_errors_are_zero_write() {
    let dir = tmp_dir("invalid");
    let _guard = bridge_guard_with_dir(dir.clone());
    with_conn_test(|conn| {
        for sort in 1..=2 {
            conn.execute(
                "INSERT INTO accounts(book_id, name, sort) VALUES (?1, '桥接重名甲', ?2)",
                rusqlite::params![BOOK, sort],
            )
            .unwrap();
        }
    });
    let before_accounts = book_account_count(BOOK);
    let csv = init_csv(&[
        row("桥接重名甲", "现金", "", "CNY", "0", "", "", "", ""),
        row("桥接坏行", "现金", "", "CNY", "0", "100", "", "", ""),
        row("桥接外币", "现金", "", "USD", "0", "", "", "", ""),
        row("桥接重复", "现金", "", "CNY", "1", "", "", "", ""),
        row(" 桥接重复 ", "现金", "", "CNY", "2", "", "", "", ""),
        row("桥接有效", "现金", "", "CNY", "10", "", "", "", ""),
    ]);
    let path = write_file(&dir, "invalid.csv", &csv);
    let pre = account_init_preflight(path.clone()).unwrap();
    assert_eq!(pre.total, 6);
    assert_eq!(pre.create_count, 2);
    assert_eq!(pre.update_candidate_count, 0);
    assert_eq!(pre.invalid_rows, 4);
    assert_eq!(pre.issues.len(), 4);
    let codes: Vec<&str> = pre.issues.iter().map(|i| i.code.as_str()).collect();
    assert!(codes.contains(&"account_ambiguous"), "{codes:?}");
    assert!(codes.contains(&"account_field_not_allowed"), "{codes:?}");
    assert!(codes.contains(&"FX_ERR:currency_invalid"), "{codes:?}");
    assert!(codes.contains(&"account_dup_in_file"), "{codes:?}");
    assert_eq!(pre.items.len(), 2);
    assert!(!format!("{:?}", pre.issues).contains("桥接外币"));
    assert_eq!(book_account_count(BOOK), before_accounts);

    let report = account_init_commit(path, sha256_hex(csv.as_bytes()), vec![]).unwrap();
    assert_eq!(report.total, 6);
    assert_eq!(
        (
            report.created,
            report.updated,
            report.kept,
            report.invalid_rows
        ),
        (0, 0, 0, 4)
    );
    assert_eq!(report.issues.len(), 4);
    assert_eq!(book_account_count(BOOK), before_accounts);

    // 无效更新名单（未知/新建/重复）返回 Err 且零写入。
    let valid_csv = init_csv(&[
        row("现金", "现金", "", "CNY", "100.00", "", "", "", ""),
        row("桥接选择新建", "现金", "", "CNY", "20.00", "", "", "", ""),
    ]);
    let valid_path = write_file(&dir, "selection.csv", &valid_csv);
    let valid_sha = sha256_hex(valid_csv.as_bytes());
    for names in [
        vec!["未知账户".to_string()],
        vec!["桥接选择新建".to_string()],
        vec!["现金".to_string(), "现金".to_string()],
    ] {
        let err = account_init_commit(valid_path.clone(), valid_sha.clone(), names).unwrap_err();
        assert!(
            err.message.contains("update_selection_invalid"),
            "{}",
            err.message
        );
        assert_eq!(book_account_count(BOOK), before_accounts);
    }

    // 文件级错误保持容器前缀与脱敏。
    let bad_utf8 = dir.join("bad-utf8.csv");
    std::fs::write(&bad_utf8, [0xff, 0xfe, 0xfd]).unwrap();
    let err = account_init_preflight(bad_utf8.to_string_lossy().into_owned()).unwrap_err();
    assert!(
        err.message.starts_with("CSV_ERR:invalid_utf8:"),
        "{}",
        err.message
    );
    let v2 = write_file(&dir, "v2.csv", "#rstar-account-init-v2\r\n");
    let err = account_init_preflight(v2).unwrap_err();
    assert!(
        err.message
            .starts_with("CSV_ERR:account_init_version_unsupported:"),
        "{}",
        err.message
    );
    let wrong_header = write_file(
        &dir,
        "header.csv",
        &format!("{FILE_MARKER}\r\n名称,类型\r\n"),
    );
    let err = account_init_preflight(wrong_header).unwrap_err();
    assert!(
        err.message.starts_with("CSV_ERR:invalid_header:"),
        "{}",
        err.message
    );
    assert!(!err.message.contains(&dir.to_string_lossy().to_string()));
}

#[test]
fn account_init_export_roundtrip_duplicate_zero_file_and_privacy() {
    let dir = tmp_dir("export");
    let _guard = bridge_guard_with_dir(dir.clone());
    with_conn_test(|conn| {
        conn.execute(
            "UPDATE accounts SET opening_balance_cents = 12345, balance_cents = 999999,
                card_num = '6222000011112222', remark = '秘密备注',
                shared_limit_group = '秘密共享组', max_limit_cents = 88888
             WHERE id = 1",
            [],
        )
        .unwrap();
    });
    let create_csv = init_csv(&[
        row(
            "现金",
            "现金",
            "现金,图标",
            "CNY",
            "1000.00",
            "",
            "",
            "",
            "是",
        ),
        row(
            "信用卡导出",
            "信用卡",
            "卡片\"图标",
            "CNY",
            "-50.00",
            "5000.00",
            "5",
            "25",
            "否",
        ),
    ]);
    let create_path = write_file(&dir, "create.csv", &create_csv);
    let report = account_init_commit(
        create_path,
        sha256_hex(create_csv.as_bytes()),
        vec!["现金".to_string()],
    )
    .unwrap();
    assert_eq!((report.created, report.updated, report.kept), (1, 1, 0));

    let out_dir = dir.join("out");
    std::fs::create_dir_all(&out_dir).unwrap();
    let exported = account_init_export(out_dir.to_string_lossy().into_owned(), BOOK).unwrap();
    assert_eq!(exported.accounts, 2);
    assert_eq!(exported.format_version, FORMAT_VERSION);
    let out_path = std::path::PathBuf::from(&exported.path);
    assert!(out_path.is_file());
    assert_eq!(
        out_path.extension().and_then(|e| e.to_str()),
        Some("csv"),
        "{}",
        exported.path
    );
    let content = std::fs::read_to_string(&out_path).unwrap();
    assert!(content.starts_with(&format!("\u{FEFF}{FILE_MARKER}\r\n{HEADER_LINE}\r\n")));
    assert!(
        content.contains("现金,现金,\"现金,图标\",CNY,123.45,,,,是"),
        "{content}"
    );
    assert!(
        content.contains("信用卡导出,信用卡,\"卡片\"\"图标\",CNY,-50.00,5000.00,5,25,否"),
        "{content}"
    );
    for secret in [
        "6222000011112222",
        "秘密备注",
        "秘密共享组",
        "9999.99",
        "888.88",
    ] {
        assert!(!content.contains(secret), "export leaked {secret}");
    }

    // 同账本 trim 后同名阻断导出且零文件。
    with_conn_test(|conn| {
        conn.execute(
            "INSERT INTO accounts(book_id, name, sort) VALUES (?1, ' 现金 ', 99)",
            [BOOK],
        )
        .unwrap();
    });
    let dup_dir = tmp_dir("export-dup");
    let err = account_init_export(dup_dir.to_string_lossy().into_owned(), BOOK).unwrap_err();
    assert_eq!(err.message, "account_export_duplicate_name");
    assert_eq!(std::fs::read_dir(&dup_dir).unwrap().count(), 0);
    // 软删同名不阻塞；跨账本同名不影响当前账本导出。
    with_conn_test(|conn| {
        conn.execute(
            "UPDATE accounts SET deleted = 1 WHERE book_id = ?1 AND name = ' 现金 '",
            [BOOK],
        )
        .unwrap();
    });
    let exported_after_fix =
        account_init_export(dup_dir.to_string_lossy().into_owned(), BOOK).unwrap();
    assert_eq!(exported_after_fix.accounts, 2);

    // 导出 → 空账本导入字段与期初一致；同账本重导全部保持、不叠期初。
    let target_book = with_conn_test(|conn| {
        conn.execute(
            "INSERT INTO books(name, currency_id) VALUES ('桥接导出目标', 0)",
            [],
        )
        .unwrap();
        let id = conn.last_insert_rowid();
        ConfigRepo::new(conn)
            .set_i64(CONFIG_CURRENT_BOOK, id)
            .unwrap();
        id
    });
    let pre = account_init_preflight(exported.path.clone()).unwrap();
    assert_eq!(pre.book_id, target_book);
    assert_eq!(pre.book_name, "桥接导出目标");
    assert_eq!(pre.create_count, 2);
    assert_eq!(pre.invalid_rows, 0);
    let first =
        account_init_commit(exported.path.clone(), pre.source_sha256.clone(), vec![]).unwrap();
    assert_eq!((first.created, first.updated, first.kept), (2, 0, 0));
    let second =
        account_init_commit(exported.path.clone(), pre.source_sha256.clone(), vec![]).unwrap();
    assert_eq!((second.created, second.updated, second.kept), (0, 0, 2));
    assert_eq!(book_account_count(target_book), 2);
    with_conn_test(|conn| {
        let accounts = AccountRepo::new(conn).list_by_book(target_book).unwrap();
        let credit = accounts.iter().find(|a| a.name == "信用卡导出").unwrap();
        assert_eq!(credit.kind, 2);
        assert_eq!(
            (credit.opening_balance_cents, credit.balance_cents),
            (-5_000, -5_000)
        );
        assert_eq!(credit.limit_cents, Some(500_000));
        assert_eq!(
            (credit.billing_date, credit.repay_date),
            (Some(5), Some(25))
        );
        assert!(!credit.include_in_net);
        assert_eq!(credit.card_num, None);
        assert_eq!(credit.remark, None);
        let cash = accounts.iter().find(|a| a.name == "现金").unwrap();
        assert_eq!(cash.opening_balance_cents, 12_345);
    });
}

#[test]
fn account_init_export_blocks_foreign_currency_literal_and_zero_file() {
    let dir = tmp_dir("export-foreign");
    let _guard = bridge_guard_with_dir(dir.clone());
    with_conn_test(|conn| {
        conn.execute("UPDATE books SET currency_audit = 0 WHERE id = ?1", [BOOK])
            .unwrap();
    });
    let out_dir = dir.join("out");
    std::fs::create_dir_all(&out_dir).unwrap();

    // 主币账本若存在非主币存活账户，字面稳定码阻断且零文件（无容器前缀）。
    let foreign_id = with_conn_test(|conn| {
        conn.execute(
            "INSERT INTO currencies(code, name, symbol, decimals) VALUES ('USD', '美元', '$', 2)",
            [],
        )
        .unwrap();
        let usd_id = conn.last_insert_rowid();
        conn.execute(
            "INSERT INTO accounts(book_id, name, currency_id, sort) VALUES (?1, '美元账户', ?2, 99)",
            rusqlite::params![BOOK, usd_id],
        )
        .unwrap();
        conn.last_insert_rowid()
    });
    let err = account_init_export(out_dir.to_string_lossy().into_owned(), BOOK).unwrap_err();
    assert_eq!(err.message, "account_export_foreign_currency");
    assert!(!err.message.starts_with("非法数据"), "{}", err.message);
    assert_eq!(std::fs::read_dir(&out_dir).unwrap().count(), 0);

    // 软删该外币账户后导出恢复；currency_audit=1 也不阻断。
    with_conn_test(|conn| {
        conn.execute(
            "UPDATE accounts SET deleted = 1 WHERE id = ?1",
            [foreign_id],
        )
        .unwrap();
        conn.execute("UPDATE books SET currency_audit = 1 WHERE id = ?1", [BOOK])
            .unwrap();
    });
    let exported = account_init_export(out_dir.to_string_lossy().into_owned(), BOOK).unwrap();
    assert!(exported.accounts >= 1);
    assert!(std::path::Path::new(&exported.path).is_file());
    with_conn_test(|conn| {
        conn.execute("UPDATE books SET currency_audit = 0 WHERE id = ?1", [BOOK])
            .unwrap();
    });
}

#[test]
fn account_init_sequential_before_ledger_import_and_after_q2_create() {
    let dir = tmp_dir("sequential");
    let _guard = bridge_guard_with_dir(dir.clone());
    // 1) 先导账户初始化包，再导流水：流水按名匹配，不报 account_not_found。
    let init_text = init_csv(&[row(
        "流水先建账户",
        "现金",
        "",
        "CNY",
        "500.00",
        "",
        "",
        "",
        "是",
    )]);
    let init_path = write_file(&dir, "init-before-ledger.csv", &init_text);
    let init_report =
        account_init_commit(init_path, sha256_hex(init_text.as_bytes()), vec![]).unwrap();
    assert_eq!(init_report.created, 1);
    let ledger_csv = v1_csv(&[v1_row("2026-11-01 08:00:00", "10.00", "流水先建账户", "")]);
    let ledger_path = write_file(&dir, "ledger-after-init.csv", &ledger_csv);
    let ledger_report = import_csv(ledger_path, NOW_MS, TZ_CN, Some(false)).unwrap();
    assert_eq!(ledger_report.imported, 1);
    let id = live_account_id("流水先建账户");
    with_conn_test(|conn| {
        let (opening, balance): (i64, i64) = conn
            .query_row(
                "SELECT opening_balance_cents, balance_cents FROM accounts WHERE id = ?1",
                [id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(opening, 50_000);
        assert_eq!(balance, 49_000);
    });

    // 2) 先 Q2 流水自动建账户（期初 0），再导同名初始化包：保持不动、不叠期初。
    let q2_csv = v1_csv(&[v1_row("2026-11-02 08:00:00", "5.00", "Q2先建账户", "")]);
    let q2_path = write_file(&dir, "q2-ledger.csv", &q2_csv);
    let q2_pre = import_preflight(q2_path.clone(), NOW_MS, TZ_CN).unwrap();
    assert_eq!(q2_pre.needs_mapping_rows, 1);
    assert!(q2_pre
        .missing_items
        .iter()
        .any(|item| item.kind == "account" && item.name == "Q2先建账户"));
    let resolution = ImportItemResolutionDto {
        kind: "account".to_string(),
        name: "Q2先建账户".to_string(),
        detail_type: 0,
        parent_group_name: String::new(),
        action: "create".to_string(),
        existing_id: 0,
        create_name: String::new(),
        create_account_type: 0,
        create_icon: String::new(),
    };
    let q2_commit = import_commit_with_plan(
        q2_path,
        NOW_MS,
        TZ_CN,
        Some(false),
        q2_pre.source_sha256.clone(),
        vec![resolution],
        vec![],
    )
    .unwrap();
    assert_eq!(q2_commit.created_accounts, 1);
    assert_eq!(q2_commit.report.imported, 1);
    let q2_id = live_account_id("Q2先建账户");
    let after_q2 = init_csv(&[row(
        "Q2先建账户",
        "现金",
        "",
        "CNY",
        "1000.00",
        "",
        "",
        "",
        "是",
    )]);
    let after_q2_path = write_file(&dir, "init-after-q2.csv", &after_q2);
    let after_pre = account_init_preflight(after_q2_path.clone()).unwrap();
    assert_eq!(after_pre.create_count, 0);
    assert_eq!(after_pre.update_candidate_count, 1);
    assert!(after_pre.items[0].opening_ignored);
    let after_report =
        account_init_commit(after_q2_path, sha256_hex(after_q2.as_bytes()), vec![]).unwrap();
    assert_eq!(
        (
            after_report.created,
            after_report.updated,
            after_report.kept
        ),
        (0, 0, 1)
    );
    with_conn_test(|conn| {
        let (opening, balance): (i64, i64) = conn
            .query_row(
                "SELECT opening_balance_cents, balance_cents FROM accounts WHERE id = ?1",
                [q2_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(opening, 0);
        assert_eq!(balance, -500);
    });
}

#[test]
fn account_init_uses_current_book_and_respects_write_gate() {
    let dir = tmp_dir("current-book");
    let _guard = bridge_guard_with_dir(dir.clone());
    let second_book = with_conn_test(|conn| {
        conn.execute(
            "INSERT INTO books(name, currency_id) VALUES ('第二账本', 0)",
            [],
        )
        .unwrap();
        let id = conn.last_insert_rowid();
        ConfigRepo::new(conn)
            .set_i64(CONFIG_CURRENT_BOOK, id)
            .unwrap();
        id
    });
    let csv = init_csv(&[row(
        "第二账本账户",
        "现金",
        "",
        "CNY",
        "10.00",
        "",
        "",
        "",
        "是",
    )]);
    let path = write_file(&dir, "second-book.csv", &csv);
    let pre = account_init_preflight(path.clone()).unwrap();
    assert_eq!(pre.book_id, second_book);
    assert_eq!(pre.book_name, "第二账本");
    let report = account_init_commit(path.clone(), pre.source_sha256.clone(), vec![]).unwrap();
    assert_eq!(report.book_id, second_book);
    assert_eq!(report.created, 1);
    assert_eq!(book_account_count(second_book), 1);
    assert_eq!(book_account_count(BOOK), 1);

    // 旧非 RMB 待审计账本为只读：写门返回 FX_ERR:legacy_audit_pending，零写入。
    with_conn_test(|conn| {
        seed::ensure_preset_currencies(conn).unwrap();
        let usd_id: i64 = conn
            .query_row(
                "SELECT id FROM currencies WHERE code = 'USD' AND deleted = 0",
                [],
                |r| r.get(0),
            )
            .unwrap();
        conn.execute(
            "UPDATE books SET currency_id = ?1, currency_audit = 1 WHERE id = ?2",
            rusqlite::params![usd_id, second_book],
        )
        .unwrap();
    });
    let gate_csv = init_csv(&[row(
        "只读账本新账户",
        "现金",
        "",
        "USD",
        "20.00",
        "",
        "",
        "",
        "是",
    )]);
    let gate_path = write_file(&dir, "gate.csv", &gate_csv);
    let err = account_init_commit(gate_path, sha256_hex(gate_csv.as_bytes()), vec![]).unwrap_err();
    assert!(
        err.message.starts_with("FX_ERR:legacy_audit_pending:"),
        "{}",
        err.message
    );
    assert_eq!(book_account_count(second_book), 1);
}
