//! 小星六表导入落库（B2）。
//!
//! 只新建账本、单事务写入；照片先落盘、失败补偿删除；提交前按账户比对条数与
//! 合计并逐行读回校验。撤销按 `(book_id, batch_id)` 物理删除整本新账本，不读
//! `current_book_id`。设计见 ADR-0067。

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};

use rusqlite::Connection;
use sha2::{Digest, Sha256};

use rstar_core::{detail_type, source};

use crate::repo::account::{replay_balances, AccountRepo};
use crate::repo::book::{purge_in_tx, Book, BookRepo};
use crate::repo::category::{Category, CategoryGroup, CategoryRepo};
use crate::repo::config::ConfigRepo;
use crate::repo::detail::{Detail, DetailRepo};
use crate::repo::link::DetailLinkRepo;
use crate::repo::member::{DetailMemberShare, MemberRepo};
use crate::repo::tag::{Tag, TagRepo};
use crate::repo::Account;
use crate::xxjz_import::images::{validate_basename, ImageIndex, ResolveOutcome};
use crate::xxjz_import::model::{
    BorrowRow, EntryRow, ImportPlan, MappedRow, MemberShare, PreflightError, ReimburseState,
    SheetKind, TransferRow, WorkbookPlan, SELF_MEMBER,
};
use crate::xxjz_import::preflight::{inspect_workbook_with_options, PreflightOptions};
use crate::StorageError;

/// 小星导入默认的 `import_batches.source`。
pub const SOURCE_XLS: &str = "xxjz-xls";
/// 小星导入 CSV ZIP 的 `import_batches.source`（后续批次启用）。
pub const SOURCE_CSV: &str = "xxjz-csv";

/// 转账一级分类名；源表“转账类别”作为它下面的二级分类。
const TRANSFER_GROUP: &str = "转账";
/// 目标照片文件名上限（字节）；低于常见文件系统 255 字节上限，留出目录余量。
const MAX_PHOTO_NAME_BYTES: usize = 200;
/// 同一照片名冲突时最多尝试的后缀数量。
const MAX_PHOTO_SUFFIX: usize = 1_000;

/// 落库参数。
#[derive(Clone, Debug)]
pub struct CommitOptions {
    /// `rstar-photos` 根目录（内含 `CURRENT` 与 `gen-*` 子目录）。
    pub photo_root: PathBuf,
    /// 源文件名，写入 `import_batches.file_name`。
    pub source_file_name: String,
    /// 源文件 SHA-256（十六进制），用于批次指纹。
    pub source_fingerprint: String,
    /// `import_batches.source`，必须以 `xxjz-` 开头。
    pub source: String,
    /// 提交时刻（UTC 毫秒），写入批次与明细的更新时间。
    pub now_ms: i64,
    /// 预检时冻结的照片代；提交时 `CURRENT` 必须仍是这一代，否则拒绝。
    pub expected_photo_generation: Option<String>,
}

/// 落库结果。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CommitReport {
    /// 新账本 id。
    pub book_id: i64,
    /// 导入批次 id。
    pub batch_id: i64,
    /// 源账本名。
    pub requested_book_name: String,
    /// 实际新建的账本名（重名时带 ` (2)` 等后缀）。
    pub book_name: String,
    /// 源账本名与既有未删账本重名。
    pub same_name_existing: bool,
    /// 实际账本名与源账本名不同（自动加了后缀）。
    pub name_adjusted: bool,
    /// 写入的明细条数。
    pub imported: usize,
    /// 跳过条数；本批不跳过行，缺图只清空该行图片。
    pub skipped: usize,
    /// 本批金额合计（分）。
    pub amount_sum_cents: i64,
    /// 源文件指纹。
    pub source_fingerprint: String,
    /// 照片写入的 `gen-*` 代名；没有照片时为 `None`。
    pub photo_generation: Option<String>,
    /// 新写入的照片文件数。
    pub photos_copied: usize,
    /// 已存在且内容相同、直接复用的照片文件数。
    pub photos_reused: usize,
    /// 因同名不同内容而改名后新写入的照片文件数。
    pub photos_renamed: usize,
    /// 找不到的图片引用数（按引用次数计，不按唯一 basename）。
    pub missing_images: usize,
}

/// 撤销结果。
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct UndoReport {
    /// 删除的明细行数（含软删）。
    pub deleted_details: i64,
    /// 删除的照片文件数。
    pub deleted_photos: usize,
    /// 删除失败或未能清理的本批照片文件数。
    pub leftover_photo_files: usize,
    /// 照片清理阶段的错误说明；账本删除已完成时不因此回滚。
    pub photo_error: Option<String>,
}

/// 落库/撤销错误。
#[derive(Debug, thiserror::Error)]
pub enum CommitError {
    /// 预检失败。
    #[error("预检失败: {0}")]
    Preflight(#[from] PreflightError),
    /// 数据库或文件 IO 错误。
    #[error("数据库/文件错误: {0}")]
    Storage(#[from] StorageError),
    /// rusqlite 直接错误（事务内查询/写入）。
    #[error("数据库错误: {0}")]
    Db(#[from] rusqlite::Error),
    /// 照片目录文件操作错误。
    #[error("文件 IO 错误: {0}")]
    Io(#[from] std::io::Error),
    /// 图片包或照片目录错误。
    #[error("图片错误: {0}")]
    Image(String),
    /// 导入状态或数据不满足落库不变量。
    #[error("导入状态非法: {0}")]
    Invalid(String),
}

/// 解析 `.xls`、预检并落库的便捷入口。
///
/// 源文件指纹由本函数计算；需要复用已确认的预检结果时改用 [`commit_plan`]。
pub fn import_xls(
    conn: &Connection,
    xls_bytes: &[u8],
    image_zip: Option<&[u8]>,
    photo_root: &Path,
    source_file_name: &str,
    now_ms: i64,
) -> Result<CommitReport, CommitError> {
    // 图片 ZIP 可选：缺图不阻止账务导入，缺图行按无图片处理。
    let workbook = inspect_workbook_with_options(
        xls_bytes,
        image_zip,
        PreflightOptions {
            allow_missing_images: true,
        },
    )?;
    let options = CommitOptions {
        photo_root: photo_root.to_path_buf(),
        source_file_name: source_file_name.to_string(),
        source_fingerprint: sha256_hex(xls_bytes),
        source: SOURCE_XLS.to_string(),
        now_ms,
        expected_photo_generation: None,
    };
    commit_workbook(conn, &workbook, image_zip, &options)
}

/// 把一份已预检的 [`ImportPlan`] 写入数据库。
///
/// 单事务写入账本、批次、账户、分类、成员、标签、照片、明细与关系；任一校验
/// 失败都回滚数据库并删除本批新写入的照片文件。
pub fn commit_plan(
    conn: &Connection,
    plan: &ImportPlan,
    image_zip: Option<&[u8]>,
    options: &CommitOptions,
) -> Result<CommitReport, CommitError> {
    commit_books(conn, std::slice::from_ref(plan), image_zip, options)
}

/// 把整本工作簿的预检结果写入数据库：每本账本各建一本，所有账本同一事务。
pub fn commit_workbook(
    conn: &Connection,
    workbook: &WorkbookPlan,
    image_zip: Option<&[u8]>,
    options: &CommitOptions,
) -> Result<CommitReport, CommitError> {
    commit_books(conn, &workbook.books, image_zip, options)
}

fn commit_books(
    conn: &Connection,
    plans: &[ImportPlan],
    image_zip: Option<&[u8]>,
    options: &CommitOptions,
) -> Result<CommitReport, CommitError> {
    let mut photos = PhotoBatch::new(options.photo_root.clone());
    photos.forced_generation = options.expected_photo_generation.clone();
    let outcome = commit_books_inner(conn, plans, image_zip, options, &mut photos);
    if outcome.is_err() {
        photos.cleanup();
    }
    outcome
}

fn commit_books_inner(
    conn: &Connection,
    plans: &[ImportPlan],
    image_zip: Option<&[u8]>,
    options: &CommitOptions,
    photos: &mut PhotoBatch,
) -> Result<CommitReport, CommitError> {
    let plans: Vec<&ImportPlan> = plans.iter().filter(|plan| !plan.rows.is_empty()).collect();
    if plans.is_empty() {
        return Err(CommitError::Invalid("没有可导入的数据".to_string()));
    }
    if !options.source.starts_with("xxjz-") {
        return Err(CommitError::Invalid(format!(
            "批次来源「{}」必须以 xxjz- 开头",
            options.source
        )));
    }
    let fingerprint = options.source_fingerprint.trim().to_string();
    if fingerprint.is_empty() {
        return Err(CommitError::Invalid("源文件指纹为空".to_string()));
    }
    if let Some(expected) = &options.expected_photo_generation {
        let actual = read_current_generation(&options.photo_root)?;
        if &actual != expected {
            return Err(CommitError::Image(format!(
                "照片代已切换（预检 {expected}，当前 {actual}），请重新预检"
            )));
        }
    }

    let tx = conn.unchecked_transaction()?;
    let mut reports = Vec::with_capacity(plans.len());
    for plan in plans {
        reports.push(commit_one_book(
            &tx,
            plan,
            image_zip,
            options,
            &fingerprint,
            photos,
        )?);
    }
    tx.commit()?;
    Ok(merge_reports(reports))
}

fn merge_reports(mut reports: Vec<CommitReport>) -> CommitReport {
    if reports.len() == 1 {
        if let Some(report) = reports.pop() {
            return report;
        }
    }
    let count = reports.len();
    let first = &reports[0];
    let mut merged = CommitReport {
        book_id: first.book_id,
        batch_id: first.batch_id,
        requested_book_name: format!("共 {count} 本账本"),
        book_name: format!("共 {count} 本账本"),
        same_name_existing: first.same_name_existing,
        name_adjusted: first.name_adjusted,
        imported: 0,
        skipped: 0,
        amount_sum_cents: 0,
        source_fingerprint: first.source_fingerprint.clone(),
        photo_generation: first.photo_generation.clone(),
        photos_copied: 0,
        photos_reused: 0,
        photos_renamed: 0,
        missing_images: 0,
    };
    for report in &reports {
        merged.imported += report.imported;
        merged.skipped += report.skipped;
        merged.amount_sum_cents += report.amount_sum_cents;
        merged.photos_copied += report.photos_copied;
        merged.photos_reused += report.photos_reused;
        merged.photos_renamed += report.photos_renamed;
        merged.missing_images += report.missing_images;
    }
    merged
}

/// 按 `(book_id, batch_id)` 撤销一次小星导入。
///
/// 只有该账本的全部明细都属于本批时才允许整本撤销；删除账本及其全部子数据、
/// 本批照片文件，并在 `current_book_id` 指向该账本时清掉配置键。若删后库内
/// 已无账本（复用了首次启动的空种子账本），重新写入默认种子以恢复启动基线。
pub fn undo_xxjz_sheet_import(
    conn: &Connection,
    book_id: i64,
    batch_id: i64,
    photo_root: &Path,
) -> Result<UndoReport, CommitError> {
    let (batch_source, status): (String, i64) = conn
        .query_row(
            "SELECT source, status FROM import_batches
             WHERE id = ?1 AND book_id = ?2 AND deleted = 0",
            rusqlite::params![batch_id, book_id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .map_err(|error| match error {
            rusqlite::Error::QueryReturnedNoRows => CommitError::Invalid("批次不存在".to_string()),
            other => CommitError::Storage(other.into()),
        })?;
    if !batch_source.starts_with("xxjz-") {
        return Err(CommitError::Invalid(format!(
            "批次来源「{batch_source}」不是小星导入"
        )));
    }
    if status != 1 {
        return Err(CommitError::Invalid(format!("批次状态 {status} 不可撤销")));
    }

    let outside: i64 = conn.query_row(
        "SELECT COUNT(*) FROM details
         WHERE book_id = ?1 AND (import_batch_id IS NULL OR import_batch_id <> ?2)",
        rusqlite::params![book_id, batch_id],
        |row| row.get(0),
    )?;
    if outside > 0 {
        return Err(CommitError::Invalid(format!(
            "账本已有本批之外的数据（{outside} 条），不能整本撤销"
        )));
    }

    let deleted_details: i64 = conn.query_row(
        "SELECT COUNT(*) FROM details WHERE book_id = ?1",
        [book_id],
        |row| row.get(0),
    )?;

    let configs = ConfigRepo::new(conn);
    let fingerprint = configs.get(&batch_fp_key(batch_id))?;
    let photo_generation = match configs.get(&batch_gen_key(batch_id))? {
        Some(gen) if valid_generation(&gen) => Some(gen),
        Some(_) => None,
        None => read_current_generation(photo_root).ok(),
    };

    let tx = conn.unchecked_transaction()?;
    purge_in_tx(&tx, book_id)?;
    let tx_configs = ConfigRepo::new(&tx);
    tx_configs.delete(&batch_fp_key(batch_id))?;
    tx_configs.delete(&batch_sum_key(batch_id))?;
    tx_configs.delete(&batch_gen_key(batch_id))?;
    if let Some(fingerprint) = &fingerprint {
        tx_configs.delete(&format!("import_fp:{book_id}:{fingerprint}"))?;
    }
    if tx_configs
        .get("current_book_id")?
        .and_then(|value| value.parse::<i64>().ok())
        == Some(book_id)
    {
        tx_configs.delete("current_book_id")?;
    }
    tx.commit()?;

    // 复用空账本后撤销会把这本也物理删掉；若它是库内最后一本，补回启动种子，
    // 否则当前账本指针与后续页面会落空（fresh install 的基线就是种子账本）。
    let remaining: i64 = conn.query_row("SELECT COUNT(*) FROM books", [], |row| row.get(0))?;
    if remaining == 0 {
        crate::seed::seed_default_data(conn)?;
    }

    let mut report = UndoReport {
        deleted_details,
        ..Default::default()
    };
    if let Some(gen) = photo_generation {
        let dir = photo_root
            .join(&gen)
            .join("photos")
            .join(format!("book_{book_id}"));
        let prefix = format!("xxjz_{batch_id}_");
        match fs::read_dir(&dir) {
            Ok(entries) => {
                for entry in entries {
                    let entry = match entry {
                        Ok(entry) => entry,
                        Err(error) => {
                            report.leftover_photo_files += 1;
                            report.photo_error = Some(error.to_string());
                            continue;
                        }
                    };
                    let name = entry.file_name().to_string_lossy().to_string();
                    if !name.starts_with(&prefix) {
                        continue;
                    }
                    if entry.file_type().map(|t| t.is_file()).unwrap_or(false) {
                        match fs::remove_file(entry.path()) {
                            Ok(()) => report.deleted_photos += 1,
                            Err(error) => {
                                report.leftover_photo_files += 1;
                                report.photo_error = Some(error.to_string());
                            }
                        }
                    } else {
                        report.leftover_photo_files += 1;
                    }
                }
                let _ = fs::remove_dir(&dir);
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => {
                report.photo_error = Some(error.to_string());
            }
        }
    }
    Ok(report)
}

fn commit_one_book(
    tx: &Connection,
    plan: &ImportPlan,
    image_zip: Option<&[u8]>,
    options: &CommitOptions,
    fingerprint: &str,
    photos: &mut PhotoBatch,
) -> Result<CommitReport, CommitError> {
    let requested_name = plan.book_name.trim();
    if requested_name.is_empty() {
        return Err(CommitError::Invalid("源账本名为空".to_string()));
    }
    if plan.rows.is_empty() {
        return Err(CommitError::Invalid("没有可导入的数据".to_string()));
    }
    for row in &plan.rows {
        if row.book().trim() != requested_name {
            return Err(CommitError::Invalid(format!(
                "第 {} 行账本名与工作簿账本名不一致",
                row.source_row()
            )));
        }
    }

    let mut index = match image_zip {
        Some(bytes) => Some(ImageIndex::open(bytes).map_err(CommitError::Image)?),
        None => None,
    };

    photos.begin_book();
    let target = choose_book_target(tx, requested_name, None)?;
    let same_name_existing = target.same_name_existing;
    let book_name = target.book_name;
    let name_adjusted = book_name != requested_name;
    let book_id = match target.book_id {
        Some(id) => id,
        None => BookRepo::new(tx).insert(&Book {
            name: book_name.clone(),
            currency_id: 0,
            month_start: 1,
            sort: next_book_sort(tx)?,
            ..Default::default()
        })?,
    };

    let batch_id = insert_batch(tx, book_id, plan.rows.len(), options)?;
    let (account_ids, accounts) = create_accounts(tx, book_id, plan)?;
    let member_ids = create_members(tx, book_id, plan)?;
    let tag_ids = create_tags(tx, book_id, plan)?;
    let link_ids = ensure_links(tx, book_id, plan)?;
    let mut catalog = Catalog::default();

    let mut expected = Vec::with_capacity(plan.rows.len());
    let mut expected_children = Vec::new();
    let mut placed: HashMap<String, String> = HashMap::new();
    let mut missing_images = 0usize;

    {
        let mut ctx = InsertCtx {
            conn: tx,
            book_id,
            batch_id,
            account_ids: &account_ids,
            member_ids: &member_ids,
            link_ids: &link_ids,
            catalog: &mut catalog,
            now_ms: options.now_ms,
        };
        for row in &plan.rows {
            let sheet = row.sheet_kind();
            let img_json = resolve_row_images(
                &mut index,
                photos,
                &mut placed,
                book_id,
                batch_id,
                row.images(),
                &mut missing_images,
            )?;
            match row {
                MappedRow::Expense(entry)
                | MappedRow::Income(entry)
                | MappedRow::Payable(entry)
                | MappedRow::Receivable(entry) => {
                    let shares = member_shares_or_none(entry);
                    let (id, detail) = ctx.insert_entry(sheet, entry, img_json, &shares)?;
                    expected.push(detail);
                    link_tags(tx, id, &entry.tags, &tag_ids)?;
                    set_member_shares(tx, id, &shares, &member_ids)?;
                    // 预记（应付/应收）在结算前不进余额，也不生成退款子单。
                    if entry.refund_cents > 0
                        && !matches!(sheet, SheetKind::Payable | SheetKind::Receivable)
                    {
                        expected_children.push(ctx.insert_refund_child(id, sheet, entry)?);
                    }
                }
                MappedRow::Transfer(entry) => {
                    let (id, detail) = ctx.insert_transfer(entry, img_json)?;
                    expected.push(detail);
                    link_tags(tx, id, &entry.tags, &tag_ids)?;
                }
                MappedRow::Borrow(entry) => {
                    let (id, detail) = ctx.insert_borrow(entry, img_json)?;
                    expected.push(detail);
                    link_tags(tx, id, &entry.tags, &tag_ids)?;
                    let shares = borrow_members(entry);
                    set_member_shares(tx, id, &shares, &member_ids)?;
                }
            }
        }
    }

    let imported = plan.rows.len();
    let imported_i64 =
        i64::try_from(imported).map_err(|_| CommitError::Invalid("行数超出范围".to_string()))?;
    tx.execute(
        "UPDATE import_batches SET imported = ?1, skipped = 0, status = 1
         WHERE id = ?2 AND book_id = ?3",
        rusqlite::params![imported_i64, batch_id, book_id],
    )?;

    let configs = ConfigRepo::new(tx);
    configs.set(&batch_fp_key(batch_id), fingerprint)?;
    let amount_sum_cents = sum_rows(&plan.rows)?;
    configs.set_i64(&batch_sum_key(batch_id), amount_sum_cents)?;
    if let Some(gen) = &photos.generation {
        configs.set(&batch_gen_key(batch_id), gen)?;
    }
    configs.set(&format!("import_fp:{book_id}:{fingerprint}"), "1")?;

    let account_repo = AccountRepo::new(tx);
    for account_id in &accounts {
        account_repo.recalc_balance(*account_id)?;
    }
    replay_balances(tx, Some(book_id))?;
    verify_rows(tx, book_id, batch_id, &expected)?;
    verify_refund_children(tx, book_id, batch_id, &expected_children)?;
    verify_account_totals(tx, book_id, batch_id, &plan.rows)?;
    verify_totals(tx, book_id, batch_id, &plan.rows, amount_sum_cents)?;

    Ok(CommitReport {
        book_id,
        batch_id,
        requested_book_name: requested_name.to_string(),
        book_name,
        same_name_existing,
        name_adjusted,
        imported,
        skipped: 0,
        amount_sum_cents,
        source_fingerprint: fingerprint.to_string(),
        photo_generation: photos.generation.clone(),
        photos_copied: photos.copied,
        photos_reused: photos.reused,
        photos_renamed: photos.renamed,
        missing_images,
    })
}

fn insert_batch(
    conn: &Connection,
    book_id: i64,
    total: usize,
    options: &CommitOptions,
) -> Result<i64, CommitError> {
    conn.execute(
        "INSERT INTO import_batches(book_id, source, file_name, created_ms, total, imported, skipped, status, deleted)
         VALUES (?1, ?2, ?3, ?4, ?5, 0, 0, 0, 0)",
        rusqlite::params![
            book_id,
            options.source,
            options.source_file_name,
            options.now_ms,
            i64::try_from(total)
                .map_err(|_| CommitError::Invalid("行数超出范围".to_string()))?
        ],
    )?;
    Ok(conn.last_insert_rowid())
}

/// 计算本次导入将使用的账本名（空同名账本复用；非空同名加 ` (2)`…），不写库。
///
/// 返回值第二项表示请求名是否已存在。预检用它给 UI 提示；提交会重新计算，
/// 因此预检后新出现的同名账本不会导致复用/合并判断失真。
pub fn suggest_book_name(
    conn: &Connection,
    requested: &str,
) -> Result<(String, bool), StorageError> {
    let target = choose_book_target(conn, requested, None)?;
    Ok((target.book_name, target.same_name_existing))
}

struct BookTarget {
    /// 可复用的空账本 id；None = 需要新建。
    book_id: Option<i64>,
    /// 本次写入使用的账本名。
    book_name: String,
    /// 请求名是否已有未删账本（含不可复用的非空账本）。
    same_name_existing: bool,
}

fn choose_book_target(
    conn: &Connection,
    requested: &str,
    in_progress_book: Option<i64>,
) -> Result<BookTarget, StorageError> {
    let exists = |name: &str| -> Result<bool, StorageError> {
        let count: i64 = conn.query_row(
            "SELECT COUNT(*) FROM books WHERE name = ?1 AND deleted = 0",
            [name],
            |row| row.get(0),
        )?;
        Ok(count > 0)
    };
    let mut ids = {
        let mut stmt =
            conn.prepare("SELECT id FROM books WHERE name = ?1 AND deleted = 0 ORDER BY id")?;
        let rows = stmt.query_map([requested], |row| row.get::<_, i64>(0))?;
        rows.collect::<Result<Vec<_>, _>>()?
    };
    let same_name_existing = !ids.is_empty();
    // 同名空账本可直接作为目标；正在写入的账本不能当复用目标。
    for id in ids.drain(..) {
        if Some(id) == in_progress_book {
            continue;
        }
        let has_details: i64 = conn.query_row(
            "SELECT COUNT(*) FROM details WHERE book_id = ?1",
            [id],
            |row| row.get(0),
        )?;
        let has_photos: i64 = conn.query_row(
            "SELECT COUNT(*) FROM details
             WHERE book_id = ?1 AND img_json IS NOT NULL AND length(img_json) > 0",
            [id],
            |row| row.get(0),
        )?;
        if has_details == 0 && has_photos == 0 {
            return Ok(BookTarget {
                book_id: Some(id),
                book_name: requested.to_string(),
                same_name_existing,
            });
        }
    }
    if !same_name_existing {
        return Ok(BookTarget {
            book_id: None,
            book_name: requested.to_string(),
            same_name_existing: false,
        });
    }
    for suffix in 2..=MAX_PHOTO_SUFFIX {
        let candidate = format!("{requested} ({suffix})");
        if !exists(&candidate)? {
            return Ok(BookTarget {
                book_id: None,
                book_name: candidate,
                same_name_existing: true,
            });
        }
    }
    Err(StorageError::Invalid(
        "同名账本过多，无法生成新名称".to_string(),
    ))
}

fn next_book_sort(conn: &Connection) -> Result<i64, CommitError> {
    Ok(
        conn.query_row("SELECT COALESCE(MAX(sort), 0) + 1 FROM books", [], |row| {
            row.get(0)
        })?,
    )
}

fn create_accounts(
    conn: &Connection,
    book_id: i64,
    plan: &ImportPlan,
) -> Result<(HashMap<String, i64>, Vec<i64>), CommitError> {
    let mut ids: HashMap<String, i64> = HashMap::new();
    let mut created = Vec::new();
    for row in &plan.rows {
        for name in row_account_names(row) {
            let name = name.trim();
            if name.is_empty() {
                return Err(CommitError::Invalid("账户名为空".to_string()));
            }
            if ids.contains_key(name) {
                continue;
            }
            // 复用同名空账本时，先按名称承接既有未删账户，避免种子「现金」等被重复创建。
            if let Some(id) = existing_entity_id(
                conn,
                "SELECT id FROM accounts WHERE book_id = ?1 AND name = ?2 AND deleted = 0
                 ORDER BY id LIMIT 1",
                book_id,
                name,
            )? {
                ids.insert(name.to_string(), id);
                created.push(id);
                continue;
            }
            let account = Account {
                book_id,
                name: name.to_string(),
                kind: 0,
                currency_id: 0,
                balance_cents: 0,
                opening_balance_cents: 0,
                include_in_net: true,
                sort: i64::try_from(created.len()).unwrap_or(i64::MAX),
                ..Default::default()
            };
            let id = AccountRepo::new(conn).insert(&account)?;
            ids.insert(name.to_string(), id);
            created.push(id);
        }
    }
    Ok((ids, created))
}

/// 按 `(book_id, name)` 查既有未删实体 id；用于复用同名空账本时不重复建种子实体。
fn existing_entity_id(
    conn: &Connection,
    sql: &str,
    book_id: i64,
    name: &str,
) -> Result<Option<i64>, CommitError> {
    match conn.query_row(sql, rusqlite::params![book_id, name], |row| row.get(0)) {
        Ok(id) => Ok(Some(id)),
        Err(rusqlite::Error::QueryReturnedNoRows) => Ok(None),
        Err(error) => Err(error.into()),
    }
}

fn create_members(
    conn: &Connection,
    book_id: i64,
    plan: &ImportPlan,
) -> Result<HashMap<String, i64>, CommitError> {
    let mut ids: HashMap<String, i64> = HashMap::new();
    for row in &plan.rows {
        let names: Vec<&str> = match row {
            MappedRow::Expense(entry)
            | MappedRow::Income(entry)
            | MappedRow::Payable(entry)
            | MappedRow::Receivable(entry) => {
                entry.members.iter().map(|m| m.name.as_str()).collect()
            }
            MappedRow::Borrow(entry) => entry.member.iter().map(String::as_str).collect(),
            MappedRow::Transfer(_) => continue,
        };
        for name in names {
            let name = name.trim();
            if name.is_empty() {
                return Err(CommitError::Invalid("成员名为空".to_string()));
            }
            if ids.contains_key(name) {
                continue;
            }
            if let Some(id) = existing_entity_id(
                conn,
                "SELECT id FROM members WHERE book_id = ?1 AND name = ?2 AND deleted = 0
                 ORDER BY id LIMIT 1",
                book_id,
                name,
            )? {
                ids.insert(name.to_string(), id);
                continue;
            }
            conn.execute(
                "INSERT INTO members(book_id, name, is_default, deleted) VALUES (?1, ?2, ?3, 0)",
                rusqlite::params![book_id, name, name == SELF_MEMBER],
            )?;
            ids.insert(name.to_string(), conn.last_insert_rowid());
        }
    }
    Ok(ids)
}

fn create_tags(
    conn: &Connection,
    book_id: i64,
    plan: &ImportPlan,
) -> Result<HashMap<String, i64>, CommitError> {
    let mut ids: HashMap<String, i64> = HashMap::new();
    for row in &plan.rows {
        for tag in row_tags(row) {
            let name = tag.trim();
            if name.is_empty() {
                return Err(CommitError::Invalid("标签名为空".to_string()));
            }
            if ids.contains_key(name) {
                continue;
            }
            if let Some(id) = existing_entity_id(
                conn,
                "SELECT id FROM tags WHERE book_id = ?1 AND name = ?2 AND deleted = 0
                 ORDER BY id LIMIT 1",
                book_id,
                name,
            )? {
                ids.insert(name.to_string(), id);
                continue;
            }
            let id = TagRepo::new(conn).insert(&Tag {
                book_id,
                name: name.to_string(),
                sort: i64::try_from(ids.len()).unwrap_or(i64::MAX),
                ..Default::default()
            })?;
            ids.insert(name.to_string(), id);
        }
    }
    Ok(ids)
}

/// 按 (账本, 标记原文) 建命名关联组；同名标记共用一组，跨表也共用。
fn ensure_links(
    conn: &Connection,
    book_id: i64,
    plan: &ImportPlan,
) -> Result<HashMap<String, i64>, CommitError> {
    let mut ids: HashMap<String, i64> = HashMap::new();
    let repo = DetailLinkRepo::new(conn);
    for row in &plan.rows {
        let Some(name) = row.link_name().map(str::trim) else {
            continue;
        };
        if name.is_empty() || ids.contains_key(name) {
            continue;
        }
        let existing = match conn.query_row(
            "SELECT id FROM detail_links
             WHERE book_id = ?1 AND name = ?2 AND deleted = 0
             ORDER BY id LIMIT 1",
            rusqlite::params![book_id, name],
            |row| row.get::<_, i64>(0),
        ) {
            Ok(id) => Some(id),
            Err(rusqlite::Error::QueryReturnedNoRows) => None,
            Err(error) => return Err(error.into()),
        };
        let id = match existing {
            Some(id) => id,
            None => repo.insert(book_id, name)?,
        };
        ids.insert(name.to_string(), id);
    }
    Ok(ids)
}

/// 一级/二级分类缓存；按 `(detail_type, 组名)` 与 `(detail_type, 组名, 分类名)` 去重。
#[derive(Default)]
struct Catalog {
    groups: HashMap<(i32, String), i64>,
    categories: HashMap<(i32, String, String), i64>,
}

impl Catalog {
    fn ensure_category(
        &mut self,
        conn: &Connection,
        book_id: i64,
        detail_type: i32,
        group_name: &str,
        category_name: &str,
    ) -> Result<(i64, i64), CommitError> {
        let group_name = group_name.trim();
        let category_name = category_name.trim();
        if group_name.is_empty() || category_name.is_empty() {
            return Err(CommitError::Invalid("分类名不能为空".to_string()));
        }
        let repo = CategoryRepo::new(conn);
        let group_key = (detail_type, group_name.to_string());
        let group_id = match self.groups.get(&group_key) {
            Some(id) => *id,
            None => {
                // 复用同名空账本时承接种子里已有的一级分类，避免重复分组。
                let existing = conn.query_row(
                    "SELECT id FROM type_groups
                     WHERE book_id = ?1 AND detail_type = ?2 AND name = ?3 AND deleted = 0
                     ORDER BY id LIMIT 1",
                    rusqlite::params![book_id, i64::from(detail_type), group_name],
                    |row| row.get::<_, i64>(0),
                );
                let id = match existing {
                    Ok(id) => id,
                    Err(rusqlite::Error::QueryReturnedNoRows) => {
                        let sort: i64 = conn.query_row(
                            "SELECT COALESCE(MAX(sort), 0) + 1 FROM type_groups
                             WHERE book_id = ?1 AND detail_type = ?2",
                            rusqlite::params![book_id, i64::from(detail_type)],
                            |row| row.get(0),
                        )?;
                        repo.insert_group(&CategoryGroup {
                            book_id,
                            detail_type,
                            name: group_name.to_string(),
                            sort,
                            ..Default::default()
                        })?
                    }
                    Err(error) => return Err(error.into()),
                };
                self.groups.insert(group_key, id);
                id
            }
        };
        let category_key = (
            detail_type,
            group_name.to_string(),
            category_name.to_string(),
        );
        let category_id = match self.categories.get(&category_key) {
            Some(id) => *id,
            None => {
                let existing = conn.query_row(
                    "SELECT id FROM categories
                     WHERE book_id = ?1 AND detail_type = ?2 AND group_id = ?3 AND name = ?4
                       AND deleted = 0
                     ORDER BY id LIMIT 1",
                    rusqlite::params![book_id, i64::from(detail_type), group_id, category_name],
                    |row| row.get::<_, i64>(0),
                );
                let id = match existing {
                    Ok(id) => id,
                    Err(rusqlite::Error::QueryReturnedNoRows) => {
                        let sort: i64 = conn.query_row(
                            "SELECT COALESCE(MAX(sort), 0) + 1 FROM categories WHERE group_id = ?1",
                            [group_id],
                            |row| row.get(0),
                        )?;
                        repo.insert_category(&Category {
                            book_id,
                            detail_type,
                            group_id,
                            name: category_name.to_string(),
                            sort,
                            ..Default::default()
                        })?
                    }
                    Err(error) => return Err(error.into()),
                };
                self.categories.insert(category_key, id);
                id
            }
        };
        Ok((group_id, category_id))
    }
}

struct NewDetail {
    detail_type: i32,
    time_ms: i64,
    amount_cents: i64,
    group_id: Option<i64>,
    category_id: Option<i64>,
    account_id: Option<i64>,
    target_account_id: Option<i64>,
    preferential_cents: i64,
    refund_account_id: Option<i64>,
    refund_amount_cents: Option<i64>,
    not_include: bool,
    budget_exclude: bool,
    shop_name: Option<String>,
    remark: Option<String>,
    img_json: Option<String>,
    member_amount_json: Option<String>,
    bx_state: i32,
    loan_role: Option<String>,
    is_pre: bool,
    paid: Option<bool>,
    link_id: Option<i64>,
}

struct ExpectedDetail {
    detail_type: i32,
    from_src: i32,
    time_ms: i64,
    amount_cents: i64,
    account_id: Option<i64>,
    target_account_id: Option<i64>,
    category_id: Option<i64>,
    img_json: Option<String>,
    preferential_cents: i64,
    refund_account_id: Option<i64>,
    refund_amount_cents: Option<i64>,
    not_include: bool,
    budget_exclude: bool,
    bx_state: i32,
    is_reimburse: bool,
    loan_role: Option<String>,
    is_pre: bool,
    paid: Option<bool>,
    link_id: Option<i64>,
    import_batch_id: i64,
    import_row_key: String,
}

struct InsertCtx<'a> {
    conn: &'a Connection,
    book_id: i64,
    batch_id: i64,
    account_ids: &'a HashMap<String, i64>,
    member_ids: &'a HashMap<String, i64>,
    link_ids: &'a HashMap<String, i64>,
    catalog: &'a mut Catalog,
    now_ms: i64,
}

impl InsertCtx<'_> {
    fn insert_entry(
        &mut self,
        sheet: SheetKind,
        entry: &EntryRow,
        img_json: Option<String>,
        members: &[MemberShare],
    ) -> Result<(i64, ExpectedDetail), CommitError> {
        let (expected_type, pending) = match sheet {
            SheetKind::Expense => (detail_type::EXPENSE, false),
            SheetKind::Income => (detail_type::INCOME, false),
            SheetKind::Payable => (detail_type::EXPENSE, true),
            SheetKind::Receivable => (detail_type::INCOME, true),
            _ => {
                return Err(CommitError::Invalid(format!(
                    "{}行不能按收支写入",
                    sheet.name()
                )))
            }
        };
        if entry.detail_type != expected_type {
            return Err(CommitError::Invalid(format!(
                "{}第 {} 行类型 {} 与工作表不符",
                sheet.name(),
                entry.source_row,
                entry.detail_type
            )));
        }
        let account = entry.account.trim();
        let account_id = *self
            .account_ids
            .get(account)
            .ok_or_else(|| CommitError::Invalid(format!("账户「{account}」未创建")))?;
        let (group_id, category_id) = self.catalog.ensure_category(
            self.conn,
            self.book_id,
            expected_type,
            &entry.group,
            &entry.category,
        )?;
        let bx_state = reimburse_state(entry.reimbursement);
        let member_amount_json = build_member_json(members, self.member_ids)?;
        let refund_account_id = match entry.refund_account.as_deref().map(str::trim) {
            Some(name) if entry.refund_cents > 0 && !name.is_empty() => Some(
                *self
                    .account_ids
                    .get(name)
                    .ok_or_else(|| CommitError::Invalid(format!("退款账户「{name}」未创建")))?,
            ),
            _ => None,
        };
        let refund_amount_cents = (entry.refund_cents > 0).then_some(entry.refund_cents);
        let new = NewDetail {
            detail_type: expected_type,
            time_ms: entry.time_ms,
            amount_cents: entry.amount_cents,
            group_id: Some(group_id),
            category_id: Some(category_id),
            account_id: Some(account_id),
            target_account_id: None,
            preferential_cents: entry.preferential_cents,
            refund_account_id,
            refund_amount_cents,
            not_include: entry.not_include,
            budget_exclude: entry.budget_exclude,
            shop_name: entry.shop.clone(),
            remark: entry.remark.clone(),
            img_json,
            member_amount_json,
            bx_state,
            loan_role: None,
            is_pre: pending,
            paid: pending.then_some(false),
            link_id: self.link_id(entry.link_name.as_deref()),
        };
        self.insert_detail(sheet, entry.source_row, new)
    }

    /// 借贷行：`detail_type=3`、分类固定「借贷/借贷类别」，对象落成员，金额恒正。
    fn insert_borrow(
        &mut self,
        entry: &BorrowRow,
        img_json: Option<String>,
    ) -> Result<(i64, ExpectedDetail), CommitError> {
        let account = entry.account.trim();
        let account_id = *self
            .account_ids
            .get(account)
            .ok_or_else(|| CommitError::Invalid(format!("借贷账户「{account}」未创建")))?;
        let (group_id, category_id) = self.catalog.ensure_category(
            self.conn,
            self.book_id,
            detail_type::BORROW,
            "借贷",
            &entry.role_name,
        )?;
        let members = borrow_members(entry);
        let member_amount_json = build_member_json(&members, self.member_ids)?;
        let new = NewDetail {
            detail_type: detail_type::BORROW,
            time_ms: entry.time_ms,
            amount_cents: entry.amount_cents,
            group_id: Some(group_id),
            category_id: Some(category_id),
            account_id: Some(account_id),
            target_account_id: None,
            preferential_cents: 0,
            refund_account_id: None,
            refund_amount_cents: None,
            not_include: false,
            budget_exclude: false,
            shop_name: None,
            remark: entry.remark.clone(),
            img_json,
            member_amount_json,
            bx_state: 0,
            loan_role: Some(entry.loan_role.clone()),
            is_pre: false,
            paid: None,
            link_id: self.link_id(entry.link_name.as_deref()),
        };
        self.insert_detail(SheetKind::Borrow, entry.source_row, new)
    }

    /// 收支退款系统子单：支出 `+退款`、收入 `-退款`，挂到父单 `cycle_id`。
    fn insert_refund_child(
        &self,
        parent_id: i64,
        parent_sheet: SheetKind,
        entry: &EntryRow,
    ) -> Result<ExpectedDetail, CommitError> {
        let name = entry
            .refund_account
            .as_deref()
            .map(str::trim)
            .filter(|name| !name.is_empty())
            .ok_or_else(|| {
                CommitError::Invalid(format!(
                    "第 {} 行有退款 {} 分但缺少退款账户",
                    entry.source_row, entry.refund_cents
                ))
            })?;
        let account_id = *self
            .account_ids
            .get(name)
            .ok_or_else(|| CommitError::Invalid(format!("退款账户「{name}」未创建")))?;
        let signed = match entry.detail_type {
            detail_type::INCOME => -entry.refund_cents,
            _ => entry.refund_cents,
        };
        let import_row_key = format!("{}:refund", self.row_key(parent_sheet, entry.source_row));
        let detail = Detail {
            book_id: self.book_id,
            detail_type: detail_type::SYSTEM,
            from_src: source::REFUND,
            time_ms: entry.time_ms,
            amount_cents: signed,
            currency_id: 0,
            currency_rate_x1000: 1000,
            account_id: Some(account_id),
            cycle_id: Some(parent_id),
            last_update_ms: self.now_ms,
            import_batch_id: Some(self.batch_id),
            import_row_key: Some(import_row_key.clone()),
            ..Default::default()
        };
        let id = DetailRepo::new(self.conn).insert(&detail)?;
        DetailRepo::new(self.conn).set_currency_snapshot(id, 100_000_000, "", "identity", false)?;
        Ok(ExpectedDetail {
            detail_type: detail.detail_type,
            from_src: detail.from_src,
            time_ms: detail.time_ms,
            amount_cents: detail.amount_cents,
            account_id: detail.account_id,
            target_account_id: None,
            category_id: None,
            img_json: None,
            preferential_cents: 0,
            refund_account_id: None,
            refund_amount_cents: None,
            not_include: false,
            budget_exclude: false,
            bx_state: 0,
            is_reimburse: false,
            loan_role: None,
            is_pre: false,
            paid: None,
            link_id: None,
            import_batch_id: self.batch_id,
            import_row_key,
        })
    }

    fn link_id(&self, name: Option<&str>) -> Option<i64> {
        let name = name?.trim();
        if name.is_empty() {
            return None;
        }
        self.link_ids.get(name).copied()
    }

    fn row_key(&self, sheet: SheetKind, source_row: usize) -> String {
        format!("xxjz:{}:{}:{source_row}", self.batch_id, sheet.name())
    }

    fn insert_transfer(
        &mut self,
        entry: &TransferRow,
        img_json: Option<String>,
    ) -> Result<(i64, ExpectedDetail), CommitError> {
        let from = entry.from_account.trim();
        let to = entry.to_account.trim();
        let account_id = *self
            .account_ids
            .get(from)
            .ok_or_else(|| CommitError::Invalid(format!("转出账户「{from}」未创建")))?;
        let target_account_id = *self
            .account_ids
            .get(to)
            .ok_or_else(|| CommitError::Invalid(format!("转入账户「{to}」未创建")))?;
        let (group_id, category_id) = match entry.category.as_deref().map(str::trim) {
            Some(name) if !name.is_empty() => {
                let (group_id, category_id) = self.catalog.ensure_category(
                    self.conn,
                    self.book_id,
                    detail_type::TRANSFER,
                    TRANSFER_GROUP,
                    name,
                )?;
                (Some(group_id), Some(category_id))
            }
            _ => (None, None),
        };
        let new = NewDetail {
            detail_type: detail_type::TRANSFER,
            time_ms: entry.time_ms,
            amount_cents: entry.amount_cents,
            group_id,
            category_id,
            account_id: Some(account_id),
            target_account_id: Some(target_account_id),
            preferential_cents: 0,
            refund_account_id: None,
            refund_amount_cents: None,
            not_include: false,
            budget_exclude: false,
            shop_name: None,
            remark: entry.remark.clone(),
            img_json,
            member_amount_json: None,
            bx_state: 0,
            loan_role: None,
            is_pre: false,
            paid: None,
            link_id: self.link_id(entry.link_name.as_deref()),
        };
        self.insert_detail(SheetKind::Transfer, entry.source_row, new)
    }

    fn insert_detail(
        &self,
        sheet: SheetKind,
        source_row: usize,
        new: NewDetail,
    ) -> Result<(i64, ExpectedDetail), CommitError> {
        let import_row_key = self.row_key(sheet, source_row);
        let detail = Detail {
            book_id: self.book_id,
            detail_type: new.detail_type,
            from_src: source::XXJZ_SHEET,
            time_ms: new.time_ms,
            amount_cents: new.amount_cents,
            currency_id: 0,
            currency_rate_x1000: 1000,
            group_id: new.group_id,
            category_id: new.category_id,
            account_id: new.account_id,
            target_account_id: new.target_account_id,
            refund_account_id: new.refund_account_id,
            refund_amount_cents: new.refund_amount_cents,
            not_include: new.not_include,
            budget_exclude: new.budget_exclude,
            shop_name: new.shop_name,
            remark: new.remark,
            img_json: new.img_json.clone(),
            member_amount_json: new.member_amount_json,
            preferential_cents: new.preferential_cents,
            bx_state: new.bx_state,
            is_reimburse: new.bx_state != 0,
            loan_role: new.loan_role,
            is_pre: new.is_pre,
            paid: new.paid,
            link_id: new.link_id,
            last_update_ms: self.now_ms,
            import_batch_id: Some(self.batch_id),
            import_row_key: Some(import_row_key.clone()),
            ..Default::default()
        };
        let id = DetailRepo::new(self.conn).insert(&detail)?;
        DetailRepo::new(self.conn).set_currency_snapshot(id, 100_000_000, "", "identity", false)?;
        let expected = ExpectedDetail {
            detail_type: detail.detail_type,
            from_src: detail.from_src,
            time_ms: detail.time_ms,
            amount_cents: detail.amount_cents,
            account_id: detail.account_id,
            target_account_id: detail.target_account_id,
            category_id: detail.category_id,
            img_json: detail.img_json,
            preferential_cents: detail.preferential_cents,
            refund_account_id: detail.refund_account_id,
            refund_amount_cents: detail.refund_amount_cents,
            not_include: detail.not_include,
            budget_exclude: detail.budget_exclude,
            bx_state: detail.bx_state,
            is_reimburse: detail.is_reimburse,
            loan_role: detail.loan_role,
            is_pre: detail.is_pre,
            paid: detail.paid,
            link_id: detail.link_id,
            import_batch_id: self.batch_id,
            import_row_key,
        };
        Ok((id, expected))
    }
}

fn reimburse_state(state: ReimburseState) -> i32 {
    match state {
        ReimburseState::None => 0,
        ReimburseState::Pending => 1,
        ReimburseState::Done => 2,
    }
}

/// 分摊只在合计等于毛额时落库，否则降级为无分摊。
///
/// 预检已把带退款的分摊回补到毛额；这里是提交层的最后兜底，确保任何来源的
/// 计划都不会因为分摊不变量而让整笔账务导入失败（ADR-0067）。
fn member_shares_or_none(entry: &EntryRow) -> Vec<MemberShare> {
    let total: i64 = entry.members.iter().map(|member| member.amount_cents).sum();
    if !entry.members.is_empty() && total == entry.amount_cents {
        entry.members.clone()
    } else {
        Vec::new()
    }
}

/// 借贷对象落成员：全额一条份额；空对象按无成员导入。
fn borrow_members(entry: &BorrowRow) -> Vec<MemberShare> {
    entry
        .member
        .as_deref()
        .map(str::trim)
        .filter(|name| !name.is_empty())
        .map(|name| {
            vec![MemberShare {
                name: name.to_string(),
                amount_cents: entry.amount_cents,
            }]
        })
        .unwrap_or_default()
}

fn build_member_json(
    members: &[MemberShare],
    member_ids: &HashMap<String, i64>,
) -> Result<Option<String>, CommitError> {
    if members.is_empty() {
        return Ok(None);
    }
    if members.len() == 1 && members[0].name.trim() == SELF_MEMBER {
        return Ok(None);
    }
    let mut out = String::from("{\"data\":[");
    for (index, member) in members.iter().enumerate() {
        let name = member.name.trim();
        let member_id = *member_ids
            .get(name)
            .ok_or_else(|| CommitError::Invalid(format!("成员「{name}」未创建")))?;
        if index > 0 {
            out.push(',');
        }
        out.push_str(&format!(
            "{{\"memberId\":{member_id},\"amount\":{},\"custom\":false}}",
            member.amount_cents
        ));
    }
    out.push_str("]}");
    Ok(Some(out))
}

fn set_member_shares(
    conn: &Connection,
    detail_id: i64,
    members: &[MemberShare],
    member_ids: &HashMap<String, i64>,
) -> Result<(), CommitError> {
    if members.is_empty() {
        return Ok(());
    }
    let mut shares = Vec::with_capacity(members.len());
    for member in members {
        let name = member.name.trim();
        let member_id = *member_ids
            .get(name)
            .ok_or_else(|| CommitError::Invalid(format!("成员「{name}」未创建")))?;
        shares.push(DetailMemberShare {
            detail_id,
            member_id,
            amount_cents: member.amount_cents,
            is_custom: false,
        });
    }
    MemberRepo::new(conn).set_detail_shares(detail_id, &shares)?;
    Ok(())
}

fn link_tags(
    conn: &Connection,
    detail_id: i64,
    tags: &[String],
    tag_ids: &HashMap<String, i64>,
) -> Result<(), CommitError> {
    if tags.is_empty() {
        return Ok(());
    }
    let mut ids = Vec::with_capacity(tags.len());
    let mut seen = HashSet::new();
    for tag in tags {
        let name = tag.trim();
        let id = *tag_ids
            .get(name)
            .ok_or_else(|| CommitError::Invalid(format!("标签「{name}」未创建")))?;
        if seen.insert(id) {
            ids.push(id);
        }
    }
    TagRepo::new(conn).set_detail_tags(detail_id, &ids)?;
    Ok(())
}

fn row_account_names(row: &MappedRow) -> Vec<&str> {
    match row {
        MappedRow::Expense(entry)
        | MappedRow::Income(entry)
        | MappedRow::Payable(entry)
        | MappedRow::Receivable(entry) => {
            let mut names = vec![entry.account.as_str()];
            // 预记行不生成退款子单，退款账户不必提前创建。
            let refundable = !matches!(row, MappedRow::Payable(_) | MappedRow::Receivable(_));
            if refundable && entry.refund_cents > 0 {
                if let Some(name) = entry.refund_account.as_deref().map(str::trim) {
                    if !name.is_empty() && name != entry.account.trim() {
                        names.push(name);
                    }
                }
            }
            names
        }
        MappedRow::Transfer(entry) => {
            vec![entry.from_account.as_str(), entry.to_account.as_str()]
        }
        MappedRow::Borrow(entry) => vec![entry.account.as_str()],
    }
}

fn row_tags(row: &MappedRow) -> &[String] {
    match row {
        MappedRow::Expense(entry)
        | MappedRow::Income(entry)
        | MappedRow::Payable(entry)
        | MappedRow::Receivable(entry) => &entry.tags,
        MappedRow::Transfer(entry) => &entry.tags,
        MappedRow::Borrow(entry) => &entry.tags,
    }
}

fn sum_rows(rows: &[MappedRow]) -> Result<i64, CommitError> {
    let mut sum = 0i64;
    for row in rows {
        sum = sum
            .checked_add(row.amount_cents())
            .ok_or_else(|| CommitError::Invalid("金额合计溢出".to_string()))?;
    }
    Ok(sum)
}

const EXPECTED_COLUMNS: &str =
    "detail_type, from_src, time_ms, amount_cents, account_id, target_account_id,
     category_id, img_json, preferential_cents, refund_account_id,
     refund_amount_cents, not_include, budget_exclude, bx_state, is_reimburse,
     loan_role, is_pre, paid, link_id, import_batch_id, import_row_key";

fn read_expected(row: &rusqlite::Row<'_>) -> rusqlite::Result<ExpectedDetail> {
    Ok(ExpectedDetail {
        detail_type: row.get(0)?,
        from_src: row.get(1)?,
        time_ms: row.get(2)?,
        amount_cents: row.get(3)?,
        account_id: row.get(4)?,
        target_account_id: row.get(5)?,
        category_id: row.get(6)?,
        img_json: row.get(7)?,
        preferential_cents: row.get(8)?,
        refund_account_id: row.get(9)?,
        refund_amount_cents: row.get(10)?,
        not_include: row.get(11)?,
        budget_exclude: row.get(12)?,
        bx_state: row.get(13)?,
        is_reimburse: row.get(14)?,
        loan_role: row.get(15)?,
        is_pre: row.get(16)?,
        paid: row.get(17)?,
        link_id: row.get(18)?,
        import_batch_id: row.get(19)?,
        import_row_key: row.get(20)?,
    })
}

fn same_detail(got: &ExpectedDetail, want: &ExpectedDetail) -> bool {
    got.detail_type == want.detail_type
        && got.from_src == want.from_src
        && got.time_ms == want.time_ms
        && got.amount_cents == want.amount_cents
        && got.account_id == want.account_id
        && got.target_account_id == want.target_account_id
        && got.category_id == want.category_id
        && got.img_json == want.img_json
        && got.preferential_cents == want.preferential_cents
        && got.refund_account_id == want.refund_account_id
        && got.refund_amount_cents == want.refund_amount_cents
        && got.not_include == want.not_include
        && got.budget_exclude == want.budget_exclude
        && got.bx_state == want.bx_state
        && got.is_reimburse == want.is_reimburse
        && got.loan_role == want.loan_role
        && got.is_pre == want.is_pre
        && got.paid == want.paid
        && got.link_id == want.link_id
        && got.import_batch_id == want.import_batch_id
        && got.import_row_key == want.import_row_key
}

/// 源行逐行对账：退款子单（`:refund`）不参与，单独走 [`verify_refund_children`]。
fn verify_rows(
    conn: &Connection,
    book_id: i64,
    batch_id: i64,
    expected: &[ExpectedDetail],
) -> Result<(), CommitError> {
    let sql = format!(
        "SELECT {EXPECTED_COLUMNS}
         FROM details
         WHERE book_id = ?1 AND import_batch_id = ?2 AND deleted = 0
           AND (import_row_key IS NULL OR import_row_key NOT LIKE '%:refund')
         ORDER BY id"
    );
    let mut stmt = conn.prepare(&sql)?;
    let mut rows = stmt.query(rusqlite::params![book_id, batch_id])?;
    let mut index = 0usize;
    while let Some(row) = rows.next()? {
        let want = expected
            .get(index)
            .ok_or_else(|| CommitError::Invalid("逐行对账：库内明细多于源行".to_string()))?;
        let got = read_expected(row)?;
        if !same_detail(&got, want) {
            return Err(CommitError::Invalid(format!(
                "逐行对账失败：第 {index} 条明细与源行不一致"
            )));
        }
        index += 1;
    }
    if index != expected.len() {
        return Err(CommitError::Invalid(format!(
            "逐行对账失败：库内 {} 条，源 {} 条",
            index,
            expected.len()
        )));
    }
    Ok(())
}

/// 退款子单逐行对账：按 `from_src=5 AND detail_type=4` 单独读回比对。
fn verify_refund_children(
    conn: &Connection,
    book_id: i64,
    batch_id: i64,
    expected: &[ExpectedDetail],
) -> Result<(), CommitError> {
    let sql = format!(
        "SELECT {EXPECTED_COLUMNS}
         FROM details
         WHERE book_id = ?1 AND import_batch_id = ?2 AND deleted = 0
           AND from_src = ?3 AND detail_type = ?4
         ORDER BY id"
    );
    let mut stmt = conn.prepare(&sql)?;
    let mut rows = stmt.query(rusqlite::params![
        book_id,
        batch_id,
        source::REFUND,
        detail_type::SYSTEM
    ])?;
    let mut index = 0usize;
    while let Some(row) = rows.next()? {
        let want = expected
            .get(index)
            .ok_or_else(|| CommitError::Invalid("退款子单对账：库内子单多于源退款".to_string()))?;
        let got = read_expected(row)?;
        if !same_detail(&got, want) {
            return Err(CommitError::Invalid(format!(
                "退款子单对账失败：第 {index} 条子单与源退款不一致"
            )));
        }
        index += 1;
    }
    if index != expected.len() {
        return Err(CommitError::Invalid(format!(
            "退款子单对账失败：库内 {} 条，源 {} 条",
            index,
            expected.len()
        )));
    }
    Ok(())
}

fn verify_account_totals(
    conn: &Connection,
    book_id: i64,
    batch_id: i64,
    rows: &[MappedRow],
) -> Result<(), CommitError> {
    let mut expected: BTreeMap<String, (usize, i64)> = BTreeMap::new();
    for row in rows {
        match row {
            MappedRow::Expense(entry) | MappedRow::Income(entry) => {
                add_total(&mut expected, entry.account.trim(), entry.amount_cents)?;
                // 退款子单走退款账户，支出 +退款、收入 −退款。
                if entry.refund_cents > 0 {
                    if let Some(name) = entry.refund_account.as_deref().map(str::trim) {
                        if !name.is_empty() {
                            let signed = if entry.detail_type == detail_type::INCOME {
                                -entry.refund_cents
                            } else {
                                entry.refund_cents
                            };
                            add_total(&mut expected, name, signed)?;
                        }
                    }
                }
            }
            MappedRow::Payable(entry) | MappedRow::Receivable(entry) => {
                add_total(&mut expected, entry.account.trim(), entry.amount_cents)?;
            }
            MappedRow::Transfer(entry) => {
                add_total(&mut expected, entry.from_account.trim(), entry.amount_cents)?;
                add_total(&mut expected, entry.to_account.trim(), entry.amount_cents)?;
            }
            MappedRow::Borrow(entry) => {
                add_total(&mut expected, entry.account.trim(), entry.amount_cents)?;
            }
        }
    }

    let mut names: HashMap<i64, String> = HashMap::new();
    {
        let mut stmt = conn.prepare("SELECT id, name FROM accounts WHERE book_id = ?1")?;
        let mut rows = stmt.query([book_id])?;
        while let Some(row) = rows.next()? {
            names.insert(row.get(0)?, row.get(1)?);
        }
    }

    let mut actual: BTreeMap<String, (usize, i64)> = BTreeMap::new();
    {
        let mut stmt = conn.prepare(
            "SELECT detail_type, amount_cents, account_id, target_account_id
             FROM details
             WHERE book_id = ?1 AND import_batch_id = ?2 AND deleted = 0",
        )?;
        let mut rows = stmt.query(rusqlite::params![book_id, batch_id])?;
        while let Some(row) = rows.next()? {
            let kind: i32 = row.get(0)?;
            let amount: i64 = row.get(1)?;
            let account: Option<i64> = row.get(2)?;
            let target: Option<i64> = row.get(3)?;
            match kind {
                detail_type::EXPENSE
                | detail_type::INCOME
                | detail_type::BORROW
                | detail_type::SYSTEM => {
                    let account = account.ok_or_else(|| {
                        CommitError::Invalid("逐账户对账：明细缺少账户".to_string())
                    })?;
                    add_total_by_id(&mut actual, &names, account, amount)?;
                }
                detail_type::TRANSFER => {
                    let account = account.ok_or_else(|| {
                        CommitError::Invalid("逐账户对账：转账缺少转出账户".to_string())
                    })?;
                    let target = target.ok_or_else(|| {
                        CommitError::Invalid("逐账户对账：转账缺少转入账户".to_string())
                    })?;
                    add_total_by_id(&mut actual, &names, account, amount)?;
                    add_total_by_id(&mut actual, &names, target, amount)?;
                }
                _ => {}
            }
        }
    }

    if expected.len() != actual.len() {
        return Err(CommitError::Invalid(format!(
            "逐账户对账失败：源 {} 个账户，库内 {} 个",
            expected.len(),
            actual.len()
        )));
    }
    for (name, (count, total)) in &expected {
        match actual.get(name) {
            Some((actual_count, actual_total))
                if actual_count == count && actual_total == total => {}
            Some((actual_count, actual_total)) => {
                return Err(CommitError::Invalid(format!(
                    "逐账户对账失败：账户「{name}」源 {count} 条/{total} 分，库内 {actual_count} 条/{actual_total} 分"
                )))
            }
            None => {
                return Err(CommitError::Invalid(format!(
                    "逐账户对账失败：库内缺少账户「{name}」"
                )))
            }
        }
    }
    Ok(())
}

fn add_total(
    map: &mut BTreeMap<String, (usize, i64)>,
    name: &str,
    amount: i64,
) -> Result<(), CommitError> {
    let entry = map.entry(name.to_string()).or_insert((0, 0));
    entry.0 += 1;
    entry.1 = entry
        .1
        .checked_add(amount)
        .ok_or_else(|| CommitError::Invalid("逐账户金额合计溢出".to_string()))?;
    Ok(())
}

fn add_total_by_id(
    map: &mut BTreeMap<String, (usize, i64)>,
    names: &HashMap<i64, String>,
    account_id: i64,
    amount: i64,
) -> Result<(), CommitError> {
    let name = names
        .get(&account_id)
        .ok_or_else(|| CommitError::Invalid(format!("账户 {account_id} 不存在")))?;
    add_total(map, name, amount)
}

fn verify_totals(
    conn: &Connection,
    book_id: i64,
    batch_id: i64,
    rows: &[MappedRow],
    expected_sum: i64,
) -> Result<(), CommitError> {
    let expected_count =
        i64::try_from(rows.len()).map_err(|_| CommitError::Invalid("行数超出范围".to_string()))?;
    let (actual_count, actual_sum): (i64, i64) = conn.query_row(
        "SELECT COUNT(*), COALESCE(SUM(amount_cents), 0)
         FROM details
         WHERE book_id = ?1 AND import_batch_id = ?2 AND deleted = 0
           AND (import_row_key IS NULL OR import_row_key NOT LIKE '%:refund')",
        rusqlite::params![book_id, batch_id],
        |row| Ok((row.get(0)?, row.get(1)?)),
    )?;
    if actual_count != expected_count || actual_sum != expected_sum {
        return Err(CommitError::Invalid(format!(
            "源行合计对账失败：源 {expected_count} 条/{expected_sum} 分，库内 {actual_count} 条/{actual_sum} 分"
        )));
    }

    // 退款子单单独对账：条数与带符号合计都必须与源行退款一致。
    let mut child_count = 0i64;
    let mut child_sum = 0i64;
    for row in rows {
        let entry = match row {
            MappedRow::Expense(entry) | MappedRow::Income(entry) => entry,
            _ => continue,
        };
        if entry.refund_cents > 0 {
            child_count += 1;
            let signed = if entry.detail_type == detail_type::INCOME {
                -entry.refund_cents
            } else {
                entry.refund_cents
            };
            child_sum = child_sum
                .checked_add(signed)
                .ok_or_else(|| CommitError::Invalid("退款子单合计溢出".to_string()))?;
        }
    }
    let (actual_children, actual_child_sum): (i64, i64) = conn.query_row(
        "SELECT COUNT(*), COALESCE(SUM(amount_cents), 0)
         FROM details
         WHERE book_id = ?1 AND import_batch_id = ?2 AND deleted = 0
           AND from_src = ?3 AND detail_type = ?4",
        rusqlite::params![book_id, batch_id, source::REFUND, detail_type::SYSTEM],
        |row| Ok((row.get(0)?, row.get(1)?)),
    )?;
    if actual_children != child_count || actual_child_sum != child_sum {
        return Err(CommitError::Invalid(format!(
            "退款子单对账失败：源 {child_count} 条/{child_sum} 分，库内 {actual_children} 条/{actual_child_sum} 分"
        )));
    }
    Ok(())
}

fn batch_fp_key(batch_id: i64) -> String {
    format!("xxjz_batch_fp:{batch_id}")
}

fn batch_sum_key(batch_id: i64) -> String {
    format!("xxjz_batch_sum:{batch_id}")
}

fn batch_gen_key(batch_id: i64) -> String {
    format!("xxjz_batch_gen:{batch_id}")
}

/// 源文件 SHA-256（十六进制）：预检/提交共用同一指纹，供批次与重复识别。
pub fn source_fingerprint(bytes: &[u8]) -> String {
    sha256_hex(bytes)
}

fn sha256_hex(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    let mut out = String::with_capacity(64);
    for byte in digest {
        out.push_str(&format!("{byte:02x}"));
    }
    out
}

/// 照片写入器：记录本批新写入的文件，失败时只清理这些文件。
struct PhotoBatch {
    root: PathBuf,
    /// 预检冻结的代；`Some` 时不再重读 `CURRENT`，直接写入该代。
    forced_generation: Option<String>,
    generation: Option<String>,
    dir: Option<PathBuf>,
    created: Vec<PathBuf>,
    created_dirs: Vec<PathBuf>,
    copied: usize,
    reused: usize,
    renamed: usize,
}

enum Placement {
    Copied,
    Reused,
    Renamed,
}

impl PhotoBatch {
    fn new(root: PathBuf) -> Self {
        Self {
            root,
            forced_generation: None,
            generation: None,
            dir: None,
            created: Vec::new(),
            created_dirs: Vec::new(),
            copied: 0,
            reused: 0,
            renamed: 0,
        }
    }

    /// 开始写入下一本账本：目录缓存失效，已建目录仍保留在清理列表。
    fn begin_book(&mut self) {
        self.dir = None;
    }

    fn ensure_dir(&mut self, book_id: i64) -> Result<(), CommitError> {
        if self.dir.is_some() {
            return Ok(());
        }
        let (generation, photos_dir) = match self.forced_generation.clone() {
            Some(generation) => {
                if !valid_generation(&generation) {
                    return Err(CommitError::Image(format!(
                        "照片代名「{generation}」不是 gen-*"
                    )));
                }
                let photos_dir = self.root.join(&generation).join("photos");
                fs::create_dir_all(&photos_dir)?;
                (generation, photos_dir)
            }
            None => current_generation(&self.root)?,
        };
        let book_dir = photos_dir.join(format!("book_{book_id}"));
        if book_dir.exists() {
            let mut entries = fs::read_dir(&book_dir)?;
            if entries.next().is_some() {
                return Err(CommitError::Image(format!(
                    "照片目录 {} 已存在且非空，拒绝覆盖",
                    book_dir.display()
                )));
            }
        } else {
            fs::create_dir_all(&book_dir)?;
            self.created_dirs.push(book_dir.clone());
        }
        self.generation = Some(generation);
        self.dir = Some(book_dir);
        Ok(())
    }

    fn place(
        &mut self,
        book_id: i64,
        desired: &str,
        bytes: &[u8],
    ) -> Result<(String, Placement), CommitError> {
        self.ensure_dir(book_id)?;
        let dir = self
            .dir
            .as_ref()
            .ok_or_else(|| CommitError::Invalid("照片目录未初始化".to_string()))?;
        let mut candidate = desired.to_string();
        let mut collided = false;
        for attempt in 0..MAX_PHOTO_SUFFIX {
            let path = dir.join(&candidate);
            match fs::read(&path) {
                Ok(existing) => {
                    if existing == bytes {
                        self.reused += 1;
                        return Ok((candidate, Placement::Reused));
                    }
                    collided = true;
                    candidate = with_suffix(desired, attempt + 2);
                }
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                    if let Err(write_error) = fs::write(&path, bytes) {
                        let _ = fs::remove_file(&path);
                        return Err(CommitError::Io(write_error));
                    }
                    self.created.push(path);
                    if collided {
                        self.renamed += 1;
                        return Ok((candidate, Placement::Renamed));
                    }
                    self.copied += 1;
                    return Ok((candidate, Placement::Copied));
                }
                Err(error) => return Err(CommitError::Storage(error.into())),
            }
        }
        Err(CommitError::Image(
            "同名照片过多，无法生成新文件名".to_string(),
        ))
    }

    fn cleanup(&self) {
        for path in self.created.iter().rev() {
            let _ = fs::remove_file(path);
        }
        for dir in self.created_dirs.iter().rev() {
            let _ = fs::remove_dir(dir);
        }
    }
}

fn current_generation(photo_root: &Path) -> Result<(String, PathBuf), CommitError> {
    let generation = read_current_generation(photo_root)?;
    let photos_dir = photo_root.join(&generation).join("photos");
    fs::create_dir_all(&photos_dir)?;
    Ok((generation, photos_dir))
}

fn read_current_generation(photo_root: &Path) -> Result<String, CommitError> {
    let path = photo_root.join("CURRENT");
    let text = fs::read_to_string(&path)
        .map_err(|error| CommitError::Image(format!("读取 {} 失败: {error}", path.display())))?;
    let generation = text.trim();
    if !valid_generation(generation) {
        return Err(CommitError::Image(format!(
            "照片代名「{generation}」不是 gen-*"
        )));
    }
    Ok(generation.to_string())
}

fn valid_generation(name: &str) -> bool {
    let Some(rest) = name.strip_prefix("gen-") else {
        return false;
    };
    !rest.is_empty()
        && rest
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
}

fn resolve_row_images(
    index: &mut Option<ImageIndex<'_>>,
    photos: &mut PhotoBatch,
    placed: &mut HashMap<String, String>,
    book_id: i64,
    batch_id: i64,
    images: &[String],
    missing_refs: &mut usize,
) -> Result<Option<String>, CommitError> {
    if images.is_empty() {
        return Ok(None);
    }
    let mut found: Vec<(String, [u8; 32])> = Vec::new();
    let mut row_missing = false;
    for name in images {
        validate_basename(name).map_err(CommitError::Image)?;
        let Some(index) = index.as_mut() else {
            *missing_refs += 1;
            row_missing = true;
            continue;
        };
        match index.resolve(name).map_err(CommitError::Image)? {
            ResolveOutcome::Found(hash) => found.push((name.clone(), hash)),
            ResolveOutcome::Missing => {
                *missing_refs += 1;
                row_missing = true;
            }
            ResolveOutcome::Conflict => {
                // 同名不同内容无法判定归属：该行按缺图处理，账务仍照常写入。
                *missing_refs += 1;
                row_missing = true;
            }
        }
    }
    if row_missing {
        return Ok(None);
    }
    let mut keys = Vec::with_capacity(found.len());
    for (name, hash) in found {
        if let Some(key) = placed.get(&name) {
            keys.push(key.clone());
            continue;
        }
        let bytes = index
            .as_mut()
            .ok_or_else(|| CommitError::Image("图片包未打开".to_string()))?
            .read_entry(&name)
            .map_err(CommitError::Image)?
            .ok_or_else(|| CommitError::Image(format!("图片「{name}」在 ZIP 中缺失")))?;
        let sha8: String = hash[..4].iter().map(|byte| format!("{byte:02x}")).collect();
        let desired = target_photo_name(batch_id, &sha8, &name);
        let (file_name, _) = photos.place(book_id, &desired, &bytes)?;
        let key = format!("book_{book_id}/{file_name}");
        placed.insert(name, key.clone());
        keys.push(key);
    }
    Ok(Some(img_json(&keys)))
}

fn img_json(keys: &[String]) -> String {
    let mut out = String::from("{\"s\":[");
    for (index, key) in keys.iter().enumerate() {
        if index > 0 {
            out.push(',');
        }
        out.push('"');
        out.push_str(&json_escape(key));
        out.push('"');
    }
    out.push_str("]}");
    out
}

fn json_escape(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for ch in text.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            ch if (ch as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", ch as u32)),
            ch => out.push(ch),
        }
    }
    out
}

fn target_photo_name(batch_id: i64, sha8: &str, basename: &str) -> String {
    let prefix = format!("xxjz_{batch_id}_{sha8}_");
    let candidate = format!("{prefix}{basename}");
    if candidate.len() <= MAX_PHOTO_NAME_BYTES {
        return candidate;
    }
    let (stem, extension) = split_extension(basename);
    let budget = MAX_PHOTO_NAME_BYTES.saturating_sub(prefix.len() + extension.len());
    let stem = truncate_bytes(stem, budget);
    format!("{prefix}{stem}{extension}")
}

fn split_extension(name: &str) -> (&str, &str) {
    match name.rsplit_once('.') {
        Some((stem, extension)) if !stem.is_empty() && !extension.is_empty() => {
            (stem, &name[stem.len()..])
        }
        _ => (name, ""),
    }
}

fn truncate_bytes(text: &str, max: usize) -> &str {
    if text.len() <= max {
        return text;
    }
    let mut end = max;
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    &text[..end]
}

fn with_suffix(name: &str, suffix: usize) -> String {
    match name.rsplit_once('.') {
        Some((stem, extension)) if !stem.is_empty() && !extension.is_empty() => {
            format!("{stem}_{suffix}.{extension}")
        }
        _ => format!("{name}_{suffix}"),
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use std::io::Write;
    use std::sync::atomic::{AtomicUsize, Ordering};

    use super::*;
    use crate::repo::AccountRepo;
    use crate::testutil::seeded_conn;
    use crate::xxjz_import::model::ImportSummary;

    struct TempRoot(PathBuf);

    impl TempRoot {
        fn new(tag: &str) -> Self {
            static SEQ: AtomicUsize = AtomicUsize::new(0);
            let root = std::env::temp_dir().join(format!(
                "rstar-xxjz-{}-{}-{tag}",
                std::process::id(),
                SEQ.fetch_add(1, Ordering::Relaxed)
            ));
            let _ = fs::remove_dir_all(&root);
            fs::create_dir_all(root.join("gen-test").join("photos")).unwrap();
            fs::write(root.join("CURRENT"), "gen-test\n").unwrap();
            Self(root)
        }

        fn path(&self) -> &Path {
            &self.0
        }

        fn book_dir(&self, book_id: i64) -> PathBuf {
            self.0
                .join("gen-test")
                .join("photos")
                .join(format!("book_{book_id}"))
        }
    }

    impl Drop for TempRoot {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn options(root: &TempRoot) -> CommitOptions {
        CommitOptions {
            photo_root: root.path().to_path_buf(),
            source_file_name: "合成.xls".to_string(),
            source_fingerprint: "fp-test".to_string(),
            source: SOURCE_XLS.to_string(),
            now_ms: 1_767_225_600_000,
            expected_photo_generation: None,
        }
    }

    fn entry(book: &str, account: &str, amount: i64, source_row: usize) -> EntryRow {
        EntryRow {
            detail_type: detail_type::EXPENSE,
            source_row,
            book: book.to_string(),
            time_ms: 1_767_225_600_000 + i64::try_from(source_row).unwrap(),
            amount_cents: amount,
            group: "餐饮".to_string(),
            category: "午餐".to_string(),
            account: account.to_string(),
            currency: "人民币".to_string(),
            preferential_cents: 0,
            refund_cents: 0,
            refund_account: None,
            not_include: false,
            budget_exclude: false,
            shop: None,
            remark: Some("合成备注".to_string()),
            tags: vec!["测试标签".to_string()],
            members: vec![MemberShare {
                name: "自己".to_string(),
                amount_cents: amount,
            }],
            reimbursement: ReimburseState::None,
            images: Vec::new(),
            link_name: None,
        }
    }

    fn plan(book: &str, rows: Vec<MappedRow>) -> ImportPlan {
        ImportPlan {
            book_name: book.to_string(),
            rows,
            summary: ImportSummary::default(),
            ..Default::default()
        }
    }

    fn zip_bytes(entries: &[(&str, &[u8])]) -> Vec<u8> {
        let mut buffer = std::io::Cursor::new(Vec::new());
        {
            let mut writer = zip::ZipWriter::new(&mut buffer);
            for (name, bytes) in entries {
                let opts = zip::write::SimpleFileOptions::default()
                    .compression_method(zip::CompressionMethod::Stored);
                writer.start_file(*name, opts).unwrap();
                writer.write_all(bytes).unwrap();
            }
            writer.finish().unwrap();
        }
        buffer.into_inner()
    }

    fn count(conn: &Connection, sql: &str, params: &[&dyn rusqlite::ToSql]) -> i64 {
        conn.query_row(sql, params, |row| row.get(0)).unwrap()
    }

    #[test]
    fn commit_workbook_imports_each_book_in_one_transaction() {
        let conn = seeded_conn();
        let root = TempRoot::new("multi-book");
        let workbook = WorkbookPlan {
            books: vec![
                plan(
                    "账本甲",
                    vec![MappedRow::Expense(entry("账本甲", "现金", 100, 2))],
                ),
                plan(
                    "账本乙",
                    vec![MappedRow::Expense(entry("账本乙", "银行卡", 200, 2))],
                ),
            ],
            ..Default::default()
        };
        let report = commit_workbook(&conn, &workbook, None, &options(&root)).unwrap();
        assert_eq!(report.imported, 2);
        assert_eq!(report.amount_sum_cents, 300);
        assert_eq!(
            count(&conn, "SELECT COUNT(*) FROM books WHERE deleted = 0", &[]),
            3
        );
        assert_eq!(count(&conn, "SELECT COUNT(*) FROM details", &[]), 2);
        assert_eq!(
            count(
                &conn,
                "SELECT COUNT(*) FROM books WHERE name IN ('账本甲', '账本乙')",
                &[],
            ),
            2
        );
    }

    #[test]
    fn refunded_split_commits_with_gross_shares_and_keeps_amounts() {
        let conn = seeded_conn();
        let root = TempRoot::new("refund-gross");
        let mut row = entry("退款分摊", "现金", 45_692, 2);
        row.refund_cents = 22_918;
        row.refund_account = Some("现金".to_string());
        row.members = vec![
            MemberShare {
                name: "自己".to_string(),
                amount_cents: 37_918,
            },
            MemberShare {
                name: "家人".to_string(),
                amount_cents: 7_774,
            },
        ];
        let report = commit_plan(
            &conn,
            &plan("退款分摊", vec![MappedRow::Expense(row)]),
            None,
            &options(&root),
        )
        .unwrap();
        assert_eq!(report.imported, 1);
        let (amount, refund, member_json): (i64, i64, Option<String>) = conn
            .query_row(
                "SELECT amount_cents, COALESCE(refund_amount_cents, 0), member_amount_json
                 FROM details WHERE book_id = ?1",
                [report.book_id],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
            )
            .unwrap();
        assert_eq!((amount, refund), (45_692, 22_918));
        assert!(member_json.is_some());
        let shares: i64 = conn
            .query_row(
                "SELECT COALESCE(SUM(amount_cents), 0) FROM detail_members",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(shares, 45_692);
    }

    #[test]
    fn mismatched_member_shares_degrade_to_none_instead_of_failing_import() {
        let conn = seeded_conn();
        let root = TempRoot::new("refund-degrade");
        let mut row = entry("降级分摊", "现金", 45_692, 2);
        row.refund_cents = 22_918;
        row.refund_account = Some("现金".to_string());
        // 未经过预检回补的净额分摊：提交层必须降级为无分摊，而不是整笔失败。
        row.members = vec![MemberShare {
            name: "自己".to_string(),
            amount_cents: 22_774,
        }];
        let report = commit_plan(
            &conn,
            &plan("降级分摊", vec![MappedRow::Expense(row)]),
            None,
            &options(&root),
        )
        .unwrap();
        assert_eq!(report.imported, 1);
        let (amount, refund): (i64, i64) = conn
            .query_row(
                "SELECT amount_cents, COALESCE(refund_amount_cents, 0) FROM details WHERE book_id = ?1",
                [report.book_id],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .unwrap();
        assert_eq!((amount, refund), (45_692, 22_918));
        assert_eq!(
            count(&conn, "SELECT COUNT(*) FROM detail_members", &[]),
            0,
            "不合毛额的分摊必须降级为空"
        );
    }

    #[test]
    fn preflight_then_commit_repairs_refunded_split_end_to_end() {
        use crate::xxjz_import::preflight::{build_workbook_plan_with_options, PreflightOptions};
        use crate::xxjz_import::{Cell, Sheet};

        let header = [
            "账本",
            "支出日期",
            "支出大类",
            "支出小类",
            "支出金额",
            "支出账户",
            "币种",
            "角色",
            "退款",
            "退款账户",
        ];
        let header_row: Vec<Cell> = header
            .iter()
            .map(|name| Cell::Text((*name).to_string()))
            .collect();
        let data_row = vec![
            Cell::Text("日常账本".to_string()),
            Cell::Text("2026-12-11 11:26:33".to_string()),
            Cell::Text("餐饮".to_string()),
            Cell::Text("午餐".to_string()),
            Cell::Number(456.92),
            Cell::Text("现金".to_string()),
            Cell::Text("人民币".to_string()),
            Cell::Text("自己：150.00，家人：77.74".to_string()),
            Cell::Number(229.18),
            Cell::Text("现金".to_string()),
        ];
        let sheet = Sheet {
            name: "支出".to_string(),
            rows: vec![header_row, data_row],
        };
        let workbook = build_workbook_plan_with_options(
            &[sheet],
            None,
            PreflightOptions {
                allow_missing_images: true,
            },
        )
        .unwrap();
        assert!(
            workbook.warnings.iter().any(|w| w.contains("回补至自己")),
            "{:?}",
            workbook.warnings
        );

        let conn = seeded_conn();
        let root = TempRoot::new("e2e-refund");
        let report = commit_workbook(&conn, &workbook, None, &options(&root)).unwrap();
        assert_eq!(report.imported, 1);
        assert_eq!(report.amount_sum_cents, 45_692);
        let (amount, refund, member_json): (i64, i64, Option<String>) = conn
            .query_row(
                "SELECT amount_cents, COALESCE(refund_amount_cents, 0), member_amount_json
                 FROM details WHERE import_batch_id = ?1",
                [report.batch_id],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
            )
            .unwrap();
        assert_eq!((amount, refund), (45_692, 22_918));
        assert!(member_json.is_some());
        let shares: i64 = conn
            .query_row(
                "SELECT COALESCE(SUM(amount_cents), 0) FROM detail_members",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(shares, 45_692);
    }

    #[test]
    fn duplicate_book_name_gets_suffix_and_hint() {
        let conn = seeded_conn();
        let existing_id = BookRepo::new(&conn)
            .insert(&Book {
                name: "重名账本".to_string(),
                ..Default::default()
            })
            .unwrap();
        DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: existing_id,
                time_ms: 1,
                amount_cents: 100,
                currency_rate_x1000: 1000,
                ..Default::default()
            })
            .unwrap();
        let root = TempRoot::new("dup");
        let report = commit_plan(
            &conn,
            &plan(
                "重名账本",
                vec![MappedRow::Expense(entry("重名账本", "现金", 846, 2))],
            ),
            None,
            &options(&root),
        )
        .unwrap();
        assert_eq!(report.book_name, "重名账本 (2)");
        assert_eq!(report.requested_book_name, "重名账本");
        assert!(report.same_name_existing);
        assert!(report.name_adjusted);
        assert_eq!(report.imported, 1);
        let books = BookRepo::new(&conn).list_all().unwrap();
        assert!(books.iter().any(|book| book.name == "重名账本"));
        assert!(books.iter().any(|book| book.name == "重名账本 (2)"));
    }

    #[test]
    fn duplicate_book_name_skips_taken_suffixes() {
        let conn = seeded_conn();
        for name in ["重名账本", "重名账本 (2)"] {
            let id = BookRepo::new(&conn)
                .insert(&Book {
                    name: name.to_string(),
                    ..Default::default()
                })
                .unwrap();
            DetailRepo::new(&conn)
                .insert(&Detail {
                    book_id: id,
                    time_ms: 1,
                    amount_cents: 100,
                    currency_rate_x1000: 1000,
                    ..Default::default()
                })
                .unwrap();
        }
        let root = TempRoot::new("dup3");
        let report = commit_plan(
            &conn,
            &plan(
                "重名账本",
                vec![MappedRow::Expense(entry("重名账本", "现金", 100, 2))],
            ),
            None,
            &options(&root),
        )
        .unwrap();
        assert_eq!(report.book_name, "重名账本 (3)");
    }

    #[test]
    fn empty_same_name_book_is_reused() {
        let conn = seeded_conn();
        let root = TempRoot::new("reuse-empty");
        let report = commit_plan(
            &conn,
            &plan(
                "日常账本",
                vec![MappedRow::Expense(entry("日常账本", "现金", 846, 2))],
            ),
            None,
            &options(&root),
        )
        .unwrap();
        assert_eq!(report.book_id, 1);
        assert_eq!(report.book_name, "日常账本");
        assert_eq!(report.requested_book_name, "日常账本");
        assert!(report.same_name_existing);
        assert!(!report.name_adjusted);
        assert_eq!(report.imported, 1);
        assert_eq!(
            count(
                &conn,
                "SELECT COUNT(*) FROM books WHERE name = '日常账本'",
                &[]
            ),
            1
        );
        assert_eq!(
            count(
                &conn,
                "SELECT COUNT(*) FROM details WHERE book_id = ?1",
                &[&report.book_id],
            ),
            1
        );
    }

    #[test]
    fn reuse_failure_falls_back_to_suffix() {
        let conn = seeded_conn();
        let empty_id = BookRepo::new(&conn)
            .insert(&Book {
                name: "复用失败".to_string(),
                ..Default::default()
            })
            .unwrap();
        let target = choose_book_target(&conn, "复用失败", Some(empty_id)).unwrap();
        assert_eq!(target.book_name, "复用失败 (2)");
        assert_eq!(target.book_id, None);
        assert!(target.same_name_existing);
    }

    #[test]
    fn undo_reused_seed_book_restores_startup_baseline() {
        let conn = seeded_conn();
        let root = TempRoot::new("reuse-undo");
        let report = commit_plan(
            &conn,
            &plan(
                "日常账本",
                vec![MappedRow::Expense(entry("日常账本", "现金", 846, 2))],
            ),
            None,
            &options(&root),
        )
        .unwrap();
        assert_eq!(report.book_id, 1);
        undo_xxjz_sheet_import(&conn, report.book_id, report.batch_id, root.path()).unwrap();
        assert_eq!(
            count(&conn, "SELECT COUNT(*) FROM books WHERE deleted = 0", &[]),
            1
        );
        assert_eq!(
            count(
                &conn,
                "SELECT COUNT(*) FROM books WHERE id = 1 AND name = '日常账本' AND deleted = 0",
                &[],
            ),
            1
        );
        assert_eq!(count(&conn, "SELECT COUNT(*) FROM details", &[]), 0);
        assert_eq!(count(&conn, "SELECT COUNT(*) FROM import_batches", &[]), 0);
    }

    #[test]
    fn changed_photo_generation_is_rejected_before_write() {
        let conn = seeded_conn();
        let root = TempRoot::new("gen-mismatch");
        let mut opts = options(&root);
        opts.expected_photo_generation = Some("gen-other".to_string());
        let outcome = commit_plan(
            &conn,
            &plan(
                "代变账本",
                vec![MappedRow::Expense(entry("代变账本", "现金", 100, 2))],
            ),
            None,
            &opts,
        );
        assert!(outcome.is_err());
        assert_eq!(
            count(
                &conn,
                "SELECT COUNT(*) FROM books WHERE name = '代变账本'",
                &[]
            ),
            0
        );

        let mut matching = options(&root);
        matching.expected_photo_generation = Some("gen-test".to_string());
        commit_plan(
            &conn,
            &plan(
                "代变账本",
                vec![MappedRow::Expense(entry("代变账本", "现金", 100, 2))],
            ),
            None,
            &matching,
        )
        .unwrap();
    }

    #[test]
    fn photo_placement_never_overwrites_different_content() {
        let root = TempRoot::new("place");
        let mut batch = PhotoBatch::new(root.path().to_path_buf());
        let (first, placement) = batch.place(1, "a.jpg", b"one").unwrap();
        assert_eq!(first, "a.jpg");
        assert!(matches!(placement, Placement::Copied));
        let (second, placement) = batch.place(1, "a.jpg", b"two").unwrap();
        assert_eq!(second, "a_2.jpg");
        assert!(matches!(placement, Placement::Renamed));
        assert_eq!(fs::read(root.book_dir(1).join("a.jpg")).unwrap(), b"one");
        assert_eq!(fs::read(root.book_dir(1).join("a_2.jpg")).unwrap(), b"two");
        let (again, placement) = batch.place(1, "a.jpg", b"one").unwrap();
        assert_eq!(again, "a.jpg");
        assert!(matches!(placement, Placement::Reused));
        assert_eq!(batch.copied, 1);
        assert_eq!(batch.renamed, 1);
        assert_eq!(batch.reused, 1);
    }

    #[test]
    fn two_details_sharing_one_image_both_resolve() {
        let conn = seeded_conn();
        let root = TempRoot::new("shared");
        let zip = zip_bytes(&[("pic.jpg", b"same-bytes")]);
        let mut first = entry("图片账本", "现金", 100, 2);
        first.images = vec!["pic.jpg".to_string()];
        let mut second = entry("图片账本", "现金", 200, 3);
        second.images = vec!["pic.jpg".to_string()];
        let report = commit_plan(
            &conn,
            &plan(
                "图片账本",
                vec![MappedRow::Expense(first), MappedRow::Expense(second)],
            ),
            Some(&zip),
            &options(&root),
        )
        .unwrap();
        assert_eq!(report.photos_copied, 1);
        assert_eq!(report.photos_reused, 0);
        assert_eq!(report.missing_images, 0);

        let dir = root.book_dir(report.book_id);
        let files: Vec<String> = fs::read_dir(&dir)
            .unwrap()
            .map(|entry| entry.unwrap().file_name().to_string_lossy().to_string())
            .collect();
        assert_eq!(files.len(), 1);
        let key = format!("book_{}/{}", report.book_id, files[0]);
        let mut stmt = conn
            .prepare("SELECT img_json FROM details WHERE book_id = ?1 ORDER BY id")
            .unwrap();
        let images: Vec<String> = stmt
            .query_map([report.book_id], |row| row.get::<_, String>(0))
            .unwrap()
            .map(|row| row.unwrap())
            .collect();
        assert_eq!(images.len(), 2);
        for json in images {
            assert_eq!(json, format!("{{\"s\":[\"{key}\"]}}"));
        }
    }

    #[test]
    fn missing_image_is_counted_and_row_has_no_images() {
        let conn = seeded_conn();
        let root = TempRoot::new("missing");
        let mut row = entry("缺图账本", "现金", 100, 2);
        row.images = vec!["missing.jpg".to_string(), "missing.jpg".to_string()];
        let report = commit_plan(
            &conn,
            &plan("缺图账本", vec![MappedRow::Expense(row)]),
            None,
            &options(&root),
        )
        .unwrap();
        assert_eq!(report.missing_images, 2);
        let img: Option<String> = conn
            .query_row(
                "SELECT img_json FROM details WHERE book_id = ?1",
                [report.book_id],
                |row| row.get(0),
            )
            .unwrap();
        assert!(img.is_none());
    }

    #[test]
    fn undo_deletes_book_details_photos_and_batch() {
        let conn = seeded_conn();
        let root = TempRoot::new("undo");
        let zip = zip_bytes(&[("pic.jpg", b"undo-bytes")]);
        let mut row = entry("撤销账本", "现金", 100, 2);
        row.images = vec!["pic.jpg".to_string()];
        let report = commit_plan(
            &conn,
            &plan("撤销账本", vec![MappedRow::Expense(row)]),
            Some(&zip),
            &options(&root),
        )
        .unwrap();
        assert_eq!(
            count(
                &conn,
                "SELECT COUNT(*) FROM details WHERE book_id = ?1",
                &[&report.book_id]
            ),
            1
        );
        ConfigRepo::new(&conn)
            .set("current_book_id", &report.book_id.to_string())
            .unwrap();

        let undo =
            undo_xxjz_sheet_import(&conn, report.book_id, report.batch_id, root.path()).unwrap();
        assert_eq!(undo.deleted_details, 1);
        assert_eq!(undo.deleted_photos, 1);
        assert_eq!(undo.leftover_photo_files, 0);
        assert!(matches!(
            BookRepo::new(&conn).get(report.book_id),
            Err(StorageError::NotFound(_, "books"))
        ));
        assert_eq!(
            count(
                &conn,
                "SELECT COUNT(*) FROM details WHERE book_id = ?1",
                &[&report.book_id]
            ),
            0
        );
        assert_eq!(
            count(
                &conn,
                "SELECT COUNT(*) FROM import_batches WHERE id = ?1",
                &[&report.batch_id]
            ),
            0
        );
        assert!(!root.book_dir(report.book_id).exists());
        assert!(ConfigRepo::new(&conn)
            .get("current_book_id")
            .unwrap()
            .is_none());
        assert!(
            undo_xxjz_sheet_import(&conn, report.book_id, report.batch_id, root.path()).is_err()
        );
    }

    #[test]
    fn transaction_failure_rolls_back_everything() {
        let conn = seeded_conn();
        let root = TempRoot::new("rollback");
        let zip = zip_bytes(&[("pic.jpg", b"rollback-bytes")]);
        let mut row = entry("回滚账本", "现金", 100, 2);
        row.images = vec!["pic.jpg".to_string()];
        conn.execute_batch(
            "CREATE TRIGGER fail_xxjz_detail BEFORE INSERT ON details
             WHEN NEW.from_src = 6
             BEGIN SELECT RAISE(ABORT, 'injected'); END;",
        )
        .unwrap();
        let outcome = commit_plan(
            &conn,
            &plan("回滚账本", vec![MappedRow::Expense(row)]),
            Some(&zip),
            &options(&root),
        );
        conn.execute_batch("DROP TRIGGER fail_xxjz_detail").unwrap();
        assert!(outcome.is_err());
        assert_eq!(
            count(
                &conn,
                "SELECT COUNT(*) FROM books WHERE name LIKE '回滚账本%'",
                &[]
            ),
            0
        );
        assert_eq!(count(&conn, "SELECT COUNT(*) FROM import_batches", &[]), 0);
        assert_eq!(
            count(
                &conn,
                "SELECT COUNT(*) FROM details WHERE from_src = 6",
                &[]
            ),
            0
        );
        let photos = root.path().join("gen-test").join("photos");
        let leftover: Vec<PathBuf> = fs::read_dir(&photos)
            .unwrap()
            .map(|entry| entry.unwrap().path())
            .collect();
        assert!(leftover.is_empty(), "失败后不得残留照片目录: {leftover:?}");
    }

    #[test]
    fn missing_account_in_plan_is_rejected_without_rows() {
        let conn = seeded_conn();
        let root = TempRoot::new("bad");
        let mut row = entry("坏账本", "现金", 100, 2);
        row.account = String::new();
        let outcome = commit_plan(
            &conn,
            &plan("坏账本", vec![MappedRow::Expense(row)]),
            None,
            &options(&root),
        );
        assert!(outcome.is_err());
        assert_eq!(
            count(
                &conn,
                "SELECT COUNT(*) FROM books WHERE name = '坏账本'",
                &[]
            ),
            0
        );
    }

    fn borrow_entry(book: &str, role: &str, account: &str, amount: i64, row: usize) -> BorrowRow {
        BorrowRow {
            source_row: row,
            book: book.to_string(),
            time_ms: 1_767_225_600_000 + i64::try_from(row).unwrap(),
            amount_cents: amount,
            role_name: role.to_string(),
            loan_role: match role {
                "借入" => "borrow_in",
                "借出" => "lend_out",
                "收款" => "collect",
                "还款" => "repay",
                _ => "borrow_in",
            }
            .to_string(),
            account: account.to_string(),
            currency: "人民币".to_string(),
            member: Some("朋友".to_string()),
            remark: None,
            tags: Vec::new(),
            images: Vec::new(),
            link_name: None,
        }
    }

    #[test]
    fn borrow_four_roles_signed_balance_and_no_target_leg() {
        let conn = seeded_conn();
        let root = TempRoot::new("borrow-roles");
        let report = commit_plan(
            &conn,
            &plan(
                "借贷账本",
                vec![
                    MappedRow::Borrow(borrow_entry("借贷账本", "借入", "现金", 100, 2)),
                    MappedRow::Borrow(borrow_entry("借贷账本", "借出", "现金", 40, 3)),
                    MappedRow::Borrow(borrow_entry("借贷账本", "收款", "现金", 30, 4)),
                    MappedRow::Borrow(borrow_entry("借贷账本", "还款", "现金", 20, 5)),
                ],
            ),
            None,
            &options(&root),
        )
        .unwrap();
        // 借入 +100、借出 −40、收款 +30、还款 −20 = +70。
        let account = AccountRepo::new(&conn)
            .list_by_book(report.book_id)
            .unwrap()
            .into_iter()
            .find(|account| account.name == "现金")
            .unwrap();
        assert_eq!(account.opening_balance_cents, 0);
        assert_eq!(account.balance_cents, 70);

        let mut stmt = conn
            .prepare(
                "SELECT loan_role, amount_cents, target_account_id, is_pre, paid
                 FROM details WHERE import_batch_id = ?1 AND detail_type = 3 ORDER BY id",
            )
            .unwrap();
        type RoleRow = (String, i64, Option<i64>, bool, Option<bool>);
        let rows: Vec<RoleRow> = stmt
            .query_map([report.batch_id], |row| {
                Ok((
                    row.get(0)?,
                    row.get(1)?,
                    row.get(2)?,
                    row.get(3)?,
                    row.get(4)?,
                ))
            })
            .unwrap()
            .map(Result::unwrap)
            .collect();
        assert_eq!(rows.len(), 4);
        assert_eq!(
            rows.iter().map(|row| row.0.as_str()).collect::<Vec<_>>(),
            vec!["borrow_in", "lend_out", "collect", "repay"]
        );
        assert_eq!(
            rows.iter().map(|row| row.1).collect::<Vec<_>>(),
            vec![100, 40, 30, 20],
            "借贷金额一律存正数"
        );
        for (_, amount, target, is_pre, paid) in &rows {
            assert!(*amount > 0, "借贷金额一律存正数");
            assert_eq!(*target, None, "借贷对象不得落对方账户");
            assert!(!is_pre);
            assert_eq!(*paid, None, "借贷不置预记 paid");
        }
        // 对象落成员：4 条借贷都分摊给「朋友」。
        let shares: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM detail_members dm
                 JOIN details d ON d.id = dm.detail_id
                 WHERE d.import_batch_id = ?1",
                [report.batch_id],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(shares, 4);
        let member_names: Vec<String> = {
            let mut stmt = conn
                .prepare(
                    "SELECT DISTINCT m.name FROM members m
                     JOIN detail_members dm ON dm.member_id = m.id
                     JOIN details d ON d.id = dm.detail_id
                     WHERE d.import_batch_id = ?1",
                )
                .unwrap();
            stmt.query_map([report.batch_id], |row| row.get(0))
                .unwrap()
                .map(Result::unwrap)
                .collect()
        };
        assert_eq!(member_names, vec!["朋友".to_string()]);
    }

    #[test]
    fn pending_payable_and_receivable_are_excluded_until_paid() {
        let conn = seeded_conn();
        let root = TempRoot::new("pending");
        let mut payable = entry("预记账本", "现金", 500, 2);
        payable.detail_type = detail_type::EXPENSE;
        let mut receivable = entry("预记账本", "银行卡", 800, 3);
        receivable.detail_type = detail_type::INCOME;
        receivable.members.clear();
        receivable.account = "银行卡".to_string();
        let report = commit_plan(
            &conn,
            &plan(
                "预记账本",
                vec![
                    MappedRow::Payable(payable),
                    MappedRow::Receivable(receivable),
                ],
            ),
            None,
            &options(&root),
        )
        .unwrap();
        let (pre_count, pre_sum): (i64, i64) = conn
            .query_row(
                "SELECT COUNT(*), COALESCE(SUM(amount_cents), 0) FROM details
                 WHERE import_batch_id = ?1 AND is_pre = 1 AND paid = 0",
                [report.batch_id],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .unwrap();
        assert_eq!((pre_count, pre_sum), (2, 1_300));
        let balances: Vec<i64> = AccountRepo::new(&conn)
            .list_by_book(report.book_id)
            .unwrap()
            .into_iter()
            .map(|account| account.balance_cents)
            .collect();
        assert!(
            balances.iter().all(|balance| *balance == 0),
            "未结算预记不得进入余额: {balances:?}"
        );

        // 确认应收：paid=1 后余额 +800，且 not_include 仍按源数据排除普通收支。
        conn.execute(
            "UPDATE details SET is_pre = 0, paid = 1 WHERE import_batch_id = ?1 AND detail_type = 1",
            [report.batch_id],
        )
        .unwrap();
        let repo = AccountRepo::new(&conn);
        for account in repo.list_by_book(report.book_id).unwrap() {
            repo.recalc_balance(account.id).unwrap();
        }
        replay_balances(&conn, Some(report.book_id)).unwrap();
        let bank = repo
            .list_by_book(report.book_id)
            .unwrap()
            .into_iter()
            .find(|account| account.name == "银行卡")
            .unwrap();
        assert_eq!(bank.balance_cents, 800);
    }

    #[test]
    fn refund_rows_create_signed_system_children() {
        let conn = seeded_conn();
        let root = TempRoot::new("refund-child");
        let mut expense = entry("退款账本", "现金", 1_000, 2);
        expense.refund_cents = 300;
        expense.refund_account = Some("银行卡".to_string());
        let mut income = entry("退款账本", "现金", 500, 3);
        income.detail_type = detail_type::INCOME;
        income.members.clear();
        income.refund_cents = 100;
        income.refund_account = Some("银行卡".to_string());
        let report = commit_plan(
            &conn,
            &plan(
                "退款账本",
                vec![MappedRow::Expense(expense), MappedRow::Income(income)],
            ),
            None,
            &options(&root),
        )
        .unwrap();
        let children: Vec<(i64, i32, Option<i64>, String)> = {
            let mut stmt = conn
                .prepare(
                    "SELECT amount_cents, detail_type, cycle_id, import_row_key
                     FROM details WHERE import_batch_id = ?1 AND from_src = 5 ORDER BY id",
                )
                .unwrap();
            stmt.query_map([report.batch_id], |row| {
                Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?))
            })
            .unwrap()
            .map(Result::unwrap)
            .collect()
        };
        assert_eq!(children.len(), 2);
        assert_eq!(children[0].0, 300, "支出退款子单为 +退款");
        assert_eq!(children[1].0, -100, "收入退款子单为 −退款");
        assert!(children.iter().all(|child| child.1 == detail_type::SYSTEM));
        assert!(children.iter().all(|child| child.2.is_some()));
        assert!(children.iter().all(|child| child.3.ends_with(":refund")));
        // 父单保留退款金额；余额 = 父单腿 + 子单腿。
        let bank = AccountRepo::new(&conn)
            .list_by_book(report.book_id)
            .unwrap()
            .into_iter()
            .find(|account| account.name == "银行卡")
            .unwrap();
        assert_eq!(bank.balance_cents, 300 - 100);
        let cash = AccountRepo::new(&conn)
            .list_by_book(report.book_id)
            .unwrap()
            .into_iter()
            .find(|account| account.name == "现金")
            .unwrap();
        assert_eq!(cash.balance_cents, -1_000 + 500);
    }

    #[test]
    fn same_link_marker_across_sheets_shares_one_detail_link() {
        let conn = seeded_conn();
        let root = TempRoot::new("links");
        let mut expense = entry("关联账本", "现金", 100, 2);
        expense.link_name = Some("出差".to_string());
        let mut income = entry("关联账本", "现金", 200, 3);
        income.detail_type = detail_type::INCOME;
        income.link_name = Some("出差".to_string());
        let report = commit_plan(
            &conn,
            &plan(
                "关联账本",
                vec![MappedRow::Expense(expense), MappedRow::Income(income)],
            ),
            None,
            &options(&root),
        )
        .unwrap();
        let links: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM detail_links WHERE book_id = ?1 AND deleted = 0",
                [report.book_id],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(links, 1, "同名标记跨表共用一组");
        let linked: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM details WHERE import_batch_id = ?1 AND link_id IS NOT NULL",
                [report.batch_id],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(linked, 2);
    }

    #[test]
    fn reused_seed_book_reuses_named_accounts_members_and_categories() {
        let conn = seeded_conn();
        let root = TempRoot::new("reuse-seed");
        let mut row = entry("日常账本", "现金", 846, 2);
        row.group = "餐饮".to_string();
        row.category = "午餐".to_string();
        row.members = vec![MemberShare {
            name: "自己".to_string(),
            amount_cents: 846,
        }];
        let report = commit_plan(
            &conn,
            &plan("日常账本", vec![MappedRow::Expense(row)]),
            None,
            &options(&root),
        )
        .unwrap();
        assert_eq!(report.book_id, crate::seed::DEFAULT_BOOK_ID);
        let cash: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM accounts WHERE book_id = ?1 AND name = '现金' AND deleted = 0",
                [report.book_id],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(cash, 1, "种子账户「现金」必须复用，不能重复创建");
        let self_member: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM members WHERE book_id = ?1 AND name = '自己' AND deleted = 0",
                [report.book_id],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(self_member, 1, "种子成员「自己」必须复用");
        let dining_groups: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM type_groups
                 WHERE book_id = ?1 AND detail_type = 0 AND name = '餐饮' AND deleted = 0",
                [report.book_id],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(dining_groups, 1, "种子一级分类「餐饮」必须复用");
        let lunch: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM categories
                 WHERE book_id = ?1 AND detail_type = 0 AND name = '午餐' AND deleted = 0",
                [report.book_id],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(lunch, 1, "种子二级分类「午餐」必须复用");
    }

    #[test]
    fn budget_exclude_is_written_and_verified() {
        let conn = seeded_conn();
        let root = TempRoot::new("budget-exclude");
        let mut row = entry("预算账本", "现金", 100, 2);
        row.budget_exclude = true;
        let report = commit_plan(
            &conn,
            &plan("预算账本", vec![MappedRow::Expense(row)]),
            None,
            &options(&root),
        )
        .unwrap();
        let value: bool = conn
            .query_row(
                "SELECT budget_exclude FROM details WHERE import_batch_id = ?1",
                [report.batch_id],
                |row| row.get(0),
            )
            .unwrap();
        assert!(value);
    }

    #[test]
    fn account_balance_matches_source_after_commit() {
        let conn = seeded_conn();
        let root = TempRoot::new("balance");
        let report = commit_plan(
            &conn,
            &plan(
                "余额账本",
                vec![
                    MappedRow::Expense(entry("余额账本", "现金", 846, 2)),
                    MappedRow::Expense(entry("余额账本", "银行卡", 154, 3)),
                ],
            ),
            None,
            &options(&root),
        )
        .unwrap();
        let accounts = AccountRepo::new(&conn)
            .list_by_book(report.book_id)
            .unwrap();
        assert_eq!(accounts.len(), 2);
        for account in accounts {
            let expected = if account.name == "现金" { -846 } else { -154 };
            assert_eq!(account.balance_cents, expected);
        }
    }

    #[test]
    fn committed_rows_write_identity_currency_snapshot() {
        let conn = seeded_conn();
        let root = TempRoot::new("snapshot");
        let mut expense = entry("快照账本", "现金", 1_000, 2);
        expense.refund_cents = 300;
        expense.refund_account = Some("现金".to_string());
        let report = commit_plan(
            &conn,
            &plan("快照账本", vec![MappedRow::Expense(expense)]),
            None,
            &options(&root),
        )
        .unwrap();
        let rows: Vec<i64> = {
            let mut stmt = conn
                .prepare("SELECT id FROM details WHERE import_batch_id = ?1 ORDER BY id")
                .unwrap();
            stmt.query_map([report.batch_id], |row| row.get(0))
                .unwrap()
                .map(Result::unwrap)
                .collect()
        };
        assert_eq!(rows.len(), 2, "应同时命中父单与退款子单插入路径");
        for id in rows {
            assert_eq!(
                DetailRepo::new(&conn).currency_snapshot(id).unwrap(),
                (100_000_000, String::new(), "identity".to_string(), false)
            );
            let raw: (i64, String, String, i64, i64, Option<i64>) = conn
                .query_row(
                    "SELECT currency_id, currency_rate_date, currency_rate_source,
                            currency_rate_est, currency_rate_x1000, currency_amount_cents
                     FROM details WHERE id = ?1",
                    [id],
                    |row| {
                        Ok((
                            row.get(0)?,
                            row.get(1)?,
                            row.get(2)?,
                            row.get(3)?,
                            row.get(4)?,
                            row.get(5)?,
                        ))
                    },
                )
                .unwrap();
            assert_eq!(raw, (0, String::new(), "identity".into(), 0, 1000, None));
        }
    }
}
