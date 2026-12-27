//! `api_impl::ledger_package` — 统一账单包导入导出桥接（ADR-0107）。
//!
//! 只做 Bridge 编排：DTO 映射、会话/进度/取消、错误码归一、文件清理与写门调用；
//! 统一包解析、校验、staging、事务落位与 Z2 确定性写出全部委托给 rstar-storage。

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use rstar_storage::account_init::{AccountInitAction, AccountInitPlanItem, AccountInitPreflight};
use rstar_storage::import_preflight::{BlankFieldResolution, ImportPreflight};
use rstar_storage::ledger_package::{
    apply_staged_ledger_package, ledger_package_preflight as storage_ledger_package_preflight,
    stage_ledger_package, LedgerPackageAccountKindOverride, LedgerPackageImportHooks,
    LedgerPackageImportOptions, LedgerPackageImportPlan, LedgerPackageImportProgress,
    LedgerPackageImportReport, StagedLedgerPackage,
};
use rstar_storage::ledger_package_export::{
    build_ledger_package_export_snapshot, probe_ledger_package_export_snapshot,
    run_ledger_package_export, scan_ledger_package_export_snapshot, LedgerPackageExportHooks,
    LedgerPackageExportOptions, LedgerPackageExportProbe, LedgerPackageExportProgress,
    LedgerPackageExportReport,
};
use rstar_storage::photo_package::PhotoImportMode;
use rstar_storage::repo::{BookRepo, ConfigRepo};
use rstar_storage::tabular_import::ImportReport;
use rstar_storage::StorageError;

use crate::api::*;
use crate::api_impl::core::with_writable_book_resolved_gate;

const LEDGER_PKG_ERR_PREFIX: &str = "LEDGER_PKG_ERR:";
const PHOTO_PKG_ERR_PREFIX: &str = "PHOTO_PKG_ERR:";
const SESSION_TTL: Duration = Duration::from_millis(600_000);
const IMPORT_STAGING_DIR: &str = ".import-staging";

fn ledger_bridge_err(code: &str, detail: &str) -> BridgeError {
    BridgeError {
        message: format!("{LEDGER_PKG_ERR_PREFIX}{code}: {detail}"),
    }
}

fn ledger_storage_err(code: &str, detail: &str) -> StorageError {
    StorageError::Invalid(format!("{LEDGER_PKG_ERR_PREFIX}{code}: {detail}"))
}

/// 在错误消息中定位稳定前缀；`PHOTO_EXPORT_ERR:` 不得被误认为 `EXPORT_ERR:`。
fn locate_stable_prefix(message: &str) -> Option<(usize, &'static str)> {
    for prefix in [
        LEDGER_PKG_ERR_PREFIX,
        PHOTO_PKG_ERR_PREFIX,
        "XLSX_ERR:",
        "CSV_ERR:",
        "FX_ERR:",
    ] {
        if let Some(pos) = message.find(prefix) {
            return Some((pos, prefix));
        }
    }
    let marker = "EXPORT_ERR:";
    let mut from = 0usize;
    while let Some(rel) = message[from..].find(marker) {
        let pos = from + rel;
        let bytes = message.as_bytes();
        let photo_prefixed = pos >= 6 && &bytes[pos - 6..pos] == b"PHOTO_";
        if !photo_prefixed {
            return Some((pos, marker));
        }
        from = pos + marker.len();
    }
    None
}

fn canonical_tail(tail: &str) -> String {
    let tail = tail.trim();
    tail.to_string()
}

/// 公开入口错误归一化：稳定前缀透传，裸码保原码，其余收敛到 `internal_error`。
fn normalize_ledger_bridge_error(err: BridgeError) -> BridgeError {
    let message = err.message;
    if let Some((pos, _)) = locate_stable_prefix(&message) {
        return BridgeError {
            message: canonical_tail(&message[pos..]),
        };
    }
    let bare = message
        .strip_prefix("非法数据: ")
        .unwrap_or(&message)
        .trim();
    for code in [
        "account_export_duplicate_name",
        "account_export_foreign_currency",
        "preflight_stale",
        "update_selection_invalid",
    ] {
        if bare == code || bare.starts_with(&format!("{code}:")) {
            return BridgeError {
                message: bare.to_string(),
            };
        }
    }
    BridgeError {
        message: format!("{LEDGER_PKG_ERR_PREFIX}internal_error: {message}"),
    }
}

/// 从错误消息提取用于会话 `error_code` 的“前缀+子码”。
fn stable_code_from_message(message: &str) -> String {
    if let Some((pos, prefix)) = locate_stable_prefix(message) {
        let rest = &message[pos + prefix.len()..];
        let code = rest.split(':').next().unwrap_or("").trim();
        if !code.is_empty() && code.bytes().all(|b| b.is_ascii_lowercase() || b == b'_') {
            return format!("{prefix}{code}");
        }
    }
    let bare = message.strip_prefix("非法数据: ").unwrap_or(message).trim();
    if bare == "account_export_duplicate_name" || bare == "account_export_foreign_currency" {
        return bare.to_string();
    }
    format!("{LEDGER_PKG_ERR_PREFIX}internal_error")
}

fn current_live_book_id(conn: &rusqlite::Connection) -> Result<Option<i64>, StorageError> {
    if let Some(saved) = ConfigRepo::new(conn).get_i64(CONFIG_CURRENT_BOOK)? {
        if BookRepo::new(conn)
            .get(saved)
            .is_ok_and(|book| !book.deleted)
        {
            return Ok(Some(saved));
        }
    }
    Ok(BookRepo::new(conn)
        .list_all()?
        .into_iter()
        .next()
        .map(|book| book.id))
}

fn current_live_book_for_write(conn: &rusqlite::Connection) -> Result<i64, StorageError> {
    current_live_book_id(conn)?
        .ok_or_else(|| ledger_storage_err("no_current_book", "当前没有未删除账本"))
}

fn row_issue_dto(issue: rstar_storage::tabular_import::RowIssue) -> CsvRowIssueDto {
    CsvRowIssueDto {
        line: issue.line,
        code: issue.code,
        reason: issue.reason,
    }
}

fn account_action_dto(action: AccountInitAction) -> AccountInitActionDto {
    match action {
        AccountInitAction::Create => AccountInitActionDto::Create,
        AccountInitAction::KeepExisting => AccountInitActionDto::KeepExisting,
        AccountInitAction::UpdateCandidate => AccountInitActionDto::UpdateCandidate,
    }
}

fn account_plan_item_dto(item: AccountInitPlanItem) -> AccountInitPlanItemDto {
    AccountInitPlanItemDto {
        line: item.line,
        name: item.name,
        kind: item.kind,
        icon: item.icon,
        currency_code: item.currency_code,
        opening_balance_cents: item.opening_balance_cents,
        limit_cents: item.limit_cents,
        billing_date: item.billing_date,
        repay_date: item.repay_date,
        include_in_net: item.include_in_net,
        action: account_action_dto(item.action),
        opening_ignored: item.opening_ignored,
    }
}

fn account_preflight_dto(pre: AccountInitPreflight) -> AccountInitPreflightDto {
    AccountInitPreflightDto {
        book_id: pre.book_id,
        book_name: pre.book_name,
        format_version: pre.format_version,
        source_sha256: pre.source_sha256,
        total: pre.total,
        create_count: pre.create_count,
        keep_count: pre.keep_count,
        update_candidate_count: pre.update_candidate_count,
        invalid_rows: pre.invalid_rows,
        issues: pre.issues.into_iter().map(row_issue_dto).collect(),
        items: pre.items.into_iter().map(account_plan_item_dto).collect(),
    }
}

fn import_entity_option_dto(
    option: rstar_storage::import_preflight::ImportEntityOption,
) -> ImportEntityOptionDto {
    ImportEntityOptionDto {
        id: option.id,
        name: option.name,
        kind: option.kind,
        detail_type: option.detail_type,
        parent_group_name: option.parent_group_name,
    }
}

fn import_missing_item_dto(
    item: rstar_storage::import_preflight::ImportMissingItem,
) -> ImportMissingItemDto {
    ImportMissingItemDto {
        kind: item.kind,
        name: item.name,
        detail_type: item.detail_type,
        parent_group_name: item.parent_group_name,
        ambiguous: item.ambiguous,
        candidates: item
            .candidates
            .into_iter()
            .map(import_entity_option_dto)
            .collect(),
        name_conflict: item.name_conflict,
        conflicting_parent_groups: item.conflicting_parent_groups,
    }
}

fn import_preflight_dto(pre: ImportPreflight) -> ImportPreflightDto {
    ImportPreflightDto {
        book_id: pre.book_id,
        book_name: pre.book_name,
        format_version: pre.format_version,
        source_sha256: pre.source_sha256,
        total: pre.total,
        valid_rows: pre.valid_rows,
        needs_mapping_rows: pre.needs_mapping_rows,
        invalid_rows: pre.invalid_rows,
        duplicate_batch_id: pre.duplicate_batch_id,
        groups: pre
            .groups
            .into_iter()
            .map(|g| ImportRowGroupDto {
                kind: g.kind,
                lines: g.lines,
                parent_line: g.parent_line,
                has_invalid_line: g.has_invalid_line,
            })
            .collect(),
        issues: pre.issues.into_iter().map(row_issue_dto).collect(),
        issues_truncated: pre.issues_truncated,
        missing_items: pre
            .missing_items
            .into_iter()
            .map(import_missing_item_dto)
            .collect(),
        missing_items_truncated: pre.missing_items_truncated,
    }
}

fn import_report_dto(report: ImportReport) -> ImportReportDto {
    ImportReportDto {
        total: report.total,
        imported: report.imported,
        skipped: report.skipped,
        batch_id: report.batch_id,
        issues: report.issues.into_iter().map(row_issue_dto).collect(),
        skipped_member_split_count: 0,
        dropped_tags_count: 0,
        dropped_shops_count: 0,
    }
}

fn preflight_to_dto(
    pre: rstar_storage::ledger_package::LedgerPackagePreflight,
) -> LedgerPackagePreflightDto {
    LedgerPackagePreflightDto {
        book_id: pre.book_id,
        book_name: pre.book_name,
        package_format: pre.package_format,
        source_sha256: pre.source_sha256,
        has_accounts: pre.has_accounts,
        has_ledger: pre.has_ledger,
        has_photos: pre.has_photos,
        accounts: pre.accounts.map(account_preflight_dto),
        missing_account_kinds: pre
            .missing_account_kinds
            .into_iter()
            .map(|item| LedgerPackageMissingAccountKindDto {
                line: item.line,
                name: item.name,
                opening_balance_cents: item.opening_balance_cents,
                include_in_net: item.include_in_net,
            })
            .collect(),
        ledger: pre.ledger.map(import_preflight_dto),
        date_only_rows: pre.date_only_rows,
        blank_field_items: pre
            .blank_field_items
            .into_iter()
            .map(|item| LedgerPackageBlankFieldItemDto {
                kind: item.kind,
                detail_type: item.detail_type,
                affected_rows: item.affected_rows,
                sample_lines: item.sample_lines,
            })
            .collect(),
        total_photos: pre.total_photos,
        total_photo_uncompressed_bytes: pre.total_photo_uncompressed_bytes,
        required_import_bytes: pre.required_import_bytes,
        supplement_target_batch_id: pre.supplement_target_batch_id,
        supplement_target_row_count: pre.supplement_target_row_count,
        supplement_target_file_name: pre.supplement_target_file_name,
        supplement_target_imported_at_ms: pre.supplement_target_imported_at_ms,
        conflict_rows: pre.conflict_rows,
        conflict_items: pre
            .conflict_items
            .into_iter()
            .map(|item| PhotoImportConflictRowDto {
                data_row: item.data_row,
                existing_photo_count: item.existing_photo_count,
            })
            .collect(),
        invalid_img_rows: pre.invalid_img_rows,
        conversion: pre.conversion.map(|c| LedgerPackageConversionDto {
            tool_version: c.tool_version,
            source_kind: c.source_kind,
            source_file_sha256: c.source_file_sha256,
            missing_fields_declared: c.missing_fields_declared,
            inferred_count: c.inferred_count,
            excluded_rows_count: c.excluded_rows_count,
        }),
    }
}

fn import_mode_storage(mode: PhotoImportModeDto) -> PhotoImportMode {
    match mode {
        PhotoImportModeDto::New => PhotoImportMode::New,
        PhotoImportModeDto::SupplementExisting => PhotoImportMode::SupplementExisting,
    }
}

fn import_mode_dto(mode: PhotoImportMode) -> PhotoImportModeDto {
    match mode {
        PhotoImportMode::New => PhotoImportModeDto::New,
        PhotoImportMode::SupplementExisting => PhotoImportModeDto::SupplementExisting,
    }
}

fn import_item_resolution_storage(
    item: ImportItemResolutionDto,
) -> rstar_storage::import_preflight::ImportItemResolution {
    rstar_storage::import_preflight::ImportItemResolution {
        kind: item.kind,
        name: item.name,
        detail_type: item.detail_type,
        parent_group_name: item.parent_group_name,
        action: item.action,
        existing_id: item.existing_id,
        create_name: item.create_name,
        create_account_type: item.create_account_type,
        create_icon: item.create_icon,
    }
}

fn plan_to_storage(plan: LedgerPackageImportPlanDto) -> LedgerPackageImportPlan {
    LedgerPackageImportPlan {
        expected_source_sha256: plan.expected_source_sha256,
        mode: import_mode_storage(plan.mode),
        allow_duplicate: plan.allow_duplicate,
        update_existing_account_names: plan.update_existing_account_names,
        account_kind_overrides: plan
            .account_kind_overrides
            .into_iter()
            .map(|item| LedgerPackageAccountKindOverride {
                name: item.name,
                kind: item.kind,
            })
            .collect(),
        item_resolutions: plan
            .item_resolutions
            .into_iter()
            .map(import_item_resolution_storage)
            .collect(),
        blank_field_resolutions: plan
            .blank_field_resolutions
            .into_iter()
            .map(|item| BlankFieldResolution {
                kind: item.kind,
                detail_type: item.detail_type,
                action: item.action,
                existing_id: item.existing_id,
                create_name: item.create_name,
                create_account_type: item.create_account_type,
                create_icon: item.create_icon,
            })
            .collect(),
        skipped_lines: plan.skipped_lines,
    }
}

fn import_report_result_dto(report: LedgerPackageImportReport) -> LedgerPackageImportReportDto {
    LedgerPackageImportReportDto {
        accounts_created: report.accounts_created,
        accounts_updated: report.accounts_updated,
        accounts_kept: report.accounts_kept,
        ledger_report: report.ledger_report.map(import_report_dto),
        created_accounts: report.created_accounts,
        created_groups: report.created_groups,
        created_categories: report.created_categories,
        created_members: report.created_members,
        photos_linked: report.photos_linked,
        photos_written: report.photos_written,
        photos_reused: report.photos_reused,
        mode: import_mode_dto(report.mode),
        affected_rows: report.affected_rows,
        supplemented_batch_id: report.supplemented_batch_id,
        supplement_id: report.supplement_id,
    }
}

// ---------------------------------------------------------------------------
// 导入会话：只读预检 + 独立 worker（staging 锁外，落位单写门短事务）
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
struct ImportSession {
    state: PhotoImportStateDto,
    processed_photos: i64,
    total_photos: i64,
    processed_rows: i64,
    total_rows: i64,
    result: Option<LedgerPackageImportReportDto>,
    error_code: Option<String>,
    cancel_code: String,
    terminal_at: Option<Instant>,
}

impl ImportSession {
    fn new(total_photos: i64, total_rows: i64, cancel_code: String) -> Self {
        Self {
            state: PhotoImportStateDto::Running,
            processed_photos: 0,
            total_photos,
            processed_rows: 0,
            total_rows,
            result: None,
            error_code: None,
            cancel_code,
            terminal_at: None,
        }
    }

    fn is_active(&self) -> bool {
        matches!(
            self.state,
            PhotoImportStateDto::Running
                | PhotoImportStateDto::Finalizing
                | PhotoImportStateDto::Canceling
        )
    }
}

#[derive(Debug)]
struct ImportSessionTable {
    next_id: i64,
    sessions: HashMap<i64, ImportSession>,
}

impl ImportSessionTable {
    fn new() -> Self {
        Self {
            next_id: 1,
            sessions: HashMap::new(),
        }
    }

    fn prune_expired(&mut self, now: Instant) {
        self.sessions.retain(|_, session| {
            !session
                .terminal_at
                .is_some_and(|at| now.saturating_duration_since(at) >= SESSION_TTL)
        });
    }

    fn has_active(&self) -> bool {
        self.sessions.values().any(ImportSession::is_active)
    }

    fn allocate_id(&mut self) -> i64 {
        let id = self.next_id.max(1);
        self.next_id = id.saturating_add(1);
        id
    }
}

static LEDGER_IMPORT_SESSIONS: OnceLock<Mutex<ImportSessionTable>> = OnceLock::new();

fn import_sessions() -> &'static Mutex<ImportSessionTable> {
    LEDGER_IMPORT_SESSIONS.get_or_init(|| Mutex::new(ImportSessionTable::new()))
}

fn lock_import_sessions() -> std::sync::MutexGuard<'static, ImportSessionTable> {
    import_sessions()
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

#[cfg(test)]
static FORCE_IMPORT_POST_STAGE_PANIC: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

#[cfg(test)]
static FORCE_IMPORT_POST_STAGE_REWRITE: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

pub(crate) fn ledger_package_preflight(
    path: String,
    now_ms: i64,
    utc_offset_ms: i64,
) -> Result<LedgerPackagePreflightDto, BridgeError> {
    let result: Result<LedgerPackagePreflightDto, BridgeError> = (|| {
        let package_path = PathBuf::from(path);
        let pre = crate::api::with_conn(|conn| {
            let book_id = current_live_book_for_write(conn)?;
            storage_ledger_package_preflight(conn, book_id, &package_path, now_ms, utc_offset_ms)
        })?;
        Ok(preflight_to_dto(pre))
    })();
    result.map_err(normalize_ledger_bridge_error)
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn ledger_package_import_begin(
    path: String,
    source_file_name: String,
    photo_root: String,
    now_ms: i64,
    utc_offset_ms: i64,
    available_bytes: i64,
    plan: LedgerPackageImportPlanDto,
) -> Result<LedgerPackageImportSessionDto, BridgeError> {
    let result: Result<LedgerPackageImportSessionDto, BridgeError> = (|| {
        let package_path = PathBuf::from(&path);
        let pre = crate::api::with_conn(|conn| {
            let book_id = current_live_book_for_write(conn)?;
            storage_ledger_package_preflight(conn, book_id, &package_path, now_ms, utc_offset_ms)
        })?;
        if pre.source_sha256 != plan.expected_source_sha256 {
            return Err(ledger_bridge_err(
                "preflight_stale",
                "包文件已变化，请重新预检后再提交",
            ));
        }
        if available_bytes < pre.required_import_bytes {
            return Err(ledger_bridge_err("insufficient_space", "可用空间不足"));
        }
        let mode = import_mode_storage(plan.mode);
        let supplement_target_batch_id = match mode {
            PhotoImportMode::New => 0,
            PhotoImportMode::SupplementExisting => {
                if pre.supplement_target_batch_id == 0 {
                    return Err(ledger_bridge_err(
                        "supplement_batch_not_found",
                        "未找到来源一致的既有导入批次",
                    ));
                }
                if pre.conflict_rows > 0 || pre.invalid_img_rows > 0 {
                    return Err(ledger_bridge_err(
                        "supplement_target_has_photos",
                        "目标账单已有图片或图片记录异常，不能补图",
                    ));
                }
                pre.supplement_target_batch_id
            }
        };
        let cancel_code = if pre.package_format.starts_with("photo-package") {
            format!("{PHOTO_PKG_ERR_PREFIX}canceled")
        } else {
            format!("{LEDGER_PKG_ERR_PREFIX}canceled")
        };
        let total_photos = pre.total_photos;
        let total_rows = pre.ledger.as_ref().map_or(0, |ledger| ledger.total);
        let session_id = {
            let mut table = lock_import_sessions();
            table.prune_expired(Instant::now());
            if table.has_active() {
                return Err(ledger_bridge_err("import_busy", "已有导入会话进行中"));
            }
            let id = table.allocate_id();
            table.sessions.insert(
                id,
                ImportSession::new(total_photos, total_rows, cancel_code),
            );
            id
        };
        let opts = LedgerPackageImportOptions {
            source_file_name,
            photo_root: PathBuf::from(&photo_root),
            session_id,
            now_ms,
            utc_offset_ms,
            available_bytes,
        };
        let storage_plan = plan_to_storage(plan);
        let spawn = std::thread::Builder::new()
            .name(format!("ledger-package-import-{session_id}"))
            .spawn(move || {
                ledger_package_import_worker_entry(session_id, package_path, opts, storage_plan)
            });
        if spawn.is_err() {
            lock_import_sessions().sessions.remove(&session_id);
            return Err(ledger_bridge_err("internal_error", "启动导入线程失败"));
        }
        Ok(LedgerPackageImportSessionDto {
            session_id,
            supplement_target_batch_id,
        })
    })();
    result.map_err(normalize_ledger_bridge_error)
}

pub(crate) fn ledger_package_import_poll(
    session_id: i64,
) -> Result<LedgerPackageImportProgressDto, BridgeError> {
    let result: Result<LedgerPackageImportProgressDto, BridgeError> = (|| {
        let mut table = lock_import_sessions();
        table.prune_expired(Instant::now());
        let Some(session) = table.sessions.get(&session_id) else {
            return Err(ledger_bridge_err(
                "session_not_found",
                "导入会话不存在或已过期",
            ));
        };
        Ok(LedgerPackageImportProgressDto {
            state: session.state,
            processed_photos: session.processed_photos,
            total_photos: session.total_photos,
            processed_rows: session.processed_rows,
            total_rows: session.total_rows,
            result: session.result.clone(),
            error_code: session.error_code.clone(),
        })
    })();
    result.map_err(normalize_ledger_bridge_error)
}

pub(crate) fn ledger_package_import_cancel(session_id: i64) -> Result<bool, BridgeError> {
    let result: Result<bool, BridgeError> = (|| {
        let mut table = lock_import_sessions();
        table.prune_expired(Instant::now());
        let Some(session) = table.sessions.get_mut(&session_id) else {
            return Err(ledger_bridge_err(
                "session_not_found",
                "导入会话不存在或已过期",
            ));
        };
        if session.state == PhotoImportStateDto::Running {
            session.state = PhotoImportStateDto::Canceling;
            Ok(true)
        } else {
            Ok(false)
        }
    })();
    result.map_err(normalize_ledger_bridge_error)
}

fn ledger_package_import_is_canceled(session_id: i64) -> bool {
    lock_import_sessions()
        .sessions
        .get(&session_id)
        .is_some_and(|session| session.state == PhotoImportStateDto::Canceling)
}

fn ledger_package_import_update_progress(session_id: i64, progress: &LedgerPackageImportProgress) {
    let mut table = lock_import_sessions();
    if let Some(session) = table.sessions.get_mut(&session_id) {
        if session.is_active() {
            session.processed_photos = progress.processed_photos;
            session.total_photos = progress.total_photos;
            session.processed_rows = progress.processed_rows;
            session.total_rows = progress.total_rows;
        }
    }
}

fn cleanup_ledger_package_staging(photo_root: &Path, session_id: i64) {
    let _ = std::fs::remove_dir_all(
        photo_root
            .join(IMPORT_STAGING_DIR)
            .join(session_id.to_string()),
    );
}

fn finish_import_session_done(session_id: i64, report: LedgerPackageImportReport) {
    let dto = import_report_result_dto(report);
    let mut table = lock_import_sessions();
    if let Some(session) = table.sessions.get_mut(&session_id) {
        let total_photos = dto
            .photos_linked
            .max(dto.photos_written.saturating_add(dto.photos_reused))
            .max(session.total_photos);
        let total_rows = dto
            .ledger_report
            .as_ref()
            .map_or(session.total_rows, |report| {
                report.total.max(session.total_rows)
            });
        session.state = PhotoImportStateDto::Done;
        session.processed_photos = total_photos;
        session.total_photos = total_photos;
        session.processed_rows = total_rows;
        session.total_rows = total_rows;
        session.result = Some(dto);
        session.error_code = None;
        session.terminal_at = Some(Instant::now());
    }
}

fn finish_import_session_failed(session_id: i64, code: &str) {
    let mut table = lock_import_sessions();
    if let Some(session) = table.sessions.get_mut(&session_id) {
        if session.is_active() {
            session.state = PhotoImportStateDto::Failed;
            session.result = None;
            session.error_code = Some(code.to_string());
            session.terminal_at = Some(Instant::now());
        }
    }
}

fn finish_import_session_canceled(session_id: i64) {
    let mut table = lock_import_sessions();
    if let Some(session) = table.sessions.get_mut(&session_id) {
        if session.is_active() {
            session.state = PhotoImportStateDto::Canceled;
            session.result = None;
            session.error_code = Some(session.cancel_code.clone());
            session.terminal_at = Some(Instant::now());
        }
    }
}

fn ledger_package_import_worker_entry(
    session_id: i64,
    package_path: PathBuf,
    opts: LedgerPackageImportOptions,
    plan: LedgerPackageImportPlan,
) {
    let photo_root = opts.photo_root.clone();
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        run_ledger_package_import_worker(session_id, &package_path, &opts, &plan)
    }));
    if result.is_err() {
        finish_import_session_failed(
            session_id,
            &format!("{LEDGER_PKG_ERR_PREFIX}internal_error"),
        );
        cleanup_ledger_package_staging(&photo_root, session_id);
    }
}

fn run_ledger_package_import_worker(
    session_id: i64,
    package_path: &Path,
    opts: &LedgerPackageImportOptions,
    plan: &LedgerPackageImportPlan,
) {
    let is_canceled = || ledger_package_import_is_canceled(session_id);
    let on_progress = |progress: &LedgerPackageImportProgress| {
        ledger_package_import_update_progress(session_id, progress);
    };
    let hooks = LedgerPackageImportHooks {
        is_canceled: Some(&is_canceled),
        on_progress: Some(&on_progress),
        on_photo_placed: None,
    };
    let staged = match stage_ledger_package(package_path, opts, &hooks) {
        Ok(staged) => {
            #[cfg(test)]
            if FORCE_IMPORT_POST_STAGE_REWRITE.swap(false, std::sync::atomic::Ordering::SeqCst) {
                if let Ok(mut file) = std::fs::OpenOptions::new().append(true).open(package_path) {
                    let _ = std::io::Write::write_all(&mut file, b"x");
                }
            }
            #[cfg(test)]
            if FORCE_IMPORT_POST_STAGE_PANIC.swap(false, std::sync::atomic::Ordering::SeqCst) {
                panic!("forced ledger package import post-stage panic");
            }
            staged
        }
        Err(err) => {
            let code = stable_code_from_message(&err.to_string());
            let state = {
                let table = lock_import_sessions();
                table.sessions.get(&session_id).map(|session| session.state)
            };
            if code.ends_with(":canceled") || state == Some(PhotoImportStateDto::Canceling) {
                finish_import_session_canceled(session_id);
            } else {
                finish_import_session_failed(session_id, &code);
            }
            cleanup_ledger_package_staging(&opts.photo_root, session_id);
            return;
        }
    };
    let proceed = {
        let mut table = lock_import_sessions();
        match table.sessions.get_mut(&session_id) {
            Some(session) if session.state == PhotoImportStateDto::Canceling => {
                session.state = PhotoImportStateDto::Canceled;
                session.result = None;
                session.error_code = Some(session.cancel_code.clone());
                session.terminal_at = Some(Instant::now());
                false
            }
            Some(session)
                if session.state == PhotoImportStateDto::Running
                    || session.state == PhotoImportStateDto::Finalizing =>
            {
                session.state = PhotoImportStateDto::Finalizing;
                true
            }
            _ => false,
        }
    };
    if !proceed {
        drop(staged);
        cleanup_ledger_package_staging(&opts.photo_root, session_id);
        return;
    }
    match ledger_package_import_finalize_on(opts, plan, staged, &hooks) {
        Ok(report) => finish_import_session_done(session_id, report),
        Err(err) => {
            let code = stable_code_from_message(&err.message);
            if code.ends_with(":canceled") {
                finish_import_session_canceled(session_id);
            } else {
                finish_import_session_failed(session_id, &code);
            }
            cleanup_ledger_package_staging(&opts.photo_root, session_id);
        }
    }
}

/// worker 最终短临界区：只调用一次写门，事务由存储引擎自持。
fn ledger_package_import_finalize_on(
    opts: &LedgerPackageImportOptions,
    plan: &LedgerPackageImportPlan,
    staged: StagedLedgerPackage,
    hooks: &LedgerPackageImportHooks<'_>,
) -> Result<LedgerPackageImportReport, BridgeError> {
    with_writable_book_resolved_gate(current_live_book_for_write, |conn| {
        let book_id = current_live_book_for_write(conn)?;
        apply_staged_ledger_package(conn, book_id, opts, plan, staged, hooks)
    })
}

// ---------------------------------------------------------------------------
// 导出会话：只读 snapshot/probe + 无锁 worker 写 `.part` 后原子落位
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
struct ExportSession {
    state: PhotoExportStateDto,
    processed_photos: i64,
    total_photos: i64,
    processed_rows: i64,
    total_rows: i64,
    result: Option<LedgerPackageExportReportDto>,
    error_code: Option<String>,
    terminal_at: Option<Instant>,
}

impl ExportSession {
    fn new(total_photos: i64, total_rows: i64) -> Self {
        Self {
            state: PhotoExportStateDto::Running,
            processed_photos: 0,
            total_photos,
            processed_rows: 0,
            total_rows,
            result: None,
            error_code: None,
            terminal_at: None,
        }
    }

    fn is_active(&self) -> bool {
        matches!(
            self.state,
            PhotoExportStateDto::Running
                | PhotoExportStateDto::Canceling
                | PhotoExportStateDto::Finalizing
        )
    }
}

#[derive(Debug)]
struct ExportSessionTable {
    next_id: i64,
    sessions: HashMap<i64, ExportSession>,
}

impl ExportSessionTable {
    fn new() -> Self {
        Self {
            next_id: 1,
            sessions: HashMap::new(),
        }
    }

    fn prune_expired(&mut self, now: Instant) {
        self.sessions.retain(|_, session| {
            !session
                .terminal_at
                .is_some_and(|at| now.saturating_duration_since(at) >= SESSION_TTL)
        });
    }

    fn has_active(&self) -> bool {
        self.sessions.values().any(ExportSession::is_active)
    }

    fn allocate_id(&mut self) -> i64 {
        let id = self.next_id.max(1);
        self.next_id = id.saturating_add(1);
        id
    }
}

static LEDGER_EXPORT_SESSIONS: OnceLock<Mutex<ExportSessionTable>> = OnceLock::new();

fn export_sessions() -> &'static Mutex<ExportSessionTable> {
    LEDGER_EXPORT_SESSIONS.get_or_init(|| Mutex::new(ExportSessionTable::new()))
}

fn lock_export_sessions() -> std::sync::MutexGuard<'static, ExportSessionTable> {
    export_sessions()
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

#[cfg(test)]
static FORCE_EXPORT_PROGRESS_PANIC: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

fn export_skip_dto(
    item: rstar_storage::photo_export_package::PhotoExportSkipItem,
) -> PhotoExportSkippedPhotoDto {
    PhotoExportSkippedPhotoDto {
        data_row: item.data_row,
        source_order: item.source_order,
        source_index: item.source_index,
        detail_id: item.detail_id,
        source_batch_id: item.source_batch_id,
        key: item.key,
        reason: item.reason,
    }
}

fn export_probe_dto(probe: LedgerPackageExportProbe) -> LedgerPackageExportProbeDto {
    LedgerPackageExportProbeDto {
        exported_at_ms: probe.exported_at_ms,
        account_rows: probe.account_rows,
        ledger_rows: probe.ledger_rows,
        ledger_format: probe.ledger_format,
        v2_reasons: probe.v2_reasons,
        warnings: probe.warnings,
        referenced_photos: probe.referenced_photos,
        included_photos: probe.included_photos,
        missing_photos: probe.missing_photos,
        unsupported_photos: probe.unsupported_photos,
        invalid_refs: probe.invalid_refs,
        accounts_csv_bytes: probe.accounts_csv_bytes,
        ledger_csv_bytes: probe.ledger_csv_bytes,
        included_photo_bytes: probe.included_photo_bytes,
        manifest_bytes: probe.manifest_bytes,
        required_export_bytes: probe.required_export_bytes,
    }
}

fn export_report_dto(report: LedgerPackageExportReport) -> LedgerPackageExportReportDto {
    LedgerPackageExportReportDto {
        path: report.path,
        account_rows: report.account_rows,
        ledger_rows: report.ledger_rows,
        ledger_format: report.ledger_format,
        photos_included: report.photos_included,
        photo_bytes: report.photo_bytes,
        photos_skipped_missing: report.photos_skipped_missing,
        photos_skipped_unsupported: report.photos_skipped_unsupported,
        photos_skipped_invalid: report.photos_skipped_invalid,
        missing_photos: report
            .missing_photos
            .into_iter()
            .map(export_skip_dto)
            .collect(),
        unsupported_photos: report
            .unsupported_photos
            .into_iter()
            .map(export_skip_dto)
            .collect(),
        invalid_refs: report
            .invalid_refs
            .into_iter()
            .map(export_skip_dto)
            .collect(),
    }
}

fn validate_ledger_export_out_path(
    out_path: &Path,
    photo_root: &Path,
    db_path: &Path,
) -> Result<(), BridgeError> {
    let invalid = || ledger_bridge_err("export_write_error", "输出路径必须位于 App 临时目录");
    let raw = out_path.to_string_lossy();
    if raw.is_empty()
        || raw.chars().any(|ch| (ch as u32) < 0x20 || ch == '\u{7f}')
        || !out_path.is_absolute()
    {
        return Err(invalid());
    }
    if out_path
        .components()
        .any(|component| matches!(component, std::path::Component::ParentDir))
    {
        return Err(invalid());
    }
    let Some(file_name) = out_path.file_name().and_then(|name| name.to_str()) else {
        return Err(invalid());
    };
    let lower_name = file_name.to_ascii_lowercase();
    if lower_name.len() <= 4 || !lower_name.ends_with(".zip") {
        return Err(invalid());
    }
    let Some(parent) = out_path.parent() else {
        return Err(invalid());
    };
    let Ok(parent_canonical) = std::fs::canonicalize(parent) else {
        return Err(invalid());
    };
    if !parent_canonical.is_dir() {
        return Err(invalid());
    }
    if let Ok(photo_canonical) = std::fs::canonicalize(photo_root) {
        if parent_canonical.starts_with(&photo_canonical) {
            return Err(invalid());
        }
    }
    let mut allowed_roots: Vec<PathBuf> = Vec::new();
    if let Some(db_dir) = db_path.parent() {
        if let Ok(root) = std::fs::canonicalize(db_dir) {
            allowed_roots.push(root);
        }
    }
    if let Some(app_data) = db_path.parent().and_then(|parent| parent.parent()) {
        for name in ["cache", "code_cache"] {
            if let Ok(root) = std::fs::canonicalize(app_data.join(name)) {
                allowed_roots.push(root);
            }
        }
    }
    if allowed_roots
        .iter()
        .any(|root| parent_canonical.starts_with(root))
    {
        Ok(())
    } else {
        Err(invalid())
    }
}

pub(crate) fn ledger_package_export_probe(
    book_id: i64,
    utc_offset_ms: i64,
    exported_at_ms: i64,
) -> Result<LedgerPackageExportProbeDto, BridgeError> {
    let result: Result<LedgerPackageExportProbeDto, BridgeError> = (|| {
        let (_, _, photo_root) = crate::api_impl::backup::rstar_paths()?;
        let snapshot = crate::api::with_conn(|conn| {
            build_ledger_package_export_snapshot(
                conn,
                LedgerPackageExportOptions {
                    book_id,
                    utc_offset_ms,
                    exported_at_ms,
                    photo_root,
                    out_path: PathBuf::new(),
                    available_bytes: i64::MAX,
                },
            )
        })?;
        let probe = probe_ledger_package_export_snapshot(&snapshot)?;
        Ok(export_probe_dto(probe))
    })();
    result.map_err(normalize_ledger_bridge_error)
}

pub(crate) fn ledger_package_export_begin(
    book_id: i64,
    utc_offset_ms: i64,
    exported_at_ms: i64,
    photo_root: String,
    out_path: String,
    available_bytes: i64,
) -> Result<LedgerPackageExportSessionDto, BridgeError> {
    let result: Result<LedgerPackageExportSessionDto, BridgeError> = (|| {
        let photo_root_path = PathBuf::from(&photo_root);
        let out_path_path = PathBuf::from(&out_path);
        if photo_root_path.as_os_str().is_empty() || !photo_root_path.is_absolute() {
            return Err(ledger_bridge_err("export_write_error", "照片根目录无效"));
        }
        let (db_path, _, _) = crate::api_impl::backup::rstar_paths()?;
        validate_ledger_export_out_path(&out_path_path, &photo_root_path, &db_path)?;
        {
            let mut table = lock_export_sessions();
            table.prune_expired(Instant::now());
            if table.has_active() {
                return Err(ledger_bridge_err("export_busy", "已有导出会话进行中"));
            }
        }
        let opts = LedgerPackageExportOptions {
            book_id,
            utc_offset_ms,
            exported_at_ms,
            photo_root: photo_root_path,
            out_path: out_path_path,
            available_bytes,
        };
        let snapshot =
            crate::api::with_conn(|conn| build_ledger_package_export_snapshot(conn, opts.clone()))?;
        // DB 锁已释放；照片扫描、限额与空间预检都在锁外。
        let scan = scan_ledger_package_export_snapshot(&snapshot)?;
        if available_bytes < scan.required_export_bytes {
            return Err(ledger_bridge_err("insufficient_space", "可用空间不足"));
        }
        let session_id = {
            let mut table = lock_export_sessions();
            table.prune_expired(Instant::now());
            if table.has_active() {
                return Err(ledger_bridge_err("export_busy", "已有导出会话进行中"));
            }
            let id = table.allocate_id();
            table.sessions.insert(
                id,
                ExportSession::new(
                    i64::try_from(scan.included_photos).unwrap_or(i64::MAX),
                    scan.ledger_rows,
                ),
            );
            id
        };
        let spawn = std::thread::Builder::new()
            .name(format!("ledger-package-export-{session_id}"))
            .spawn(move || ledger_package_export_worker_entry(session_id, snapshot));
        if spawn.is_err() {
            lock_export_sessions().sessions.remove(&session_id);
            return Err(ledger_bridge_err("internal_error", "启动导出线程失败"));
        }
        Ok(LedgerPackageExportSessionDto { session_id })
    })();
    result.map_err(normalize_ledger_bridge_error)
}

pub(crate) fn ledger_package_export_poll(
    session_id: i64,
) -> Result<LedgerPackageExportProgressDto, BridgeError> {
    let result: Result<LedgerPackageExportProgressDto, BridgeError> = (|| {
        let mut table = lock_export_sessions();
        table.prune_expired(Instant::now());
        let Some(session) = table.sessions.get(&session_id) else {
            return Err(ledger_bridge_err(
                "session_not_found",
                "导出会话不存在或已过期",
            ));
        };
        Ok(LedgerPackageExportProgressDto {
            state: session.state,
            processed_photos: session.processed_photos,
            total_photos: session.total_photos,
            processed_rows: session.processed_rows,
            total_rows: session.total_rows,
            result: session.result.clone(),
            error_code: session.error_code.clone(),
        })
    })();
    result.map_err(normalize_ledger_bridge_error)
}

pub(crate) fn ledger_package_export_cancel(session_id: i64) -> Result<bool, BridgeError> {
    let result: Result<bool, BridgeError> = (|| {
        let mut table = lock_export_sessions();
        table.prune_expired(Instant::now());
        let Some(session) = table.sessions.get_mut(&session_id) else {
            return Err(ledger_bridge_err(
                "session_not_found",
                "导出会话不存在或已过期",
            ));
        };
        if session.state == PhotoExportStateDto::Running {
            session.state = PhotoExportStateDto::Canceling;
            Ok(true)
        } else {
            Ok(false)
        }
    })();
    result.map_err(normalize_ledger_bridge_error)
}

fn ledger_package_export_is_canceled(session_id: i64) -> bool {
    lock_export_sessions()
        .sessions
        .get(&session_id)
        .is_some_and(|session| session.state == PhotoExportStateDto::Canceling)
}

fn ledger_package_export_update_progress(session_id: i64, progress: &LedgerPackageExportProgress) {
    let mut table = lock_export_sessions();
    if let Some(session) = table.sessions.get_mut(&session_id) {
        if session.is_active() {
            session.processed_photos = progress.processed_photos;
            session.processed_rows = progress.processed_rows;
            if progress.total_photos > 0 {
                session.total_photos = progress.total_photos;
            }
            if progress.total_rows > 0 {
                session.total_rows = progress.total_rows;
            }
        }
    }
}

fn enter_ledger_export_finalizing(session_id: i64) -> bool {
    let mut table = lock_export_sessions();
    match table.sessions.get_mut(&session_id) {
        Some(session)
            if session.state == PhotoExportStateDto::Running
                || session.state == PhotoExportStateDto::Finalizing =>
        {
            session.state = PhotoExportStateDto::Finalizing;
            true
        }
        Some(session) if session.state == PhotoExportStateDto::Canceling => {
            session.state = PhotoExportStateDto::Canceled;
            session.result = None;
            session.error_code = Some(format!("{LEDGER_PKG_ERR_PREFIX}canceled"));
            session.terminal_at = Some(Instant::now());
            false
        }
        _ => false,
    }
}

fn finish_export_session_done(session_id: i64, report: LedgerPackageExportReport) {
    let dto = export_report_dto(report);
    let mut table = lock_export_sessions();
    if let Some(session) = table.sessions.get_mut(&session_id) {
        let total_photos = dto.photos_included.max(session.total_photos);
        let total_rows = dto.ledger_rows.max(session.total_rows);
        session.state = PhotoExportStateDto::Done;
        session.processed_photos = total_photos;
        session.total_photos = total_photos;
        session.processed_rows = total_rows;
        session.total_rows = total_rows;
        session.result = Some(dto);
        session.error_code = None;
        session.terminal_at = Some(Instant::now());
    }
}

fn finish_export_session_failed(session_id: i64, code: &str) {
    let mut table = lock_export_sessions();
    if let Some(session) = table.sessions.get_mut(&session_id) {
        if session.is_active() {
            session.state = PhotoExportStateDto::Failed;
            session.result = None;
            session.error_code = Some(code.to_string());
            session.terminal_at = Some(Instant::now());
        }
    }
}

fn finish_export_session_canceled(session_id: i64) {
    let mut table = lock_export_sessions();
    if let Some(session) = table.sessions.get_mut(&session_id) {
        if session.is_active() {
            session.state = PhotoExportStateDto::Canceled;
            session.result = None;
            session.error_code = Some(format!("{LEDGER_PKG_ERR_PREFIX}canceled"));
            session.terminal_at = Some(Instant::now());
        }
    }
}

fn ledger_export_part_path(out_path: &Path) -> PathBuf {
    let mut os = out_path.as_os_str().to_os_string();
    os.push(".part");
    PathBuf::from(os)
}

fn cleanup_ledger_export_part(out_path: &Path) {
    let _ = std::fs::remove_file(ledger_export_part_path(out_path));
}

fn ledger_package_export_worker_entry(
    session_id: i64,
    snapshot: rstar_storage::ledger_package_export::LedgerPackageExportSnapshot,
) {
    let out_path = snapshot.opts.out_path.clone();
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        run_ledger_package_export_worker(session_id, &snapshot)
    }));
    match result {
        Ok(Ok(report)) => finish_export_session_done(session_id, report),
        Ok(Err(err)) => {
            let code = stable_code_from_message(&err.message);
            if code.ends_with(":canceled") {
                finish_export_session_canceled(session_id);
            } else {
                finish_export_session_failed(session_id, &code);
            }
            cleanup_ledger_export_part(&out_path);
        }
        Err(_) => {
            cleanup_ledger_export_part(&out_path);
            finish_export_session_failed(
                session_id,
                &format!("{LEDGER_PKG_ERR_PREFIX}internal_error"),
            );
        }
    }
}

fn run_ledger_package_export_worker(
    session_id: i64,
    snapshot: &rstar_storage::ledger_package_export::LedgerPackageExportSnapshot,
) -> Result<LedgerPackageExportReport, BridgeError> {
    let is_canceled = || ledger_package_export_is_canceled(session_id);
    let on_progress = |progress: &LedgerPackageExportProgress| {
        ledger_package_export_update_progress(session_id, progress);
        #[cfg(test)]
        if (progress.total_photos > 0 || progress.processed_photos > 0)
            && FORCE_EXPORT_PROGRESS_PANIC.swap(false, std::sync::atomic::Ordering::SeqCst)
        {
            panic!("forced ledger package export progress panic");
        }
    };
    let enter_finalizing = || enter_ledger_export_finalizing(session_id);
    let hooks = LedgerPackageExportHooks {
        is_canceled: Some(&is_canceled),
        on_progress: Some(&on_progress),
        enter_finalizing: Some(&enter_finalizing),
    };
    run_ledger_package_export(snapshot, &hooks).map_err(BridgeError::from)
}

#[cfg(test)]
pub(crate) fn reset_ledger_package_sessions_for_test() {
    *lock_import_sessions() = ImportSessionTable::new();
    *lock_export_sessions() = ExportSessionTable::new();
    FORCE_IMPORT_POST_STAGE_PANIC.store(false, std::sync::atomic::Ordering::SeqCst);
    FORCE_IMPORT_POST_STAGE_REWRITE.store(false, std::sync::atomic::Ordering::SeqCst);
    FORCE_EXPORT_PROGRESS_PANIC.store(false, std::sync::atomic::Ordering::SeqCst);
}

#[cfg(test)]
pub(crate) fn force_ledger_package_import_post_stage_panic_for_test() {
    FORCE_IMPORT_POST_STAGE_PANIC.store(true, std::sync::atomic::Ordering::SeqCst);
}

#[cfg(test)]
pub(crate) fn force_ledger_package_import_post_stage_rewrite_for_test() {
    FORCE_IMPORT_POST_STAGE_REWRITE.store(true, std::sync::atomic::Ordering::SeqCst);
}

#[cfg(test)]
pub(crate) fn force_ledger_package_export_progress_panic_for_test() {
    FORCE_EXPORT_PROGRESS_PANIC.store(true, std::sync::atomic::Ordering::SeqCst);
}

#[cfg(test)]
pub(crate) fn prepare_ledger_package_import_session_for_test(
    session_id: i64,
    state: PhotoImportStateDto,
    cancel_code: &str,
) {
    let mut table = lock_import_sessions();
    table.prune_expired(Instant::now());
    table.next_id = table.next_id.max(session_id.saturating_add(1));
    let mut session = ImportSession::new(0, 0, cancel_code.to_string());
    session.state = state;
    table.sessions.insert(session_id, session);
}

#[cfg(test)]
pub(crate) fn prepare_ledger_package_export_session_for_test(
    session_id: i64,
    state: PhotoExportStateDto,
) {
    let mut table = lock_export_sessions();
    table.prune_expired(Instant::now());
    table.next_id = table.next_id.max(session_id.saturating_add(1));
    let mut session = ExportSession::new(0, 0);
    session.state = state;
    table.sessions.insert(session_id, session);
}

#[cfg(test)]
pub(crate) fn run_ledger_package_import_worker_for_test(
    session_id: i64,
    package_path: PathBuf,
    opts: LedgerPackageImportOptions,
    plan: LedgerPackageImportPlan,
) {
    ledger_package_import_worker_entry(session_id, package_path, opts, plan);
}

#[cfg(test)]
pub(crate) fn run_ledger_package_export_worker_for_test(
    session_id: i64,
    snapshot: rstar_storage::ledger_package_export::LedgerPackageExportSnapshot,
) {
    ledger_package_export_worker_entry(session_id, snapshot);
}
