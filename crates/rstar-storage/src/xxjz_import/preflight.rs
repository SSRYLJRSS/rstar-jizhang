//! 小星六表只读预检：表头识别、逐行映射、图片包匹配与汇总。
//!
//! 所有列按表头名定位，不依赖列序；金额转分、日期按固定 UTC+8 解释。
//! 本模块不写数据库、不复制照片、不碰 bridge。

use std::collections::{BTreeMap, HashMap, HashSet};

use crate::xxjz_import::amount::{parse_amount_cell, parse_text_cents};
use crate::xxjz_import::datetime::parse_local_datetime_utc8;
use crate::xxjz_import::images::{validate_basename, ImageIndex, ResolveOutcome};
use crate::xxjz_import::model::{
    AccountTotal, EntryRow, ImageReport, ImportPlan, ImportSummary, MappedRow, MemberShare,
    PreflightError, ReimburseState, SheetKind, TransferRow,
};
use crate::xxjz_import::xls_read::{parse_xls_bytes, Cell, Sheet};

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

type RejectCheck = (&'static str, &'static str);

const EXPENSE_REJECT: &[RejectCheck] = &[
    ("退款", "refund_not_empty"),
    ("退款账户", "refund_account_not_empty"),
    ("收支统计设置", "stats_setting_not_empty"),
    ("预算统计设置", "budget_setting_not_empty"),
    ("关联标记", "link_marker_not_empty"),
];
const INCOME_REJECT: &[RejectCheck] = EXPENSE_REJECT;
const TRANSFER_REJECT: &[RejectCheck] = &[("关联标记", "link_marker_not_empty")];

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
    let sheets = parse_xls_bytes(bytes)?;
    build_plan_with_options(&sheets, image_zip, options)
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
    for sheet in sheets {
        if SheetKind::from_name(&sheet.name).is_none() && has_any_content(sheet) {
            return Err(batch(
                "unknown_sheet_data",
                sheet.name.as_str(),
                "未知工作表含数据行",
            ));
        }
    }
    for kind in SheetKind::ALL {
        if find_sheet(sheets, kind).is_none() {
            return Err(batch(
                "missing_sheet",
                "工作簿",
                format!("缺少工作表「{}」", kind.name()),
            ));
        }
    }
    for kind in [SheetKind::Borrow, SheetKind::Payable, SheetKind::Receivable] {
        let sheet = find_sheet(sheets, kind).ok_or_else(|| {
            batch(
                "missing_sheet",
                "工作簿",
                format!("缺少工作表「{}」", kind.name()),
            )
        })?;
        if let Some(row) = first_data_row(sheet) {
            let code = kind.reject_code().unwrap_or("unsupported_sheet");
            return Err(batch(
                code,
                sheet.name.as_str(),
                format!("第 {row} 行有数据；本卡不导入该表"),
            ));
        }
    }

    let mut rows = Vec::new();
    let mut books = Vec::new();
    for kind in [SheetKind::Expense, SheetKind::Income, SheetKind::Transfer] {
        let sheet = find_sheet(sheets, kind).ok_or_else(|| {
            batch(
                "missing_sheet",
                "工作簿",
                format!("缺少工作表「{}」", kind.name()),
            )
        })?;
        rows.extend(map_sheet(kind, sheet, &mut books)?);
        if rows.len() > MAX_ROWS {
            return Err(batch(
                "too_many_rows",
                "工作簿",
                format!("数据行超过上限 {MAX_ROWS}"),
            ));
        }
    }

    let book_name = match books.len() {
        0 => String::new(),
        1 => books.remove(0),
        count => {
            return Err(batch(
                "multiple_books",
                "工作簿",
                format!("源中有 {count} 个不同账本，需按账本分别导出"),
            ))
        }
    };
    let image_report = resolve_images(&rows, image_zip, options.allow_missing_images)?;
    let summary = summarize(&book_name, &rows, image_report)?;
    Ok(ImportPlan {
        book_name,
        rows,
        summary,
    })
}

fn find_sheet(sheets: &[Sheet], kind: SheetKind) -> Option<&Sheet> {
    sheets
        .iter()
        .find(|sheet| SheetKind::from_name(&sheet.name) == Some(kind))
}

fn has_any_content(sheet: &Sheet) -> bool {
    sheet
        .rows
        .iter()
        .any(|row| row.iter().any(|cell| !is_blank(cell)))
}

fn first_data_row(sheet: &Sheet) -> Option<usize> {
    let first = sheet.rows.first()?;
    let header_like = first.iter().any(|cell| match cell {
        Cell::Text(text) => is_known_header(text.trim()),
        _ => false,
    });
    let start = if header_like { 1 } else { 0 };
    sheet
        .rows
        .iter()
        .enumerate()
        .skip(start)
        .find(|(_, row)| row.iter().any(|cell| !is_blank(cell)))
        .map(|(index, _)| index + 1)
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
    books: &mut Vec<String>,
) -> Result<Vec<MappedRow>, PreflightError> {
    if sheet.rows.is_empty() {
        return Ok(Vec::new());
    }
    let table = Table::new(kind, sheet)?;
    table.check_unknown_columns()?;
    let mut rows = Vec::new();
    for (index, row) in sheet.rows.iter().enumerate().skip(1) {
        if row.iter().all(is_blank) {
            continue;
        }
        let source_row = index + 1;
        let mapped = match kind {
            SheetKind::Expense => MappedRow::Expense(map_entry(&table, row, source_row, 0, books)?),
            SheetKind::Income => MappedRow::Income(map_entry(&table, row, source_row, 1, books)?),
            SheetKind::Transfer => {
                MappedRow::Transfer(map_transfer(&table, row, source_row, books)?)
            }
            _ => {
                return Err(batch("internal", "工作簿", "内部错误"));
            }
        };
        rows.push(mapped);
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

    fn check_unknown_columns(&self) -> Result<(), PreflightError> {
        for (col, header) in &self.unknown {
            for (index, row) in self.sheet.rows.iter().enumerate().skip(1) {
                if !is_blank(cell_at(row, Some(*col))) {
                    let label = if header.is_empty() {
                        format!("第 {} 列（空表头）", col + 1)
                    } else {
                        format!("未知列「{header}」")
                    };
                    return Err(batch(
                        "unknown_column_data",
                        self.sheet.name.as_str(),
                        format!("第 {} 行 {label} 有数据", index + 1),
                    ));
                }
            }
        }
        Ok(())
    }
}

fn map_entry(
    table: &Table<'_>,
    row: &[Cell],
    source_row: usize,
    detail_type: i32,
    books: &mut Vec<String>,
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
    let reject = if detail_type == 0 {
        EXPENSE_REJECT
    } else {
        INCOME_REJECT
    };

    let book = required_text(row, table.col("账本"), "账本")
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    push_book(books, &book);
    let time_ms = date_cell(row, table.col(date_name), date_name)
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let amount_cents = parse_amount_cell(cell_at(row, table.col(amount_name)), false, amount_name)
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let group = required_text(row, table.col(group_name), group_name)
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let category = required_text(row, table.col(category_name), category_name)
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let account = required_text(row, table.col(account_name), account_name)
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let currency = currency_cell(row, table.col("币种"), sheet, source_row)?;
    reject_columns(table, row, source_row, reject)?;
    let preferential_cents = if detail_type == 0 {
        parse_amount_cell(cell_at(row, table.col("优惠")), true, "优惠")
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
    let reimbursement = reimburse_cell(cell_at(row, table.col("报销")))
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let members = match optional_text(row, table.col("角色"), "角色")
        .map_err(|reason| row_error(sheet, source_row, reason))?
    {
        Some(text) => parse_role(&text, amount_cents)
            .map_err(|reason| row_error(sheet, source_row, reason))?,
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
    books: &mut Vec<String>,
) -> Result<TransferRow, PreflightError> {
    let sheet = table.sheet.name.as_str();
    let book = required_text(row, table.col("账本"), "账本")
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    push_book(books, &book);
    let time_ms = date_cell(row, table.col("转账日期"), "转账日期")
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let amount_cents = parse_amount_cell(cell_at(row, table.col("金额")), false, "金额")
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let from_account = required_text(row, table.col("转出账户"), "转出账户")
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let to_account = required_text(row, table.col("转入账户"), "转入账户")
        .map_err(|reason| row_error(sheet, source_row, reason))?;
    let currency = currency_cell(row, table.col("币种"), sheet, source_row)?;
    reject_columns(table, row, source_row, TRANSFER_REJECT)?;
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

fn push_book(books: &mut Vec<String>, book: &str) {
    if !books.iter().any(|existing| existing == book) {
        books.push(book.to_string());
    }
}

fn reject_columns(
    table: &Table<'_>,
    row: &[Cell],
    source_row: usize,
    checks: &[RejectCheck],
) -> Result<(), PreflightError> {
    for (header, code) in checks {
        if let Some(col) = table.col(header) {
            if !is_blank(cell_at(row, Some(col))) {
                return Err(batch(
                    code,
                    table.sheet.name.as_str(),
                    format!("第 {source_row} 行「{header}」非空"),
                ));
            }
        }
    }
    Ok(())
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
        Err(batch(
            "currency_not_rmb",
            sheet,
            format!("第 {source_row} 行币种「{text}」不是人民币"),
        ))
    }
}

fn parse_role(text: &str, amount_cents: i64) -> Result<Vec<MemberShare>, String> {
    let mut members: Vec<MemberShare> = Vec::new();
    let mut total = 0i64;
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
        let cents = parse_text_cents(amount_text.trim(), true)
            .map_err(|reason| format!("角色金额「{}」: {reason}", amount_text.trim()))?;
        total = total
            .checked_add(cents)
            .ok_or_else(|| "角色金额合计溢出".to_string())?;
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
    if total != amount_cents {
        return Err(format!(
            "角色金额合计 {total} 分与明细金额 {amount_cents} 分不相等"
        ));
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
                if conflicting_names.insert(name) {
                    conflicts += 1;
                }
            }
        }
    }
    if conflicts > 0 {
        return Err(batch(
            "image_name_conflict",
            "图片包",
            format!("{conflicts} 个图片 basename 同名不同内容"),
        ));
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
        Cell::Number(_) => Err(format!("{name}必须是文本")),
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
        Cell::Number(_) => Err(format!("{name}必须是文本")),
    }
}

fn date_cell(row: &[Cell], col: Option<usize>, name: &str) -> Result<i64, String> {
    match cell_at(row, col) {
        Cell::Text(text) => parse_local_datetime_utc8(text.trim())
            .map_err(|reason| format!("{name}「{}」: {reason}", text.trim())),
        Cell::Number(_) => Err(format!("{name}是不支持的数值日期单元格")),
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
    fn rejects_missing_required_column() {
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
        match build_plan(&sheets, None) {
            Err(PreflightError::Sheet { sheet, reason }) => {
                assert_eq!(sheet, "支出");
                assert!(reason.contains("支出金额"), "{reason}");
            }
            other => panic!("unexpected: {other:?}"),
        }
    }

    #[test]
    fn rejects_duplicate_header() {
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
        assert!(matches!(
            build_plan(&sheets, None),
            Err(PreflightError::Sheet { .. })
        ));
    }

    #[test]
    fn rejects_unknown_column_with_data() {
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
        match build_plan(&sheets, None) {
            Err(PreflightError::Batch { code, .. }) => assert_eq!(code, "unknown_column_data"),
            other => panic!("unexpected: {other:?}"),
        }
    }

    #[test]
    fn rejects_borrow_payable_and_receivable_with_data() {
        for (index, code) in [
            (3usize, "borrow_not_empty"),
            (4, "payable_not_empty"),
            (5, "receivable_not_empty"),
        ] {
            let mut sheets = workbook(Vec::new(), Vec::new(), Vec::new());
            let header = match index {
                3 => BORROW_HEADER,
                4 => EXPENSE_HEADER,
                _ => INCOME_HEADER,
            };
            sheets[index] = sheet(
                sheets[index].name.as_str(),
                header,
                vec![row(header, &[("账本", text("测试账本"))])],
            );
            match build_plan(&sheets, None) {
                Err(PreflightError::Batch { code: actual, .. }) => assert_eq!(actual, code),
                other => panic!("unexpected: {other:?}"),
            }
        }
    }

    #[test]
    fn rejects_multiple_source_books() {
        let sheets = workbook(
            vec![
                expense_row("账本甲", num(8.46), "自己：8.46"),
                expense_row("账本乙", num(8.46), "自己：8.46"),
            ],
            Vec::new(),
            Vec::new(),
        );
        match build_plan(&sheets, None) {
            Err(PreflightError::Batch { code, .. }) => assert_eq!(code, "multiple_books"),
            other => panic!("unexpected: {other:?}"),
        }
    }

    #[test]
    fn rejects_non_rmb_currency_and_unsupported_columns() {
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
        match build_plan(&sheets, None) {
            Err(PreflightError::Batch { code, .. }) => assert_eq!(code, "currency_not_rmb"),
            other => panic!("unexpected: {other:?}"),
        }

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
                    ("角色", text("自己：8.46")),
                    ("退款", text("是")),
                ],
            )],
            Vec::new(),
            Vec::new(),
        );
        match build_plan(&sheets, None) {
            Err(PreflightError::Batch { code, .. }) => assert_eq!(code, "refund_not_empty"),
            other => panic!("unexpected: {other:?}"),
        }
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

        let sheets = workbook(
            vec![expense_row("测试账本", num(8.46), "自己：5.00")],
            Vec::new(),
            Vec::new(),
        );
        assert!(matches!(
            build_plan(&sheets, None),
            Err(PreflightError::Row { .. })
        ));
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
    fn rejects_numeric_dates_and_unknown_reimburse_states() {
        let mut expense = expense_row("测试账本", num(8.46), "自己：8.46");
        let date_col = EXPENSE_HEADER
            .iter()
            .position(|name| *name == "支出日期")
            .unwrap();
        expense[date_col] = num(46_000.0);
        let sheets = workbook(vec![expense], Vec::new(), Vec::new());
        assert!(matches!(
            build_plan(&sheets, None),
            Err(PreflightError::Row { .. })
        ));

        let mut expense = expense_row("测试账本", num(8.46), "自己：8.46");
        let bx_col = EXPENSE_HEADER
            .iter()
            .position(|name| *name == "报销")
            .unwrap();
        expense[bx_col] = text("部分报销");
        let sheets = workbook(vec![expense], Vec::new(), Vec::new());
        assert!(matches!(
            build_plan(&sheets, None),
            Err(PreflightError::Row { .. })
        ));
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
