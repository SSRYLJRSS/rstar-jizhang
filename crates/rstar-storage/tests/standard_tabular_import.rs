//! 标准 18 列 CSV/XLSX 导入导出完整回归（ADR-0088 / standard-ledger-v1）。

#![allow(clippy::unwrap_used)]

use std::io::Write;
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};

use rstar_core::{detail_type, source};
use rstar_storage::csvio::{
    export_book_to_path, import_book_from_path_with, import_book_from_str,
    import_book_from_str_with, undo_import_batch, HEADER,
};
use rstar_storage::repo::{AccountRepo, Detail, DetailRepo, MemberRepo};
use rstar_storage::tabular_import::{MAX_DATA_ROWS, MAX_ISSUES, RATE_SOURCE_TABULAR_V1};
use rstar_storage::xlsx_export::export_book_xlsx;
use rstar_storage::xlsx_import::{import_xlsx_path, parse_standard_xlsx_bytes, MAX_XML_BYTES};
use rstar_storage::{open_memory, seed};
use rusqlite::Connection;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipWriter};

const NOW_MS: i64 = 1_786_761_000_000;
const TZ_CN: i64 = 8 * 3_600_000;

fn temp_dir(tag: &str) -> PathBuf {
    static SEQ: AtomicUsize = AtomicUsize::new(0);
    let dir = std::env::temp_dir().join(format!(
        "rstar-tabular-{tag}-{}-{}",
        std::process::id(),
        SEQ.fetch_add(1, Ordering::Relaxed)
    ));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn setup_rich_book() -> (Connection, i64, i64, i64, i64, i64, i64, i64) {
    let conn = open_memory().unwrap();
    seed::seed_default_data(&conn).unwrap();
    seed::ensure_preset_currencies(&conn).unwrap();

    // 开启 USD(2位), JPY(0位), VND(0位) 以便测试历史外币快照往返（不重复插入已存在预置币种）。
    for (code, name, symbol, decimals, rate_x1000, rate_e8) in [
        ("USD", "美元", "$", 2i64, 7123i64, 712_340_000i64),
        ("JPY", "日元", "¥", 0i64, 48i64, 4_800_000i64),
        ("VND", "越南盾", "₫", 0i64, 3i64, 300_000i64),
    ] {
        let updated = conn
            .execute(
                "UPDATE currencies
                 SET use = 1, deleted = 0, decimals = ?2, decimals_unknown = 0,
                     rate_x1000 = ?3, rate_e8 = ?4, rate_source = 'manual'
                 WHERE UPPER(code) = ?1",
                rusqlite::params![code, decimals, rate_x1000, rate_e8],
            )
            .unwrap();
        if updated == 0 {
            conn.execute(
                "INSERT INTO currencies(code, name, symbol, decimals, decimals_unknown, rate_x1000, rate_e8, rate_source, use, deleted)
                 VALUES (?1, ?2, ?3, ?4, 0, ?5, ?6, 'manual', 1, 0)",
                rusqlite::params![code, name, symbol, decimals, rate_x1000, rate_e8],
            )
            .unwrap();
        }
    }
    let usd_id: i64 = conn
        .query_row(
            "SELECT id FROM currencies WHERE UPPER(code)='USD'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    let jpy_id: i64 = conn
        .query_row(
            "SELECT id FROM currencies WHERE UPPER(code)='JPY'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    let vnd_id: i64 = conn
        .query_row(
            "SELECT id FROM currencies WHERE UPPER(code)='VND'",
            [],
            |r| r.get(0),
        )
        .unwrap();

    let acc1 = seed::DEFAULT_ACCOUNT_ID;
    let acc2 = AccountRepo::new(&conn)
        .insert(&rstar_storage::repo::Account {
            book_id: seed::DEFAULT_BOOK_ID,
            name: "招商银行".into(),
            kind: 1,
            ..Default::default()
        })
        .unwrap();
    let (exp_g, exp_c): (i64, i64) = conn
        .query_row(
            "SELECT g.id, c.id FROM type_groups g JOIN categories c ON c.group_id = g.id
             WHERE g.book_id = 1 AND g.detail_type = 0 LIMIT 1",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    let (inc_g, inc_c): (i64, i64) = conn
        .query_row(
            "SELECT g.id, c.id FROM type_groups g JOIN categories c ON c.group_id = g.id
             WHERE g.book_id = 1 AND g.detail_type = 1 LIMIT 1",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    let (bor_g, bor_c): (i64, i64) = conn
        .query_row(
            "SELECT g.id, c.id FROM type_groups g JOIN categories c ON c.group_id = g.id
             WHERE g.book_id = 1 AND g.detail_type = 3 LIMIT 1",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    let member_id = MemberRepo::new(&conn)
        .insert(&rstar_storage::repo::Member {
            book_id: seed::DEFAULT_BOOK_ID,
            name: "张三".into(),
            ..Default::default()
        })
        .unwrap();

    let d_repo = DetailRepo::new(&conn);
    // 1) USD 快照 10.00 @ 7.1234 -> 71.23 (rate_x1000=7123)
    let id_usd = d_repo
        .insert(&Detail {
            book_id: 1,
            detail_type: detail_type::EXPENSE,
            time_ms: NOW_MS,
            amount_cents: 7123,
            currency_id: usd_id,
            currency_amount_cents: Some(1000),
            currency_rate_x1000: 7123,
            group_id: Some(exp_g),
            category_id: Some(exp_c),
            account_id: Some(acc1),
            remark: Some("海外咖啡".into()),
            preferential_cents: 100,
            fee_cents: 50,
            budget_exclude: true,
            not_include: true,
            ..Default::default()
        })
        .unwrap();
    d_repo
        .set_currency_snapshot(id_usd, 712_340_000, "", "manual", true)
        .unwrap();

    // 2) JPY 快照 1000 JPY (0位, 内部 ×100 = 100_000) @ rate_x1000 = 24_199? 简化为 48 -> 48.00
    //    按题目要求测试 JPY 24.199 (rate_x1000 = 24199, orig=100 JPY => base = 2419.90 => 2420 分)
    let id_jpy = d_repo
        .insert(&Detail {
            book_id: 1,
            detail_type: detail_type::EXPENSE,
            time_ms: NOW_MS + 1000,
            amount_cents: 2420,
            currency_id: jpy_id,
            currency_amount_cents: Some(100),
            currency_rate_x1000: 24_199,
            group_id: Some(exp_g),
            category_id: Some(exp_c),
            account_id: Some(acc1),
            remark: Some("日元测试".into()),
            ..Default::default()
        })
        .unwrap();
    d_repo
        .set_currency_snapshot(id_jpy, 2_420_000_000, "", "manual", true)
        .unwrap();

    // 3) VND 快照 rate_x1000 = 3 (低面额镜像: orig=100_000 VND = 10_000_000 内部, base=300.00 元)
    let id_vnd = d_repo
        .insert(&Detail {
            book_id: 1,
            detail_type: detail_type::EXPENSE,
            time_ms: NOW_MS + 2000,
            amount_cents: 30_000,
            currency_id: vnd_id,
            currency_amount_cents: Some(10_000_000),
            currency_rate_x1000: 3,
            group_id: Some(exp_g),
            category_id: Some(exp_c),
            account_id: Some(acc1),
            remark: Some("越南盾测试".into()),
            ..Default::default()
        })
        .unwrap();
    d_repo
        .set_currency_snapshot(id_vnd, 3_000, "", "manual", true)
        .unwrap();

    // 4) 历史 收入 + 报销 (bx_state = 1 & 2)
    d_repo
        .insert(&Detail {
            book_id: 1,
            detail_type: detail_type::INCOME,
            time_ms: NOW_MS + 3000,
            amount_cents: 5000,
            group_id: Some(inc_g),
            category_id: Some(inc_c),
            account_id: Some(acc2),
            bx_state: 1,
            is_reimburse: true,
            remark: Some("历史收入待报销".into()),
            ..Default::default()
        })
        .unwrap();
    d_repo
        .insert(&Detail {
            book_id: 1,
            detail_type: detail_type::INCOME,
            time_ms: NOW_MS + 4000,
            amount_cents: 8000,
            group_id: Some(inc_g),
            category_id: Some(inc_c),
            account_id: Some(acc2),
            bx_state: 2,
            is_reimburse: true,
            remark: Some("历史收入已报销".into()),
            ..Default::default()
        })
        .unwrap();

    // 5) 应付款 / 应收款 (is_pre = 1)
    d_repo
        .insert(&Detail {
            book_id: 1,
            detail_type: detail_type::EXPENSE,
            is_pre: true,
            paid: Some(false),
            time_ms: NOW_MS + 5000,
            amount_cents: 300_000,
            group_id: Some(exp_g),
            category_id: Some(exp_c),
            account_id: Some(acc2),
            remark: Some("应付房租".into()),
            ..Default::default()
        })
        .unwrap();
    d_repo
        .insert(&Detail {
            book_id: 1,
            detail_type: detail_type::INCOME,
            is_pre: true,
            paid: Some(true),
            time_ms: NOW_MS + 6000,
            amount_cents: 120_000,
            group_id: Some(inc_g),
            category_id: Some(inc_c),
            account_id: Some(acc2),
            remark: Some("应收奖金".into()),
            ..Default::default()
        })
        .unwrap();

    // 6) 转账 + 借贷带成员
    d_repo
        .insert(&Detail {
            book_id: 1,
            detail_type: detail_type::TRANSFER,
            time_ms: NOW_MS + 7000,
            amount_cents: 10_000,
            account_id: Some(acc1),
            target_account_id: Some(acc2),
            fee_cents: 200,
            remark: Some("转账,含逗号\n与换行\"引号\"".into()),
            ..Default::default()
        })
        .unwrap();
    let bor_id = d_repo
        .insert(&Detail {
            book_id: 1,
            detail_type: detail_type::BORROW,
            time_ms: NOW_MS + 8000,
            amount_cents: 50_000,
            group_id: Some(bor_g),
            category_id: Some(bor_c),
            account_id: Some(acc1),
            remark: Some("借出".into()),
            ..Default::default()
        })
        .unwrap();
    MemberRepo::new(&conn)
        .set_detail_counterparty(bor_id, Some(member_id))
        .unwrap();

    // 7) 应被排除导出：系统对账行 (detail_type=4) 与软删退款子单/差额行 (from_src=5)
    //    （live 退款组会触发 v2 并整组导出，由 v2 专项测试覆盖）
    d_repo
        .insert(&Detail {
            book_id: 1,
            detail_type: detail_type::SYSTEM,
            from_src: source::MANUAL,
            time_ms: NOW_MS + 9000,
            amount_cents: 999,
            account_id: Some(acc1),
            remark: Some("系统对账".into()),
            ..Default::default()
        })
        .unwrap();
    d_repo
        .insert(&Detail {
            book_id: 1,
            detail_type: detail_type::SYSTEM,
            from_src: source::REFUND,
            time_ms: NOW_MS + 9001,
            amount_cents: 100,
            account_id: Some(acc1),
            refund_parent_id: Some(id_usd),
            remark: Some("退款子单".into()),
            deleted: true,
            ..Default::default()
        })
        .unwrap();
    d_repo
        .insert(&Detail {
            book_id: 1,
            detail_type: detail_type::EXPENSE,
            from_src: source::REFUND,
            time_ms: NOW_MS + 9002,
            amount_cents: 50,
            account_id: Some(acc1),
            refund_parent_id: Some(id_usd),
            remark: Some("退款差额".into()),
            deleted: true,
            ..Default::default()
        })
        .unwrap();

    (conn, acc1, acc2, usd_id, jpy_id, vnd_id, member_id, exp_g)
}

#[test]
fn standard_csv_and_xlsx_roundtrip_excludes_system_and_refund_preserves_fx_bx_pre() {
    let dir = temp_dir("roundtrip");
    let (src_conn, _, _, usd_id, jpy_id, vnd_id, _, _) = setup_rich_book();
    let csv_path = dir.join("std.csv");
    let xlsx_path = dir.join("std.xlsx");

    let csv_rows = export_book_to_path(&src_conn, 1, TZ_CN, &csv_path).unwrap();
    let xlsx_rows = export_book_xlsx(&src_conn, 1, 0, 0, TZ_CN, &xlsx_path).unwrap();
    assert_eq!(csv_rows, 9, "应导出 9 条业务行（排除 3 条系统/退款行）");
    assert_eq!(xlsx_rows, 9);

    // 分别导回两个全新且已备齐账户/币种/成员的库
    for (label, is_xlsx) in [("csv", false), ("xlsx", true)] {
        let (dst, _, _, dst_usd, dst_jpy, dst_vnd, _, _) = setup_rich_book();
        // 清空目标明细以纯验导入
        dst.execute_batch("DELETE FROM detail_members; DELETE FROM details;")
            .unwrap();
        let report = if is_xlsx {
            import_xlsx_path(&dst, 1, &xlsx_path, TZ_CN, NOW_MS + 100_000, false).unwrap()
        } else {
            import_book_from_path_with(&dst, 1, TZ_CN, &csv_path, NOW_MS + 100_000, false).unwrap()
        };
        assert_eq!(report.total, 9, "{label}: {report:?}");
        assert_eq!(report.imported, 9, "{label}: {report:?}");
        assert_eq!(report.skipped, 0, "{label}: {report:?}");
        assert!(report.batch_id > 0);
        assert!(report.issues.is_empty());

        let rows = DetailRepo::new(&dst).list_by_range(1, 0, i64::MAX).unwrap();
        assert_eq!(rows.len(), 9, "{label}");

        // USD 快照断言
        let usd = rows
            .iter()
            .find(|d| d.remark.as_deref() == Some("海外咖啡"))
            .unwrap();
        assert_eq!(usd.currency_id, dst_usd);
        assert_eq!(usd.amount_cents, 7123);
        assert_eq!(usd.currency_amount_cents, Some(1000));
        assert_eq!(usd.currency_rate_x1000, 7123);
        assert_eq!(usd.preferential_cents, 100);
        assert_eq!(usd.fee_cents, 50);
        assert!(usd.budget_exclude);
        assert!(usd.not_include);
        assert_eq!(usd.from_src, source::IMPORT);
        let usd_src: (String, i64) = dst
            .query_row(
                "SELECT currency_rate_source, currency_rate_est FROM details WHERE id = ?1",
                [usd.id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(usd_src, (RATE_SOURCE_TABULAR_V1.to_string(), 1));

        // JPY 24.199 快照断言
        let jpy = rows
            .iter()
            .find(|d| d.remark.as_deref() == Some("日元测试"))
            .unwrap();
        assert_eq!(jpy.currency_id, dst_jpy);
        assert_eq!(jpy.amount_cents, 2420);
        assert_eq!(jpy.currency_amount_cents, Some(100));
        assert_eq!(jpy.currency_rate_x1000, 24_199);

        // VND rate_x1000=0 快照断言
        let vnd = rows
            .iter()
            .find(|d| d.remark.as_deref() == Some("越南盾测试"))
            .unwrap();
        assert_eq!(vnd.currency_id, dst_vnd);
        assert_eq!(vnd.amount_cents, 30_000);
        assert_eq!(vnd.currency_amount_cents, Some(10_000_000));
        assert_eq!(vnd.currency_rate_x1000, 3);

        // 历史收入 + 报销 bx_state=1/2 往返
        let inc1 = rows
            .iter()
            .find(|d| d.remark.as_deref() == Some("历史收入待报销"))
            .unwrap();
        assert_eq!(inc1.detail_type, detail_type::INCOME);
        assert_eq!(inc1.bx_state, 1);
        let inc2 = rows
            .iter()
            .find(|d| d.remark.as_deref() == Some("历史收入已报销"))
            .unwrap();
        assert_eq!(inc2.detail_type, detail_type::INCOME);
        assert_eq!(inc2.bx_state, 2);

        // 应付款 / 应收款 is_pre=1 往返
        let ap = rows
            .iter()
            .find(|d| d.remark.as_deref() == Some("应付房租"))
            .unwrap();
        assert_eq!(ap.detail_type, detail_type::EXPENSE);
        assert!(ap.is_pre);
        assert_eq!(ap.paid, Some(false));
        let ar = rows
            .iter()
            .find(|d| d.remark.as_deref() == Some("应收奖金"))
            .unwrap();
        assert_eq!(ar.detail_type, detail_type::INCOME);
        assert!(ar.is_pre);
        assert_eq!(ar.paid, Some(true));

        // 重复指纹拦截与 allow_duplicate 放行
        let dup_err = if is_xlsx {
            import_xlsx_path(&dst, 1, &xlsx_path, TZ_CN, NOW_MS + 200_000, false)
                .unwrap_err()
                .to_string()
        } else {
            import_book_from_path_with(&dst, 1, TZ_CN, &csv_path, NOW_MS + 200_000, false)
                .unwrap_err()
                .to_string()
        };
        let expected_prefix = if is_xlsx {
            "XLSX_ERR:duplicate:"
        } else {
            "CSV_ERR:duplicate:"
        };
        assert!(dup_err.contains(expected_prefix), "{dup_err}");

        let report2 = if is_xlsx {
            import_xlsx_path(&dst, 1, &xlsx_path, TZ_CN, NOW_MS + 300_000, true).unwrap()
        } else {
            import_book_from_path_with(&dst, 1, TZ_CN, &csv_path, NOW_MS + 300_000, true).unwrap()
        };
        assert_eq!(report2.imported, 9);
        assert_eq!(undo_import_batch(&dst, 1, report2.batch_id).unwrap(), 9);
        let _ = (usd_id, jpy_id, vnd_id);
    }

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn missing_refs_all_or_nothing_no_auto_create_and_issues_cap() {
    let conn = open_memory().unwrap();
    seed::seed_default_data(&conn).unwrap();
    let acc_before = AccountRepo::new(&conn).list_by_book(1).unwrap().len();

    let csv = format!(
        "{HEADER}\r\n\
支出,2026-11-01 08:00:00,餐饮,早餐,10.00,现金,,,,,,,,CNY,,,,\r\n\
支出,2026-11-01 09:00:00,不存在大类,,20.00,不存在账户,,,,,,,,CNY,,,,\r\n\
转账,2026-11-01 10:00:00,,,30.00,现金,现金,待报销,,,,,,CNY,1.00,,,\r\n"
    );
    let report = import_book_from_str(&conn, 1, 0, &csv, NOW_MS).unwrap();
    assert_eq!(report.total, 3);
    assert_eq!(report.imported, 0, "整单拒绝：零入库");
    assert_eq!(report.skipped, 2);
    assert_eq!(report.batch_id, 0);
    assert_eq!(report.issues.len(), 2);
    assert_eq!(report.issues[0].line, 3);
    assert_eq!(report.issues[1].line, 4);

    // 确认零写入且未自动建账户
    let live_count: i64 = conn
        .query_row("SELECT COUNT(*) FROM details", [], |r| r.get(0))
        .unwrap();
    assert_eq!(live_count, 0);
    assert_eq!(
        AccountRepo::new(&conn).list_by_book(1).unwrap().len(),
        acc_before
    );

    // 超过 200 条错误行：issues 上限 200，skipped 准确等于总错误数
    let mut big_csv = format!("{HEADER}\r\n");
    for _ in 0..220 {
        big_csv.push_str("支出,2026-11-01 08:00:00,缺失大类,,1.00,现金,,,,,,,,CNY,,,,\r\n");
    }
    let big_report =
        import_book_from_str_with(&conn, 1, 0, &big_csv, "big.csv", NOW_MS, false).unwrap();
    assert_eq!(big_report.total, 220);
    assert_eq!(big_report.imported, 0);
    assert_eq!(big_report.skipped, 220);
    assert_eq!(big_report.issues.len(), MAX_ISSUES);
}

#[test]
fn xlsx_security_guards_zip_bomb_dtd_path_traversal_legacy_and_row_limit() {
    fn build_zip(entries: &[(&str, &[u8])]) -> Vec<u8> {
        let mut buf = Vec::new();
        {
            let mut w = ZipWriter::new(std::io::Cursor::new(&mut buf));
            let opts = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
            for (name, data) in entries {
                w.start_file(*name, opts).unwrap();
                w.write_all(data).unwrap();
            }
            w.finish().unwrap();
        }
        buf
    }

    let wb = br#"<?xml version="1.0"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="&#36134;&#21333;" sheetId="1" r:id="rId1"/></sheets></workbook>"#;
    let rels = br#"<?xml version="1.0"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Target="worksheets/sheet1.xml"/></Relationships>"#;

    // 1) DTD / ENTITY 拒绝
    let dtd_sheet = br#"<!DOCTYPE foo [<!ENTITY xxe "bad">]><worksheet><sheetData/></worksheet>"#;
    let dtd_zip = build_zip(&[
        ("xl/workbook.xml", wb),
        ("xl/_rels/workbook.xml.rels", rels),
        ("xl/worksheets/sheet1.xml", dtd_sheet),
    ]);
    let err = parse_standard_xlsx_bytes(&dtd_zip).unwrap_err().to_string();
    assert!(err.contains("XLSX_ERR:xml_forbidden:"), "{err}");

    // 2) 路径穿越拒绝
    let trav_zip = build_zip(&[("../evil.xml", b"<x/>")]);
    let err = parse_standard_xlsx_bytes(&trav_zip)
        .unwrap_err()
        .to_string();
    assert!(err.contains("XLSX_ERR:unsafe_path:"), "{err}");

    // 3) XML > 16 MiB (zip-bomb) 拒绝
    let mut bomb = Vec::with_capacity(MAX_XML_BYTES + 128);
    bomb.extend_from_slice(b"<worksheet>");
    bomb.resize(MAX_XML_BYTES + 16, b' ');
    bomb.extend_from_slice(b"</worksheet>");
    let bomb_zip = build_zip(&[
        ("xl/workbook.xml", wb),
        ("xl/_rels/workbook.xml.rels", rels),
        ("xl/worksheets/sheet1.xml", &bomb),
    ]);
    let err = parse_standard_xlsx_bytes(&bomb_zip)
        .unwrap_err()
        .to_string();
    assert!(err.contains("XLSX_ERR:size_limit:"), "{err}");

    // 4) 旧 6 表 XLSX 拒绝
    let legacy_wb = br#"<?xml version="1.0"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="&#25903;&#20986;" sheetId="1" r:id="rId1"/><sheet name="&#25910;&#20837;" sheetId="2" r:id="rId2"/><sheet name="&#36716;&#36134;" sheetId="3" r:id="rId3"/><sheet name="&#20511;&#36151;" sheetId="4" r:id="rId4"/><sheet name="&#24212;&#20184;" sheetId="5" r:id="rId5"/><sheet name="&#24212;&#25910;" sheetId="6" r:id="rId6"/></sheets></workbook>"#;
    let legacy_rels = br#"<?xml version="1.0"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Target="worksheets/sheet2.xml"/><Relationship Id="rId3" Target="worksheets/sheet3.xml"/><Relationship Id="rId4" Target="worksheets/sheet4.xml"/><Relationship Id="rId5" Target="worksheets/sheet5.xml"/><Relationship Id="rId6" Target="worksheets/sheet6.xml"/></Relationships>"#;
    let legacy_zip = build_zip(&[
        ("xl/workbook.xml", legacy_wb),
        ("xl/_rels/workbook.xml.rels", legacy_rels),
        (
            "xl/worksheets/sheet1.xml",
            b"<worksheet><sheetData/></worksheet>",
        ),
    ]);
    let err = parse_standard_xlsx_bytes(&legacy_zip)
        .unwrap_err()
        .to_string();
    assert!(err.contains("XLSX_ERR:invalid_header:"), "{err}");

    // 5) 超过 50,000 行拒绝
    let mut big_sheet = String::from("<worksheet><sheetData><row r=\"1\"><c r=\"A1\" t=\"inlineStr\"><is><t>H</t></is></c></row>");
    for i in 2..=(MAX_DATA_ROWS + 3) {
        big_sheet.push_str(&format!(
            "<row r=\"{i}\"><c r=\"A{i}\" t=\"inlineStr\"><is><t>x</t></is></c></row>"
        ));
    }
    big_sheet.push_str("</sheetData></worksheet>");
    let big_zip = build_zip(&[
        ("xl/workbook.xml", wb),
        ("xl/_rels/workbook.xml.rels", rels),
        ("xl/worksheets/sheet1.xml", big_sheet.as_bytes()),
    ]);
    let err = parse_standard_xlsx_bytes(&big_zip).unwrap_err().to_string();
    assert!(err.contains("XLSX_ERR:too_many_rows:"), "{err}");
}

#[test]
fn undo_then_reimport_stale_fp_empty_file_and_mid_tx_rollback() {
    let dir = temp_dir("undo-reimport");
    let (conn, _, _, _, _, _, _, _) = setup_rich_book();
    let csv_path = dir.join("one.csv");
    let xlsx_path = dir.join("one.xlsx");

    let csv =
        format!("{HEADER}\r\n支出,2026-11-01 08:30:15,餐饮,早餐,12.50,现金,,,,,,,,CNY,,,,\r\n");
    std::fs::write(&csv_path, &csv).unwrap();

    // 1) CSV 导入 → 撤销 → 默认 allow_duplicate=false 重导成功（B2 回归）
    let r1 = import_book_from_path_with(&conn, 1, TZ_CN, &csv_path, NOW_MS, false).unwrap();
    assert_eq!(r1.imported, 1);
    assert_eq!(undo_import_batch(&conn, 1, r1.batch_id).unwrap(), 1);
    let r2 = import_book_from_path_with(&conn, 1, TZ_CN, &csv_path, NOW_MS + 1000, false).unwrap();
    assert_eq!(r2.imported, 1);
    assert_ne!(r2.batch_id, r1.batch_id);

    // 2) XLSX 导入 → 撤销 → 默认 allow_duplicate=false 重导成功（setup_rich_book 含 9 条 + 1 条 CSV = 10 条）
    let x_rows = export_book_xlsx(&conn, 1, 0, 0, TZ_CN, &xlsx_path).unwrap();
    assert_eq!(x_rows, 10);
    let xr1 = import_xlsx_path(&conn, 1, &xlsx_path, TZ_CN, NOW_MS + 2000, false).unwrap();
    assert_eq!(xr1.imported, 10);
    assert_eq!(undo_import_batch(&conn, 1, xr1.batch_id).unwrap(), 10);
    let xr2 = import_xlsx_path(&conn, 1, &xlsx_path, TZ_CN, NOW_MS + 3000, false).unwrap();
    assert_eq!(xr2.imported, 10);

    // 3) stale 指纹指向不存在的批次 id → 忽略并允许重导
    let stale_csv =
        format!("{HEADER}\r\n支出,2026-11-02 09:00:00,餐饮,午餐,20.00,现金,,,,,,,,CNY,,,,\r\n");
    let stale_sha = rstar_storage::tabular_import::sha256_hex(stale_csv.as_bytes());
    let stale_key = rstar_storage::tabular_import::fingerprint_key(1, &stale_sha);
    rstar_storage::repo::ConfigRepo::new(&conn)
        .set(&stale_key, "999999")
        .unwrap();
    let r_stale = import_book_from_str_with(
        &conn,
        1,
        TZ_CN,
        &stale_csv,
        "stale.csv",
        NOW_MS + 4000,
        false,
    )
    .unwrap();
    assert_eq!(r_stale.imported, 1);

    // 4) 仅表头 0 数据行 → 不写空批次、不写指纹
    let batches_before: i64 = conn
        .query_row("SELECT COUNT(*) FROM import_batches", [], |r| r.get(0))
        .unwrap();
    let header_only = format!("{HEADER}\r\n");
    let empty_rep = import_book_from_str_with(
        &conn,
        1,
        TZ_CN,
        &header_only,
        "empty.csv",
        NOW_MS + 5000,
        false,
    )
    .unwrap();
    assert_eq!(empty_rep.total, 0);
    assert_eq!(empty_rep.imported, 0);
    assert_eq!(empty_rep.skipped, 0);
    assert_eq!(empty_rep.batch_id, 0);
    let batches_after: i64 = conn
        .query_row("SELECT COUNT(*) FROM import_batches", [], |r| r.get(0))
        .unwrap();
    assert_eq!(batches_before, batches_after);

    // 5) 事务中途失败（触发器阻断第二条 INSERT）→ 批次/明细/指纹全回滚
    let details_before: i64 = conn
        .query_row("SELECT COUNT(*) FROM details", [], |r| r.get(0))
        .unwrap();
    conn.execute_batch(
        "CREATE TRIGGER fail_mid_import BEFORE INSERT ON details
         WHEN NEW.remark = 'BOOM'
         BEGIN SELECT RAISE(ABORT, 'synthetic_mid_tx_fail'); END;",
    )
    .unwrap();
    let boom_csv = format!(
        "{HEADER}\r\n\
支出,2026-11-03 08:00:00,餐饮,早餐,5.00,现金,,,,,,,OK,CNY,,,,\r\n\
支出,2026-11-03 09:00:00,餐饮,早餐,6.00,现金,,,,,,,BOOM,CNY,,,,\r\n"
    );
    let boom_sha = rstar_storage::tabular_import::sha256_hex(boom_csv.as_bytes());
    let boom_key = rstar_storage::tabular_import::fingerprint_key(1, &boom_sha);
    assert!(import_book_from_str_with(
        &conn,
        1,
        TZ_CN,
        &boom_csv,
        "boom.csv",
        NOW_MS + 6000,
        false
    )
    .is_err());
    let details_after: i64 = conn
        .query_row("SELECT COUNT(*) FROM details", [], |r| r.get(0))
        .unwrap();
    let batches_after_boom: i64 = conn
        .query_row("SELECT COUNT(*) FROM import_batches", [], |r| r.get(0))
        .unwrap();
    assert_eq!(details_after, details_before);
    assert_eq!(batches_after_boom, batches_after);
    assert!(rstar_storage::repo::ConfigRepo::new(&conn)
        .get(&boom_key)
        .unwrap()
        .is_none());

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn standard_18_col_negative_and_fx_boundary_matrix() {
    let (conn, _, _, _, _, _, _, _) = setup_rich_book();
    // 配置停用币种（EUR）与小数位未知币种（KWD，schema CHECK 约束 decimals IN (0,2)，以 decimals_unknown=1 触发拒绝），以及同名成员
    conn.execute_batch(
        "UPDATE currencies SET use = 0, deleted = 0 WHERE UPPER(code) = 'EUR';
         UPDATE currencies SET use = 1, deleted = 0, decimals = 2, decimals_unknown = 1 WHERE UPPER(code) = 'KWD';
         INSERT INTO members(book_id, name, deleted) VALUES (1,'重名成员',0),(1,'重名成员',0);",
    )
    .unwrap();
    for (code, name, symbol, enabled, dec_unknown) in [
        ("EUR", "欧元", "€", 0i64, 0i64),
        ("KWD", "科威特第纳尔", "KD", 1i64, 1i64),
    ] {
        let exists: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM currencies WHERE UPPER(code) = ?1",
                [code],
                |r| r.get(0),
            )
            .unwrap();
        if exists == 0 {
            conn.execute(
                "INSERT INTO currencies(code, name, symbol, decimals, decimals_unknown, rate_x1000, rate_e8, rate_source, use, deleted)
                 VALUES (?1, ?2, ?3, 2, ?4, 7800, 780000000, 'manual', ?5, 0)",
                rusqlite::params![code, name, symbol, dec_unknown, enabled],
            )
            .unwrap();
        }
    }

    let bor_group: String = conn
        .query_row(
            "SELECT name FROM type_groups WHERE book_id = 1 AND detail_type = 3 AND deleted = 0 ORDER BY id LIMIT 1",
            [],
            |r| r.get(0),
        )
        .unwrap();
    let inc_group: String = conn
        .query_row(
            "SELECT name FROM type_groups WHERE book_id = 1 AND detail_type = 1 AND deleted = 0 ORDER BY id LIMIT 1",
            [],
            |r| r.get(0),
        )
        .unwrap();
    let bad_rows = [
        (
            "type_invalid",
            "花钱,2026-11-01 08:00:00,餐饮,,10.00,现金,,,,,,,,CNY,,,,".to_string(),
        ),
        (
            "date_invalid",
            "支出,2026/11/01 08:00:00,餐饮,,10.00,现金,,,,,,,,CNY,,,,".to_string(),
        ),
        (
            "date_invalid",
            "支出,2026-02-29 08:00:00,餐饮,,10.00,现金,,,,,,,,CNY,,,,".to_string(),
        ),
        (
            "date_invalid",
            "支出,2026-11-01 24:00:00,餐饮,,10.00,现金,,,,,,,,CNY,,,,".to_string(),
        ),
        (
            "csv_amount_overflow",
            "支出,2026-11-01 08:00:00,餐饮,,-10.00,现金,,,,,,,,CNY,,,,".to_string(),
        ),
        (
            "csv_amount_overflow",
            "支出,2026-11-01 08:00:00,餐饮,,10.005,现金,,,,,,,,CNY,,,,".to_string(),
        ),
        (
            "csv_amount_overflow",
            "支出,2026-11-01 08:00:00,餐饮,,1e3,现金,,,,,,,,CNY,,,,".to_string(),
        ),
        (
            "csv_amount_overflow",
            "支出,2026-11-01 08:00:00,餐饮,,100000000000.01,现金,,,,,,,,CNY,,,,".to_string(),
        ),
        (
            "bx_not_allowed",
            "转账,2026-11-01 08:00:00,,,10.00,现金,招商银行,待报销,,,,,,CNY,,,,".to_string(),
        ),
        (
            "bx_not_allowed",
            format!("借贷,2026-11-01 08:00:00,{bor_group},,10.00,现金,,已报销,,,,,,CNY,,,,"),
        ),
        (
            "paid_not_allowed",
            "支出,2026-11-01 08:00:00,餐饮,,10.00,现金,,,,,未付,,,CNY,,,,".to_string(),
        ),
        (
            "member_not_allowed",
            "支出,2026-11-01 08:00:00,餐饮,,10.00,现金,,,,,,张三,,CNY,,,,".to_string(),
        ),
        (
            "member_not_found",
            format!("借贷,2026-11-01 08:00:00,{bor_group},,10.00,现金,,,,,,不存在,,CNY,,,,"),
        ),
        (
            "member_ambiguous",
            format!("借贷,2026-11-01 08:00:00,{bor_group},,10.00,现金,,,,,,重名成员,,CNY,,,,"),
        ),
        (
            "preferential_not_allowed",
            "应付款,2026-11-01 08:00:00,餐饮,,10.00,现金,,,,,未付,,,CNY,1.00,,,".to_string(),
        ),
        (
            "fee_not_allowed",
            format!("应收款,2026-11-01 08:00:00,{inc_group},,10.00,现金,,,,,未付,,,CNY,,1.00,,"),
        ),
        (
            "preferential_not_allowed",
            "转账,2026-11-01 08:00:00,,,10.00,现金,招商银行,,,,,,,CNY,1.00,,,".to_string(),
        ),
        (
            "csv_currency_disabled",
            "支出,2026-11-01 08:00:00,餐饮,,78.00,现金,,,,,,,,EUR,,,10.00,7800".to_string(),
        ),
        (
            "csv_currency_decimals_unsupported",
            "支出,2026-11-01 08:00:00,餐饮,,230.00,现金,,,,,,,,KWD,,,10.00,23000".to_string(),
        ),
        (
            "csv_v2_rate_underflow",
            "支出,2026-11-01 08:00:00,餐饮,,0.00,现金,,,,,,,,USD,,,10.00,0".to_string(),
        ),
        (
            "csv_v2_rate_mismatch",
            "支出,2026-11-01 08:00:00,餐饮,,0.01,现金,,,,,,,,USD,,,0.00,7123".to_string(),
        ),
        (
            "csv_v2_rate_mismatch",
            "支出,2026-11-01 08:00:00,餐饮,,90.00,现金,,,,,,,,USD,,,10.00,7123".to_string(),
        ),
        (
            "csv_v2_rate_invalid",
            "支出,2026-11-01 08:00:00,餐饮,,10.00,现金,,,,,,,,USD,,,10.00,10000001".to_string(),
        ),
        (
            "foreign_row_invalid",
            "支出,2026-11-01 08:00:00,餐饮,,10.00,现金,,,,,,,,CNY,,,10.00,1000".to_string(),
        ),
        (
            "target_account_same",
            "转账,2026-11-01 08:00:00,,,10.00,现金,现金,,,,,,,CNY,,,,".to_string(),
        ),
    ];
    for (expected_code, row) in bad_rows {
        let csv = format!("{HEADER}\r\n{row}\r\n");
        let rep = import_book_from_str(&conn, 1, TZ_CN, &csv, NOW_MS).unwrap();
        assert_eq!(rep.imported, 0, "expected {expected_code} for: {row}");
        assert_eq!(
            rep.issues.len(),
            1,
            "expected 1 issue for: {row} -> {rep:?}"
        );
        assert_eq!(
            rep.issues[0].code, expected_code,
            "row={row} got {:?}",
            rep.issues[0]
        );
    }

    // 正例边界：orig=0 && base=0、rate_x1000=10_000_000（上限允许）、JPY 0 位小数拒绝带点
    let max_rate_csv = format!(
        "{HEADER}\r\n\
支出,2026-11-01 08:00:00,餐饮,,0.00,现金,,,,,,,,USD,,,0.00,7000\r\n\
支出,2026-11-01 08:01:00,餐饮,,100000.00,现金,,,,,,,,USD,,,10.00,10000000\r\n"
    );
    let ok_rep = import_book_from_str(&conn, 1, TZ_CN, &max_rate_csv, NOW_MS).unwrap();
    assert_eq!(ok_rep.imported, 2, "{ok_rep:?}");

    let jpy_dot_csv =
        format!("{HEADER}\r\n支出,2026-11-01 08:02:00,餐饮,,24.20,现金,,,,,,,,JPY,,,100.5,242\r\n");
    let jpy_rep = import_book_from_str(&conn, 1, TZ_CN, &jpy_dot_csv, NOW_MS).unwrap();
    assert_eq!(jpy_rep.imported, 0);
    assert_eq!(jpy_rep.issues[0].code, "csv_amount_overflow");
}

#[test]
fn standard_roundtrip_extra_assertions_non_cny_and_export_edges() {
    let dir = temp_dir("extra-edges");
    let (src_conn, _, _, _, _, _, _, _) = setup_rich_book();

    // 1) format_amount_by_decimals 支持 i64::MIN 不溢出
    assert_eq!(
        rstar_storage::tabular_import::format_amount_by_decimals(i64::MIN, 2),
        "-92233720368547758.08"
    );
    assert_eq!(
        rstar_storage::tabular_import::format_amount_by_decimals(i64::MIN, 0),
        "-92233720368547758"
    );

    // 2) 导出单边窗口 start>0 && end==0 / start==0 && end>0
    let p_start = dir.join("start-only.xlsx");
    let p_end = dir.join("end-only.xlsx");
    let n_start = export_book_xlsx(&src_conn, 1, NOW_MS + 7000, 0, TZ_CN, &p_start).unwrap();
    let n_end = export_book_xlsx(&src_conn, 1, 0, NOW_MS + 2000, TZ_CN, &p_end).unwrap();
    assert_eq!(n_start, 2, "仅转账(+7000)与借贷(+8000)在窗口内");
    assert_eq!(n_end, 2, "仅 USD(+0)与 JPY(+1000)在窗口内");

    // 3) 完整往返额外断言：time_ms、多行引号备注、借贷成员 detail_members、currency_rate_e8
    let csv_path = dir.join("full.csv");
    export_book_to_path(&src_conn, 1, TZ_CN, &csv_path).unwrap();
    let (dst, _, _, _, _, _, dst_member, _) = setup_rich_book();
    dst.execute_batch("DELETE FROM detail_members; DELETE FROM details;")
        .unwrap();
    let rep =
        import_book_from_path_with(&dst, 1, TZ_CN, &csv_path, NOW_MS + 50_000, false).unwrap();
    assert_eq!(rep.imported, 9);
    let rows = DetailRepo::new(&dst).list_by_range(1, 0, i64::MAX).unwrap();
    let xfer = rows
        .iter()
        .find(|d| d.detail_type == detail_type::TRANSFER)
        .unwrap();
    assert_eq!(xfer.time_ms, NOW_MS + 7000);
    assert_eq!(xfer.remark.as_deref(), Some("转账,含逗号\n与换行\"引号\""));
    assert_eq!(xfer.fee_cents, 200);
    let bor = rows
        .iter()
        .find(|d| d.detail_type == detail_type::BORROW)
        .unwrap();
    assert_eq!(
        MemberRepo::new(&dst)
            .detail_counterparty_id(bor.id)
            .unwrap(),
        Some(dst_member)
    );
    let usd = rows
        .iter()
        .find(|d| d.remark.as_deref() == Some("海外咖啡"))
        .unwrap();
    let e8: i64 = dst
        .query_row(
            "SELECT currency_rate_e8 FROM details WHERE id = ?1",
            [usd.id],
            |r| r.get(0),
        )
        .unwrap();
    assert!(
        e8 > 700_000_000 && e8 < 720_000_000,
        "unexpected rate_e8={e8}"
    );

    // 4) 空 CSV 与缺表头拒绝
    let empty_err = import_book_from_str(&dst, 1, TZ_CN, "", NOW_MS)
        .unwrap_err()
        .to_string();
    assert!(empty_err.contains("CSV_ERR:invalid_header:"), "{empty_err}");
    let bad_hdr_err = import_book_from_str(&dst, 1, TZ_CN, "a,b,c\r\n1,2,3\r\n", NOW_MS)
        .unwrap_err()
        .to_string();
    assert!(
        bad_hdr_err.contains("CSV_ERR:invalid_header:"),
        "{bad_hdr_err}"
    );

    // 5) 应付款 paid=None 导出当前语义记录（归一化为「已付」）
    let (pre_conn, acc1, _, _, _, _, _, exp_g) = setup_rich_book();
    pre_conn
        .execute_batch("DELETE FROM detail_members; DELETE FROM details;")
        .unwrap();
    let exp_c: i64 = pre_conn
        .query_row(
            "SELECT id FROM categories WHERE group_id = ?1 LIMIT 1",
            [exp_g],
            |r| r.get(0),
        )
        .unwrap();
    DetailRepo::new(&pre_conn)
        .insert(&Detail {
            book_id: 1,
            detail_type: detail_type::EXPENSE,
            is_pre: true,
            paid: None,
            time_ms: NOW_MS,
            amount_cents: 100,
            group_id: Some(exp_g),
            category_id: Some(exp_c),
            account_id: Some(acc1),
            ..Default::default()
        })
        .unwrap();
    let (out_str, _) = rstar_storage::csvio::export_book_to_string(&pre_conn, 1, TZ_CN).unwrap();
    assert!(
        out_str.contains(",已付,"),
        "paid=None 当前导出为已付: {out_str}"
    );

    // 6) XLSX sharedStrings + 数值单元格 + 非「账单」首表回退
    fn build_zip(entries: &[(&str, &[u8])]) -> Vec<u8> {
        let mut buf = Vec::new();
        {
            let mut w = ZipWriter::new(std::io::Cursor::new(&mut buf));
            let opts = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
            for (name, data) in entries {
                w.start_file(*name, opts).unwrap();
                w.write_all(data).unwrap();
            }
            w.finish().unwrap();
        }
        buf
    }
    let wb = br#"<?xml version="1.0"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Sheet1" sheetId="1" r:id="rId1"/></sheets></workbook>"#;
    let rels = br#"<?xml version="1.0"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Target="worksheets/sheet1.xml"/></Relationships>"#;
    let mut sst = String::from("<sst>");
    let headers: Vec<&str> = HEADER.split(',').collect();
    for h in &headers {
        sst.push_str(&format!("<si><t>{h}</t></si>"));
    }
    sst.push_str("<si><t>支出</t></si><si><t>2026-11-01 12:00:00</t></si><si><t>餐饮</t></si><si><t>现金</t></si><si><t>CNY</t></si></sst>");
    let mut sheet = String::from("<worksheet><sheetData><row r=\"1\">");
    for (idx, _) in headers.iter().enumerate() {
        let col = (b'A' + idx as u8) as char;
        sheet.push_str(&format!("<c r=\"{col}1\" t=\"s\"><v>{idx}</v></c>"));
    }
    sheet.push_str("</row><row r=\"2\">");
    sheet.push_str("<c r=\"A2\" t=\"s\"><v>18</v></c>");
    sheet.push_str("<c r=\"B2\" t=\"s\"><v>19</v></c>");
    sheet.push_str("<c r=\"C2\" t=\"s\"><v>20</v></c>");
    sheet.push_str("<c r=\"E2\"><v>15.50</v></c>");
    sheet.push_str("<c r=\"F2\" t=\"s\"><v>21</v></c>");
    sheet.push_str("<c r=\"N2\" t=\"s\"><v>22</v></c>");
    sheet.push_str("</row></sheetData></worksheet>");
    let xlsx_bytes = build_zip(&[
        ("xl/workbook.xml", wb),
        ("xl/_rels/workbook.xml.rels", rels),
        ("xl/sharedStrings.xml", sst.as_bytes()),
        ("xl/worksheets/sheet1.xml", sheet.as_bytes()),
    ]);
    let (hdr, data) = parse_standard_xlsx_bytes(&xlsx_bytes).unwrap();
    assert_eq!(
        hdr,
        headers.iter().map(|s| s.to_string()).collect::<Vec<_>>()
    );
    assert_eq!(data.len(), 1);
    assert_eq!(data[0].1[4], "15.50");

    // 7) 非 CNY 主币（USD 2 位主币）导出导入往返
    let usd_conn = open_memory().unwrap();
    seed::seed_default_data(&usd_conn).unwrap();
    seed::ensure_preset_currencies(&usd_conn).unwrap();
    usd_conn
        .execute_batch(
            "UPDATE currencies SET use = 1, deleted = 0, decimals = 2, decimals_unknown = 0
              WHERE UPPER(code) = 'USD';
             UPDATE books SET currency_id = (SELECT id FROM currencies WHERE UPPER(code)='USD' LIMIT 1)
              WHERE id = 1;",
        )
        .unwrap();
    let (ug, uc): (i64, i64) = usd_conn
        .query_row(
            "SELECT g.id, c.id FROM type_groups g JOIN categories c ON c.group_id = g.id
             WHERE g.book_id = 1 AND g.detail_type = 0 LIMIT 1",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    DetailRepo::new(&usd_conn)
        .insert(&Detail {
            book_id: 1,
            detail_type: detail_type::EXPENSE,
            time_ms: NOW_MS,
            amount_cents: 1234,
            group_id: Some(ug),
            category_id: Some(uc),
            account_id: Some(seed::DEFAULT_ACCOUNT_ID),
            ..Default::default()
        })
        .unwrap();
    let (usd_csv, _) = rstar_storage::csvio::export_book_to_string(&usd_conn, 1, TZ_CN).unwrap();
    assert!(usd_csv.contains(",USD,"), "{usd_csv}");
    usd_conn.execute_batch("DELETE FROM details;").unwrap();
    let usd_rep = import_book_from_str(&usd_conn, 1, TZ_CN, &usd_csv, NOW_MS + 1000).unwrap();
    assert_eq!(usd_rep.imported, 1, "{usd_rep:?}");

    let _ = std::fs::remove_dir_all(&dir);
}
