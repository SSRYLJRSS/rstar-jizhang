//! 小星 `.xls` 只读诊断：打印每张表的行数、账本列表、跳过原因与合计。
//!
//! 用法：`cargo run -p rstar-storage --example xxjz_diag -- <文件.xls>`。
//! 只读本地文件，不写数据库、不碰照片目录，便于用户报错时一步定位。

#![allow(clippy::print_stdout)]

use std::error::Error;
use std::io::ErrorKind;

use rstar_storage::xxjz_import::{
    inspect_workbook_with_options, parse_xls_bytes_report, PreflightOptions,
};

fn main() -> Result<(), Box<dyn Error>> {
    let path = std::env::args_os().nth(1).ok_or_else(|| {
        std::io::Error::new(
            ErrorKind::InvalidInput,
            "用法：cargo run -p rstar-storage --example xxjz_diag -- <文件.xls>",
        )
    })?;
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
    Ok(())
}
