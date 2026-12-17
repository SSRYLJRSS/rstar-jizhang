//! 小星六表只读预检：表头识别、逐行映射、图片包匹配与汇总。
//!
//! 所有列按表头名定位，不依赖列序；金额转分、日期按固定 UTC+8 解释。
//! 本模块不写数据库、不复制照片、不碰 bridge。

use std::collections::{BTreeMap, HashMap, HashSet};

use crate::xxjz_import::amount::parse_amount_cell_lenient;
use crate::xxjz_import::datetime::{parse_excel_serial_utc8, parse_local_datetime_utc8};
use crate::xxjz_import::images::{validate_basename, ImageIndex, ResolveOutcome};
use crate::xxjz_import::model::{
    AccountTotal, BorrowRow, EntryRow, ImageReport, ImportPlan, ImportSummary, MappedRow,
    MemberShare, PreflightError, ReimburseState, SheetKind, SkippedRow, SkippedSheet, TransferRow,
    WorkbookPlan, SELF_MEMBER,
};
use crate::xxjz_import::xls_read::{parse_xls_bytes_report, Cell, Sheet, XlsWarning};

/// 单次预检的数据行上限。
const MAX_ROWS: usize = 200_000;

const EXPENSE_REQUIRED: &[&str] = &[
    "账本",
    "支出日期",
    "支出大类",
    "支出小类",
    "支出金额",
    "支出账户",
    "币种",
];
const INCOME_REQUIRED: &[&str] = &[
    "账本",
    "收入日期",
    "收入大类",
    "收入小类",
    "收入金额",
    "收入账户",
    "币种",
];
const TRANSFER_REQUIRED: &[&str] = &["账本", "转账日期", "金额", "币种", "转出账户", "转入账户"];
const BORROW_REQUIRED: &[&str] = &["账本", "借贷日期", "借贷类别", "金额", "币种", "账户"];

const EXPENSE_COLUMNS: &[&str] = &[
    "账本",
    "支出日期",
    "支出大类",
    "支出小类",
    "支出金额",
    "支出账户",
    "币种",
    "优惠",
    "退款",
    "退款账户",
    "报销",
    "商家",
    "角色",
    "收支统计设置",
    "预算统计设置",
    "标签",
    "备注",
    "关联标记",
];
const INCOME_COLUMNS: &[&str] = &[
    "账本",
    "收入日期",
    "收入大类",
    "收入小类",
    "收入金额",
    "收入账户",
    "币种",
    "报销",
    "退款",
    "退款账户",
    "商家",
    "角色",
    "收支统计设置",
    "预算统计设置",
    "标签",
    "备注",
    "关联标记",
];
const TRANSFER_COLUMNS: &[&str] = &[
    "账本",
    "转账日期",
    "转账类别",
    "金额",
    "币种",
    "转出账户",
    "转入账户",
    "标签",
    "备注",
    "关联标记",
];
const BORROW_COLUMNS: &[&str] = &[
    "账本",
    "借贷日期",
    "借贷类别",
    "金额",
    "币种",
    "借贷对象",
    "账户",
    "标签",
    "备注",
    "关联标记",
];

static EMPTY_CELL: Cell = Cell::Empty;

/// 预检选项。
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct PreflightOptions {
    /// 允许图片引用在 ZIP 中缺失（或未提供图片 ZIP）：继续预检并报告缺图数。
    ///
    /// 默认 `false`：缺图整批拒绝。打开本开关后，提交阶段会把这些行的
    /// `img_json` 置空，并报告缺失引用数。
    pub allow_missing_images: bool,
}

/// 从 `.xls` 字节直接做预检（缺图默认拒绝）。
pub fn inspect_xls(bytes: &[u8], image_zip: Option<&[u8]>) -> Result<ImportPlan, PreflightError> {
    inspect_xls_with_options(bytes, image_zip, PreflightOptions::default())
}

/// 从 `.xls` 字节直接做预检，可配置缺图策略。
pub fn inspect_xls_with_options(
    bytes: &[u8],
    image_zip: Option<&[u8]>,
    options: PreflightOptions,
) -> Result<ImportPlan, PreflightError> {
    inspect_workbook_with_options(bytes, image_zip, options).and_then(workbook_into_single)
}

/// 从 `.xls` 字节做整本预检：支持文件中含多本账本。
pub fn inspect_workbook_with_options(
    bytes: &[u8],
    image_zip: Option<&[u8]>,
    options: PreflightOptions,
) -> Result<WorkbookPlan, PreflightError> {
    let parsed = parse_xls_bytes_report(bytes)?;
    build_workbook_plan_inner(&parsed.sheets, &parsed.warnings, image_zip, options)
}

/// 对已解析的六表做只读预检（缺图默认拒绝）。
pub fn build_plan(
    sheets: &[Sheet],
    image_zip: Option<&[u8]>,
) -> Result<ImportPlan, PreflightError> {
    build_plan_with_options(sheets, image_zip, PreflightOptions::default())
}

/// 对已解析的六表做只读预检，可配置缺图策略。
pub fn build_plan_with_options(
    sheets: &[Sheet],
    image_zip: Option<&[u8]>,
    options: PreflightOptions,
) -> Result<ImportPlan, PreflightError> {
    build_workbook_plan_with_options(sheets, image_zip, options).and_then(workbook_into_single)
}

/// 对已解析的工作表做整本预检：支持文件中含多本账本。
pub fn build_workbook_plan_with_options(
    sheets: &[Sheet],
    image_zip: Option<&[u8]>,
    options: PreflightOptions,
) -> Result<WorkbookPlan, PreflightError> {
    build_workbook_plan_inner(sheets, &[], image_zip, options)
}

fn workbook_into_single(workbook: WorkbookPlan) -> Result<ImportPlan, PreflightError> {
    if workbook.books.len() > 1 {
        return Err(batch(
            "multiple_books",
            "工作簿",
            format!(
                "源中有 {} 个不同账本，需按账本分别导出",
                workbook.books.len()
            ),
        ));
    }
    let images = workbook.images;
    let mut plan = workbook.books.into_iter().next().unwrap_or_default();
    plan.summary.images = images;
    plan.warnings = workbook.warnings;
    plan.skipped_sheets = workbook.skipped_sheets;
    plan.skipped_rows = workbook.skipped_rows;
    Ok(plan)
}

fn build_workbook_plan_inner(
    sheets: &[Sheet],
    parse_warnings: &[XlsWarning],
    image_zip: Option<&[u8]>,
    options: PreflightOptions,
) -> Result<WorkbookPlan, PreflightError> {
    let mut warnings: Vec<String> = Vec::new();
    for warning in parse_warnings {
        push_unique(&mut warnings, warning.describe());
    }

    // 六张已知表都要导入；只有未知自定义表有数据时跳过并报数，
    // 由用户在预览里确认，而不是因为一张未支持的表丢掉整本账。
    let mut skipped_sheets = Vec::new();
    for sheet in sheets {
        let kind = SheetKind::from_name(&sheet.name);
        if kind.is_some() {
            continue;
        }
        let data_rows = data_row_count(sheet);
        if data_rows > 0 {
            skipped_sheets.push(SkippedSheet {
                name: sheet.name.clone(),
                data_rows,
            });
        } else {
            // 多出来的未知表即使为空也列出名字，方便用户确认没导错文件。
            push_unique(
                &mut warnings,
                format!("未识别工作表「{}」已跳过（0 行）。", sheet.name),
            );
        }
    }
    if !skipped_sheets.is_empty() {
        let detail: Vec<String> = skipped_sheets
            .iter()
            .map(|sheet| format!("跳过 {} {} 行", sheet.name, sheet.data_rows))
            .collect();
        warnings.push(format!("{}。", detail.join("、")));
    }

    for kind in SheetKind::ALL {
        if find_sheet(sheets, kind).is_none() {
            push_unique(
                &mut warnings,
                format!("未找到工作表「{}」，该表数据不会导入。", kind.name()),
            );
        }
    }

    let mut rows = Vec::new();
    let mut skipped_rows: Vec<SkippedRow> = Vec::new();
    for kind in SheetKind::ALL {
        let Some(sheet) = find_sheet(sheets, kind) else {
            continue;
        };
        match map_sheet(kind, sheet, &mut skipped_rows, &mut warnings) {
            Ok(mapped) => rows.extend(mapped),
            Err(error) => {
                // 表头结构不匹配：跳过整张表并说明原因，不因此丢掉其他表。
                let data_rows = data_row_count(sheet);
                skipped_sheets.push(SkippedSheet {
                    name: sheet.name.clone(),
                    data_rows,
                });
                push_unique(
                    &mut warnings,
                    format!(
                        "跳过工作表「{}」：{error}（{data_rows} 行未导入）。",
                        sheet.name
                    ),
                );
            }
        }
        if rows.len() > MAX_ROWS {
            return Err(batch(
                "too_many_rows",
                "工作簿",
                format!("数据行超过上限 {MAX_ROWS}"),
            ));
        }
    }

    if !skipped_rows.is_empty() {
        let mut counts: BTreeMap<&str, usize> = BTreeMap::new();
        for skipped in &skipped_rows {
            *counts.entry(skipped.sheet.as_str()).or_insert(0) += 1;
        }
        let per_sheet: Vec<String> = counts
            .iter()
            .map(|(sheet, count)| format!("{sheet} {count} 行"))
            .collect();
        let first = &skipped_rows[0];
        push_unique(
            &mut warnings,
            format!(
                "跳过 {} 行无法映射的数据（{}）；首个原因：第 {} 行「{}」: {}",
                skipped_rows.len(),
                per_sheet.join("、"),
                first.row,
                first.sheet,
                first.reason
            ),
        );
    }

    let repaired = normalize_member_shares(&mut rows);
    if repaired > 0 {
        warnings.push(format!(
            "{repaired} 笔的分摊按净额回补至自己，账务金额未改动。"
        ));
    }
    // 旧成员分摊分类：单默认（自己）全额保留并清空分摊；其它整行按
    // `legacy_member_split` 跳过并报告。标签/商家列不导入并计数。
    let mut dropped_by_book: BTreeMap<String, (i64, i64)> = BTreeMap::new();
    let mut member_skip_by_book: BTreeMap<String, i64> = BTreeMap::new();
    let mut member_skipped_rows: Vec<(String, SkippedRow)> = Vec::new();
    let mut kept: Vec<MappedRow> = Vec::with_capacity(rows.len());
    for mut row in rows {
        let book = row.book().trim().to_string();
        let tags_count = match &row {
            MappedRow::Expense(e)
            | MappedRow::Income(e)
            | MappedRow::Payable(e)
            | MappedRow::Receivable(e) => e.tags.len(),
            MappedRow::Transfer(e) => e.tags.len(),
            MappedRow::Borrow(e) => e.tags.len(),
        } as i64;
        let shop_count = match &row {
            MappedRow::Expense(e)
            | MappedRow::Income(e)
            | MappedRow::Payable(e)
            | MappedRow::Receivable(e) => e
                .shop
                .as_deref()
                .map(|v| !v.trim().is_empty())
                .unwrap_or(false),
            _ => false,
        } as i64;
        let counts = dropped_by_book.entry(book.clone()).or_insert((0, 0));
        counts.0 += tags_count;
        counts.1 += shop_count;

        let mut skip_reason: Option<&'static str> = None;
        {
            let entry = match &mut row {
                MappedRow::Expense(entry)
                | MappedRow::Income(entry)
                | MappedRow::Payable(entry)
                | MappedRow::Receivable(entry) => Some(entry),
                MappedRow::Transfer(_) | MappedRow::Borrow(_) => None,
            };
            if let Some(entry) = entry {
                if entry.role_parse_failed {
                    skip_reason = Some("旧成员分摊无法解析");
                } else if !entry.members.is_empty() {
                    let single_default_full = entry.members.len() == 1
                        && entry.members[0].name.trim() == SELF_MEMBER
                        && entry.members[0].amount_cents == entry.amount_cents;
                    if single_default_full {
                        entry.members.clear();
                    } else {
                        skip_reason = Some("旧成员分摊不支持（多人/非默认/金额不一致）");
                    }
                }
            }
        }
        if let Some(reason) = skip_reason {
            let sheet_name = row.sheet_kind().name().to_string();
            let source_row = row.source_row();
            let skipped = SkippedRow {
                sheet: sheet_name,
                row: source_row,
                code: "legacy_member_split".to_string(),
                reason: reason.to_string(),
            };
            skipped_rows.push(skipped.clone());
            member_skipped_rows.push((book.clone(), skipped));
            *member_skip_by_book.entry(book).or_insert(0) += 1;
            continue;
        }
        kept.push(row);
    }
    let rows = kept;

    warn_cross_pending_duplicates(&rows, &mut warnings);

    let image_report = resolve_images(&rows, image_zip, options.allow_missing_images)?;

    let mut books: Vec<ImportPlan> = Vec::new();
    for row in rows {
        let name = row.book().trim().to_string();
        let index = match books.iter().position(|book| book.book_name == name) {
            Some(index) => index,
            None => {
                books.push(ImportPlan {
                    book_name: name,
                    ..Default::default()
                });
                books.len() - 1
            }
        };
        books[index].rows.push(row);
    }
    for key in member_skip_by_book.keys() {
        let key = key.trim().to_string();
        if !books.iter().any(|book| book.book_name.trim() == key) {
            books.push(ImportPlan {
                book_name: key,
                ..Default::default()
            });
        }
    }
    for book in &mut books {
        book.summary = summarize(&book.book_name, &book.rows, ImageReport::default())?;
        let key = book.book_name.trim().to_string();
        let (tags_dropped, shops_dropped) = dropped_by_book.get(&key).copied().unwrap_or((0, 0));
        book.summary.dropped_tags_count = tags_dropped;
        book.summary.dropped_shops_count = shops_dropped;
        book.summary.skipped_member_split_count =
            member_skip_by_book.get(&key).copied().unwrap_or(0);
        book.skipped_rows = member_skipped_rows
            .iter()
            .filter(|(b, _)| b.trim() == key)
            .map(|(_, row)| row.clone())
            .collect();
    }

    // 一行总览：预览首屏直接给出「导入多少本、三表笔数与合计、跳过哪些表、缺图几张」，
    // 与下方逐条明细互补，避免用户在多本/多表时自行汇总。
    warnings.push(preflight_summary_line(
        &books,
        &skipped_sheets,
        image_report.missing,
    ));

    Ok(WorkbookPlan {
        books,
        images: image_report,
        warnings,
        skipped_sheets,
        skipped_rows,
    })
}

/// 汇总整本预检的一行总览；金额以「元.角分」呈现，计数含跨账本合计。
fn preflight_summary_line(
    books: &[ImportPlan],
    skipped_sheets: &[SkippedSheet],
    missing_images: usize,
) -> String {
    let mut s = ImportSummary::default();
    for book in books {
        let summary = &book.summary;
        s.expense_count += summary.expense_count;
        s.expense_total_cents = s
            .expense_total_cents
            .saturating_add(summary.expense_total_cents);
        s.income_count += summary.income_count;
        s.income_total_cents = s
            .income_total_cents
            .saturating_add(summary.income_total_cents);
        s.transfer_count += summary.transfer_count;
        s.transfer_total_cents = s
            .transfer_total_cents
            .saturating_add(summary.transfer_total_cents);
        s.borrow_count += summary.borrow_count;
        s.borrow_total_cents = s
            .borrow_total_cents
            .saturating_add(summary.borrow_total_cents);
        s.borrow_in_count += summary.borrow_in_count;
        s.borrow_in_total_cents = s
            .borrow_in_total_cents
            .saturating_add(summary.borrow_in_total_cents);
        s.lend_out_count += summary.lend_out_count;
        s.lend_out_total_cents = s
            .lend_out_total_cents
            .saturating_add(summary.lend_out_total_cents);
        s.collect_count += summary.collect_count;
        s.collect_total_cents = s
            .collect_total_cents
            .saturating_add(summary.collect_total_cents);
        s.repay_count += summary.repay_count;
        s.repay_total_cents = s
            .repay_total_cents
            .saturating_add(summary.repay_total_cents);
        s.payable_count += summary.payable_count;
        s.payable_total_cents = s
            .payable_total_cents
            .saturating_add(summary.payable_total_cents);
        s.receivable_count += summary.receivable_count;
        s.receivable_total_cents = s
            .receivable_total_cents
            .saturating_add(summary.receivable_total_cents);
        s.refund_rows += summary.refund_rows;
        s.budget_exclude_rows += summary.budget_exclude_rows;
        s.not_include_rows += summary.not_include_rows;
        s.linked_rows += summary.linked_rows;
        s.link_groups += summary.link_groups;
    }
    let skipped: usize = skipped_sheets.iter().map(|sheet| sheet.data_rows).sum();
    let mut line = format!(
        "将导入 {} 本 / 支出 {} 笔 合计 {} / 收入 {} 笔 合计 {} / 转账 {} 笔 合计 {} / 借贷 {} 笔 合计 {} / 应付 {} 笔 合计 {} / 应收 {} 笔 合计 {} / 跳过表 {skipped} 行 / 缺图 {missing_images} 张",
        books.len(),
        s.expense_count,
        format_cents_yuan(s.expense_total_cents),
        s.income_count,
        format_cents_yuan(s.income_total_cents),
        s.transfer_count,
        format_cents_yuan(s.transfer_total_cents),
        s.borrow_count,
        format_cents_yuan(s.borrow_total_cents),
        s.payable_count,
        format_cents_yuan(s.payable_total_cents),
        s.receivable_count,
        format_cents_yuan(s.receivable_total_cents),
    );
    line.push_str(&format!(
        "；借贷角色：借入 {} 笔 {} / 借出 {} 笔 {} / 收款 {} 笔 {} / 还款 {} 笔 {}；关联 {} 组 {} 行；退款子单预计 {} 张；不计预算 {} 行；不计收支 {} 行",
        s.borrow_in_count,
        format_cents_yuan(s.borrow_in_total_cents),
        s.lend_out_count,
        format_cents_yuan(s.lend_out_total_cents),
        s.collect_count,
        format_cents_yuan(s.collect_total_cents),
        s.repay_count,
        format_cents_yuan(s.repay_total_cents),
        s.link_groups,
        s.linked_rows,
        s.refund_rows,
        s.budget_exclude_rows,
        s.not_include_rows,
    ));
    line
}

/// 分 → 「元.角分」文本；纯整数运算，不经浮点。
fn format_cents_yuan(cents: i64) -> String {
    let sign = if cents < 0 { "-" } else { "" };
    let abs = cents.unsigned_abs();
    format!("{sign}{}.{:02}", abs / 100, abs % 100)
}

fn push_unique(warnings: &mut Vec<String>, message: String) {
    if !warnings.iter().any(|existing| existing == &message) {
        warnings.push(message);
    }
}

fn find_sheet(sheets: &[Sheet], kind: SheetKind) -> Option<&Sheet> {
    sheets
        .iter()
        .find(|sheet| SheetKind::from_name(&sheet.name) == Some(kind))
}

fn looks_like_header(row: &[Cell]) -> bool {
    row.iter().any(|cell| match cell {
        Cell::Text(text) => is_known_header(text.trim()),
        _ => false,
    })
}

/// 非空数据行数；首行像已知表头时不计入。
fn data_row_count(sheet: &Sheet) -> usize {
    let start = usize::from(sheet.rows.first().is_some_and(|row| looks_like_header(row)));
    sheet
        .rows
        .iter()
        .skip(start)
        .filter(|row| row.iter().any(|cell| !is_blank(cell)))
        .count()
}

fn is_known_header(name: &str) -> bool {
    name.starts_with("图片名")
        || SheetKind::ALL
            .iter()
            .any(|kind| canonical_column(*kind, name).is_some())
}

fn known_columns(kind: SheetKind) -> &'static [&'static str] {
    match kind {
        SheetKind::Expense | SheetKind::Payable => EXPENSE_COLUMNS,
        SheetKind::Income | SheetKind::Receivable => INCOME_COLUMNS,
        SheetKind::Transfer => TRANSFER_COLUMNS,
        SheetKind::Borrow => BORROW_COLUMNS,
    }
}

fn required_columns(kind: SheetKind) -> &'static [&'static str] {
    match kind {
        SheetKind::Expense | SheetKind::Payable => EXPENSE_REQUIRED,
        SheetKind::Income | SheetKind::Receivable => INCOME_REQUIRED,
        SheetKind::Transfer => TRANSFER_REQUIRED,
        SheetKind::Borrow => BORROW_REQUIRED,
    }
}

/// 把表头别名归一到规范列名（借贷表真实文件用「账户」，测试夹具用「借贷账户」）。
fn canonical_column(kind: SheetKind, name: &str) -> Option<&'static str> {
    let name = match (kind, name) {
        (SheetKind::Borrow, "借贷账户") => "账户",
        _ => name,
    };
    known_columns(kind)
        .iter()
        .copied()
        .find(|column| *column == name)
}

fn map_sheet(
    kind: SheetKind,
    sheet: &Sheet,
    skipped_rows: &mut Vec<SkippedRow>,
    warnings: &mut Vec<String>,
) -> Result<Vec<MappedRow>, PreflightError> {
    if sheet.rows.is_empty() {
        return Ok(Vec::new());
    }
    let table = Table::new(kind, sheet)?;
    table.warn_ignored_columns(warnings);
    let mut rows = Vec::new();
    let mut unmapped_reimburse: BTreeMap<String, usize> = BTreeMap::new();
    for (index, row) in sheet.rows.iter().enumerate().skip(1) {
        if row.iter().all(is_blank) {
            continue;
        }
        let source_row = index + 1;
        let mapped = match kind {
            SheetKind::Expense => map_entry(
                &table,
                row,
                source_row,
                0,
                warnings,
                &mut unmapped_reimburse,
            )
            .map(MappedRow::Expense),
            SheetKind::Income => map_entry(
                &table,
                row,
                source_row,
                1,
                warnings,
                &mut unmapped_reimburse,
            )
            .map(MappedRow::Income),
            SheetKind::Payable => map_entry(
                &table,
                row,
                source_row,
                0,
                warnings,
                &mut unmapped_reimburse,
            )
            .map(MappedRow::Payable),
            SheetKind::Receivable => map_entry(
                &table,
                row,
                source_row,
                1,
                warnings,
                &mut unmapped_reimburse,
            )
            .map(MappedRow::Receivable),
            SheetKind::Transfer => map_transfer(&table, row, source_row).map(MappedRow::Transfer),
            SheetKind::Borrow => {
                map_borrow(&table, row, source_row, warnings).map(MappedRow::Borrow)
            }
        };
        match mapped {
            Ok(mapped) => rows.push(mapped),
            Err(PreflightError::Row { row, reason, .. }) => {
                // 单行无法映射时跳过该行并保留原因，不拖垮整张表。
                skipped_rows.push(SkippedRow {
                    sheet: sheet.name.clone(),
                    row,
                    code: String::new(),
                    reason,
                });
            }
            Err(error) => return Err(error),
        }
    }
    for (text, count) in unmapped_reimburse {
        push_unique(
            warnings,
            format!("{count} 行「{text}」的报销口径未映射（金额已导入）。"),
        );
    }
    Ok(rows)
}

struct Table<'a> {
    sheet: &'a Sheet,
    columns: HashMap<String, usize>,
    image_col: Option<usize>,
    unknown: Vec<(usize, String)>,
}

impl<'a> Table<'a> {
    fn new(kind: SheetKind, sheet: &'a Sheet) -> Result<Self, PreflightError> {
        let header = sheet
            .rows
            .first()
            .ok_or_else(|| sheet_error(sheet.name.as_str(), "缺少表头行"))?;
        let width = sheet.rows.iter().map(Vec::len).max().unwrap_or(0);
        let mut columns = HashMap::new();
        let mut image_col = None;
        let mut unknown = Vec::new();
        for col in 0..width {
            let cell = header.get(col).unwrap_or(&EMPTY_CELL);
            match cell {
                Cell::Text(text) => {
                    let name = text.trim();
                    if name.starts_with("图片名") {
                        if image_col.is_some() {
                            return Err(sheet_error(sheet.name.as_str(), "存在多个图片名列"));
                        }
                        image_col = Some(col);
                    } else if name.is_empty() {
                        unknown.push((col, String::new()));
                    } else if let Some(canonical) = canonical_column(kind, name) {
                        if columns.insert(canonical.to_string(), col).is_some() {
                            return Err(sheet_error(
                                sheet.name.as_str(),
                                format!("表头「{canonical}」重复"),
                            ));
                        }
                    } else {
                        unknown.push((col, name.to_string()));
                    }
                }
                Cell::Empty => unknown.push((col, String::new())),
                Cell::Number(_) => {
                    return Err(sheet_error(
                        sheet.name.as_str(),
                        format!("第 {} 列表头不是文本", col + 1),
                    ));
                }
            }
        }
        let missing: Vec<&str> = required_columns(kind)
            .iter()
            .copied()
            .filter(|name| !columns.contains_key(*name))
            .collect();
        if !missing.is_empty() {
            return Err(sheet_error(
                sheet.name.as_str(),
                format!("缺少必需列: {}", missing.join(", ")),
            ));
        }
        Ok(Self {
            sheet,
            columns,
            image_col,
            unknown,
        })
    }

    fn col(&self, name: &str) -> Option<usize> {
        self.columns.get(name).copied()
    }

    /// 未知列有值时只告警，不拒绝整批。
    fn warn_ignored_columns(&self, warnings: &mut Vec<String>) {
        let mut parts = Vec::new();
        for (col, header) in &self.unknown {
            let count = non_blank_count(self.sheet, *col);
            if count > 0 {
                let label = if header.is_empty() {
                    format!("第 {} 列（空表头）", col + 1)
                } else {
                    format!("未知列「{header}」")
                };
                parts.push(format!("{label} {count} 行"));
            }
        }
        if !parts.is_empty() {
            warnings.push(format!(
                "工作表「{}」有未导入的列/值：{}；账务仍按原金额导入。",
                self.sheet.name,
                parts.join("、")
            ));
        }
    }
}

/// 某列在数据区的非空行数（不含表头）。
fn non_blank_count(sheet: &Sheet, col: usize) -> usize {
    sheet
        .rows
        .iter()
        .skip(1)
        .filter(|row| !is_blank(cell_at(row, Some(col))))
        .count()
}

fn map_entry(
    table: &Table<'_>,
    row: &[Cell],
    source_row: usize,
    detail_type: i32,
    warnings: &mut Vec<String>,
    unmapped_reimburse: &mut BTreeMap<String, usize>,
) -> Result<EntryRow, PreflightError> {
    let sheet = table.sheet.name.as_str();
    let date_name = if detail_type == 0 {
        "支出日期"
    } else {
        "收入日期"
    };
    let group_name = if detail_type == 0 {
        "支出大类"
    } else {
        "收入大类"
    };
    let category_name = if detail_type == 0 {
        "支出小类"
    } else {
        "收入小类"
    };
    let amount_name = if detail_type == 0 {
        "支出金额"
    } else {
        "收入金额"
    };
    let account_name = if detail_type == 0 {
        "支出账户"
    } else {
        "收入账户"
    };

    let book = required_text(row, table.col("账本"), "账本")
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let time_ms = date_cell(row, table.col(date_name), date_name)
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let amount_cents =
        parse_amount_cell_lenient(cell_at(row, table.col(amount_name)), false, amount_name)
            .map_err(|reason| row_error(sheet, source_row, reason))?;
    let group = required_text(row, table.col(group_name), group_name)
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let category = required_text(row, table.col(category_name), category_name)
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let account = required_text(row, table.col(account_name), account_name)
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let currency = currency_cell(row, table.col("币种"), sheet, source_row)?;
    let preferential_cents = if detail_type == 0 {
        parse_amount_cell_lenient(cell_at(row, table.col("优惠")), true, "优惠")
            .map_err(|reason| row_error(sheet, source_row, reason))?
    } else {
        0
    };
    let shop = optional_text(row, table.col("商家"), "商家")
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let remark = optional_raw_text(row, table.col("备注"), "备注")
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let tags = tags_cell(row, table.col("标签"), sheet, source_row)?;
    let images = images_cell(row, table.image_col, sheet, source_row)?;
    let reimbursement = match reimburse_cell(cell_at(row, table.col("报销"))) {
        Ok(state) => state,
        Err(text) => {
            // 未识别文案（例如收入表的「报销款」）：金额照常导入，报销标记保持 0，
            // 只为整表汇总一行「口径未映射」，不猜成非报销/已报销。
            *unmapped_reimburse.entry(text).or_insert(0) += 1;
            ReimburseState::None
        }
    };
    let mut refund_cents = parse_amount_cell_lenient(cell_at(row, table.col("退款")), true, "退款")
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    if refund_cents > amount_cents {
        push_unique(
            warnings,
            format!(
                "工作表「{sheet}」第 {source_row} 行退款 {refund_cents} 分大于金额 {amount_cents} 分，已忽略退款。"
            ),
        );
        refund_cents = 0;
    }
    let refund_account = optional_text(row, table.col("退款账户"), "退款账户")
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let not_include = match optional_text(row, table.col("收支统计设置"), "收支统计设置")
        .map_err(|reason| row_error(sheet, source_row, reason))?
    {
        None => false,
        Some(text) if text == "不计入收支" => true,
        Some(text) => {
            push_unique(
                warnings,
                format!(
                    "工作表「{sheet}」第 {source_row} 行收支统计设置「{text}」未识别，按计入收支处理。"
                ),
            );
            false
        }
    };
    let budget_exclude = match optional_text(row, table.col("预算统计设置"), "预算统计设置")
        .map_err(|reason| row_error(sheet, source_row, reason))?
    {
        None => false,
        Some(text) if text == "不计入预算" => true,
        Some(text) => {
            push_unique(
                warnings,
                format!(
                    "工作表「{sheet}」第 {source_row} 行预算统计设置「{text}」未识别，按计入预算处理。"
                ),
            );
            false
        }
    };
    let link_name = optional_text(row, table.col("关联标记"), "关联标记")
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    // 角色分摊只解析，不在行级拒绝：分摊无法解析或合计对不上时降级为无分摊，
    // 由 [normalize_member_shares] 统一修复并汇总警告；账务金额永远优先。
    let (members, role_parse_failed) = match optional_text(row, table.col("角色"), "角色")
        .map_err(|reason| row_error(sheet, source_row, reason))?
    {
        Some(text) => match parse_role(&text) {
            Ok(members) => (members, false),
            Err(_) => (Vec::new(), true),
        },
        None => (Vec::new(), false),
    };
    Ok(EntryRow {
        detail_type,
        source_row,
        book,
        time_ms,
        amount_cents,
        group,
        category,
        account,
        currency,
        preferential_cents,
        refund_cents,
        refund_account,
        not_include,
        budget_exclude,
        shop,
        remark,
        tags,
        members,
        role_parse_failed,
        reimbursement,
        images,
        link_name,
    })
}

fn map_transfer(
    table: &Table<'_>,
    row: &[Cell],
    source_row: usize,
) -> Result<TransferRow, PreflightError> {
    let sheet = table.sheet.name.as_str();
    let book = required_text(row, table.col("账本"), "账本")
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let time_ms = date_cell(row, table.col("转账日期"), "转账日期")
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let amount_cents = parse_amount_cell_lenient(cell_at(row, table.col("金额")), false, "金额")
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let from_account = required_text(row, table.col("转出账户"), "转出账户")
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let to_account = required_text(row, table.col("转入账户"), "转入账户")
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let currency = currency_cell(row, table.col("币种"), sheet, source_row)?;
    let category = optional_text(row, table.col("转账类别"), "转账类别")
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let remark = optional_raw_text(row, table.col("备注"), "备注")
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let tags = tags_cell(row, table.col("标签"), sheet, source_row)?;
    let images = images_cell(row, table.image_col, sheet, source_row)?;
    let link_name = optional_text(row, table.col("关联标记"), "关联标记")
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    Ok(TransferRow {
        source_row,
        book,
        time_ms,
        amount_cents,
        category,
        from_account,
        to_account,
        currency,
        remark,
        tags,
        images,
        link_name,
    })
}

/// 借贷行：金额恒为正，方向由「借贷类别」决定；借贷对象落成员而非对方账户。
fn map_borrow(
    table: &Table<'_>,
    row: &[Cell],
    source_row: usize,
    warnings: &mut Vec<String>,
) -> Result<BorrowRow, PreflightError> {
    let sheet = table.sheet.name.as_str();
    let book = required_text(row, table.col("账本"), "账本")
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let time_ms = date_cell(row, table.col("借贷日期"), "借贷日期")
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let amount_cents = parse_amount_cell_lenient(cell_at(row, table.col("金额")), false, "金额")
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let role_name = required_text(row, table.col("借贷类别"), "借贷类别")
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let loan_role = match role_name.as_str() {
        "借入" => "borrow_in",
        "借出" => "lend_out",
        "收款" => "collect",
        "还款" => "repay",
        _ => {
            return Err(row_error(
                sheet,
                source_row,
                format!("未知借贷类别「{role_name}」"),
            ))
        }
    };
    let account = required_text(row, table.col("账户"), "账户")
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let currency = currency_cell(row, table.col("币种"), sheet, source_row)?;
    let member = optional_text(row, table.col("借贷对象"), "借贷对象")
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    if member.is_none() {
        push_unique(
            warnings,
            format!("工作表「{sheet}」第 {source_row} 行借贷对象为空，按无成员导入。"),
        );
    }
    let remark = optional_raw_text(row, table.col("备注"), "备注")
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let tags = tags_cell(row, table.col("标签"), sheet, source_row)?;
    let images = images_cell(row, table.image_col, sheet, source_row)?;
    let link_name = optional_text(row, table.col("关联标记"), "关联标记")
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    Ok(BorrowRow {
        source_row,
        book,
        time_ms,
        amount_cents,
        role_name,
        loan_role: loan_role.to_string(),
        account,
        currency,
        member,
        remark,
        tags,
        images,
        link_name,
    })
}

fn currency_cell(
    row: &[Cell],
    col: Option<usize>,
    sheet: &str,
    source_row: usize,
) -> Result<String, PreflightError> {
    let text =
        required_text(row, col, "币种").map_err(|reason| row_error(sheet, source_row, reason))?;
    if text == "人民币" || text.eq_ignore_ascii_case("CNY") || text.eq_ignore_ascii_case("RMB") {
        Ok("人民币".to_string())
    } else {
        Err(row_error(
            sheet,
            source_row,
            format!("币种「{text}」不是人民币（只支持人民币）"),
        ))
    }
}

/// 把成员分摊按退款回补到明细毛额（仅回补，不改比例）；无法对齐的行留给
/// 调用方按旧分摊规则整行跳过并报告 `legacy_member_split`。
fn normalize_member_shares(rows: &mut [MappedRow]) -> usize {
    let mut repaired = 0usize;
    for row in rows {
        let entry = match row {
            MappedRow::Expense(entry)
            | MappedRow::Income(entry)
            | MappedRow::Payable(entry)
            | MappedRow::Receivable(entry) => entry,
            MappedRow::Transfer(_) | MappedRow::Borrow(_) => continue,
        };
        if entry.members.is_empty() {
            continue;
        }
        let total: i64 = entry.members.iter().map(|member| member.amount_cents).sum();
        if total == entry.amount_cents {
            continue;
        }
        if entry.refund_cents > 0 && total == entry.amount_cents.saturating_sub(entry.refund_cents)
        {
            let mut index = entry
                .members
                .iter()
                .position(|member| member.name.trim() == SELF_MEMBER)
                .unwrap_or(0);
            if entry.members[index].name.trim() != SELF_MEMBER {
                for (i, member) in entry.members.iter().enumerate() {
                    if member.amount_cents > entry.members[index].amount_cents {
                        index = i;
                    }
                }
            }
            entry.members[index].amount_cents = entry.members[index]
                .amount_cents
                .saturating_add(entry.refund_cents);
            repaired += 1;
        }
    }
    repaired
}

fn parse_role(text: &str) -> Result<Vec<MemberShare>, String> {
    let mut members: Vec<MemberShare> = Vec::new();
    for segment in split_multi(text) {
        let segment = segment.trim();
        if segment.is_empty() {
            return Err("角色含空段".to_string());
        }
        let (name, amount_text) = segment
            .rsplit_once(['：', ':'])
            .ok_or_else(|| format!("角色段「{segment}」缺少冒号"))?;
        let name = name.trim();
        if name.is_empty() {
            return Err(format!("角色段「{segment}」缺少成员名"));
        }
        let cents = parse_amount_cell_lenient(
            &Cell::Text(amount_text.trim().to_string()),
            true,
            "角色金额",
        )
        .map_err(|reason| format!("角色金额「{}」: {reason}", amount_text.trim()))?;
        if let Some(existing) = members.iter_mut().find(|member| member.name == name) {
            existing.amount_cents = existing
                .amount_cents
                .checked_add(cents)
                .ok_or_else(|| "角色金额合计溢出".to_string())?;
        } else {
            members.push(MemberShare {
                name: name.to_string(),
                amount_cents: cents,
            });
        }
    }
    Ok(members)
}

fn split_multi(text: &str) -> Vec<&str> {
    if text.contains('，') {
        text.split('，').collect()
    } else {
        text.split(',').collect()
    }
}

fn tags_cell(
    row: &[Cell],
    col: Option<usize>,
    sheet: &str,
    source_row: usize,
) -> Result<Vec<String>, PreflightError> {
    let Some(text) =
        optional_text(row, col, "标签").map_err(|reason| row_error(sheet, source_row, reason))?
    else {
        return Ok(Vec::new());
    };
    let mut tags = Vec::new();
    for token in split_multi(&text) {
        let token = token.trim();
        if token.is_empty() {
            return Err(row_error(sheet, source_row, "标签含空项"));
        }
        tags.push(token.to_string());
    }
    Ok(tags)
}

fn images_cell(
    row: &[Cell],
    col: Option<usize>,
    sheet: &str,
    source_row: usize,
) -> Result<Vec<String>, PreflightError> {
    let Some(text) =
        optional_text(row, col, "图片名").map_err(|reason| row_error(sheet, source_row, reason))?
    else {
        return Ok(Vec::new());
    };
    let mut images = Vec::new();
    for token in split_multi(&text) {
        let token = token.trim();
        if token.is_empty() {
            return Err(row_error(sheet, source_row, "图片名含空项"));
        }
        validate_basename(token).map_err(|reason| {
            row_error(sheet, source_row, format!("图片名「{token}」: {reason}"))
        })?;
        images.push(token.to_string());
    }
    Ok(images)
}

fn resolve_images(
    rows: &[MappedRow],
    image_zip: Option<&[u8]>,
    allow_missing: bool,
) -> Result<ImageReport, PreflightError> {
    let references: Vec<&str> = rows
        .iter()
        .flat_map(|row| row.images().iter().map(String::as_str))
        .collect();
    if references.is_empty() {
        if let Some(bytes) = image_zip {
            let index =
                ImageIndex::open(bytes).map_err(|reason| batch("image_zip", "图片包", reason))?;
            let entries = index.entry_count();
            return Ok(ImageReport {
                entries,
                refs: 0,
                unique_contents: 0,
                missing: 0,
                same_name_conflicts: 0,
                unreferenced: entries,
            });
        }
        return Ok(ImageReport::default());
    }
    let Some(bytes) = image_zip else {
        if allow_missing {
            return Ok(ImageReport {
                entries: 0,
                refs: references.len(),
                unique_contents: 0,
                missing: references.len(),
                same_name_conflicts: 0,
                unreferenced: 0,
            });
        }
        return Err(batch(
            "image_zip_required",
            "图片包",
            "存在图片引用但未提供图片 ZIP",
        ));
    };
    let mut index =
        ImageIndex::open(bytes).map_err(|reason| batch("image_zip", "图片包", reason))?;
    let mut unique_names: HashSet<&str> = HashSet::new();
    let mut outcomes: HashMap<&str, ResolveOutcome> = HashMap::new();
    let mut hashes: HashSet<[u8; 32]> = HashSet::new();
    let mut missing = 0usize;
    let mut conflicts = 0usize;
    let mut conflict_refs = 0usize;
    let mut conflicting_names: HashSet<&str> = HashSet::new();
    for name in &references {
        unique_names.insert(name);
        let outcome = match outcomes.get(name) {
            Some(outcome) => outcome.clone(),
            None => {
                let outcome = index
                    .resolve(name)
                    .map_err(|reason| batch("image_zip", "图片包", reason))?;
                outcomes.insert(name, outcome.clone());
                outcome
            }
        };
        match outcome {
            ResolveOutcome::Found(hash) => {
                hashes.insert(hash);
            }
            ResolveOutcome::Missing => missing += 1,
            ResolveOutcome::Conflict => {
                conflict_refs += 1;
                if conflicting_names.insert(name) {
                    conflicts += 1;
                }
            }
        }
    }
    if conflicts > 0 && !allow_missing {
        return Err(batch(
            "image_name_conflict",
            "图片包",
            format!("{conflicts} 个图片 basename 同名不同内容"),
        ));
    }
    if allow_missing {
        // 同名不同内容无法替用户猜，按缺图处理：该行不带图片，但账务照常导入。
        missing += conflict_refs;
    }
    if missing > 0 && !allow_missing {
        return Err(batch(
            "missing_image",
            "图片包",
            format!("{missing} 个图片引用在 ZIP 中缺失"),
        ));
    }
    Ok(ImageReport {
        entries: index.entry_count(),
        refs: references.len(),
        unique_contents: hashes.len(),
        missing,
        same_name_conflicts: conflicts,
        unreferenced: index.unreferenced(&unique_names),
    })
}

/// 应付/应收与对应已结算表按（账本、日期、金额、分类、账户）完全相同则告警。
///
/// 只提示，不跳过：同一笔既记待收付又记已结算可能是源数据错误，也可能是两笔
/// 真实业务；交给用户判断，不在导入时擅自去重。
fn warn_cross_pending_duplicates(rows: &[MappedRow], warnings: &mut Vec<String>) {
    type Key<'a> = (&'a str, i64, i64, &'a str, &'a str, &'a str);
    fn key_of(entry: &EntryRow) -> Key<'_> {
        (
            entry.book.trim(),
            entry.time_ms,
            entry.amount_cents,
            entry.group.trim(),
            entry.category.trim(),
            entry.account.trim(),
        )
    }
    let mut expense: HashSet<Key<'_>> = HashSet::new();
    let mut income: HashSet<Key<'_>> = HashSet::new();
    for row in rows {
        match row {
            MappedRow::Expense(entry) => {
                expense.insert(key_of(entry));
            }
            MappedRow::Income(entry) => {
                income.insert(key_of(entry));
            }
            _ => {}
        }
    }
    let mut payable = 0usize;
    let mut receivable = 0usize;
    for row in rows {
        match row {
            MappedRow::Payable(entry) if expense.contains(&key_of(entry)) => payable += 1,
            MappedRow::Receivable(entry) if income.contains(&key_of(entry)) => receivable += 1,
            _ => {}
        }
    }
    if payable + receivable > 0 {
        push_unique(
            warnings,
            format!(
                "{payable} 笔应付款与支出表完全重复、{receivable} 笔应收款与收入表完全重复；请核对是否同一笔既待收付又已结算。"
            ),
        );
    }
}

fn summarize(
    book_name: &str,
    rows: &[MappedRow],
    images: ImageReport,
) -> Result<ImportSummary, PreflightError> {
    let mut summary = ImportSummary {
        book_name: book_name.to_string(),
        images,
        ..ImportSummary::default()
    };
    let mut accounts: BTreeMap<String, (usize, i64)> = BTreeMap::new();
    let mut link_names: std::collections::BTreeSet<&str> = std::collections::BTreeSet::new();
    for row in rows {
        let time_ms = row.time_ms();
        summary.date_min_ms = Some(
            summary
                .date_min_ms
                .map_or(time_ms, |current| current.min(time_ms)),
        );
        summary.date_max_ms = Some(
            summary
                .date_max_ms
                .map_or(time_ms, |current| current.max(time_ms)),
        );
        if let Some(name) = row.link_name() {
            summary.linked_rows += 1;
            link_names.insert(name);
        }
        match row {
            MappedRow::Expense(entry) => {
                summary.expense_count += 1;
                summary.expense_total_cents =
                    checked_add(summary.expense_total_cents, entry.amount_cents)?;
                add_account(&mut accounts, &entry.account, entry.amount_cents)?;
                if entry.preferential_cents > 0 {
                    summary.preferential_count += 1;
                    summary.preferential_total_cents =
                        checked_add(summary.preferential_total_cents, entry.preferential_cents)?;
                }
                if entry.refund_cents > 0 {
                    summary.refund_rows += 1;
                }
                if entry.budget_exclude {
                    summary.budget_exclude_rows += 1;
                }
                if entry.not_include {
                    summary.not_include_rows += 1;
                }
            }
            MappedRow::Income(entry) | MappedRow::Receivable(entry) => {
                if matches!(row, MappedRow::Income(_)) {
                    summary.income_count += 1;
                    summary.income_total_cents =
                        checked_add(summary.income_total_cents, entry.amount_cents)?;
                } else {
                    summary.receivable_count += 1;
                    summary.receivable_total_cents =
                        checked_add(summary.receivable_total_cents, entry.amount_cents)?;
                }
                add_account(&mut accounts, &entry.account, entry.amount_cents)?;
                if entry.refund_cents > 0 {
                    summary.refund_rows += 1;
                }
                if entry.budget_exclude {
                    summary.budget_exclude_rows += 1;
                }
                if entry.not_include {
                    summary.not_include_rows += 1;
                }
            }
            MappedRow::Payable(entry) => {
                summary.payable_count += 1;
                summary.payable_total_cents =
                    checked_add(summary.payable_total_cents, entry.amount_cents)?;
                add_account(&mut accounts, &entry.account, entry.amount_cents)?;
                if entry.refund_cents > 0 {
                    summary.refund_rows += 1;
                }
                if entry.budget_exclude {
                    summary.budget_exclude_rows += 1;
                }
                if entry.not_include {
                    summary.not_include_rows += 1;
                }
            }
            MappedRow::Transfer(entry) => {
                summary.transfer_count += 1;
                summary.transfer_total_cents =
                    checked_add(summary.transfer_total_cents, entry.amount_cents)?;
                add_account(&mut accounts, &entry.from_account, entry.amount_cents)?;
                add_account(&mut accounts, &entry.to_account, entry.amount_cents)?;
            }
            MappedRow::Borrow(entry) => {
                summary.borrow_count += 1;
                summary.borrow_total_cents =
                    checked_add(summary.borrow_total_cents, entry.amount_cents)?;
                match entry.loan_role.as_str() {
                    "borrow_in" => {
                        summary.borrow_in_count += 1;
                        summary.borrow_in_total_cents =
                            checked_add(summary.borrow_in_total_cents, entry.amount_cents)?;
                    }
                    "lend_out" => {
                        summary.lend_out_count += 1;
                        summary.lend_out_total_cents =
                            checked_add(summary.lend_out_total_cents, entry.amount_cents)?;
                    }
                    "collect" => {
                        summary.collect_count += 1;
                        summary.collect_total_cents =
                            checked_add(summary.collect_total_cents, entry.amount_cents)?;
                    }
                    "repay" => {
                        summary.repay_count += 1;
                        summary.repay_total_cents =
                            checked_add(summary.repay_total_cents, entry.amount_cents)?;
                    }
                    _ => {}
                }
                add_account(&mut accounts, &entry.account, entry.amount_cents)?;
            }
        }
    }
    summary.link_groups = link_names.len();
    summary.accounts = accounts
        .into_iter()
        .map(|(account, (count, total_cents))| AccountTotal {
            account,
            count,
            total_cents,
        })
        .collect();
    Ok(summary)
}

fn checked_add(left: i64, right: i64) -> Result<i64, PreflightError> {
    left.checked_add(right)
        .ok_or_else(|| batch("amount_overflow", "汇总", "金额合计溢出"))
}

fn add_account(
    accounts: &mut BTreeMap<String, (usize, i64)>,
    account: &str,
    amount_cents: i64,
) -> Result<(), PreflightError> {
    let entry = accounts.entry(account.to_string()).or_insert((0, 0));
    entry.0 += 1;
    entry.1 = checked_add(entry.1, amount_cents)?;
    Ok(())
}

fn is_blank(cell: &Cell) -> bool {
    match cell {
        Cell::Empty => true,
        Cell::Text(text) => text.trim().is_empty(),
        Cell::Number(_) => false,
    }
}

fn cell_at(row: &[Cell], col: Option<usize>) -> &Cell {
    match col {
        Some(index) => row.get(index).unwrap_or(&EMPTY_CELL),
        None => &EMPTY_CELL,
    }
}

fn required_text(row: &[Cell], col: Option<usize>, name: &str) -> Result<String, String> {
    match optional_text(row, col, name)? {
        Some(text) => Ok(text),
        None => Err(format!("{name}不能为空")),
    }
}

fn optional_text(row: &[Cell], col: Option<usize>, name: &str) -> Result<Option<String>, String> {
    match cell_at(row, col) {
        Cell::Empty => Ok(None),
        Cell::Text(text) => {
            let text = text.trim();
            if text.is_empty() {
                Ok(None)
            } else {
                Ok(Some(text.to_string()))
            }
        }
        Cell::Number(value) if value.is_finite() => Ok(Some(number_text(*value))),
        Cell::Number(_) => Err(format!("{name}不是有限数值")),
    }
}

/// 数值单元格当文本读取时的显示形式：整数值不带小数尾。
fn number_text(value: f64) -> String {
    if value == value.trunc() && value.abs() < 9_000_000_000_000_000.0 {
        format!("{}", value as i64)
    } else {
        format!("{value}")
    }
}

fn optional_raw_text(
    row: &[Cell],
    col: Option<usize>,
    name: &str,
) -> Result<Option<String>, String> {
    match cell_at(row, col) {
        Cell::Empty => Ok(None),
        Cell::Text(text) => {
            if text.is_empty() {
                Ok(None)
            } else {
                Ok(Some(text.clone()))
            }
        }
        Cell::Number(value) if value.is_finite() => Ok(Some(number_text(*value))),
        Cell::Number(_) => Err(format!("{name}不是有限数值")),
    }
}

fn date_cell(row: &[Cell], col: Option<usize>, name: &str) -> Result<i64, String> {
    match cell_at(row, col) {
        Cell::Text(text) => parse_local_datetime_utc8(text.trim())
            .map_err(|reason| format!("{name}「{}」: {reason}", text.trim())),
        Cell::Number(value) => parse_excel_serial_utc8(*value)
            .map_err(|reason| format!("{name}数值「{value}」: {reason}")),
        Cell::Empty => Err(format!("{name}不能为空")),
    }
}

/// 已证实的三态；其余文本原样返回给调用方汇总，不在此处猜语义。
fn reimburse_cell(cell: &Cell) -> Result<ReimburseState, String> {
    match cell {
        Cell::Empty => Ok(ReimburseState::None),
        Cell::Text(text) => match text.trim() {
            "" | "非报销" => Ok(ReimburseState::None),
            "待报销" => Ok(ReimburseState::Pending),
            "已报销" => Ok(ReimburseState::Done),
            other => Err(other.to_string()),
        },
        Cell::Number(_) => Err("数字单元格".to_string()),
    }
}

fn row_error(sheet: &str, row: usize, reason: impl Into<String>) -> PreflightError {
    PreflightError::Row {
        sheet: sheet.to_string(),
        row,
        reason: reason.into(),
    }
}

fn sheet_error(sheet: &str, reason: impl Into<String>) -> PreflightError {
    PreflightError::Sheet {
        sheet: sheet.to_string(),
        reason: reason.into(),
    }
}

fn batch(
    code: &'static str,
    context: impl Into<String>,
    reason: impl Into<String>,
) -> PreflightError {
    PreflightError::Batch {
        code,
        context: context.into(),
        reason: reason.into(),
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use std::io::{Cursor, Write};

    use super::*;
    use crate::xxjz_import::xls_read::Cell;

    const EXPENSE_HEADER: &[&str] = &[
        "账本",
        "支出日期",
        "支出大类",
        "支出小类",
        "支出金额",
        "支出账户",
        "优惠",
        "退款",
        "退款账户",
        "报销",
        "商家",
        "角色",
        "币种",
        "收支统计设置",
        "预算统计设置",
        "标签",
        "备注",
        "图片名（可在本地相册查看）",
        "关联标记",
    ];
    const INCOME_HEADER: &[&str] = &[
        "账本",
        "收入日期",
        "收入大类",
        "收入小类",
        "收入金额",
        "报销",
        "收入账户",
        "退款",
        "退款账户",
        "商家",
        "角色",
        "币种",
        "收支统计设置",
        "预算统计设置",
        "标签",
        "备注",
        "图片名（可在本地相册查看）",
        "关联标记",
    ];
    const TRANSFER_HEADER: &[&str] = &[
        "账本",
        "转账日期",
        "转账类别",
        "金额",
        "币种",
        "转出账户",
        "转入账户",
        "标签",
        "备注",
        "图片名（可在本地相册查看）",
        "关联标记",
    ];
    const BORROW_HEADER: &[&str] = &[
        "账本",
        "借贷日期",
        "借贷类别",
        "借贷对象",
        "金额",
        "币种",
        "借贷账户",
        "标签",
        "备注",
        "图片名（可在本地相册查看）",
        "关联标记",
    ];

    fn text(value: &str) -> Cell {
        Cell::Text(value.to_string())
    }

    fn num(value: f64) -> Cell {
        Cell::Number(value)
    }

    fn header_row(header: &[&str]) -> Vec<Cell> {
        header.iter().map(|name| text(name)).collect()
    }

    fn sheet(name: &str, header: &[&str], data: Vec<Vec<Cell>>) -> Sheet {
        let mut rows = vec![header_row(header)];
        rows.extend(data);
        Sheet {
            name: name.to_string(),
            rows,
        }
    }

    fn row(header: &[&str], values: &[(&str, Cell)]) -> Vec<Cell> {
        let mut cells = vec![Cell::Empty; header.len()];
        for (name, value) in values {
            let index = header.iter().position(|header| header == name).unwrap();
            cells[index] = value.clone();
        }
        cells
    }

    fn expense_row(book: &str, amount: Cell, role: &str) -> Vec<Cell> {
        row(
            EXPENSE_HEADER,
            &[
                ("账本", text(book)),
                ("支出日期", text("2026-12-11 11:26:33")),
                ("支出大类", text("餐饮")),
                ("支出小类", text("午餐")),
                ("支出金额", amount),
                ("支出账户", text("现金")),
                ("币种", text("人民币")),
                ("角色", text(role)),
            ],
        )
    }

    fn income_row(book: &str, amount: Cell, role: &str) -> Vec<Cell> {
        row(
            INCOME_HEADER,
            &[
                ("账本", text(book)),
                ("收入日期", text("2026-12-11 12:00:00")),
                ("收入大类", text("工资")),
                ("收入小类", text("月薪")),
                ("收入金额", amount),
                ("收入账户", text("银行卡")),
                ("币种", text("人民币")),
                ("角色", text(role)),
            ],
        )
    }

    /// 借贷行；`header` 传真实表头（`账户`）或测试别名（`借贷账户`）。
    fn borrow_row_on(
        header: &[&str],
        book: &str,
        role: &str,
        amount: Cell,
        object: Cell,
    ) -> Vec<Cell> {
        let mut cells = vec![Cell::Empty; header.len()];
        let values = [
            ("账本", text(book)),
            ("借贷日期", text("2026-12-11 11:00:00")),
            ("借贷类别", text(role)),
            ("金额", amount),
            ("币种", text("人民币")),
            ("借贷对象", object),
            ("账户", text("现金")),
            ("借贷账户", text("现金")),
        ];
        for (name, value) in values {
            if let Some(index) = header.iter().position(|column| *column == name) {
                cells[index] = value;
            }
        }
        cells
    }

    fn borrow_row(book: &str, role: &str, amount: Cell, object: Cell) -> Vec<Cell> {
        borrow_row_on(BORROW_HEADER, book, role, amount, object)
    }

    fn transfer_row(book: &str, amount: Cell) -> Vec<Cell> {
        row(
            TRANSFER_HEADER,
            &[
                ("账本", text(book)),
                ("转账日期", text("2026-12-11 13:00:00")),
                ("转账类别", text("转账")),
                ("金额", amount),
                ("币种", text("人民币")),
                ("转出账户", text("现金")),
                ("转入账户", text("银行卡")),
            ],
        )
    }

    fn workbook(
        expense: Vec<Vec<Cell>>,
        income: Vec<Vec<Cell>>,
        transfer: Vec<Vec<Cell>>,
    ) -> Vec<Sheet> {
        vec![
            sheet("支出", EXPENSE_HEADER, expense),
            sheet("收入", INCOME_HEADER, income),
            sheet("转账", TRANSFER_HEADER, transfer),
            sheet("借贷", BORROW_HEADER, Vec::new()),
            sheet("应付款", EXPENSE_HEADER, Vec::new()),
            sheet("应收款", INCOME_HEADER, Vec::new()),
        ]
    }

    fn zip_bytes(entries: &[(&str, &[u8])]) -> Vec<u8> {
        let mut writer = zip::ZipWriter::new(Cursor::new(Vec::new()));
        let options = zip::write::SimpleFileOptions::default()
            .compression_method(zip::CompressionMethod::Stored);
        for (name, data) in entries {
            writer.start_file(*name, options).unwrap();
            writer.write_all(data).unwrap();
        }
        writer.finish().unwrap().into_inner()
    }

    #[test]
    fn maps_standard_workbook_and_summarizes() {
        let sheets = workbook(
            vec![expense_row("测试账本", num(8.46), "自己：8.46")],
            vec![income_row("测试账本", num(10.0), "自己：10.00")],
            vec![transfer_row("测试账本", num(5.0))],
        );
        let plan = build_plan(&sheets, None).unwrap();
        assert_eq!(plan.book_name, "测试账本");
        assert_eq!(plan.rows.len(), 3);
        assert_eq!(plan.summary.expense_count, 1);
        assert_eq!(plan.summary.expense_total_cents, 846);
        assert_eq!(plan.summary.income_count, 1);
        assert_eq!(plan.summary.income_total_cents, 1_000);
        assert_eq!(plan.summary.transfer_count, 1);
        assert_eq!(plan.summary.transfer_total_cents, 500);
        assert_eq!(
            plan.summary.accounts,
            vec![
                AccountTotal {
                    account: "现金".to_string(),
                    count: 2,
                    total_cents: 1_346,
                },
                AccountTotal {
                    account: "银行卡".to_string(),
                    count: 2,
                    total_cents: 1_500,
                },
            ]
        );
        assert_eq!(
            plan.summary.date_min_ms,
            Some(parse_local_datetime_utc8("2026-12-11 11:26:33").unwrap())
        );
        assert_eq!(
            plan.summary.date_max_ms,
            Some(parse_local_datetime_utc8("2026-12-11 13:00:00").unwrap())
        );
        let MappedRow::Expense(expense) = &plan.rows[0] else {
            panic!("expected expense");
        };
        assert!(
            expense.members.is_empty(),
            "单默认自己分摊保留行并清空旧分摊"
        );
        assert!(plan.skipped_rows.is_empty());
        assert_eq!(expense.currency, "人民币");
        assert_eq!(expense.source_row, 2);
    }

    #[test]
    fn locates_columns_by_header_not_position() {
        let shuffled = [
            "币种",
            "支出账户",
            "支出金额",
            "支出小类",
            "支出大类",
            "支出日期",
            "账本",
            "角色",
        ];
        let data = row(
            &shuffled,
            &[
                ("账本", text("乱序账本")),
                ("支出日期", text("2026-12-11 11:26:33")),
                ("支出大类", text("餐饮")),
                ("支出小类", text("午餐")),
                ("支出金额", num(8.46)),
                ("支出账户", text("现金")),
                ("币种", text("人民币")),
                ("角色", text("自己：8.46")),
            ],
        );
        let mut sheets = workbook(Vec::new(), Vec::new(), Vec::new());
        sheets[0] = sheet("支出", &shuffled, vec![data]);
        let plan = build_plan(&sheets, None).unwrap();
        let MappedRow::Expense(expense) = &plan.rows[0] else {
            panic!("expected expense");
        };
        assert_eq!(expense.book, "乱序账本");
        assert_eq!(expense.group, "餐饮");
        assert_eq!(expense.category, "午餐");
        assert_eq!(expense.account, "现金");
        assert_eq!(expense.amount_cents, 846);
    }

    #[test]
    fn skips_sheet_with_missing_required_column() {
        let header = [
            "账本",
            "支出日期",
            "支出大类",
            "支出小类",
            "支出账户",
            "币种",
        ];
        let mut sheets = workbook(Vec::new(), Vec::new(), Vec::new());
        sheets[0] = sheet("支出", &header, Vec::new());
        let plan = build_plan(&sheets, None).unwrap();
        assert!(plan.rows.is_empty());
        assert_eq!(plan.skipped_sheets[0].name, "支出");
        assert!(plan
            .warnings
            .iter()
            .any(|warning| warning.contains("缺少必需列") && warning.contains("支出金额")));
    }

    #[test]
    fn skips_sheet_with_duplicate_header() {
        let header = [
            "账本",
            "账本",
            "支出日期",
            "支出大类",
            "支出小类",
            "支出金额",
            "支出账户",
            "币种",
        ];
        let mut sheets = workbook(Vec::new(), Vec::new(), Vec::new());
        sheets[0] = sheet("支出", &header, Vec::new());
        let plan = build_plan(&sheets, None).unwrap();
        assert!(plan.rows.is_empty());
        assert_eq!(plan.skipped_sheets[0].name, "支出");
        assert!(plan
            .warnings
            .iter()
            .any(|warning| warning.contains("表头「账本」重复")));
    }

    #[test]
    fn ignores_unknown_column_with_data_and_warns() {
        let mut header = EXPENSE_HEADER.to_vec();
        header.push("神秘列");
        let data = row(
            &header,
            &[
                ("账本", text("测试账本")),
                ("支出日期", text("2026-12-11 11:26:33")),
                ("支出大类", text("餐饮")),
                ("支出小类", text("午餐")),
                ("支出金额", num(8.46)),
                ("支出账户", text("现金")),
                ("币种", text("人民币")),
                ("角色", text("自己：8.46")),
                ("神秘列", text("有值")),
            ],
        );
        let mut sheets = workbook(Vec::new(), Vec::new(), Vec::new());
        sheets[0] = sheet("支出", &header, vec![data]);
        let plan = build_plan(&sheets, None).unwrap();
        assert_eq!(plan.summary.expense_count, 1);
        assert_eq!(plan.summary.expense_total_cents, 846);
        assert!(plan
            .warnings
            .iter()
            .any(|warning| warning.contains("未知列「神秘列」") && warning.contains("1 行")));
    }

    #[test]
    fn imports_borrow_payable_and_receivable() {
        let mut sheets = workbook(Vec::new(), Vec::new(), Vec::new());
        sheets[3] = sheet(
            "借贷",
            BORROW_HEADER,
            vec![
                borrow_row("测试账本", "借入", num(100.0), text("朋友")),
                borrow_row("测试账本", "借出", num(40.0), text("朋友")),
            ],
        );
        sheets[4] = sheet(
            "应付款",
            EXPENSE_HEADER,
            vec![expense_row("测试账本", num(20.0), "自己：20.00")],
        );
        sheets[5] = sheet(
            "应收款",
            INCOME_HEADER,
            vec![income_row("测试账本", num(30.0), "自己：30.00")],
        );
        let plan = build_plan(&sheets, None).unwrap();
        assert!(plan.skipped_sheets.is_empty(), "{:?}", plan.skipped_sheets);
        assert!(plan.skipped_rows.is_empty(), "{:?}", plan.skipped_rows);
        assert_eq!(plan.rows.len(), 4);
        assert_eq!(plan.summary.expense_count, 0);
        assert_eq!(plan.summary.income_count, 0);
        assert_eq!(plan.summary.borrow_count, 2);
        assert_eq!(plan.summary.borrow_total_cents, 14_000);
        assert_eq!(plan.summary.borrow_in_count, 1);
        assert_eq!(plan.summary.borrow_in_total_cents, 10_000);
        assert_eq!(plan.summary.lend_out_count, 1);
        assert_eq!(plan.summary.lend_out_total_cents, 4_000);
        assert_eq!(plan.summary.payable_count, 1);
        assert_eq!(plan.summary.payable_total_cents, 2_000);
        assert_eq!(plan.summary.receivable_count, 1);
        assert_eq!(plan.summary.receivable_total_cents, 3_000);
        let MappedRow::Borrow(borrow) = &plan.rows[0] else {
            panic!("expected borrow");
        };
        assert_eq!(borrow.loan_role, "borrow_in");
        assert_eq!(borrow.account, "现金");
        assert_eq!(borrow.member.as_deref(), Some("朋友"));
        assert_eq!(borrow.amount_cents, 10_000);
        assert!(
            plan.warnings
                .iter()
                .any(|warning| warning.contains("借贷 2 笔 合计 140.00")
                    && warning.contains("应付 1 笔 合计 20.00")
                    && warning.contains("应收 1 笔 合计 30.00")),
            "缺少六表总览: {:?}",
            plan.warnings
        );
    }

    #[test]
    fn warns_when_pending_row_duplicates_settled_sheet() {
        let row = expense_row("测试账本", num(20.0), "自己：20.00");
        let mut sheets = workbook(vec![row.clone()], Vec::new(), Vec::new());
        sheets[4] = sheet("应付款", EXPENSE_HEADER, vec![row]);
        let plan = build_plan(&sheets, None).unwrap();
        assert_eq!(plan.summary.payable_count, 1);
        assert!(
            plan.warnings
                .iter()
                .any(|warning| warning.contains("1 笔应付款与支出表完全重复")),
            "{:?}",
            plan.warnings
        );
    }

    #[test]
    fn accepts_real_borrow_header_with_account_alias() {
        const REAL_BORROW_HEADER: &[&str] = &[
            "账本",
            "借贷日期",
            "借贷类别",
            "金额",
            "币种",
            "借贷对象",
            "账户",
            "标签",
            "备注",
            "图片名（可在本地相册查看）",
            "关联标记",
        ];
        let mut sheets = workbook(Vec::new(), Vec::new(), Vec::new());
        sheets[3] = sheet(
            "借贷",
            REAL_BORROW_HEADER,
            vec![borrow_row_on(
                REAL_BORROW_HEADER,
                "测试账本",
                "收款",
                num(12.5),
                text("家人"),
            )],
        );
        let plan = build_plan(&sheets, None).unwrap();
        assert_eq!(plan.summary.borrow_count, 1);
        let MappedRow::Borrow(borrow) = &plan.rows[0] else {
            panic!("expected borrow");
        };
        assert_eq!(borrow.account, "现金");
        assert_eq!(borrow.loan_role, "collect");
    }

    #[test]
    fn skips_borrow_row_with_unknown_role() {
        let mut sheets = workbook(Vec::new(), Vec::new(), Vec::new());
        sheets[3] = sheet(
            "借贷",
            BORROW_HEADER,
            vec![borrow_row("测试账本", "代付", num(10.0), text("朋友"))],
        );
        let plan = build_plan(&sheets, None).unwrap();
        assert!(plan.rows.is_empty());
        assert_eq!(plan.skipped_rows.len(), 1);
        assert!(plan.skipped_rows[0].reason.contains("未知借贷类别"));
    }

    #[test]
    fn borrow_empty_object_imports_with_warning() {
        let mut sheets = workbook(Vec::new(), Vec::new(), Vec::new());
        sheets[3] = sheet(
            "借贷",
            BORROW_HEADER,
            vec![borrow_row("测试账本", "还款", num(10.0), Cell::Empty)],
        );
        let plan = build_plan(&sheets, None).unwrap();
        assert_eq!(plan.summary.borrow_count, 1);
        let MappedRow::Borrow(borrow) = &plan.rows[0] else {
            panic!("expected borrow");
        };
        assert!(borrow.member.is_none());
        assert!(plan
            .warnings
            .iter()
            .any(|warning| warning.contains("借贷对象为空")));
    }

    #[test]
    fn skips_non_rmb_borrow_row() {
        let mut borrow = borrow_row("测试账本", "借入", num(10.0), text("朋友"));
        let col = BORROW_HEADER
            .iter()
            .position(|name| *name == "币种")
            .unwrap();
        borrow[col] = text("美元");
        let mut sheets = workbook(Vec::new(), Vec::new(), Vec::new());
        sheets[3] = sheet("借贷", BORROW_HEADER, vec![borrow]);
        let plan = build_plan(&sheets, None).unwrap();
        assert!(plan.rows.is_empty());
        assert_eq!(plan.skipped_rows.len(), 1);
        assert!(plan.skipped_rows[0].reason.contains("币种「美元」"));
    }

    #[test]
    fn link_marker_groups_cross_sheets_and_budget_flag_is_parsed() {
        let mut expense = expense_row("测试账本", num(10.0), "自己：10.00");
        let mut income = income_row("测试账本", num(20.0), "自己：20.00");
        let expense_marker = EXPENSE_HEADER
            .iter()
            .position(|name| *name == "关联标记")
            .unwrap();
        let income_marker = INCOME_HEADER
            .iter()
            .position(|name| *name == "关联标记")
            .unwrap();
        expense[expense_marker] = text("出差");
        income[income_marker] = text("出差");
        let budget_col = EXPENSE_HEADER
            .iter()
            .position(|name| *name == "预算统计设置")
            .unwrap();
        expense[budget_col] = text("不计入预算");
        let sheets = workbook(vec![expense], vec![income], Vec::new());
        let plan = build_plan(&sheets, None).unwrap();
        assert_eq!(plan.summary.link_groups, 1);
        assert_eq!(plan.summary.linked_rows, 2);
        assert_eq!(plan.summary.budget_exclude_rows, 1);
        let MappedRow::Expense(entry) = &plan.rows[0] else {
            panic!("expected expense");
        };
        assert_eq!(entry.link_name.as_deref(), Some("出差"));
        assert!(entry.budget_exclude);
        assert!(
            !plan
                .warnings
                .iter()
                .any(|warning| warning.contains("关联标记") || warning.contains("预算统计设置")),
            "已映射列不应再报未导入: {:?}",
            plan.warnings
        );
    }

    #[test]
    fn skips_unknown_sheet_with_data_instead_of_rejecting() {
        let mut sheets = workbook(Vec::new(), Vec::new(), Vec::new());
        sheets.push(sheet(
            "说明",
            &["账本", "备注"],
            vec![row(&["账本", "备注"], &[("账本", text("测试账本"))])],
        ));
        let plan = build_plan(&sheets, None).unwrap();
        assert_eq!(plan.skipped_sheets.len(), 1);
        assert_eq!(plan.skipped_sheets[0].name, "说明");
        assert_eq!(plan.skipped_sheets[0].data_rows, 1);
    }

    #[test]
    fn single_book_api_rejects_but_workbook_plan_groups_multiple_books() {
        let sheets = workbook(
            vec![
                expense_row("账本甲", num(8.46), "自己：8.46"),
                expense_row("账本乙", num(9.00), "自己：9.00"),
                expense_row("账本甲", num(1.00), "自己：1.00"),
            ],
            Vec::new(),
            Vec::new(),
        );
        match build_plan(&sheets, None) {
            Err(PreflightError::Batch { code, .. }) => assert_eq!(code, "multiple_books"),
            other => panic!("unexpected: {other:?}"),
        }

        let workbook = build_workbook_plan_with_options(
            &sheets,
            None,
            PreflightOptions {
                allow_missing_images: true,
            },
        )
        .unwrap();
        assert_eq!(workbook.books.len(), 2);
        assert_eq!(workbook.books[0].book_name, "账本甲");
        assert_eq!(workbook.books[0].rows.len(), 2);
        assert_eq!(workbook.books[0].summary.expense_total_cents, 946);
        assert_eq!(workbook.books[1].book_name, "账本乙");
        assert_eq!(workbook.books[1].rows.len(), 1);
        assert_eq!(workbook.books[1].summary.expense_total_cents, 900);
    }

    #[test]
    fn skips_non_rmb_currency_rows_and_ignores_unsupported_columns() {
        let sheets = workbook(
            vec![row(
                EXPENSE_HEADER,
                &[
                    ("账本", text("测试账本")),
                    ("支出日期", text("2026-12-11 11:26:33")),
                    ("支出大类", text("餐饮")),
                    ("支出小类", text("午餐")),
                    ("支出金额", num(8.46)),
                    ("支出账户", text("现金")),
                    ("币种", text("美元")),
                    ("角色", text("自己：8.46")),
                ],
            )],
            Vec::new(),
            Vec::new(),
        );
        let plan = build_plan(&sheets, None).unwrap();
        assert!(plan.rows.is_empty());
        assert_eq!(plan.skipped_rows.len(), 1);
        assert!(plan.skipped_rows[0].reason.contains("币种「美元」"));

        let sheets = workbook(
            vec![row(
                EXPENSE_HEADER,
                &[
                    ("账本", text("测试账本")),
                    ("支出日期", text("2026-12-11 11:26:33")),
                    ("支出大类", text("餐饮")),
                    ("支出小类", text("午餐")),
                    ("支出金额", num(8.46)),
                    ("支出账户", text("现金")),
                    ("币种", text("人民币")),
                    ("角色", text("自己：7.46")),
                    ("退款", text("1.00")),
                    ("退款账户", text("银行卡")),
                    ("收支统计设置", text("不计入收支")),
                    ("预算统计设置", text("不计入预算")),
                    ("关联标记", text("L1")),
                ],
            )],
            Vec::new(),
            Vec::new(),
        );
        let plan = build_plan(&sheets, None).unwrap();
        assert_eq!(plan.summary.expense_count, 1);
        assert_eq!(plan.summary.expense_total_cents, 846);
        let MappedRow::Expense(entry) = &plan.rows[0] else {
            panic!("expected expense");
        };
        assert_eq!(entry.refund_cents, 100);
        assert_eq!(entry.refund_account.as_deref(), Some("银行卡"));
        assert!(entry.not_include);
        assert!(entry.budget_exclude);
        assert_eq!(entry.link_name.as_deref(), Some("L1"));
        // 单默认自己分摊保留行并清空旧分摊；金额与退款逐字保留。
        assert!(entry.members.is_empty());
        assert!(
            !plan
                .warnings
                .iter()
                .any(|warning| warning.contains("未导入的列/值")),
            "预算与关联列已映射，不应再报未导入: {:?}",
            plan.warnings
        );
        assert_eq!(plan.summary.refund_rows, 1);
        assert_eq!(plan.summary.budget_exclude_rows, 1);
        assert_eq!(plan.summary.link_groups, 1);
    }

    #[test]
    fn duplicate_image_content_can_be_referenced_by_two_rows() {
        let zip = zip_bytes(&[("a.jpg", b"same-bytes"), ("b.jpg", b"same-bytes")]);
        let mut first = expense_row("测试账本", num(8.46), "自己：8.46");
        let mut second = expense_row("测试账本", num(9.0), "自己：9.00");
        let image_col = EXPENSE_HEADER
            .iter()
            .position(|name| name.starts_with("图片名"))
            .unwrap();
        first[image_col] = text("a.jpg");
        second[image_col] = text("b.jpg");
        let sheets = workbook(vec![first, second], Vec::new(), Vec::new());
        let plan = build_plan(&sheets, Some(&zip)).unwrap();
        assert_eq!(plan.rows[0].images(), &["a.jpg".to_string()]);
        assert_eq!(plan.rows[1].images(), &["b.jpg".to_string()]);
        assert_eq!(plan.summary.images.entries, 2);
        assert_eq!(plan.summary.images.refs, 2);
        assert_eq!(plan.summary.images.unique_contents, 1);
        assert_eq!(plan.summary.images.unreferenced, 0);
    }

    #[test]
    fn rejects_same_basename_with_different_content() {
        let zip = zip_bytes(&[("dir1/x.jpg", b"one"), ("dir2/x.jpg", b"two")]);
        let mut expense = expense_row("测试账本", num(8.46), "自己：8.46");
        let image_col = EXPENSE_HEADER
            .iter()
            .position(|name| name.starts_with("图片名"))
            .unwrap();
        expense[image_col] = text("x.jpg");
        let sheets = workbook(vec![expense], Vec::new(), Vec::new());
        match build_plan(&sheets, Some(&zip)) {
            Err(PreflightError::Batch { code, .. }) => assert_eq!(code, "image_name_conflict"),
            other => panic!("unexpected: {other:?}"),
        }
    }

    #[test]
    fn rejects_missing_image_and_required_zip() {
        let zip = zip_bytes(&[("other.jpg", b"bytes")]);
        let mut expense = expense_row("测试账本", num(8.46), "自己：8.46");
        let image_col = EXPENSE_HEADER
            .iter()
            .position(|name| name.starts_with("图片名"))
            .unwrap();
        expense[image_col] = text("x.jpg");
        let sheets = workbook(vec![expense], Vec::new(), Vec::new());
        match build_plan(&sheets, Some(&zip)) {
            Err(PreflightError::Batch { code, .. }) => assert_eq!(code, "missing_image"),
            other => panic!("unexpected: {other:?}"),
        }
        match build_plan(&sheets, None) {
            Err(PreflightError::Batch { code, .. }) => assert_eq!(code, "image_zip_required"),
            other => panic!("unexpected: {other:?}"),
        }
    }

    #[test]
    fn allow_missing_images_reports_count_and_continues() {
        let zip = zip_bytes(&[("other.jpg", b"bytes")]);
        let mut expense = expense_row("测试账本", num(8.46), "自己：8.46");
        let image_col = EXPENSE_HEADER
            .iter()
            .position(|name| name.starts_with("图片名"))
            .unwrap();
        expense[image_col] = text("x.jpg");
        let sheets = workbook(vec![expense], Vec::new(), Vec::new());
        let allow = PreflightOptions {
            allow_missing_images: true,
        };
        let with_zip = build_plan_with_options(&sheets, Some(&zip), allow).unwrap();
        assert_eq!(with_zip.summary.images.missing, 1);
        let no_zip = build_plan_with_options(&sheets, None, allow).unwrap();
        assert_eq!(no_zip.summary.images.missing, 1);
        assert_eq!(no_zip.summary.images.refs, 1);
    }

    #[test]
    fn counts_unreferenced_images() {
        let zip = zip_bytes(&[("a.jpg", b"one"), ("b.jpg", b"two")]);
        let mut expense = expense_row("测试账本", num(8.46), "自己：8.46");
        let image_col = EXPENSE_HEADER
            .iter()
            .position(|name| name.starts_with("图片名"))
            .unwrap();
        expense[image_col] = text("a.jpg");
        let sheets = workbook(vec![expense], Vec::new(), Vec::new());
        let plan = build_plan(&sheets, Some(&zip)).unwrap();
        assert_eq!(plan.summary.images.refs, 1);
        assert_eq!(plan.summary.images.unique_contents, 1);
        assert_eq!(plan.summary.images.unreferenced, 1);
    }

    #[test]
    fn keeps_single_default_split_and_skips_legacy_multi_member_splits() {
        let sheets = workbook(
            vec![expense_row("测试账本", num(8.46), "自己：5.00，朋友：3.46")],
            Vec::new(),
            Vec::new(),
        );
        let plan = build_plan(&sheets, None).unwrap();
        assert!(plan.rows.is_empty());
        assert_eq!(plan.skipped_rows.len(), 1);
        assert_eq!(plan.skipped_rows[0].code, "legacy_member_split");
        assert_eq!(plan.summary.skipped_member_split_count, 1);

        // 同名重复段合并后恰一个默认全额 → 保留行并清空分摊。
        let sheets = workbook(
            vec![expense_row("测试账本", num(8.46), "自己：1.00，自己：7.46")],
            Vec::new(),
            Vec::new(),
        );
        let plan = build_plan(&sheets, None).unwrap();
        let MappedRow::Expense(expense) = &plan.rows[0] else {
            panic!("expected expense");
        };
        assert!(expense.members.is_empty());
        assert_eq!(expense.amount_cents, 846);

        // 合计对不上毛额且无退款可回补：整行按旧成员分摊跳过。
        let sheets = workbook(
            vec![expense_row("测试账本", num(8.46), "自己：5.00")],
            Vec::new(),
            Vec::new(),
        );
        let plan = build_plan(&sheets, None).unwrap();
        assert!(plan.rows.is_empty());
        assert_eq!(plan.skipped_rows.len(), 1);
        assert_eq!(plan.skipped_rows[0].code, "legacy_member_split");
    }

    #[test]
    fn refunded_multi_member_split_is_skipped_with_legacy_code() {
        let mut expense = expense_row("测试账本", num(456.92), "自己：150.00，家人：77.74");
        let refund_col = EXPENSE_HEADER.iter().position(|h| *h == "退款").unwrap();
        let account_col = EXPENSE_HEADER
            .iter()
            .position(|h| *h == "退款账户")
            .unwrap();
        expense[refund_col] = num(229.18);
        expense[account_col] = text("现金");
        let sheets = workbook(vec![expense], Vec::new(), Vec::new());
        let plan = build_plan(&sheets, None).unwrap();
        assert!(plan.rows.is_empty());
        assert_eq!(plan.skipped_rows.len(), 1);
        assert_eq!(plan.skipped_rows[0].code, "legacy_member_split");
        assert_eq!(plan.summary.skipped_member_split_count, 1);
    }

    #[test]
    fn refunded_net_multi_member_without_self_is_skipped() {
        let mut expense = expense_row("测试账本", num(100.00), "家人：40.00，朋友：30.00");
        let refund_col = EXPENSE_HEADER.iter().position(|h| *h == "退款").unwrap();
        let account_col = EXPENSE_HEADER
            .iter()
            .position(|h| *h == "退款账户")
            .unwrap();
        expense[refund_col] = num(30.00);
        expense[account_col] = text("现金");
        let sheets = workbook(vec![expense], Vec::new(), Vec::new());
        let plan = build_plan(&sheets, None).unwrap();
        assert!(plan.rows.is_empty());
        assert_eq!(plan.skipped_rows.len(), 1);
        assert_eq!(plan.skipped_rows[0].code, "legacy_member_split");
    }

    #[test]
    fn empty_role_imports_without_member_shares() {
        let mut expense = expense_row("测试账本", num(12.34), "");
        expense[EXPENSE_HEADER.iter().position(|h| *h == "角色").unwrap()] = Cell::Empty;
        let sheets = workbook(vec![expense], Vec::new(), Vec::new());
        let plan = build_plan(&sheets, None).unwrap();
        let MappedRow::Expense(expense) = &plan.rows[0] else {
            panic!("expected expense");
        };
        assert!(expense.members.is_empty());
        assert_eq!(expense.amount_cents, 1_234);
        assert_eq!(expense.refund_cents, 0);
    }

    #[test]
    fn full_width_colon_single_default_role_is_kept_without_shares() {
        let sheets = workbook(
            vec![expense_row("测试账本", num(14.87), "自己：14.87")],
            Vec::new(),
            Vec::new(),
        );
        let plan = build_plan(&sheets, None).unwrap();
        let MappedRow::Expense(expense) = &plan.rows[0] else {
            panic!("expected expense");
        };
        assert!(expense.members.is_empty());
        assert_eq!(expense.amount_cents, 1_487);
        assert!(plan.skipped_rows.is_empty());
    }

    #[test]
    fn splits_tags_and_images_on_full_width_or_half_width() {
        let zip = zip_bytes(&[("a.jpg", b"a"), ("b.jpg", b"b")]);
        let mut first = expense_row("测试账本", num(8.46), "自己：8.46");
        let image_col = EXPENSE_HEADER
            .iter()
            .position(|name| name.starts_with("图片名"))
            .unwrap();
        let tag_col = EXPENSE_HEADER
            .iter()
            .position(|name| *name == "标签")
            .unwrap();
        first[tag_col] = text("餐饮，朋友");
        first[image_col] = text("a.jpg，b.jpg");
        let mut second = expense_row("测试账本", num(9.0), "自己：9.00");
        second[tag_col] = text("餐饮,朋友");
        second[image_col] = text("a.jpg,b.jpg");
        let sheets = workbook(vec![first, second], Vec::new(), Vec::new());
        let plan = build_plan(&sheets, Some(&zip)).unwrap();
        let MappedRow::Expense(first) = &plan.rows[0] else {
            panic!("expected expense");
        };
        assert_eq!(first.tags, vec!["餐饮".to_string(), "朋友".to_string()]);
        assert_eq!(first.images, vec!["a.jpg".to_string(), "b.jpg".to_string()]);
        let MappedRow::Expense(second) = &plan.rows[1] else {
            panic!("expected expense");
        };
        assert_eq!(second.tags, vec!["餐饮".to_string(), "朋友".to_string()]);
        assert_eq!(
            second.images,
            vec!["a.jpg".to_string(), "b.jpg".to_string()]
        );
        assert_eq!(plan.summary.images.refs, 4);
        assert_eq!(plan.summary.images.unique_contents, 2);
    }

    #[test]
    fn skips_fully_blank_rows_but_keeps_source_row_numbers() {
        let sheets = workbook(
            vec![
                expense_row("测试账本", num(8.46), "自己：8.46"),
                vec![Cell::Empty; EXPENSE_HEADER.len()],
                expense_row("测试账本", num(9.0), "自己：9.00"),
            ],
            Vec::new(),
            Vec::new(),
        );
        let plan = build_plan(&sheets, None).unwrap();
        assert_eq!(plan.rows.len(), 2);
        assert_eq!(plan.rows[0].source_row(), 2);
        assert_eq!(plan.rows[1].source_row(), 4);
    }

    #[test]
    fn accepts_numeric_dates_and_unknown_reimburse_states() {
        let mut expense = expense_row("测试账本", num(8.46), "自己：8.46");
        let date_col = EXPENSE_HEADER
            .iter()
            .position(|name| *name == "支出日期")
            .unwrap();
        expense[date_col] = num(46_000.0);
        let sheets = workbook(vec![expense], Vec::new(), Vec::new());
        let plan = build_plan(&sheets, None).unwrap();
        assert_eq!(plan.rows.len(), 1);
        assert!(plan.skipped_rows.is_empty());

        let mut expense = expense_row("测试账本", num(8.46), "自己：8.46");
        let bx_col = EXPENSE_HEADER
            .iter()
            .position(|name| *name == "报销")
            .unwrap();
        expense[bx_col] = text("部分报销");
        let sheets = workbook(vec![expense], Vec::new(), Vec::new());
        let plan = build_plan(&sheets, None).unwrap();
        assert_eq!(plan.rows.len(), 1);
        assert!(plan
            .warnings
            .iter()
            .any(|warning| warning.contains("1 行「部分报销」的报销口径未映射（金额已导入）")));
        let MappedRow::Expense(entry) = &plan.rows[0] else {
            panic!("expected expense");
        };
        assert_eq!(entry.reimbursement, ReimburseState::None);
    }

    #[test]
    fn maps_preferential_without_affecting_amount() {
        let mut expense = expense_row("测试账本", num(8.46), "自己：8.46");
        let pref_col = EXPENSE_HEADER
            .iter()
            .position(|name| *name == "优惠")
            .unwrap();
        expense[pref_col] = num(2.0);
        let sheets = workbook(vec![expense], Vec::new(), Vec::new());
        let plan = build_plan(&sheets, None).unwrap();
        let MappedRow::Expense(entry) = &plan.rows[0] else {
            panic!("expected expense");
        };
        assert_eq!(entry.amount_cents, 846);
        assert_eq!(entry.preferential_cents, 200);
        assert_eq!(plan.summary.expense_total_cents, 846);
        assert_eq!(plan.summary.preferential_count, 1);
        assert_eq!(plan.summary.preferential_total_cents, 200);
    }

    #[test]
    fn allows_header_only_and_empty_workbook() {
        let sheets = workbook(Vec::new(), Vec::new(), Vec::new());
        let plan = build_plan(&sheets, None).unwrap();
        assert!(plan.rows.is_empty());
        assert_eq!(plan.book_name, "");
        assert_eq!(plan.summary.expense_count, 0);
    }
}
