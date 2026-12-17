//! 小星 `.xls` 只读诊断：打印每张表的行数、账本列表、跳过原因与合计。
//!
//! 用法：
//! - `cargo run -p rstar-storage --example xxjz_diag -- <文件.xls>`：只读解析与预检；
//! - `cargo run -p rstar-storage --example xxjz_diag -- --commit <文件.xls>`：
//!   在临时目录建空库与临时照片根，跑完整「预检 → 提交」，打印真实 `CommitError`。
//!
//! 提交模式只写临时目录，退出前删除；不碰用户数据库与应用照片目录。

#![allow(clippy::print_stdout)]

use std::error::Error;
use std::io::ErrorKind;

use rstar_storage::xxjz_import::{
    commit_workbook, inspect_workbook_with_options, parse_xls_bytes_report, source_fingerprint,
    undo_xxjz_sheet_import, CommitOptions, PreflightOptions, SOURCE_XLS,
};

/// 提交后按 `import_batch_id` 打印库内硬指标，供验收核对。
fn print_db_checks(
    conn: &rusqlite::Connection,
    book_id: i64,
    batch_id: i64,
) -> Result<(), Box<dyn Error>> {
    let (source_count, source_sum): (i64, i64) = conn.query_row(
        "SELECT COUNT(*), COALESCE(SUM(amount_cents), 0) FROM details
         WHERE import_batch_id = ?1 AND deleted = 0
           AND (import_row_key IS NULL OR import_row_key NOT LIKE '%:refund')",
        [batch_id],
        |row| Ok((row.get(0)?, row.get(1)?)),
    )?;
    println!("库内源行：{source_count} 条 / {source_sum} 分");

    let mut stmt = conn.prepare(
        "SELECT detail_type, COUNT(*), COALESCE(SUM(amount_cents), 0) FROM details
         WHERE import_batch_id = ?1 AND deleted = 0
           AND (import_row_key IS NULL OR import_row_key NOT LIKE '%:refund')
         GROUP BY detail_type ORDER BY detail_type",
    )?;
    let mut rows = stmt.query([batch_id])?;
    while let Some(row) = rows.next()? {
        let kind: i32 = row.get(0)?;
        let count: i64 = row.get(1)?;
        let sum: i64 = row.get(2)?;
        println!("  类型 {kind}：{count} 条 / {sum} 分");
    }

    let mut stmt = conn.prepare(
        "SELECT loan_role, COUNT(*), COALESCE(SUM(amount_cents), 0) FROM details
         WHERE import_batch_id = ?1 AND detail_type = 3 AND deleted = 0
         GROUP BY loan_role ORDER BY loan_role",
    )?;
    let mut rows = stmt.query([batch_id])?;
    while let Some(row) = rows.next()? {
        let role: Option<String> = row.get(0)?;
        let count: i64 = row.get(1)?;
        let sum: i64 = row.get(2)?;
        println!("  借贷角色 {:?}：{count} 条 / {sum} 分", role);
    }
    let (signed,): (i64,) = conn.query_row(
        "SELECT COALESCE(SUM(CASE loan_role
             WHEN 'borrow_in' THEN amount_cents
             WHEN 'collect' THEN amount_cents
             WHEN 'lend_out' THEN -amount_cents
             WHEN 'repay' THEN -amount_cents ELSE 0 END), 0)
         FROM details WHERE import_batch_id = ?1 AND detail_type = 3 AND deleted = 0",
        [batch_id],
        |row| Ok((row.get(0)?,)),
    )?;
    println!("  借贷带符号净额：{signed} 分");

    let (pre_count, pre_sum): (i64, i64) = conn.query_row(
        "SELECT COUNT(*), COALESCE(SUM(amount_cents), 0) FROM details
         WHERE import_batch_id = ?1 AND is_pre = 1 AND paid = 0 AND deleted = 0",
        [batch_id],
        |row| Ok((row.get(0)?, row.get(1)?)),
    )?;
    println!("  预记：{pre_count} 条 / {pre_sum} 分");
    let borrow_bad: i64 = conn.query_row(
        "SELECT COUNT(*) FROM details WHERE import_batch_id = ?1 AND detail_type = 3
           AND (is_pre <> 0 OR paid IS NOT NULL OR target_account_id IS NOT NULL)",
        [batch_id],
        |row| row.get(0),
    )?;
    println!("  借贷异常行（预记/paid/对方账户）：{borrow_bad}");

    let (child_count, child_sum): (i64, i64) = conn.query_row(
        "SELECT COUNT(*), COALESCE(SUM(amount_cents), 0) FROM details
         WHERE import_batch_id = ?1 AND from_src = 5 AND detail_type = 4 AND deleted = 0",
        [batch_id],
        |row| Ok((row.get(0)?, row.get(1)?)),
    )?;
    println!("  退款子单：{child_count} 条 / {child_sum} 分");

    let (total_count, total_sum): (i64, i64) = conn.query_row(
        "SELECT COUNT(*), COALESCE(SUM(amount_cents), 0) FROM details
         WHERE import_batch_id = ?1 AND deleted = 0",
        [batch_id],
        |row| Ok((row.get(0)?, row.get(1)?)),
    )?;
    println!("  合计：{total_count} 条 / {total_sum} 分");

    let links: i64 = conn.query_row(
        "SELECT COUNT(*) FROM detail_links WHERE book_id = ?1 AND deleted = 0",
        [book_id],
        |row| row.get(0),
    )?;
    let linked: i64 = conn.query_row(
        "SELECT COUNT(*) FROM details
         WHERE import_batch_id = ?1 AND link_id IS NOT NULL AND deleted = 0",
        [batch_id],
        |row| row.get(0),
    )?;
    println!("  关联：{links} 组 / {linked} 行");
    let budget: i64 = conn.query_row(
        "SELECT COUNT(*) FROM details
         WHERE import_batch_id = ?1 AND budget_exclude = 1 AND deleted = 0",
        [batch_id],
        |row| row.get(0),
    )?;
    let not_include: i64 = conn.query_row(
        "SELECT COUNT(*) FROM details
         WHERE import_batch_id = ?1 AND not_include = 1 AND deleted = 0",
        [batch_id],
        |row| row.get(0),
    )?;
    println!("  不计预算 {budget} 行；不计收支 {not_include} 行");
    let income_reimburse_flags: i64 = conn.query_row(
        "SELECT COUNT(*) FROM details
         WHERE import_batch_id = ?1 AND detail_type = 1 AND deleted = 0
           AND (bx_state <> 0 OR is_reimburse = 1)",
        [batch_id],
        |row| row.get(0),
    )?;
    println!("  收入行报销标记非 0：{income_reimburse_flags}");

    let members: i64 = conn.query_row(
        "SELECT COUNT(DISTINCT m.name) FROM members m
         JOIN detail_members dm ON dm.member_id = m.id
         JOIN details d ON d.id = dm.detail_id
         WHERE d.import_batch_id = ?1 AND d.deleted = 0",
        [batch_id],
        |row| row.get(0),
    )?;
    let ghost_borrow_accounts: i64 = conn.query_row(
        "SELECT COUNT(*) FROM accounts a WHERE a.book_id = ?1 AND a.deleted = 0
           AND NOT EXISTS (
             SELECT 1 FROM details d WHERE d.deleted = 0 AND d.book_id = a.book_id
               AND (d.account_id = a.id OR d.target_account_id = a.id
                    OR d.refund_account_id = a.id))",
        [book_id],
        |row| row.get(0),
    )?;
    println!("  成员（本批引用）：{members} 个；无引用账户：{ghost_borrow_accounts} 个");

    // 独立重放：逐账户把明细腿重新累加，与 accounts.balance_cents 比对。
    match rstar_storage::repo::account::replay_balances(conn, Some(book_id)) {
        Ok(count) => println!("  逐账户独立重放：{count} 个账户一致"),
        Err(error) => println!("  逐账户独立重放失败：{error}"),
    }
    Ok(())
}

fn main() -> Result<(), Box<dyn Error>> {
    let mut args = std::env::args_os().skip(1);
    let first = args.next().ok_or_else(|| {
        std::io::Error::new(
            ErrorKind::InvalidInput,
            "用法：cargo run -p rstar-storage --example xxjz_diag -- [--commit] <文件.xls>",
        )
    })?;
    let commit = first == "--commit";
    let path = if commit {
        args.next().ok_or_else(|| {
            std::io::Error::new(
                ErrorKind::InvalidInput,
                "用法：cargo run -p rstar-storage --example xxjz_diag -- --commit <文件.xls>",
            )
        })?
    } else {
        first
    };
    let bytes = std::fs::read(&path)?;

    println!("== 解析结果");
    let parsed = match parse_xls_bytes_report(&bytes) {
        Ok(parsed) => parsed,
        Err(error) => {
            println!("解析失败：{error}");
            return Ok(());
        }
    };
    for sheet in &parsed.sheets {
        println!(
            "工作表「{}」：{} 行，最宽 {} 列",
            sheet.name,
            sheet.rows.len(),
            sheet.rows.iter().map(Vec::len).max().unwrap_or(0)
        );
    }
    for warning in &parsed.warnings {
        println!("解析提示：{}", warning.describe());
    }

    println!("== 预检结果（无图片 ZIP）");
    let workbook = match inspect_workbook_with_options(
        &bytes,
        None,
        PreflightOptions {
            allow_missing_images: true,
        },
    ) {
        Ok(workbook) => workbook,
        Err(error) => {
            println!("预检失败：{error}");
            return Ok(());
        }
    };
    println!(
        "账本 {} 本，待导入 {} 行",
        workbook.books.len(),
        workbook.rows_total()
    );
    for book in &workbook.books {
        let s = &book.summary;
        println!(
            "账本「{}」：{} 行；支出 {} 笔/{} 分；收入 {} 笔/{} 分；转账 {} 笔/{} 分；\
             借贷 {} 笔/{} 分；应付 {} 笔/{} 分；应收 {} 笔/{} 分",
            book.book_name,
            book.rows.len(),
            s.expense_count,
            s.expense_total_cents,
            s.income_count,
            s.income_total_cents,
            s.transfer_count,
            s.transfer_total_cents,
            s.borrow_count,
            s.borrow_total_cents,
            s.payable_count,
            s.payable_total_cents,
            s.receivable_count,
            s.receivable_total_cents
        );
        println!(
            "  借贷角色：借入 {} 笔/{} 分；借出 {} 笔/{} 分；收款 {} 笔/{} 分；还款 {} 笔/{} 分",
            s.borrow_in_count,
            s.borrow_in_total_cents,
            s.lend_out_count,
            s.lend_out_total_cents,
            s.collect_count,
            s.collect_total_cents,
            s.repay_count,
            s.repay_total_cents
        );
        println!(
            "  关联 {} 组/{} 行；退款子单预计 {} 张；不计预算 {} 行；不计收支 {} 行；预记 {} 笔/{} 分",
            s.link_groups,
            s.linked_rows,
            s.refund_rows,
            s.budget_exclude_rows,
            s.not_include_rows,
            s.payable_count + s.receivable_count,
            s.payable_total_cents + s.receivable_total_cents
        );
    }
    println!(
        "图片：引用 {} 张，缺图 {} 张，未引用 {} 张",
        workbook.images.refs, workbook.images.missing, workbook.images.unreferenced
    );
    for sheet in &workbook.skipped_sheets {
        println!("跳过表：{} {} 行", sheet.name, sheet.data_rows);
    }
    for row in &workbook.skipped_rows {
        println!("跳过行：{} 第 {} 行：{}", row.sheet, row.row, row.reason);
    }
    for warning in &workbook.warnings {
        println!("提示：{warning}");
    }

    if commit {
        println!("== 提交结果（临时空库）");
        let stamp = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis())
            .unwrap_or(0);
        let root = std::env::temp_dir().join(format!(
            "rstar_xxjz_diag_commit_{}_{stamp}",
            std::process::id()
        ));
        let generation = "gen-diag";
        std::fs::create_dir_all(root.join(generation).join("photos"))?;
        std::fs::write(root.join("CURRENT"), generation)?;
        let conn = rstar_storage::open_new(&root.join("diag.db"))?;
        // 与首次启动一致：币种/默认账本等基线数据必须先存在（外键依赖）。
        rstar_storage::seed::seed_default_data(&conn)?;
        let options = CommitOptions {
            photo_root: root.clone(),
            source_file_name: std::path::Path::new(&path)
                .file_name()
                .map(|name| name.to_string_lossy().to_string())
                .unwrap_or_else(|| "diag.xls".to_string()),
            source_fingerprint: source_fingerprint(&bytes),
            source: SOURCE_XLS.to_string(),
            now_ms: i64::try_from(stamp).unwrap_or(i64::MAX),
            expected_photo_generation: Some(generation.to_string()),
        };
        match commit_workbook(&conn, &workbook, None, &options) {
            Ok(report) => {
                println!(
                    "提交成功：账本「{}」(id {})，批次 {}，源行 {} 条，金额合计 {} 分",
                    report.book_name,
                    report.book_id,
                    report.batch_id,
                    report.imported,
                    report.amount_sum_cents
                );
                print_db_checks(&conn, report.book_id, report.batch_id)?;
                let undo = undo_xxjz_sheet_import(&conn, report.book_id, report.batch_id, &root)?;
                let remaining: i64 = conn.query_row(
                    "SELECT COUNT(*) FROM details WHERE book_id = ?1",
                    [report.book_id],
                    |row| row.get(0),
                )?;
                let links_left: i64 = conn.query_row(
                    "SELECT COUNT(*) FROM detail_links WHERE book_id = ?1",
                    [report.book_id],
                    |row| row.get(0),
                )?;
                println!(
                    "撤销：删除明细 {} 条、照片 {} 张；账本剩余明细 {remaining} 条、关联 {links_left} 组",
                    undo.deleted_details, undo.deleted_photos
                );
            }
            Err(error) => {
                println!("提交失败：{error}");
                println!("错误详情：{error:?}");
            }
        }
        drop(conn);
        let _ = std::fs::remove_dir_all(&root);
    }
    Ok(())
}
