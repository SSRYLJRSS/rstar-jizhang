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
        ("VND", "越南盾", "₫", 0i64, 0i64, 3_000i64),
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

    // 3) VND 快照 rate_x1000 = 0 (低面额镜像: orig=100_000 VND = 10_000_000 内部, base=300 分)
    let id_vnd = d_repo
        .insert(&Detail {
            book_id: 1,
            detail_type: detail_type::EXPENSE,
            time_ms: NOW_MS + 2000,
            amount_cents: 300,
            currency_id: vnd_id,
            currency_amount_cents: Some(10_000_000),
            currency_rate_x1000: 0,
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

    // 7) 应被排除导出：系统对账行 (detail_type=4) 与退款子单/差额行 (from_src=5)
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
        assert_eq!(vnd.amount_cents, 300);
        assert_eq!(vnd.currency_amount_cents, Some(10_000_000));
        assert_eq!(vnd.currency_rate_x1000, 0);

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
