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
    CommitOptions, PreflightOptions, SOURCE_XLS,
};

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
        println!(
            "账本「{}」：{} 行；支出 {} 笔/{} 分；收入 {} 笔/{} 分；转账 {} 笔/{} 分",
            book.book_name,
            book.rows.len(),
            book.summary.expense_count,
            book.summary.expense_total_cents,
            book.summary.income_count,
            book.summary.income_total_cents,
            book.summary.transfer_count,
            book.summary.transfer_total_cents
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
        let conn = rstar_storage::open(&root.join("diag.db"))?;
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
            Ok(report) => println!(
                "提交成功：账本「{}」(id {})，批次 {}，写入 {} 条，金额合计 {} 分",
                report.book_name,
                report.book_id,
                report.batch_id,
                report.imported,
                report.amount_sum_cents
            ),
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
