//! 小星六表只读预检：表头识别、逐行映射、图片包匹配与汇总。
//!
//! 所有列按表头名定位，不依赖列序；金额转分、日期按固定 UTC+8 解释。
//! 本模块不写数据库、不复制照片、不碰 bridge。

use std::collections::{BTreeMap, HashMap, HashSet};

use crate::xxjz_import::amount::parse_amount_cell_lenient;
use crate::xxjz_import::datetime::{parse_excel_serial_utc8, parse_local_datetime_utc8};
use crate::xxjz_import::images::{validate_basename, ImageIndex, ResolveOutcome};
use crate::xxjz_import::model::{
    AccountTotal, EntryRow, ImageReport, ImportPlan, ImportSummary, MappedRow, MemberShare,
    PreflightError, ReimburseState, SheetKind, SkippedRow, SkippedSheet, TransferRow, WorkbookPlan,
    SELF_MEMBER,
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

/// 本次不导入、但有值时只告警不拒绝的列。
///
/// 退款金额、退款账户与「收支统计设置」已映射到目标模型；这里剩下无法还原的
/// 预算口径与关联标记，有数据时仍然导入整行，只为用户列出被忽略的列。
const IGNORED_COLUMNS: &[&str] = &["预算统计设置", "关联标记"];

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

    // 借贷/应付款/应收款以及任何自定义表都不导入：有数据就跳过并报数，
    // 由用户在预览里确认，而不是因为一张未支持的表丢掉整本账。
    let mut skipped_sheets = Vec::new();
    for sheet in sheets {
        let kind = SheetKind::from_name(&sheet.name);
        if matches!(
            kind,
            Some(SheetKind::Expense | SheetKind::Income | SheetKind::Transfer)
        ) {
            continue;
        }
        let data_rows = data_row_count(sheet);
        if data_rows > 0 {
            skipped_sheets.push(SkippedSheet {
                name: sheet.name.clone(),
                data_rows,
            });
        } else if kind.is_none() {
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
    for kind in [SheetKind::Expense, SheetKind::Income, SheetKind::Transfer] {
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

    let (repaired, dropped) = normalize_member_shares(&mut rows);
    if repaired > 0 {
        warnings.push(format!(
            "{repaired} 笔的分摊按净额回补至自己，账务金额未改动。"
        ));
    }
    if dropped > 0 {
        warnings.push(format!(
            "{dropped} 笔的分摊合计无法与金额对上，已按无分摊导入。"
        ));
    }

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
    for book in &mut books {
        book.summary = summarize(&book.book_name, &book.rows, ImageReport::default())?;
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
    let mut expense_count = 0usize;
    let mut expense_cents = 0i64;
    let mut income_count = 0usize;
    let mut income_cents = 0i64;
    let mut transfer_count = 0usize;
    let mut transfer_cents = 0i64;
    for book in books {
        let summary = &book.summary;
        expense_count += summary.expense_count;
        expense_cents = expense_cents.saturating_add(summary.expense_total_cents);
        income_count += summary.income_count;
        income_cents = income_cents.saturating_add(summary.income_total_cents);
        transfer_count += summary.transfer_count;
        transfer_cents = transfer_cents.saturating_add(summary.transfer_total_cents);
    }
    let skipped = |name: &str| -> usize {
        skipped_sheets
            .iter()
            .filter(|sheet| sheet.name == name)
            .map(|sheet| sheet.data_rows)
            .sum()
    };
    format!(
        "将导入 {} 本 / 支出 {expense_count} 笔 合计 {} / 收入 {income_count} 笔 合计 {} / 转账 {transfer_count} 笔 合计 {} / 跳过 借贷 {}、应收 {}、应付 {} / 缺图 {missing_images} 张",
        books.len(),
        format_cents_yuan(expense_cents),
        format_cents_yuan(income_cents),
        format_cents_yuan(transfer_cents),
        skipped("借贷"),
        skipped("应收款"),
        skipped("应付款"),
    )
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
            .any(|kind| known_columns(*kind).contains(&name))
}

fn known_columns(kind: SheetKind) -> &'static [&'static str] {
    match kind {
        SheetKind::Expense => EXPENSE_COLUMNS,
        SheetKind::Income => INCOME_COLUMNS,
        SheetKind::Transfer => TRANSFER_COLUMNS,
        _ => &[],
    }
}

fn required_columns(kind: SheetKind) -> &'static [&'static str] {
    match kind {
        SheetKind::Expense => EXPENSE_REQUIRED,
        SheetKind::Income => INCOME_REQUIRED,
        SheetKind::Transfer => TRANSFER_REQUIRED,
        _ => &[],
    }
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
    for (index, row) in sheet.rows.iter().enumerate().skip(1) {
        if row.iter().all(is_blank) {
            continue;
        }
        let source_row = index + 1;
        let mapped = match kind {
            SheetKind::Expense => {
                map_entry(&table, row, source_row, 0, warnings).map(MappedRow::Expense)
            }
            SheetKind::Income => {
                map_entry(&table, row, source_row, 1, warnings).map(MappedRow::Income)
            }
            SheetKind::Transfer => map_transfer(&table, row, source_row).map(MappedRow::Transfer),
            _ => {
                return Err(batch("internal", "工作簿", "内部错误"));
            }
        };
        match mapped {
            Ok(mapped) => rows.push(mapped),
            Err(PreflightError::Row { row, reason, .. }) => {
                // 单行无法映射时跳过该行并保留原因，不拖垮整张表。
                skipped_rows.push(SkippedRow {
                    sheet: sheet.name.clone(),
                    row,
                    reason,
                });
            }
            Err(error) => return Err(error),
        }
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
                    } else if known_columns(kind).contains(&name) {
                        if columns.insert(name.to_string(), col).is_some() {
                            return Err(sheet_error(
                                sheet.name.as_str(),
                                format!("表头「{name}」重复"),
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

    /// 未知列与未导入的已知列有值时只告警，不拒绝整批。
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
        for name in IGNORED_COLUMNS {
            if let Some(col) = self.col(name) {
                let count = non_blank_count(self.sheet, col);
                if count > 0 {
                    parts.push(format!("「{name}」{count} 行"));
                }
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
        Err(reason) => {
            // 未识别的报销文案（例如收入表的「报销款」）不阻断导入，按非报销处理。
            push_unique(
                warnings,
                format!("工作表「{sheet}」报销列有未识别状态：{reason}，按非报销处理。"),
            );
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
    // 角色分摊只解析，不在行级拒绝：分摊无法解析或合计对不上时降级为无分摊，
    // 由 [normalize_member_shares] 统一修复并汇总警告；账务金额永远优先。
    let members = match optional_text(row, table.col("角色"), "角色")
        .map_err(|reason| row_error(sheet, source_row, reason))?
    {
        Some(text) => match parse_role(&text) {
            Ok(members) => members,
            Err(reason) => {
                push_unique(
                    warnings,
                    format!(
                        "工作表「{sheet}」第 {source_row} 行角色分摊无法解析（{reason}），该行按无分摊导入。"
                    ),
                );
                Vec::new()
            }
        },
        None => Vec::new(),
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
        shop,
        remark,
        tags,
        members,
        reimbursement,
        images,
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

/// 把成员分摊修到与明细毛额一致；分摊永远不阻塞账务导入。
///
/// 源「角色」列合计等于「金额 − 退款」时，把退款额补到「自己」（没有该成员时
/// 补到份额最大者），不做按比例缩放（ADR-0035）。仍无法对齐时清空该行分摊，
/// 由调用方汇总成预检警告；`amount_cents` 与 `refund_cents` 始终原样保留。
fn normalize_member_shares(rows: &mut [MappedRow]) -> (usize, usize) {
    let mut repaired = 0usize;
    let mut dropped = 0usize;
    for row in rows {
        let entry = match row {
            MappedRow::Expense(entry) | MappedRow::Income(entry) => entry,
            MappedRow::Transfer(_) => continue,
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
            continue;
        }
        entry.members.clear();
        dropped += 1;
    }
    (repaired, dropped)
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
            }
            MappedRow::Income(entry) => {
                summary.income_count += 1;
                summary.income_total_cents =
                    checked_add(summary.income_total_cents, entry.amount_cents)?;
                add_account(&mut accounts, &entry.account, entry.amount_cents)?;
            }
            MappedRow::Transfer(entry) => {
                summary.transfer_count += 1;
                summary.transfer_total_cents =
                    checked_add(summary.transfer_total_cents, entry.amount_cents)?;
                add_account(&mut accounts, &entry.from_account, entry.amount_cents)?;
                add_account(&mut accounts, &entry.to_account, entry.amount_cents)?;
            }
        }
    }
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

fn reimburse_cell(cell: &Cell) -> Result<ReimburseState, String> {
    match cell {
        Cell::Empty => Ok(ReimburseState::None),
        Cell::Text(text) => match text.trim() {
            "" | "非报销" => Ok(ReimburseState::None),
            "待报销" => Ok(ReimburseState::Pending),
            "已报销" => Ok(ReimburseState::Done),
            other => Err(format!("未知报销状态「{other}」")),
        },
        Cell::Number(_) => Err("报销必须是文本".to_string()),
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
        assert_eq!(expense.members.len(), 1);
        assert_eq!(expense.members[0].amount_cents, 846);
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
    fn skips_borrow_payable_and_receivable_with_data() {
        let mut sheets = workbook(Vec::new(), Vec::new(), Vec::new());
        sheets[3] = sheet(
            "借贷",
            BORROW_HEADER,
            vec![
                row(BORROW_HEADER, &[("账本", text("测试账本"))]),
                row(BORROW_HEADER, &[("账本", text("测试账本"))]),
            ],
        );
        sheets[4] = sheet(
            "应付款",
            EXPENSE_HEADER,
            vec![row(EXPENSE_HEADER, &[("账本", text("测试账本"))])],
        );
        sheets[5] = sheet(
            "应收款",
            INCOME_HEADER,
            vec![row(INCOME_HEADER, &[("账本", text("测试账本"))])],
        );
        let plan = build_plan(&sheets, None).unwrap();
        assert!(plan.rows.is_empty());
        assert_eq!(plan.skipped_sheets.len(), 3);
        assert_eq!(plan.skipped_sheets[0].name, "借贷");
        assert_eq!(plan.skipped_sheets[0].data_rows, 2);
        assert_eq!(plan.skipped_sheets[1].name, "应付款");
        assert_eq!(plan.skipped_sheets[1].data_rows, 1);
        assert_eq!(plan.skipped_sheets[2].name, "应收款");
        assert_eq!(plan.skipped_sheets[2].data_rows, 1);
        let warning = plan
            .warnings
            .iter()
            .find(|warning| warning.contains("跳过 借贷 2 行"));
        assert!(
            warning.is_some_and(|warning| warning.contains("应付款 1 行")),
            "缺少跳过表提示: {:?}",
            plan.warnings
        );
        assert!(
            plan.warnings
                .iter()
                .any(|warning| warning.contains("跳过 借贷 2、应收 1、应付 1")),
            "缺少一行总览: {:?}",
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
        // 角色按净额（846−100=746）导出；退款 100 分回补到「自己」，合计回到毛额。
        assert_eq!(entry.members[0].amount_cents, 846);
        let warning = plan
            .warnings
            .iter()
            .find(|warning| warning.contains("未导入的列/值"));
        assert!(
            warning.is_some_and(|warning| {
                warning.contains("「预算统计设置」1 行")
                    && warning.contains("「关联标记」1 行")
                    && !warning.contains("「退款」")
            }),
            "缺少未导入列提示: {:?}",
            plan.warnings
        );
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
    fn splits_and_validates_roles() {
        let sheets = workbook(
            vec![expense_row("测试账本", num(8.46), "自己：5.00，朋友：3.46")],
            Vec::new(),
            Vec::new(),
        );
        let plan = build_plan(&sheets, None).unwrap();
        let MappedRow::Expense(expense) = &plan.rows[0] else {
            panic!("expected expense");
        };
        assert_eq!(
            expense.members,
            vec![
                MemberShare {
                    name: "自己".to_string(),
                    amount_cents: 500,
                },
                MemberShare {
                    name: "朋友".to_string(),
                    amount_cents: 346,
                },
            ]
        );

        let sheets = workbook(
            vec![expense_row("测试账本", num(8.46), "自己：1.00，自己：7.46")],
            Vec::new(),
            Vec::new(),
        );
        let plan = build_plan(&sheets, None).unwrap();
        let MappedRow::Expense(expense) = &plan.rows[0] else {
            panic!("expected expense");
        };
        assert_eq!(expense.members.len(), 1);
        assert_eq!(expense.members[0].amount_cents, 846);

        // 合计对不上毛额且无退款可回补：不丢账务行，只降级为无分摊并警告。
        let sheets = workbook(
            vec![expense_row("测试账本", num(8.46), "自己：5.00")],
            Vec::new(),
            Vec::new(),
        );
        let plan = build_plan(&sheets, None).unwrap();
        assert!(plan.skipped_rows.is_empty());
        let MappedRow::Expense(expense) = &plan.rows[0] else {
            panic!("expected expense");
        };
        assert!(expense.members.is_empty());
        assert_eq!(expense.amount_cents, 846);
        assert!(
            plan.warnings.iter().any(|w| w.contains("已按无分摊导入")),
            "{:?}",
            plan.warnings
        );
    }

    #[test]
    fn refunded_net_role_shares_are_topped_up_to_self() {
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
        let MappedRow::Expense(expense) = &plan.rows[0] else {
            panic!("expected expense");
        };
        // 账务金额与退款原样保留。
        assert_eq!(expense.amount_cents, 45_692);
        assert_eq!(expense.refund_cents, 22_918);
        // 退款补到「自己」，合计回到毛额；不做比例缩放。
        assert_eq!(expense.members.len(), 2);
        assert_eq!(expense.members[0].name, "自己");
        assert_eq!(expense.members[0].amount_cents, 15_000 + 22_918);
        assert_eq!(expense.members[1].amount_cents, 7_774);
        assert_eq!(
            expense.members.iter().map(|m| m.amount_cents).sum::<i64>(),
            expense.amount_cents
        );
        assert!(
            plan.warnings
                .iter()
                .any(|w| w.contains("1 笔的分摊按净额回补至自己")),
            "{:?}",
            plan.warnings
        );
    }

    #[test]
    fn refunded_net_role_without_self_goes_to_largest_share() {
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
        let MappedRow::Expense(expense) = &plan.rows[0] else {
            panic!("expected expense");
        };
        assert_eq!(expense.amount_cents, 10_000);
        assert_eq!(expense.refund_cents, 3_000);
        // 没有「自己」：退款的 3000 分补到最大份额（家人）。
        assert_eq!(expense.members[0].amount_cents, 7_000);
        assert_eq!(expense.members[1].amount_cents, 3_000);
        assert_eq!(
            expense.members.iter().map(|m| m.amount_cents).sum::<i64>(),
            expense.amount_cents
        );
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
    fn full_width_colon_role_is_parsed() {
        // 中文冒号「：」与英文冒号「:」都按分隔符处理。
        let sheets = workbook(
            vec![expense_row("测试账本", num(14.87), "福利：14.87")],
            Vec::new(),
            Vec::new(),
        );
        let plan = build_plan(&sheets, None).unwrap();
        let MappedRow::Expense(expense) = &plan.rows[0] else {
            panic!("expected expense");
        };
        assert_eq!(expense.members.len(), 1);
        assert_eq!(expense.members[0].name, "福利");
        assert_eq!(expense.members[0].amount_cents, 1_487);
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
            .any(|warning| warning.contains("未识别状态") && warning.contains("部分报销")));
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
