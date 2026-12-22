//! `api_impl::photo` — 由 `api.rs` 薄转发调用；公开 DTO/签名见 [`crate::api`]。

use std::collections::{BTreeSet, HashMap};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use rusqlite::Connection;

use crate::api::*;
use crate::api_impl::core::with_writable_book_resolved_gate;
use rstar_storage::photo_export_package::{
    build_photo_export_snapshot, probe_photo_export_snapshot, run_photo_export,
    scan_photo_export_snapshot, PhotoExportHooks, PhotoExportOptions, PhotoExportProgress,
    PhotoExportReport, PhotoExportSnapshot,
};
use rstar_storage::photo_package::{
    apply_staged_photo_package, preinspect_photo_package, probe_package_summary,
    probe_preinspection_summary, stage_photo_package, PhotoImportHooks, PhotoImportMode,
    PhotoImportOptions, PhotoImportProgress, PhotoImportReport, StagedPhotoPackage,
    SPACE_RESERVED_BYTES,
};
use rstar_storage::photo_sync::ImportOrphanProtection;
use rstar_storage::repo::{BookRepo, ConfigRepo};
use rstar_storage::StorageError;

const PHOTO_PKG_ERR_PREFIX: &str = "PHOTO_PKG_ERR:";
const IMPORT_SESSION_TTL: Duration = Duration::from_millis(600_000);
const PHOTO_EXPORT_ERR_PREFIX: &str = "PHOTO_EXPORT_ERR:";
const EXPORT_SESSION_TTL: Duration = Duration::from_millis(600_000);

fn photo_pkg_err(code: &str, detail: &str) -> StorageError {
    StorageError::Invalid(format!("{PHOTO_PKG_ERR_PREFIX}{code}: {detail}"))
}

fn photo_pkg_bridge_err(code: &str, detail: &str) -> BridgeError {
    BridgeError {
        message: format!("{PHOTO_PKG_ERR_PREFIX}{code}: {detail}"),
    }
}

fn photo_error_code_from_message(message: &str) -> String {
    if let Some(pos) = message.find(PHOTO_PKG_ERR_PREFIX) {
        let rest = &message[pos + PHOTO_PKG_ERR_PREFIX.len()..];
        let code = rest.split(':').next().unwrap_or("").trim();
        if !code.is_empty() && code.bytes().all(|b| b.is_ascii_lowercase() || b == b'_') {
            return format!("{PHOTO_PKG_ERR_PREFIX}{code}");
        }
    }
    format!("{PHOTO_PKG_ERR_PREFIX}internal_error")
}

/// 公开 photo 入口的统一错误归一化：稳定码消息必须以 `PHOTO_PKG_ERR:<code>` 开头。
fn normalize_photo_bridge_error(err: BridgeError) -> BridgeError {
    let message = err.message;
    if let Some(pos) = message.find(PHOTO_PKG_ERR_PREFIX) {
        let rest = &message[pos + PHOTO_PKG_ERR_PREFIX.len()..];
        let (code, detail) = match rest.split_once(':') {
            Some((code, detail)) => (code.trim(), detail.trim()),
            None => (rest.trim(), ""),
        };
        if !code.is_empty() && code.bytes().all(|b| b.is_ascii_lowercase() || b == b'_') {
            let message = if detail.is_empty() {
                format!("{PHOTO_PKG_ERR_PREFIX}{code}")
            } else {
                format!("{PHOTO_PKG_ERR_PREFIX}{code}: {detail}")
            };
            return BridgeError { message };
        }
    }
    for prefix in ["CSV_ERR:", "XLSX_ERR:"] {
        if let Some(pos) = message.find(prefix) {
            return BridgeError {
                message: message[pos..].trim().to_string(),
            };
        }
    }
    let fallback = if message.contains("文件 IO 错误") {
        "photo_storage_error"
    } else {
        "internal_error"
    };
    BridgeError {
        message: format!("{PHOTO_PKG_ERR_PREFIX}{fallback}: {message}"),
    }
}

#[derive(Debug, Clone)]
struct ImportSession {
    state: PhotoImportStateDto,
    processed_photos: i64,
    total_photos: i64,
    processed_rows: i64,
    total_rows: i64,
    result: Option<PhotoImportReportDto>,
    error_code: Option<String>,
    terminal_at: Option<Instant>,
}

impl ImportSession {
    fn new(total_photos: i64) -> Self {
        Self {
            state: PhotoImportStateDto::Running,
            processed_photos: 0,
            total_photos,
            processed_rows: 0,
            total_rows: 0,
            result: None,
            error_code: None,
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
                .is_some_and(|at| now.saturating_duration_since(at) >= IMPORT_SESSION_TTL)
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

static PHOTO_IMPORT_SESSIONS: OnceLock<Mutex<ImportSessionTable>> = OnceLock::new();

fn import_sessions() -> &'static Mutex<ImportSessionTable> {
    PHOTO_IMPORT_SESSIONS.get_or_init(|| Mutex::new(ImportSessionTable::new()))
}

/// 串行化「新会话登记」与「孤儿清理取活跃集合 + 扫 staging」，避免清理把刚登记的新会话 staging 当孤儿删掉。
static IMPORT_SESSION_REGISTRATION_LOCK: Mutex<()> = Mutex::new(());

fn lock_import_sessions() -> std::sync::MutexGuard<'static, ImportSessionTable> {
    import_sessions()
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn lock_import_registration() -> std::sync::MutexGuard<'static, ()> {
    IMPORT_SESSION_REGISTRATION_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn active_import_staging_sessions() -> BTreeSet<i64> {
    let mut table = lock_import_sessions();
    table.prune_expired(Instant::now());
    table
        .sessions
        .iter()
        .filter(|(_, session)| session.is_active())
        .map(|(id, _)| *id)
        .collect()
}

struct BeginTarget {
    batch_id: i64,
    row_count: i64,
    file_name: String,
    imported_at_ms: i64,
}

fn current_live_book_id(conn: &Connection) -> Result<Option<i64>, StorageError> {
    if let Some(saved) = ConfigRepo::new(conn).get_i64(crate::api::CONFIG_CURRENT_BOOK)? {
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

fn current_live_book_for_write(conn: &Connection) -> Result<i64, StorageError> {
    current_live_book_id(conn)?
        .ok_or_else(|| photo_pkg_err("no_current_book", "当前没有未删除账本"))
}

fn photo_import_report_dto(report: PhotoImportReport) -> PhotoImportReportDto {
    PhotoImportReportDto {
        total: report.total,
        imported: report.imported,
        skipped: report.skipped,
        batch_id: report.batch_id,
        issues: report
            .issues
            .into_iter()
            .map(|issue| CsvRowIssueDto {
                line: issue.line,
                code: issue.code,
                reason: issue.reason,
            })
            .collect(),
        photos_linked: report.photos_linked,
        photos_written: report.photos_written,
        photos_reused: report.photos_reused,
        mode: match report.mode {
            PhotoImportMode::New => PhotoImportModeDto::New,
            PhotoImportMode::SupplementExisting => PhotoImportModeDto::SupplementExisting,
        },
        affected_rows: report.affected_rows,
        supplemented_batch_id: report.supplemented_batch_id,
        supplement_id: report.supplement_id,
    }
}

fn photo_import_probe_dto(
    probe: rstar_storage::photo_package::PhotoImportProbe,
) -> PhotoImportProbeDto {
    PhotoImportProbeDto {
        total_photos: probe.total_photos,
        total_uncompressed_bytes: probe.total_uncompressed_bytes,
        supplement_target_batch_id: probe.supplement_target_batch_id,
        supplement_target_row_count: probe.supplement_target_row_count,
        supplement_target_file_name: probe.supplement_target_file_name,
        supplement_target_imported_at_ms: probe.supplement_target_imported_at_ms,
        conflict_rows: probe.conflict_rows,
        conflict_items: probe
            .conflict_items
            .into_iter()
            .map(|item| PhotoImportConflictRowDto {
                data_row: item.data_row,
                existing_photo_count: item.existing_photo_count,
            })
            .collect(),
        invalid_img_rows: probe.invalid_img_rows,
    }
}

fn photo_supplement_dto(
    record: rstar_storage::photo_package::PhotoSupplementRecord,
) -> PhotoSupplementDto {
    PhotoSupplementDto {
        supplement_id: record.supplement_id,
        batch_id: record.batch_id,
        created_at_ms: record.created_at_ms,
        affected_rows: record.affected_rows,
        source_file_name: record.source_file_name,
        undone_at_ms: record.undone_at_ms,
    }
}

pub(crate) fn photo_import_probe(path: String) -> Result<PhotoImportProbeDto, BridgeError> {
    let result: Result<PhotoImportProbeDto, BridgeError> = (|| {
        let package_path = PathBuf::from(path);
        let inspection = rstar_storage::photo_package::inspect_photo_package(&package_path)?;
        let probe = crate::api::with_conn(|conn| {
            let Some(book_id) = current_live_book_id(conn)? else {
                return Ok(rstar_storage::photo_package::PhotoImportProbe {
                    total_photos: inspection.total_photos,
                    total_uncompressed_bytes: inspection.total_photo_bytes,
                    ..Default::default()
                });
            };
            probe_package_summary(conn, book_id, &inspection)
        })?;
        Ok(photo_import_probe_dto(probe))
    })();
    result.map_err(normalize_photo_bridge_error)
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn photo_import_begin(
    path: String,
    source_file_name: String,
    photo_root: String,
    now_ms: i64,
    utc_offset_ms: i64,
    allow_duplicate: bool,
    mode: PhotoImportModeDto,
    available_bytes: i64,
) -> Result<PhotoImportSessionDto, BridgeError> {
    let result: Result<PhotoImportSessionDto, BridgeError> = (|| {
        let package_path = PathBuf::from(&path);
        let photo_root_path = PathBuf::from(&photo_root);
        let pre = preinspect_photo_package(&package_path)?;
        let required = pre
            .total_uncompressed_bytes
            .saturating_add(SPACE_RESERVED_BYTES);
        if available_bytes < required {
            return Err(photo_pkg_bridge_err("insufficient_space", "可用空间不足"));
        }
        {
            let mut table = lock_import_sessions();
            table.prune_expired(Instant::now());
            if table.has_active() {
                return Err(photo_pkg_bridge_err("import_busy", "已有导入会话进行中"));
            }
        }
        let storage_mode = match mode {
            PhotoImportModeDto::New => PhotoImportMode::New,
            PhotoImportModeDto::SupplementExisting => PhotoImportMode::SupplementExisting,
        };
        let target = crate::api::with_conn(|conn| {
            let book_id = current_live_book_for_write(conn)?;
            let probe = probe_preinspection_summary(conn, book_id, &pre)?;
            match storage_mode {
                PhotoImportMode::New => {
                    if !allow_duplicate && probe.supplement_target_batch_id != 0 {
                        return Err(StorageError::Invalid(format!(
                            "{}duplicate: 文件已于批次 #{} 导入，如需重复导入请允许重复",
                            pre.ledger_kind.err_prefix(),
                            probe.supplement_target_batch_id
                        )));
                    }
                    Ok(BeginTarget {
                        batch_id: 0,
                        row_count: 0,
                        file_name: String::new(),
                        imported_at_ms: 0,
                    })
                }
                PhotoImportMode::SupplementExisting => {
                    if probe.supplement_target_batch_id == 0 {
                        return Err(photo_pkg_err(
                            "supplement_batch_not_found",
                            "未找到来源一致的既有导入批次",
                        ));
                    }
                    if probe.conflict_rows > 0 || probe.invalid_img_rows > 0 {
                        return Err(photo_pkg_err(
                            "supplement_target_has_photos",
                            "目标账单已有图片或图片记录异常，不能补图",
                        ));
                    }
                    Ok(BeginTarget {
                        batch_id: probe.supplement_target_batch_id,
                        row_count: probe.supplement_target_row_count,
                        file_name: probe.supplement_target_file_name,
                        imported_at_ms: probe.supplement_target_imported_at_ms,
                    })
                }
            }
        })?;
        let session_id = {
            let _registration = lock_import_registration();
            let mut table = lock_import_sessions();
            table.prune_expired(Instant::now());
            if table.has_active() {
                return Err(photo_pkg_bridge_err("import_busy", "已有导入会话进行中"));
            }
            let id = table.allocate_id();
            table
                .sessions
                .insert(id, ImportSession::new(pre.total_photos));
            id
        };
        let opts = PhotoImportOptions {
            source_file_name,
            photo_root: photo_root_path,
            session_id,
            now_ms,
            utc_offset_ms,
            allow_duplicate,
            mode: storage_mode,
            available_bytes,
        };
        let spawn = std::thread::Builder::new()
            .name(format!("photo-import-{session_id}"))
            .spawn(move || photo_import_worker_entry(session_id, package_path, opts));
        if spawn.is_err() {
            lock_import_sessions().sessions.remove(&session_id);
            return Err(photo_pkg_bridge_err("internal_error", "启动导入线程失败"));
        }
        Ok(PhotoImportSessionDto {
            session_id,
            supplement_target_batch_id: target.batch_id,
            supplement_target_row_count: target.row_count,
            supplement_target_file_name: target.file_name,
            supplement_target_imported_at_ms: target.imported_at_ms,
        })
    })();
    result.map_err(normalize_photo_bridge_error)
}

pub(crate) fn photo_import_poll(session_id: i64) -> Result<PhotoImportProgressDto, BridgeError> {
    let result: Result<PhotoImportProgressDto, BridgeError> = (|| {
        let mut table = lock_import_sessions();
        table.prune_expired(Instant::now());
        let Some(session) = table.sessions.get(&session_id) else {
            return Err(photo_pkg_bridge_err(
                "session_not_found",
                "导入会话不存在或已过期",
            ));
        };
        Ok(PhotoImportProgressDto {
            state: session.state,
            processed_photos: session.processed_photos,
            total_photos: session.total_photos,
            processed_rows: session.processed_rows,
            total_rows: session.total_rows,
            result: session.result.clone(),
            error_code: session.error_code.clone(),
        })
    })();
    result.map_err(normalize_photo_bridge_error)
}

pub(crate) fn photo_import_cancel(session_id: i64) -> Result<bool, BridgeError> {
    let result: Result<bool, BridgeError> = (|| {
        let mut table = lock_import_sessions();
        table.prune_expired(Instant::now());
        let Some(session) = table.sessions.get_mut(&session_id) else {
            return Err(photo_pkg_bridge_err(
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
    result.map_err(normalize_photo_bridge_error)
}

fn photo_import_is_canceled(session_id: i64) -> bool {
    lock_import_sessions()
        .sessions
        .get(&session_id)
        .is_some_and(|session| session.state == PhotoImportStateDto::Canceling)
}

fn photo_import_update_progress(session_id: i64, progress: &PhotoImportProgress) {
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

fn cleanup_import_staging(photo_root: &Path, session_id: i64) {
    let _ = std::fs::remove_dir_all(
        photo_root
            .join(".import-staging")
            .join(session_id.to_string()),
    );
}

fn finish_import_session_done(session_id: i64, report: PhotoImportReport) {
    let dto = photo_import_report_dto(report);
    let mut table = lock_import_sessions();
    if let Some(session) = table.sessions.get_mut(&session_id) {
        let total_photos = dto.photos_linked.max(session.total_photos);
        let total_rows = dto.total.max(session.total_rows);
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

fn finish_import_session_failed(session_id: i64, message: &str, photo_root: &Path) {
    let code = photo_error_code_from_message(message);
    let mut table = lock_import_sessions();
    if let Some(session) = table.sessions.get_mut(&session_id) {
        if session.is_active() {
            session.state = PhotoImportStateDto::Failed;
            session.result = None;
            session.error_code = Some(code);
            session.terminal_at = Some(Instant::now());
        }
    }
    drop(table);
    cleanup_import_staging(photo_root, session_id);
}

fn finish_import_session_canceled(session_id: i64, photo_root: &Path) {
    let mut table = lock_import_sessions();
    if let Some(session) = table.sessions.get_mut(&session_id) {
        if session.is_active() {
            session.state = PhotoImportStateDto::Canceled;
            session.result = None;
            session.error_code = Some(format!("{PHOTO_PKG_ERR_PREFIX}canceled"));
            session.terminal_at = Some(Instant::now());
        }
    }
    drop(table);
    cleanup_import_staging(photo_root, session_id);
}

#[cfg(test)]
static FORCE_WORKER_PANIC: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

fn photo_import_worker_entry(session_id: i64, package_path: PathBuf, opts: PhotoImportOptions) {
    let photo_root = opts.photo_root.clone();
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        run_import_worker(session_id, &package_path, &opts)
    }));
    if result.is_err() {
        let mut table = lock_import_sessions();
        if let Some(session) = table.sessions.get_mut(&session_id) {
            if session.is_active() {
                session.state = PhotoImportStateDto::Failed;
                session.result = None;
                session.error_code = Some(format!("{PHOTO_PKG_ERR_PREFIX}internal_error"));
                session.terminal_at = Some(Instant::now());
            }
        }
        drop(table);
        cleanup_import_staging(&photo_root, session_id);
    }
}

fn run_import_worker(session_id: i64, package_path: &Path, opts: &PhotoImportOptions) {
    #[cfg(test)]
    if FORCE_WORKER_PANIC.swap(false, std::sync::atomic::Ordering::SeqCst) {
        panic!("forced photo import worker panic");
    }
    let is_canceled = || photo_import_is_canceled(session_id);
    let on_progress = |progress: &PhotoImportProgress| {
        photo_import_update_progress(session_id, progress);
    };
    let hooks = PhotoImportHooks {
        is_canceled: Some(&is_canceled),
        on_progress: Some(&on_progress),
    };
    let staged = match stage_photo_package(package_path, opts, &hooks) {
        Ok(staged) => staged,
        Err(err) => {
            let message = err.to_string();
            let canceled = photo_error_code_from_message(&message)
                == format!("{PHOTO_PKG_ERR_PREFIX}canceled");
            let state = {
                let table = lock_import_sessions();
                table.sessions.get(&session_id).map(|session| session.state)
            };
            if canceled || state == Some(PhotoImportStateDto::Canceling) {
                finish_import_session_canceled(session_id, &opts.photo_root);
            } else {
                finish_import_session_failed(session_id, &message, &opts.photo_root);
            }
            return;
        }
    };
    let proceed = {
        let mut table = lock_import_sessions();
        match table.sessions.get_mut(&session_id) {
            Some(session) if session.state == PhotoImportStateDto::Canceling => {
                session.state = PhotoImportStateDto::Canceled;
                session.result = None;
                session.error_code = Some(format!("{PHOTO_PKG_ERR_PREFIX}canceled"));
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
        cleanup_import_staging(&opts.photo_root, session_id);
        return;
    }
    match photo_import_finalize_on(session_id, opts, staged, &hooks) {
        Ok(report) => finish_import_session_done(session_id, report),
        Err(err) => finish_import_session_failed(session_id, &err.message, &opts.photo_root),
    }
}

/// worker 最终短临界区：只调用一次写门，内部完成复检、落位与提交。
fn photo_import_finalize_on(
    _session_id: i64,
    opts: &PhotoImportOptions,
    staged: StagedPhotoPackage,
    hooks: &PhotoImportHooks<'_>,
) -> Result<PhotoImportReport, BridgeError> {
    with_writable_book_resolved_gate(current_live_book_for_write, |conn| {
        let book_id = current_live_book_for_write(conn)?;
        apply_staged_photo_package(conn, book_id, opts, staged, hooks)
    })
}

pub(crate) fn cleanup_photo_import_orphans(
    photo_root: String,
    now_ms: i64,
) -> Result<i64, BridgeError> {
    let photo_root = PathBuf::from(photo_root);
    let result: Result<i64, BridgeError> =
        with_writable_book_resolved_gate(current_live_book_for_write, |conn| {
            let book_id = current_live_book_for_write(conn)?;
            // 写门内与 begin 的新会话登记串行化，再取活跃集合，避免新会话 staging 被当孤儿清理。
            let _registration = lock_import_registration();
            let protection = ImportOrphanProtection {
                active_created_keys: BTreeSet::new(),
                active_staging_sessions: active_import_staging_sessions(),
            };
            let removed = rstar_storage::photo_sync::prune_import_orphans(
                conn,
                &photo_root,
                book_id,
                now_ms,
                &protection,
            )?;
            Ok(i64::try_from(removed).unwrap_or(i64::MAX))
        });
    result.map_err(normalize_photo_bridge_error)
}

pub(crate) fn undo_photo_supplement(
    supplement_id: i64,
    now_ms: i64,
) -> Result<PhotoImportUndoReportDto, BridgeError> {
    let result: Result<PhotoImportUndoReportDto, BridgeError> = (|| {
        let photo_root = crate::api_impl::backup::rstar_paths()?.2;
        let report = with_writable_book_resolved_gate(current_live_book_for_write, |conn| {
            let book_id = current_live_book_for_write(conn)?;
            rstar_storage::photo_package::undo_photo_supplement(
                conn,
                book_id,
                &photo_root,
                supplement_id,
                now_ms,
            )
        })?;
        Ok(PhotoImportUndoReportDto {
            supplement_id: report.supplement_id,
            affected_rows: report.affected_rows,
            removed_keys: report.removed_keys,
            removed_files: report.removed_files,
        })
    })();
    result.map_err(normalize_photo_bridge_error)
}

pub(crate) fn list_photo_supplements(
    batch_id: i64,
) -> Result<Vec<PhotoSupplementDto>, BridgeError> {
    let result: Result<Vec<PhotoSupplementDto>, BridgeError> = crate::api::with_conn(|conn| {
        let book_id = current_live_book_for_write(conn)?;
        let records =
            rstar_storage::photo_package::list_photo_supplements(conn, book_id, batch_id)?;
        Ok(records.into_iter().map(photo_supplement_dto).collect())
    });
    result.map_err(normalize_photo_bridge_error)
}

/// 把某账本照片目录打包为 ZIP（含 manifest.csv）。
pub(crate) fn export_photos_zip(
    book_id: i64,
    book_dir: String,
    out_path: String,
) -> Result<PhotoZipDto, BridgeError> {
    let report = rstar_storage::photo_export::export_book_photos_zip(
        book_id,
        std::path::Path::new(&book_dir),
        std::path::Path::new(&out_path),
    )?;
    Ok(PhotoZipDto {
        path: out_path,
        files: i64::try_from(report.files).unwrap_or(0),
        bytes: i64::try_from(report.bytes).unwrap_or(0),
    })
}

// ---------------------------------------------------------------------------
// 图文包导出（ADR-0092）：只读预检 + 独立会话表 + 无锁 worker
// ---------------------------------------------------------------------------

fn photo_export_bridge_err(code: &str, detail: &str) -> BridgeError {
    BridgeError {
        message: format!("{PHOTO_EXPORT_ERR_PREFIX}{code}: {detail}"),
    }
}

fn photo_export_error_code_from_message(message: &str) -> String {
    if let Some(pos) = message.find(PHOTO_EXPORT_ERR_PREFIX) {
        let rest = &message[pos + PHOTO_EXPORT_ERR_PREFIX.len()..];
        let code = rest.split(':').next().unwrap_or("").trim();
        if !code.is_empty() && code.bytes().all(|b| b.is_ascii_lowercase() || b == b'_') {
            return format!("{PHOTO_EXPORT_ERR_PREFIX}{code}");
        }
    }
    format!("{PHOTO_EXPORT_ERR_PREFIX}internal_error")
}

/// 公开导出入口的统一错误归一化：稳定码消息必须以 `PHOTO_EXPORT_ERR:<code>` 开头。
fn normalize_photo_export_bridge_error(err: BridgeError) -> BridgeError {
    let message = err.message;
    if let Some(pos) = message.find(PHOTO_EXPORT_ERR_PREFIX) {
        let rest = &message[pos + PHOTO_EXPORT_ERR_PREFIX.len()..];
        let (code, detail) = match rest.split_once(':') {
            Some((code, detail)) => (code.trim(), detail.trim()),
            None => (rest.trim(), ""),
        };
        if !code.is_empty() && code.bytes().all(|b| b.is_ascii_lowercase() || b == b'_') {
            let message = if detail.is_empty() {
                format!("{PHOTO_EXPORT_ERR_PREFIX}{code}")
            } else {
                format!("{PHOTO_EXPORT_ERR_PREFIX}{code}: {detail}")
            };
            return BridgeError { message };
        }
    }
    let fallback = if message.contains("文件 IO 错误") {
        "export_write_error"
    } else {
        "internal_error"
    };
    BridgeError {
        message: format!("{PHOTO_EXPORT_ERR_PREFIX}{fallback}: {message}"),
    }
}

#[derive(Debug, Clone)]
struct ExportSession {
    state: PhotoExportStateDto,
    processed_photos: i64,
    total_photos: i64,
    processed_rows: i64,
    total_rows: i64,
    result: Option<PhotoExportReportDto>,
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
                .is_some_and(|at| now.saturating_duration_since(at) >= EXPORT_SESSION_TTL)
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

static PHOTO_EXPORT_SESSIONS: OnceLock<Mutex<ExportSessionTable>> = OnceLock::new();

fn export_sessions() -> &'static Mutex<ExportSessionTable> {
    PHOTO_EXPORT_SESSIONS.get_or_init(|| Mutex::new(ExportSessionTable::new()))
}

fn lock_export_sessions() -> std::sync::MutexGuard<'static, ExportSessionTable> {
    export_sessions()
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn photo_export_skip_dto(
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

fn photo_export_report_dto(report: PhotoExportReport) -> PhotoExportReportDto {
    PhotoExportReportDto {
        path: report.path,
        ledger_rows: report.ledger_rows,
        photos_included: report.photos_included,
        photos_skipped_missing: report.photos_skipped_missing,
        photos_skipped_unsupported: report.photos_skipped_unsupported,
        photos_skipped_invalid: report.photos_skipped_invalid,
        photo_bytes: report.photo_bytes,
        missing_photos: report
            .missing_photos
            .into_iter()
            .map(photo_export_skip_dto)
            .collect(),
        unsupported_photos: report
            .unsupported_photos
            .into_iter()
            .map(photo_export_skip_dto)
            .collect(),
        invalid_refs: report
            .invalid_refs
            .into_iter()
            .map(photo_export_skip_dto)
            .collect(),
    }
}

fn photo_export_probe_dto(
    probe: rstar_storage::photo_export_package::PhotoExportProbe,
) -> PhotoExportProbeDto {
    PhotoExportProbeDto {
        exported_at_ms: probe.exported_at_ms,
        ledger_rows: probe.ledger_rows,
        referenced_photos: probe.referenced_photos,
        included_photos: probe.included_photos,
        missing_photos: probe.missing_photos,
        unsupported_photos: probe.unsupported_photos,
        invalid_refs: probe.invalid_refs,
        included_photo_bytes: probe.included_photo_bytes,
        ledger_csv_bytes: probe.ledger_csv_bytes,
        required_export_bytes: probe.required_export_bytes,
        manifest_bytes: probe.manifest_bytes,
    }
}

/// 校验 `out_path` 位于 App 可写临时目录（Android 应用 cache/code_cache，或数据库
/// 所在目录——桌面/测试环境及同目录临时工作区），且不是照片根目录下的路径。
/// 不读取 `std::env::temp_dir()`：Android 应用进程的系统临时目录不可写。
fn validate_export_out_path(
    out_path: &Path,
    photo_root: &Path,
    db_path: &Path,
) -> Result<(), BridgeError> {
    let invalid = || photo_export_bridge_err("export_write_error", "输出路径必须位于 App 临时目录");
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

pub(crate) fn photo_export_probe(
    book_id: i64,
    utc_offset_ms: i64,
    exported_at_ms: i64,
) -> Result<PhotoExportProbeDto, BridgeError> {
    let result: Result<PhotoExportProbeDto, BridgeError> = (|| {
        let (_, _, photo_root) = crate::api_impl::backup::rstar_paths()?;
        let snapshot = crate::api::with_conn(|conn| {
            build_photo_export_snapshot(
                conn,
                PhotoExportOptions {
                    book_id,
                    utc_offset_ms,
                    exported_at_ms,
                    photo_root,
                    out_path: PathBuf::new(),
                    available_bytes: 0,
                },
            )
        })?;
        let probe = probe_photo_export_snapshot(&snapshot)?;
        Ok(photo_export_probe_dto(probe))
    })();
    result.map_err(normalize_photo_export_bridge_error)
}

pub(crate) fn photo_export_begin(
    book_id: i64,
    utc_offset_ms: i64,
    exported_at_ms: i64,
    photo_root: String,
    out_path: String,
    available_bytes: i64,
) -> Result<PhotoExportSessionDto, BridgeError> {
    let result: Result<PhotoExportSessionDto, BridgeError> = (|| {
        let photo_root_path = PathBuf::from(&photo_root);
        let out_path_path = PathBuf::from(&out_path);
        if photo_root_path.as_os_str().is_empty() || !photo_root_path.is_absolute() {
            return Err(photo_export_bridge_err(
                "export_write_error",
                "照片根目录无效",
            ));
        }
        let (db_path, _, _) = crate::api_impl::backup::rstar_paths()?;
        validate_export_out_path(&out_path_path, &photo_root_path, &db_path)?;
        {
            let mut table = lock_export_sessions();
            table.prune_expired(Instant::now());
            if table.has_active() {
                return Err(photo_export_bridge_err("export_busy", "已有导出会话进行中"));
            }
        }
        let opts = PhotoExportOptions {
            book_id,
            utc_offset_ms,
            exported_at_ms,
            photo_root: photo_root_path,
            out_path: out_path_path,
            available_bytes,
        };
        let snapshot = crate::api::with_conn(|conn| build_photo_export_snapshot(conn, opts))?;
        if snapshot.rows.is_empty() {
            return Err(photo_export_bridge_err(
                "no_ledger_rows",
                "无业务流水可导出",
            ));
        }
        // DB 锁已释放；照片扫描、限额与空间预检都在锁外。
        let scan = scan_photo_export_snapshot(&snapshot)?;
        if available_bytes < scan.required_export_bytes {
            return Err(photo_export_bridge_err(
                "insufficient_space",
                "可用空间不足",
            ));
        }
        let session_id = {
            let mut table = lock_export_sessions();
            table.prune_expired(Instant::now());
            if table.has_active() {
                return Err(photo_export_bridge_err("export_busy", "已有导出会话进行中"));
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
            .name(format!("photo-export-{session_id}"))
            .spawn(move || photo_export_worker_entry(session_id, snapshot));
        if spawn.is_err() {
            lock_export_sessions().sessions.remove(&session_id);
            return Err(photo_export_bridge_err(
                "internal_error",
                "启动导出线程失败",
            ));
        }
        Ok(PhotoExportSessionDto { session_id })
    })();
    result.map_err(normalize_photo_export_bridge_error)
}

pub(crate) fn photo_export_poll(session_id: i64) -> Result<PhotoExportProgressDto, BridgeError> {
    let result: Result<PhotoExportProgressDto, BridgeError> = (|| {
        let mut table = lock_export_sessions();
        table.prune_expired(Instant::now());
        let Some(session) = table.sessions.get(&session_id) else {
            return Err(photo_export_bridge_err(
                "session_not_found",
                "导出会话不存在或已过期",
            ));
        };
        Ok(PhotoExportProgressDto {
            state: session.state,
            processed_photos: session.processed_photos,
            total_photos: session.total_photos,
            processed_rows: session.processed_rows,
            total_rows: session.total_rows,
            result: session.result.clone(),
            error_code: session.error_code.clone(),
        })
    })();
    result.map_err(normalize_photo_export_bridge_error)
}

pub(crate) fn photo_export_cancel(session_id: i64) -> Result<bool, BridgeError> {
    let result: Result<bool, BridgeError> = (|| {
        let mut table = lock_export_sessions();
        table.prune_expired(Instant::now());
        let Some(session) = table.sessions.get_mut(&session_id) else {
            return Err(photo_export_bridge_err(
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
    result.map_err(normalize_photo_export_bridge_error)
}

fn photo_export_is_canceled(session_id: i64) -> bool {
    lock_export_sessions()
        .sessions
        .get(&session_id)
        .is_some_and(|session| session.state == PhotoExportStateDto::Canceling)
}

fn photo_export_update_progress(session_id: i64, progress: &PhotoExportProgress) {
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

/// 所有条目写完后切 `Finalizing`；若已 `Canceling` 则转 `Canceled` 并返回 false。
fn enter_export_finalizing(session_id: i64) -> bool {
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
            session.error_code = Some(format!("{PHOTO_EXPORT_ERR_PREFIX}canceled"));
            session.terminal_at = Some(Instant::now());
            false
        }
        _ => false,
    }
}

fn finish_export_session_done(session_id: i64, report: PhotoExportReport) {
    let dto = photo_export_report_dto(report);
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
            session.error_code = Some(format!("{PHOTO_EXPORT_ERR_PREFIX}canceled"));
            session.terminal_at = Some(Instant::now());
        }
    }
}

fn export_part_path(out_path: &Path) -> PathBuf {
    let mut os = out_path.as_os_str().to_os_string();
    os.push(".part");
    PathBuf::from(os)
}

fn cleanup_export_part(out_path: &Path) {
    let _ = std::fs::remove_file(export_part_path(out_path));
}

#[cfg(test)]
static FORCE_EXPORT_WORKER_PANIC: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

fn photo_export_worker_entry(session_id: i64, snapshot: PhotoExportSnapshot) {
    let out_path = snapshot.opts.out_path.clone();
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        run_export_worker(session_id, &snapshot)
    }));
    match result {
        Ok(Ok(report)) => finish_export_session_done(session_id, report),
        Ok(Err(err)) => {
            let code = photo_export_error_code_from_message(&err.message);
            if code == format!("{PHOTO_EXPORT_ERR_PREFIX}canceled") {
                finish_export_session_canceled(session_id);
            } else {
                finish_export_session_failed(session_id, &code);
            }
            cleanup_export_part(&out_path);
        }
        Err(_) => {
            cleanup_export_part(&out_path);
            finish_export_session_failed(
                session_id,
                &format!("{PHOTO_EXPORT_ERR_PREFIX}internal_error"),
            );
        }
    }
}

fn run_export_worker(
    session_id: i64,
    snapshot: &PhotoExportSnapshot,
) -> Result<PhotoExportReport, BridgeError> {
    #[cfg(test)]
    if FORCE_EXPORT_WORKER_PANIC.swap(false, std::sync::atomic::Ordering::SeqCst) {
        panic!("forced photo export worker panic");
    }
    let is_canceled = || photo_export_is_canceled(session_id);
    let on_progress =
        |progress: &PhotoExportProgress| photo_export_update_progress(session_id, progress);
    let enter_finalizing = || enter_export_finalizing(session_id);
    let hooks = PhotoExportHooks {
        is_canceled: Some(&is_canceled),
        on_progress: Some(&on_progress),
        enter_finalizing: Some(&enter_finalizing),
    };
    run_photo_export(snapshot, &hooks).map_err(BridgeError::from)
}

/// 只读扫描照片快照：引用键、引用数、本地路径与内容哈希。
///
/// `db_path` 必须是**快照文件**（Dart 刚生成的 `.db`），不是活库；
/// `photo_root` 是 `<app support>/rstar-photos`。不迁移、不修改任何文件。
pub(crate) fn photo_snapshot_scan(
    db_path: String,
    photo_root: String,
) -> Result<PhotoScanDto, BridgeError> {
    // 持有恢复读门贯穿扫描：避免换代期间拿到半旧半新的引用集。
    let _gate = crate::recovery_gate::try_read()?;
    let scan = rstar_storage::photo_sync::scan_snapshot(
        std::path::Path::new(&db_path),
        std::path::Path::new(&photo_root),
    )?;
    Ok(PhotoScanDto {
        photos: scan
            .photos
            .into_iter()
            .map(|p| PhotoRefDto {
                key: p.key,
                ref_count: p.ref_count,
                path: p.path,
                sha256: p.sha256,
                size: p.size,
                mtime_ms: p.mtime_ms,
                missing: p.missing,
            })
            .collect(),
        legacy_absolute: scan.legacy_absolute,
        key_set_sha256: scan.key_set_sha256,
        generation: scan.generation,
    })
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::expect_used)]

    use super::*;
    use rusqlite::OptionalExtension;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::time::{SystemTime, UNIX_EPOCH};

    const TEST_NOW_MS: i64 = 1_786_761_000_000;
    const TEST_TZ_CN: i64 = 8 * 3_600_000;
    const OLD_MTIME_MS: u64 = 1_700_000_000_000;

    static TEST_SEQ: AtomicUsize = AtomicUsize::new(0);

    fn reset_import_sessions_for_test() {
        *lock_import_sessions() = ImportSessionTable::new();
    }

    fn reset_export_sessions_for_test() {
        *lock_export_sessions() = ExportSessionTable::new();
    }

    struct PhotoTestGuard {
        dir: PathBuf,
        photo_root: PathBuf,
        _lock: std::sync::MutexGuard<'static, ()>,
    }

    impl PhotoTestGuard {
        fn new(tag: &str) -> Self {
            let lock = crate::api::BRIDGE_TEST_GLOBALS_LOCK
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            reset_import_sessions_for_test();
            reset_export_sessions_for_test();
            FORCE_WORKER_PANIC.store(false, Ordering::SeqCst);
            FORCE_EXPORT_WORKER_PANIC.store(false, Ordering::SeqCst);
            let unique = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos();
            let dir = std::env::temp_dir().join(format!(
                "rstar-photo-bridge-{tag}-{}-{}-{unique}",
                std::process::id(),
                TEST_SEQ.fetch_add(1, Ordering::Relaxed)
            ));
            let _ = std::fs::remove_dir_all(&dir);
            std::fs::create_dir_all(&dir).unwrap();
            let photo_root = dir.join("rstar-photos");
            std::fs::create_dir_all(photo_root.join("gen-test").join("photos")).unwrap();
            std::fs::write(photo_root.join("CURRENT"), "gen-test").unwrap();
            let db_path = dir.join("ledger.db");
            let conn = rstar_storage::open_new(&db_path).unwrap();
            rstar_storage::seed::seed_default_data(&conn).unwrap();
            *crate::api::CONN
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner()) = Some(conn);
            *crate::api::DB_PATH
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner()) = Some(db_path);
            *crate::api::PENDING_MIGRATION
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner()) = None;
            Self {
                dir,
                photo_root,
                _lock: lock,
            }
        }

        fn package(&self, name: &str, bytes: &[u8]) -> PathBuf {
            let path = self.dir.join(name);
            std::fs::write(&path, bytes).unwrap();
            path
        }

        fn photo_root_string(&self) -> String {
            self.photo_root.to_string_lossy().into_owned()
        }

        fn book_dir(&self, book_id: i64) -> PathBuf {
            self.photo_root
                .join("gen-test")
                .join("photos")
                .join(format!("book_{book_id}"))
        }

        fn staging_dir(&self, session_id: i64) -> PathBuf {
            self.photo_root
                .join(".import-staging")
                .join(session_id.to_string())
        }
    }

    impl Drop for PhotoTestGuard {
        fn drop(&mut self) {
            reset_import_sessions_for_test();
            reset_export_sessions_for_test();
            FORCE_WORKER_PANIC.store(false, Ordering::SeqCst);
            FORCE_EXPORT_WORKER_PANIC.store(false, Ordering::SeqCst);
            *crate::api::CONN
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner()) = None;
            *crate::api::DB_PATH
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner()) = None;
            *crate::api::PENDING_MIGRATION
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner()) = None;
            let _ = std::fs::remove_dir_all(&self.dir);
        }
    }

    fn crc32(data: &[u8]) -> u32 {
        let mut crc = 0xFFFF_FFFFu32;
        for &byte in data {
            crc ^= u32::from(byte);
            for _ in 0..8 {
                crc = if crc & 1 != 0 {
                    (crc >> 1) ^ 0xEDB8_8320
                } else {
                    crc >> 1
                };
            }
        }
        !crc
    }

    fn build_stored_zip(entries: &[(String, Vec<u8>)]) -> Vec<u8> {
        let mut data = Vec::new();
        let mut central = Vec::new();
        for (name, bytes) in entries {
            let name_bytes = name.as_bytes();
            let crc = crc32(bytes);
            let size = u32::try_from(bytes.len()).unwrap();
            let name_len = u16::try_from(name_bytes.len()).unwrap();
            let offset = u32::try_from(data.len()).unwrap();
            data.extend_from_slice(&0x0403_4b50u32.to_le_bytes());
            data.extend_from_slice(&20u16.to_le_bytes());
            data.extend_from_slice(&0x0800u16.to_le_bytes());
            data.extend_from_slice(&0u16.to_le_bytes());
            data.extend_from_slice(&0u16.to_le_bytes());
            data.extend_from_slice(&0x0021u16.to_le_bytes());
            data.extend_from_slice(&crc.to_le_bytes());
            data.extend_from_slice(&size.to_le_bytes());
            data.extend_from_slice(&size.to_le_bytes());
            data.extend_from_slice(&name_len.to_le_bytes());
            data.extend_from_slice(&0u16.to_le_bytes());
            data.extend_from_slice(name_bytes);
            data.extend_from_slice(bytes);

            central.extend_from_slice(&0x0201_4b50u32.to_le_bytes());
            central.extend_from_slice(&20u16.to_le_bytes());
            central.extend_from_slice(&20u16.to_le_bytes());
            central.extend_from_slice(&0x0800u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0x0021u16.to_le_bytes());
            central.extend_from_slice(&crc.to_le_bytes());
            central.extend_from_slice(&size.to_le_bytes());
            central.extend_from_slice(&size.to_le_bytes());
            central.extend_from_slice(&name_len.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u32.to_le_bytes());
            central.extend_from_slice(&offset.to_le_bytes());
            central.extend_from_slice(name_bytes);
        }
        let cd_offset = u32::try_from(data.len()).unwrap();
        let cd_size = u32::try_from(central.len()).unwrap();
        let entry_count = u16::try_from(entries.len()).unwrap();
        data.extend_from_slice(&central);
        data.extend_from_slice(&0x0605_4b50u32.to_le_bytes());
        data.extend_from_slice(&0u16.to_le_bytes());
        data.extend_from_slice(&0u16.to_le_bytes());
        data.extend_from_slice(&entry_count.to_le_bytes());
        data.extend_from_slice(&entry_count.to_le_bytes());
        data.extend_from_slice(&cd_size.to_le_bytes());
        data.extend_from_slice(&cd_offset.to_le_bytes());
        data.extend_from_slice(&0u16.to_le_bytes());
        data
    }

    fn jpeg(tag: &[u8]) -> Vec<u8> {
        let mut out = vec![0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10];
        out.extend_from_slice(b"JFIF\0\x01");
        out.extend_from_slice(tag);
        out
    }

    fn ledger_csv(rows: usize) -> String {
        let mut out = format!("{}\r\n", rstar_storage::csvio::HEADER);
        for i in 0..rows {
            let day = (i % 28) + 1;
            out.push_str(&format!(
                "支出,2026-11-{day:02} 08:00:00,餐饮,早餐,{}.00,现金,,,,,,,,CNY,,,,\r\n",
                i + 1
            ));
        }
        out
    }

    fn build_photo_package(ledger: &str, photos: &[(i64, i64, &str, Vec<u8>)]) -> Vec<u8> {
        build_photo_package_with_ledger("ledger.csv", ledger.as_bytes(), photos)
    }

    fn build_photo_package_with_ledger(
        ledger_name: &str,
        ledger: &[u8],
        photos: &[(i64, i64, &str, Vec<u8>)],
    ) -> Vec<u8> {
        let mut photos_csv = String::from("数据行号,图片顺序,图片路径,SHA256\r\n");
        let mut entries = vec![
            (ledger_name.to_string(), ledger.to_vec()),
            ("photos.csv".to_string(), Vec::new()),
        ];
        for (data_row, order, path, bytes) in photos {
            photos_csv.push_str(&format!(
                "{data_row},{order},{path},{}\r\n",
                rstar_storage::tabular_import::sha256_hex(bytes)
            ));
            entries.push(((*path).to_string(), bytes.clone()));
        }
        entries[1].1 = photos_csv.into_bytes();
        build_stored_zip(&entries)
    }

    fn import_standard_csv(guard: &PhotoTestGuard, name: &str, ledger: &str) -> i64 {
        let path = guard.dir.join(name);
        std::fs::write(&path, ledger).unwrap();
        let report = crate::api::import_csv(
            path.to_string_lossy().into_owned(),
            TEST_NOW_MS,
            TEST_TZ_CN,
            Some(false),
        )
        .unwrap();
        report.batch_id
    }

    fn begin_import(
        guard: &PhotoTestGuard,
        path: &Path,
        source_file_name: &str,
        mode: PhotoImportModeDto,
        allow_duplicate: bool,
        available_bytes: i64,
    ) -> Result<PhotoImportSessionDto, BridgeError> {
        photo_import_begin(
            path.to_string_lossy().into_owned(),
            source_file_name.to_string(),
            guard.photo_root_string(),
            TEST_NOW_MS,
            TEST_TZ_CN,
            allow_duplicate,
            mode,
            available_bytes,
        )
    }

    fn wait_terminal(session_id: i64) -> PhotoImportProgressDto {
        let deadline = Instant::now() + Duration::from_secs(15);
        loop {
            let progress = photo_import_poll(session_id).unwrap();
            if !progress.state.is_active() {
                return progress;
            }
            assert!(
                Instant::now() < deadline,
                "import session timed out: {:?}",
                progress
            );
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    fn set_all_details_img_json(value: Option<&str>) {
        crate::api::with_conn(|conn| {
            conn.execute("UPDATE details SET img_json = ?1", [value])?;
            Ok(())
        })
        .unwrap();
    }

    fn detail_img_json_row(offset: usize) -> Option<String> {
        crate::api::with_conn(|conn| {
            Ok(conn
                .query_row(
                    "SELECT img_json FROM details ORDER BY id ASC LIMIT 1 OFFSET ?1",
                    [i64::try_from(offset).unwrap()],
                    |row| row.get::<_, Option<String>>(0),
                )
                .optional()?)
        })
        .unwrap()
        .flatten()
    }

    fn count_files(dir: &Path) -> usize {
        if !dir.is_dir() {
            return 0;
        }
        std::fs::read_dir(dir)
            .unwrap()
            .filter_map(Result::ok)
            .filter(|entry| entry.file_type().is_ok_and(|kind| kind.is_file()))
            .count()
    }

    fn set_current_book(book_id: i64) {
        crate::api::with_conn(|conn| {
            ConfigRepo::new(conn)
                .set_i64(crate::api::CONFIG_CURRENT_BOOK, book_id)
                .map(|_| ())
        })
        .unwrap();
    }

    fn set_mtime_ms(path: &Path, mtime_ms: u64) {
        let file = std::fs::OpenOptions::new().write(true).open(path).unwrap();
        file.set_modified(UNIX_EPOCH + Duration::from_millis(mtime_ms))
            .unwrap();
    }

    trait StateActive {
        fn is_active(&self) -> bool;
    }

    impl StateActive for PhotoImportStateDto {
        fn is_active(&self) -> bool {
            matches!(
                self,
                PhotoImportStateDto::Running
                    | PhotoImportStateDto::Finalizing
                    | PhotoImportStateDto::Canceling
            )
        }
    }

    #[test]
    fn probe_conflict_counts_and_begin_rejection() {
        let guard = PhotoTestGuard::new("probe-conflict");
        let ledger = ledger_csv(4);
        let base_batch = import_standard_csv(&guard, "base.csv", &ledger);
        crate::api::with_conn(|conn| {
            conn.execute(
                "UPDATE details SET img_json = '{\"s\":[]}' WHERE id = (SELECT id FROM details ORDER BY id LIMIT 1 OFFSET 0)",
                [],
            )?;
            conn.execute(
                "UPDATE details SET img_json = '{\"s\":[\"book_1/valid.jpg\",\"/absolute/path\"]}' WHERE id = (SELECT id FROM details ORDER BY id LIMIT 1 OFFSET 1)",
                [],
            )?;
            conn.execute(
                "UPDATE details SET img_json = '{bad' WHERE id = (SELECT id FROM details ORDER BY id LIMIT 1 OFFSET 2)",
                [],
            )?;
            Ok(())
        })
        .unwrap();
        let package = build_photo_package(&ledger, &[]);
        let path = guard.package("probe.zip", &package);

        let probe = photo_import_probe(path.to_string_lossy().into_owned()).unwrap();
        assert_eq!(probe.supplement_target_batch_id, base_batch);
        assert_eq!(probe.conflict_rows, 1);
        assert_eq!(probe.conflict_items.len(), 1);
        assert_eq!(probe.conflict_items[0].data_row, 2);
        assert_eq!(probe.conflict_items[0].existing_photo_count, 1);
        assert_eq!(probe.invalid_img_rows, 2);

        let err = begin_import(
            &guard,
            &path,
            "probe.zip",
            PhotoImportModeDto::SupplementExisting,
            false,
            i64::MAX,
        )
        .unwrap_err();
        assert!(
            err.message
                .starts_with("PHOTO_PKG_ERR:supplement_target_has_photos"),
            "err={}",
            err.message
        );
        assert!(lock_import_sessions().sessions.is_empty());

        // 清空所有图片记录后，{"s":[]} 与 NULL 不构成补图冲突，begin 可正常完成。
        set_all_details_img_json(None);
        crate::api::with_conn(|conn| {
            conn.execute(
                "UPDATE details SET img_json = '{\"s\":[]}' WHERE id = (SELECT id FROM details ORDER BY id LIMIT 1)",
                [],
            )?;
            Ok(())
        })
        .unwrap();
        let probe = photo_import_probe(path.to_string_lossy().into_owned()).unwrap();
        assert_eq!(probe.conflict_rows, 0);
        assert!(probe.conflict_items.is_empty());
        assert_eq!(probe.invalid_img_rows, 0);
        // probe 之后目标行被写入图片：begin 必须按当前库重新复检并拒绝。
        crate::api::with_conn(|conn| {
            conn.execute(
                "UPDATE details SET img_json = '{\"s\":[\"book_1/raced.jpg\"]}' WHERE id = (SELECT id FROM details ORDER BY id LIMIT 1)",
                [],
            )?;
            Ok(())
        })
        .unwrap();
        let err = begin_import(
            &guard,
            &path,
            "probe.zip",
            PhotoImportModeDto::SupplementExisting,
            false,
            i64::MAX,
        )
        .unwrap_err();
        assert!(
            err.message
                .starts_with("PHOTO_PKG_ERR:supplement_target_has_photos"),
            "err={}",
            err.message
        );
        assert!(lock_import_sessions().sessions.is_empty());
        set_all_details_img_json(None);
        let session = begin_import(
            &guard,
            &path,
            "probe.zip",
            PhotoImportModeDto::SupplementExisting,
            false,
            i64::MAX,
        )
        .unwrap();
        let done = wait_terminal(session.session_id);
        assert_eq!(done.state, PhotoImportStateDto::Done);
        assert_eq!(
            done.result.as_ref().map(|r| r.mode),
            Some(PhotoImportModeDto::SupplementExisting)
        );
    }

    #[test]
    fn probe_conflict_items_are_capped_at_200_for_201_and_200_rows() {
        for rows in [200usize, 201usize] {
            let guard = PhotoTestGuard::new("probe-cap");
            let ledger = ledger_csv(rows);
            import_standard_csv(&guard, "base.csv", &ledger);
            set_all_details_img_json(Some(r#"{"s":["book_1/x.jpg"]}"#));
            let path = guard.package("cap.zip", &build_photo_package(&ledger, &[]));
            let probe = photo_import_probe(path.to_string_lossy().into_owned()).unwrap();
            assert_eq!(probe.conflict_rows, i64::try_from(rows).unwrap());
            assert_eq!(probe.conflict_items.len(), 200);
            assert_eq!(probe.invalid_img_rows, 0);
            assert_eq!(probe.conflict_items.first().unwrap().data_row, 1);
            assert_eq!(probe.conflict_items.last().unwrap().data_row, 200);
        }
    }

    #[test]
    fn supplement_flow_audit_undo_and_source_name_sanitization() {
        let guard = PhotoTestGuard::new("supplement-flow");
        let ledger = ledger_csv(1);
        let base_batch = import_standard_csv(&guard, "base.csv", &ledger);
        let photo = jpeg(b"bridge-supplement");
        let photo_sha = rstar_storage::tabular_import::sha256_hex(&photo);
        let package = build_photo_package(&ledger, &[(1, 1, "photos/r1/1.jpg", photo.clone())]);
        let path = guard.package("supplement.zip", &package);
        let long_name = format!("C:\\fake\\dir\\{}.zip", "a".repeat(220));
        let session = begin_import(
            &guard,
            &path,
            &long_name,
            PhotoImportModeDto::SupplementExisting,
            false,
            i64::MAX,
        )
        .unwrap();
        assert_eq!(session.supplement_target_batch_id, base_batch);
        assert_eq!(session.supplement_target_row_count, 1);
        let done = wait_terminal(session.session_id);
        assert_eq!(done.state, PhotoImportStateDto::Done);
        let report = done.result.unwrap();
        assert_eq!(report.mode, PhotoImportModeDto::SupplementExisting);
        assert_eq!(report.supplemented_batch_id, base_batch);
        assert!(report.supplement_id > 0);
        assert_eq!(report.affected_rows, 1);
        assert_eq!(report.photos_linked, 1);
        assert_eq!(report.photos_written, 1);
        let expected_name = "a".repeat(200);
        let stored_name: String = crate::api::with_conn(|conn| {
            Ok(conn.query_row(
                "SELECT source_file_name FROM photo_supplement_ops WHERE id = ?1",
                [report.supplement_id],
                |row| row.get(0),
            )?)
        })
        .unwrap();
        assert_eq!(stored_name, expected_name);
        assert!(guard
            .book_dir(1)
            .join(format!("import_{photo_sha}.jpg"))
            .is_file());

        let list = photo_import_list_for_test(base_batch);
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].supplement_id, report.supplement_id);
        assert_eq!(list[0].source_file_name, expected_name);
        assert_eq!(list[0].undone_at_ms, None);

        let undo = undo_photo_supplement(report.supplement_id, TEST_NOW_MS + 1).unwrap();
        assert_eq!(undo.supplement_id, report.supplement_id);
        assert_eq!(undo.affected_rows, 1);
        assert_eq!(undo.removed_keys, 1);
        assert_eq!(undo.removed_files, 1);
        assert!(!guard
            .book_dir(1)
            .join(format!("import_{photo_sha}.jpg"))
            .exists());
        let detail_count: i64 = crate::api::with_conn(|conn| {
            Ok(conn.query_row("SELECT COUNT(*) FROM details", [], |row| row.get(0))?)
        })
        .unwrap();
        assert_eq!(detail_count, 1);
        assert_eq!(detail_img_json_row(0), None);
        let list = photo_import_list_for_test(base_batch);
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].undone_at_ms, Some(TEST_NOW_MS + 1));
    }

    fn photo_import_list_for_test(batch_id: i64) -> Vec<PhotoSupplementDto> {
        list_photo_supplements(batch_id).unwrap()
    }

    #[test]
    fn new_import_duplicate_allow_duplicate_and_source_name() {
        let guard = PhotoTestGuard::new("new-dup");
        let ledger = ledger_csv(1);
        let base_batch = import_standard_csv(&guard, "base.csv", &ledger);
        let photo = jpeg(b"bridge-new");
        let package = build_photo_package(&ledger, &[(1, 1, "photos/r1/1.jpg", photo.clone())]);
        let path = guard.package("new.zip", &package);

        let err = begin_import(
            &guard,
            &path,
            "new.zip",
            PhotoImportModeDto::New,
            false,
            i64::MAX,
        )
        .unwrap_err();
        assert!(
            err.message.starts_with("CSV_ERR:duplicate:")
                && err.message.contains(&format!("#{base_batch}")),
            "err={}",
            err.message
        );

        let source_name = "C:\\fake\\dir\\Picked Name.zip";
        let session = begin_import(
            &guard,
            &path,
            source_name,
            PhotoImportModeDto::New,
            true,
            i64::MAX,
        )
        .unwrap();
        assert_eq!(session.supplement_target_batch_id, 0);
        let done = wait_terminal(session.session_id);
        assert_eq!(done.state, PhotoImportStateDto::Done);
        let report = done.result.unwrap();
        assert_eq!(report.mode, PhotoImportModeDto::New);
        assert_ne!(report.batch_id, base_batch);
        assert_eq!(report.supplemented_batch_id, 0);
        assert_eq!(report.supplement_id, 0);
        assert_eq!(report.affected_rows, report.imported);
        let (source, file_name): (String, String) = crate::api::with_conn(|conn| {
            Ok(conn.query_row(
                "SELECT source, file_name FROM import_batches WHERE id = ?1",
                [report.batch_id],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )?)
        })
        .unwrap();
        assert_eq!(source, "photo_csv");
        assert_eq!(file_name, "Picked Name.zip");
        assert!(photo_import_list_for_test(base_batch).is_empty());
    }

    #[test]
    fn ledger_row_error_completes_with_issues_and_no_files() {
        let guard = PhotoTestGuard::new("row-error");
        let ledger = ledger_csv(1).replace(",1.00,", ",abc,");
        let photo = jpeg(b"row-error-photo");
        let package = build_photo_package(&ledger, &[(1, 1, "photos/r1/1.jpg", photo)]);
        let path = guard.package("row-error.zip", &package);
        let session = begin_import(
            &guard,
            &path,
            "row-error.zip",
            PhotoImportModeDto::New,
            false,
            i64::MAX,
        )
        .unwrap();
        let done = wait_terminal(session.session_id);
        assert_eq!(done.state, PhotoImportStateDto::Done);
        let report = done.result.unwrap();
        assert_eq!(report.imported, 0);
        assert_eq!(report.batch_id, 0);
        assert!(!report.issues.is_empty());
        assert_eq!(report.issues[0].code, "csv_amount_overflow");
        assert_eq!(report.photos_written, 0);
        assert_eq!(count_files(&guard.book_dir(1)), 0);
        assert!(!guard.staging_dir(session.session_id).exists());
    }

    #[test]
    fn insufficient_space_uses_exact_boundary() {
        let guard = PhotoTestGuard::new("space");
        let ledger = ledger_csv(1);
        let photo = jpeg(b"space-photo");
        let total_uncompressed = i64::try_from(photo.len()).unwrap();
        let required = total_uncompressed + SPACE_RESERVED_BYTES;
        let package = build_photo_package(&ledger, &[(1, 1, "photos/r1/1.jpg", photo)]);
        let path = guard.package("space.zip", &package);
        let err = begin_import(
            &guard,
            &path,
            "space.zip",
            PhotoImportModeDto::New,
            false,
            required - 1,
        )
        .unwrap_err();
        assert!(
            err.message.starts_with("PHOTO_PKG_ERR:insufficient_space"),
            "err={}",
            err.message
        );
        assert!(lock_import_sessions().sessions.is_empty());

        let session = begin_import(
            &guard,
            &path,
            "space.zip",
            PhotoImportModeDto::New,
            false,
            required,
        )
        .unwrap();
        let done = wait_terminal(session.session_id);
        assert_eq!(done.state, PhotoImportStateDto::Done);
    }

    #[test]
    fn cancel_before_finalize_is_zero_write_and_finalizing_ignores_cancel() {
        let guard = PhotoTestGuard::new("cancel-state");
        let ledger = ledger_csv(1);
        let photo = jpeg(b"cancel-photo");
        let package = build_photo_package(&ledger, &[(1, 1, "photos/r1/1.jpg", photo)]);
        let path = guard.package("cancel.zip", &package);
        let staging = guard.staging_dir(100);
        std::fs::create_dir_all(&staging).unwrap();
        std::fs::write(staging.join("junk.part"), b"partial").unwrap();
        {
            let mut table = lock_import_sessions();
            table.next_id = 101;
            table.sessions.insert(100, ImportSession::new(1));
        }
        assert!(photo_import_cancel(100).unwrap());
        assert_eq!(
            photo_import_poll(100).unwrap().state,
            PhotoImportStateDto::Canceling
        );
        assert!(!photo_import_cancel(100).unwrap(), "二次取消幂等返回 false");
        let opts = PhotoImportOptions {
            source_file_name: "cancel.zip".into(),
            photo_root: guard.photo_root.clone(),
            session_id: 100,
            now_ms: TEST_NOW_MS,
            utc_offset_ms: TEST_TZ_CN,
            allow_duplicate: false,
            mode: PhotoImportMode::New,
            available_bytes: i64::MAX,
        };
        run_import_worker(100, &path, &opts);
        let canceled = photo_import_poll(100).unwrap();
        assert_eq!(canceled.state, PhotoImportStateDto::Canceled);
        assert_eq!(
            canceled.error_code.as_deref(),
            Some("PHOTO_PKG_ERR:canceled")
        );
        assert!(!staging.exists());
        assert_eq!(count_files(&guard.book_dir(1)), 0);
        assert_eq!(detail_img_json_row(0), None);

        reset_import_sessions_for_test();
        {
            let mut table = lock_import_sessions();
            table.next_id = 201;
            let mut session = ImportSession::new(1);
            session.state = PhotoImportStateDto::Finalizing;
            table.sessions.insert(200, session);
        }
        assert!(!photo_import_cancel(200).unwrap());
        let opts = PhotoImportOptions {
            session_id: 200,
            ..opts
        };
        run_import_worker(200, &path, &opts);
        let done = photo_import_poll(200).unwrap();
        assert_eq!(done.state, PhotoImportStateDto::Done);
        assert_eq!(done.result.as_ref().map(|r| r.imported), Some(1));
        assert!(!photo_import_cancel(200).unwrap());
    }

    #[test]
    fn session_expiry_boundary_and_unknown_session() {
        let now = Instant::now();
        let mut table = ImportSessionTable::new();
        let mut session = ImportSession::new(0);
        session.state = PhotoImportStateDto::Done;
        session.terminal_at = Some(now - Duration::from_millis(599_999));
        table.sessions.insert(1, session);
        table.prune_expired(now);
        assert!(table.sessions.contains_key(&1));

        let mut session = ImportSession::new(0);
        session.state = PhotoImportStateDto::Done;
        session.terminal_at = Some(now - Duration::from_millis(600_000));
        table.sessions.insert(2, session);
        table.prune_expired(now);
        assert!(!table.sessions.contains_key(&2));

        let _guard = PhotoTestGuard::new("session-expiry");
        let mut table = lock_import_sessions();
        table.next_id = 3;
        let mut session = ImportSession::new(0);
        session.state = PhotoImportStateDto::Done;
        session.terminal_at = Some(Instant::now() - Duration::from_millis(600_001));
        table.sessions.insert(3, session);
        drop(table);
        let err = photo_import_poll(3).unwrap_err();
        assert!(err.message.contains("PHOTO_PKG_ERR:session_not_found"));
        let err = photo_import_cancel(99_999).unwrap_err();
        assert!(err.message.contains("PHOTO_PKG_ERR:session_not_found"));
    }

    #[test]
    fn import_busy_and_worker_panic_map_to_contract_errors() {
        let guard = PhotoTestGuard::new("busy-panic");
        let ledger = ledger_csv(1);
        let photo = jpeg(b"busy-photo");
        let package = build_photo_package(&ledger, &[(1, 1, "photos/r1/1.jpg", photo)]);
        let path = guard.package("busy.zip", &package);
        {
            let mut table = lock_import_sessions();
            let mut session = ImportSession::new(1);
            session.state = PhotoImportStateDto::Finalizing;
            table.sessions.insert(1, session);
        }
        let err = begin_import(
            &guard,
            &path,
            "busy.zip",
            PhotoImportModeDto::New,
            false,
            i64::MAX,
        )
        .unwrap_err();
        assert!(
            err.message.contains("PHOTO_PKG_ERR:import_busy"),
            "err={}",
            err.message
        );
        reset_import_sessions_for_test();

        FORCE_WORKER_PANIC.store(true, Ordering::SeqCst);
        let session = begin_import(
            &guard,
            &path,
            "panic.zip",
            PhotoImportModeDto::New,
            false,
            i64::MAX,
        )
        .unwrap();
        let failed = wait_terminal(session.session_id);
        assert_eq!(failed.state, PhotoImportStateDto::Failed);
        assert_eq!(
            failed.error_code.as_deref(),
            Some("PHOTO_PKG_ERR:internal_error")
        );
        assert!(failed.result.is_none());
        assert!(!guard.staging_dir(session.session_id).exists());
        assert_eq!(count_files(&guard.book_dir(1)), 0);
    }

    #[test]
    fn worker_package_error_maps_to_stable_error_code() {
        let guard = PhotoTestGuard::new("worker-error-code");
        let ledger = ledger_csv(1);
        let good = jpeg(b"expected-photo");
        let tampered = jpeg(b"tampered-photo");
        let good_sha = rstar_storage::tabular_import::sha256_hex(&good);
        let photos_csv =
            format!("数据行号,图片顺序,图片路径,SHA256\r\n1,1,photos/r1/1.jpg,{good_sha}\r\n");
        let package = build_stored_zip(&[
            ("ledger.csv".to_string(), ledger.as_bytes().to_vec()),
            ("photos.csv".to_string(), photos_csv.into_bytes()),
            ("photos/r1/1.jpg".to_string(), tampered),
        ]);
        let path = guard.package("worker-error.zip", &package);
        let session = begin_import(
            &guard,
            &path,
            "worker-error.zip",
            PhotoImportModeDto::New,
            false,
            i64::MAX,
        )
        .unwrap();
        let failed = wait_terminal(session.session_id);
        assert_eq!(failed.state, PhotoImportStateDto::Failed);
        assert_eq!(
            failed.error_code.as_deref(),
            Some("PHOTO_PKG_ERR:hash_mismatch")
        );
        assert!(failed.result.is_none());
        assert!(!guard.staging_dir(session.session_id).exists());
        assert_eq!(count_files(&guard.book_dir(1)), 0);
        let batch_count: i64 = crate::api::with_conn(|conn| {
            Ok(conn.query_row("SELECT COUNT(*) FROM import_batches", [], |row| row.get(0))?)
        })
        .unwrap();
        assert_eq!(batch_count, 0);
    }

    #[test]
    fn cleanup_scope_no_current_book_and_cross_book_undo() {
        let guard = PhotoTestGuard::new("cleanup-undo");
        let photo_root = guard.photo_root_string();
        let old_book1 = guard
            .book_dir(1)
            .join(format!("import_{}.jpg", "a".repeat(64)));
        let old_book2 = guard
            .book_dir(2)
            .join(format!("import_{}.jpg", "b".repeat(64)));
        let normal_book2 = guard.book_dir(2).join("normal.jpg");
        std::fs::create_dir_all(old_book1.parent().unwrap()).unwrap();
        std::fs::create_dir_all(old_book2.parent().unwrap()).unwrap();
        std::fs::write(&old_book1, b"book1").unwrap();
        std::fs::write(&old_book2, b"book2").unwrap();
        std::fs::write(&normal_book2, b"normal").unwrap();
        let staging = guard.photo_root.join(".import-staging").join("9000");
        std::fs::create_dir_all(&staging).unwrap();
        std::fs::write(staging.join("stale.part"), b"stale").unwrap();
        for path in [
            &old_book1,
            &old_book2,
            &normal_book2,
            &staging.join("stale.part"),
        ] {
            set_mtime_ms(path, OLD_MTIME_MS);
        }

        crate::api::with_conn(|conn| {
            conn.execute(
                "INSERT INTO books(id, name, currency_id, sort, deleted) VALUES (2, '二账本', 0, 2, 0)",
                [],
            )?;
            Ok(())
        })
        .unwrap();
        set_current_book(2);
        let removed = cleanup_photo_import_orphans(photo_root.clone(), TEST_NOW_MS).unwrap();
        assert!(removed >= 2, "removed={removed}");
        assert!(old_book1.is_file(), "不得清理其他账本孤儿");
        assert!(!old_book2.exists());
        assert!(normal_book2.is_file(), "不得清理非导入文件");
        assert!(!staging.exists());

        set_current_book(1);
        let _ = cleanup_photo_import_orphans(photo_root.clone(), TEST_NOW_MS).unwrap();
        assert!(!old_book1.exists());

        // 跨账本补图撤销：补图在书 1，当前书切到书 2 后拒绝且零修改。
        let ledger = ledger_csv(1);
        let base_batch = import_standard_csv(&guard, "base.csv", &ledger);
        let photo = jpeg(b"cross-book");
        let photo_sha = rstar_storage::tabular_import::sha256_hex(&photo);
        let package = build_photo_package(&ledger, &[(1, 1, "photos/r1/1.jpg", photo)]);
        let path = guard.package("cross.zip", &package);
        let session = begin_import(
            &guard,
            &path,
            "cross.zip",
            PhotoImportModeDto::SupplementExisting,
            false,
            i64::MAX,
        )
        .unwrap();
        let done = wait_terminal(session.session_id);
        assert_eq!(done.state, PhotoImportStateDto::Done);
        let supplement_id = done.result.unwrap().supplement_id;
        set_current_book(2);
        let err = undo_photo_supplement(supplement_id, TEST_NOW_MS + 5).unwrap_err();
        assert!(
            err.message
                .starts_with("PHOTO_PKG_ERR:supplement_cross_book"),
            "err={}",
            err.message
        );
        assert!(guard
            .book_dir(1)
            .join(format!("import_{photo_sha}.jpg"))
            .is_file());
        let undone: Option<i64> = crate::api::with_conn(|conn| {
            Ok(conn.query_row(
                "SELECT undone_at_ms FROM photo_supplement_ops WHERE id = ?1",
                [supplement_id],
                |row| row.get(0),
            )?)
        })
        .unwrap();
        assert_eq!(undone, None);

        // 无未删除账本时 cleanup/undo/list 全部返回 no_current_book 且不删文件。
        crate::api::with_conn(|conn| {
            conn.execute("UPDATE books SET deleted = 1", [])?;
            Ok(())
        })
        .unwrap();
        let orphan = guard
            .book_dir(2)
            .join(format!("import_{}.jpg", "c".repeat(64)));
        std::fs::write(&orphan, b"orphan").unwrap();
        set_mtime_ms(&orphan, OLD_MTIME_MS);
        let err = cleanup_photo_import_orphans(photo_root, TEST_NOW_MS).unwrap_err();
        assert!(err.message.starts_with("PHOTO_PKG_ERR:no_current_book"));
        assert!(orphan.is_file());
        let list_err = list_photo_supplements(base_batch).unwrap_err();
        assert!(list_err
            .message
            .starts_with("PHOTO_PKG_ERR:no_current_book"));
        let undo_err = undo_photo_supplement(supplement_id, TEST_NOW_MS + 6).unwrap_err();
        assert!(undo_err
            .message
            .starts_with("PHOTO_PKG_ERR:no_current_book"));
        assert!(orphan.is_file());
    }

    #[test]
    fn normalize_photo_bridge_error_maps_storage_prefixes() {
        let storage_code = normalize_photo_bridge_error(BridgeError {
            message: "非法数据: PHOTO_PKG_ERR:invalid_zip: 不是有效的 ZIP 文件".to_string(),
        });
        assert_eq!(
            storage_code.message,
            "PHOTO_PKG_ERR:invalid_zip: 不是有效的 ZIP 文件"
        );

        let io = normalize_photo_bridge_error(BridgeError {
            message: "文件 IO 错误: 拒绝访问 (os error 5)".to_string(),
        });
        assert!(
            io.message.starts_with("PHOTO_PKG_ERR:photo_storage_error"),
            "io={}",
            io.message
        );

        let other = normalize_photo_bridge_error(BridgeError {
            message: "数据库错误: disk I/O error".to_string(),
        });
        assert!(
            other.message.starts_with("PHOTO_PKG_ERR:internal_error"),
            "other={}",
            other.message
        );

        let duplicate = normalize_photo_bridge_error(BridgeError {
            message: "非法数据: CSV_ERR:duplicate: 文件已于批次 #7 导入，如需重复导入请允许重复"
                .to_string(),
        });
        assert!(
            duplicate.message.starts_with("CSV_ERR:duplicate:"),
            "dup={}",
            duplicate.message
        );
    }

    #[test]
    fn public_photo_errors_start_with_stable_code() {
        let guard = PhotoTestGuard::new("stable-codes");
        let missing = guard.dir.join("missing.zip");

        let probe_err = photo_import_probe(missing.to_string_lossy().into_owned()).unwrap_err();
        assert!(
            probe_err.message.starts_with("PHOTO_PKG_ERR:invalid_zip"),
            "probe err={}",
            probe_err.message
        );

        let begin_err = begin_import(
            &guard,
            &missing,
            "missing.zip",
            PhotoImportModeDto::New,
            false,
            i64::MAX,
        )
        .unwrap_err();
        assert!(
            begin_err.message.starts_with("PHOTO_PKG_ERR:invalid_zip"),
            "begin err={}",
            begin_err.message
        );

        let ledger = ledger_csv(1);
        let package = build_photo_package(&ledger, &[]);
        let path = guard.package("stable.zip", &package);
        let space_err = begin_import(
            &guard,
            &path,
            "stable.zip",
            PhotoImportModeDto::New,
            false,
            0,
        )
        .unwrap_err();
        assert!(
            space_err
                .message
                .starts_with("PHOTO_PKG_ERR:insufficient_space"),
            "space err={}",
            space_err.message
        );

        let supplement_err = begin_import(
            &guard,
            &path,
            "stable.zip",
            PhotoImportModeDto::SupplementExisting,
            false,
            i64::MAX,
        )
        .unwrap_err();
        assert!(
            supplement_err
                .message
                .starts_with("PHOTO_PKG_ERR:supplement_batch_not_found"),
            "supplement err={}",
            supplement_err.message
        );
        assert!(lock_import_sessions().sessions.is_empty());

        let list_err = list_photo_supplements(987_654).unwrap_err();
        assert!(
            list_err
                .message
                .starts_with("PHOTO_PKG_ERR:supplement_batch_not_found"),
            "list err={}",
            list_err.message
        );

        let undo_err = undo_photo_supplement(987_654, TEST_NOW_MS).unwrap_err();
        assert!(
            undo_err
                .message
                .starts_with("PHOTO_PKG_ERR:supplement_not_found"),
            "undo err={}",
            undo_err.message
        );
    }

    #[test]
    fn xlsx_ledger_duplicate_reports_xlsx_err() {
        let guard = PhotoTestGuard::new("xlsx-dup");
        let ledger = ledger_csv(1);
        import_standard_csv(&guard, "base.csv", &ledger);
        let xlsx_path = guard.dir.join("ledger.xlsx");
        crate::api::with_conn(|conn| {
            rstar_storage::xlsx_export::export_book_xlsx(conn, 1, 0, 0, TEST_TZ_CN, &xlsx_path)?;
            Ok(())
        })
        .unwrap();
        let xlsx_bytes = std::fs::read(&xlsx_path).unwrap();
        let package = build_photo_package_with_ledger("ledger.xlsx", &xlsx_bytes, &[]);
        let path = guard.package("xlsx-dup.zip", &package);

        let session = begin_import(
            &guard,
            &path,
            "xlsx-dup.zip",
            PhotoImportModeDto::New,
            false,
            i64::MAX,
        )
        .unwrap();
        let done = wait_terminal(session.session_id);
        assert_eq!(done.state, PhotoImportStateDto::Done);
        let report = done.result.unwrap();
        assert_ne!(report.batch_id, 0);
        assert_eq!(report.imported, 1);

        let err = begin_import(
            &guard,
            &path,
            "xlsx-dup.zip",
            PhotoImportModeDto::New,
            false,
            i64::MAX,
        )
        .unwrap_err();
        assert!(
            err.message.starts_with("XLSX_ERR:duplicate:"),
            "err={}",
            err.message
        );
        assert!(
            err.message.contains(&format!("#{}", report.batch_id)),
            "err={}",
            err.message
        );
        assert_eq!(lock_import_sessions().sessions.len(), 1);

        let session = begin_import(
            &guard,
            &path,
            "xlsx-dup.zip",
            PhotoImportModeDto::New,
            true,
            i64::MAX,
        )
        .unwrap();
        let done = wait_terminal(session.session_id);
        assert_eq!(done.state, PhotoImportStateDto::Done);
        let second = done.result.unwrap();
        assert_ne!(second.batch_id, report.batch_id);
        assert_eq!(second.mode, PhotoImportModeDto::New);
        assert_eq!(second.supplemented_batch_id, 0);
        assert_eq!(second.supplement_id, 0);
    }

    #[test]
    fn undo_delete_failure_reports_photo_storage_error() {
        let guard = PhotoTestGuard::new("undo-delete-fail");
        let ledger = ledger_csv(1);
        let base_batch = import_standard_csv(&guard, "base.csv", &ledger);
        let photo = jpeg(b"undo-delete-photo");
        let photo_sha = rstar_storage::tabular_import::sha256_hex(&photo);
        let package = build_photo_package(&ledger, &[(1, 1, "photos/r1/1.jpg", photo)]);
        let path = guard.package("undo-delete.zip", &package);
        let session = begin_import(
            &guard,
            &path,
            "undo-delete.zip",
            PhotoImportModeDto::SupplementExisting,
            false,
            i64::MAX,
        )
        .unwrap();
        let done = wait_terminal(session.session_id);
        assert_eq!(done.state, PhotoImportStateDto::Done);
        let report = done.result.unwrap();
        let final_path = guard.book_dir(1).join(format!("import_{photo_sha}.jpg"));
        assert!(final_path.is_file());

        // 同名目录占位模拟删除失败（跨平台可复现），undo 提交后删文件应报 photo_storage_error。
        std::fs::remove_file(&final_path).unwrap();
        std::fs::create_dir(&final_path).unwrap();
        let err = undo_photo_supplement(report.supplement_id, TEST_NOW_MS + 1).unwrap_err();
        assert!(
            err.message.starts_with("PHOTO_PKG_ERR:photo_storage_error"),
            "err={}",
            err.message
        );
        assert!(final_path.is_dir(), "删除失败不得抹掉残留路径");
        let list = photo_import_list_for_test(base_batch);
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].undone_at_ms, Some(TEST_NOW_MS + 1));
        assert_eq!(detail_img_json_row(0), None);
    }

    #[test]
    fn cleanup_protects_session_started_before_gate_entry() {
        let guard = PhotoTestGuard::new("cleanup-race");
        let photo_root = guard.photo_root.clone();
        let (ready_tx, ready_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();
        let hold_conn = std::thread::spawn(move || {
            let _conn = crate::api::CONN
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            ready_tx.send(()).unwrap();
            let _ = release_rx.recv();
        });
        ready_rx.recv().unwrap();
        let cleanup_root = photo_root.clone();
        let cleanup = std::thread::spawn(move || {
            cleanup_photo_import_orphans(cleanup_root.to_string_lossy().into_owned(), TEST_NOW_MS)
        });
        // 让 cleanup 走到 CONN 阻塞点：旧实现会在阻塞前完成活跃会话快照。
        std::thread::sleep(Duration::from_millis(100));

        // 写门阻塞期间登记的新活跃会话及其 staging。
        let active_session_id = 4242;
        {
            let mut table = lock_import_sessions();
            table
                .sessions
                .insert(active_session_id, ImportSession::new(1));
        }
        let active_staging = photo_root
            .join(".import-staging")
            .join(active_session_id.to_string());
        std::fs::create_dir_all(&active_staging).unwrap();
        let active_part = active_staging.join("stale.part");
        std::fs::write(&active_part, b"new-session-staging").unwrap();
        set_mtime_ms(&active_part, OLD_MTIME_MS);
        let dead_staging = photo_root.join(".import-staging").join("9001");
        std::fs::create_dir_all(&dead_staging).unwrap();
        let dead_part = dead_staging.join("old.part");
        std::fs::write(&dead_part, b"dead-session-staging").unwrap();
        set_mtime_ms(&dead_part, OLD_MTIME_MS);

        let _ = release_tx.send(());
        hold_conn.join().unwrap();
        let removed = cleanup.join().unwrap().unwrap();
        assert!(removed >= 1, "removed={removed}");
        assert!(!dead_staging.exists(), "非活跃超龄 staging 应清理");
        assert!(
            active_staging.exists(),
            "写门内重新取活跃集合，新会话 staging 必须保留"
        );
        assert!(active_part.exists());
    }

    const EXPORT_AT_MS: i64 = 1_766_300_000_000;

    fn png(tag: &[u8]) -> Vec<u8> {
        let mut out = vec![0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
        out.extend_from_slice(tag);
        out
    }

    fn export_photo_bytes(guard: &PhotoTestGuard, key: &str, bytes: &[u8]) -> PathBuf {
        let path = guard.book_dir(1).join(key);
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent).unwrap();
        }
        std::fs::write(&path, bytes).unwrap();
        path
    }

    fn set_detail_img_json(detail_id: i64, img_json: &str) {
        crate::api::with_conn(|conn| {
            conn.execute(
                "UPDATE details SET img_json = ?1 WHERE id = ?2",
                rusqlite::params![img_json, detail_id],
            )?;
            Ok(())
        })
        .unwrap();
    }

    fn detail_ids() -> Vec<i64> {
        crate::api::with_conn(|conn| {
            let mut stmt = conn.prepare("SELECT id FROM details ORDER BY id ASC")?;
            let rows = stmt.query_map([], |row| row.get::<_, i64>(0))?;
            let mut ids = Vec::new();
            for row in rows {
                ids.push(row?);
            }
            Ok(ids)
        })
        .unwrap()
    }

    fn export_out_path(guard: &PhotoTestGuard, name: &str) -> String {
        guard.dir.join(name).to_string_lossy().into_owned()
    }

    fn begin_export(
        guard: &PhotoTestGuard,
        out_name: &str,
        exported_at_ms: i64,
        available_bytes: i64,
    ) -> Result<PhotoExportSessionDto, BridgeError> {
        photo_export_begin(
            1,
            TEST_TZ_CN,
            exported_at_ms,
            guard.photo_root_string(),
            export_out_path(guard, out_name),
            available_bytes,
        )
    }

    fn wait_export_terminal(session_id: i64) -> PhotoExportProgressDto {
        let deadline = Instant::now() + Duration::from_secs(20);
        loop {
            let progress = photo_export_poll(session_id).unwrap();
            if !matches!(
                progress.state,
                PhotoExportStateDto::Running
                    | PhotoExportStateDto::Canceling
                    | PhotoExportStateDto::Finalizing
            ) {
                return progress;
            }
            assert!(
                Instant::now() < deadline,
                "export session timed out: {progress:?}"
            );
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    fn assert_export_error<T: std::fmt::Debug>(result: Result<T, BridgeError>, code: &str) {
        let error = result.expect_err("expected export error");
        let prefix = format!("PHOTO_EXPORT_ERR:{code}");
        assert!(
            error.message.starts_with(&prefix),
            "expected message starting with {prefix}, got {}",
            error.message
        );
    }

    fn set_detail_rows_for_export(guard: &PhotoTestGuard) -> (Vec<u8>, Vec<u8>, i64) {
        let a = jpeg(b"export-bridge-a");
        let b = png(b"export-bridge-b");
        export_photo_bytes(guard, "e1.jpg", &a);
        export_photo_bytes(guard, "e2.png", &b);
        let batch_id = import_standard_csv(guard, "export-ledger.csv", &ledger_csv(2));
        let ids = detail_ids();
        assert_eq!(ids.len(), 2);
        set_detail_img_json(ids[0], r#"{"s":["book_1/e1.jpg","book_1/missing.jpg"]}"#);
        set_detail_img_json(ids[1], r#"{"s":["book_1/e2.png"]}"#);
        (a, b, batch_id)
    }

    #[test]
    fn export_probe_begin_poll_roundtrip_and_error_prefix() {
        let guard = PhotoTestGuard::new("export-happy");
        let (a, b, batch_id) = set_detail_rows_for_export(&guard);
        let ids = detail_ids();

        let probe = photo_export_probe(1, TEST_TZ_CN, EXPORT_AT_MS).unwrap();
        assert_eq!(probe.exported_at_ms, EXPORT_AT_MS);
        assert_eq!(probe.ledger_rows, 2);
        assert_eq!(probe.referenced_photos, 3);
        assert_eq!(probe.included_photos, 2);
        assert_eq!(probe.missing_photos, 1);
        assert_eq!(probe.unsupported_photos, 0);
        assert_eq!(probe.invalid_refs, 0);
        assert_eq!(
            probe.included_photo_bytes,
            i64::try_from(a.len() + b.len()).unwrap()
        );
        assert!(probe.ledger_csv_bytes > 0);
        assert!(probe.manifest_bytes > 0);
        assert_eq!(
            probe.required_export_bytes,
            probe.ledger_csv_bytes + probe.included_photo_bytes + 8 * 1024 * 1024
        );
        // 同一 exported_at_ms 下 probe 的 manifest_bytes 可复现。
        let probe_again = photo_export_probe(1, TEST_TZ_CN, EXPORT_AT_MS).unwrap();
        assert_eq!(probe_again.manifest_bytes, probe.manifest_bytes);
        assert_ne!(
            photo_export_probe(1, TEST_TZ_CN, 7).unwrap().manifest_bytes,
            probe.manifest_bytes
        );

        // available_bytes 等于 required_export_bytes 通过。
        let session = begin_export(
            &guard,
            "export-happy.zip",
            EXPORT_AT_MS,
            probe.required_export_bytes,
        )
        .unwrap();
        assert_eq!(session.session_id, 1);
        let done = wait_export_terminal(session.session_id);
        assert_eq!(done.state, PhotoExportStateDto::Done);
        assert_eq!(
            done.state,
            PhotoExportStateDto::Done,
            "terminal state: {:?}",
            done
        );
        assert!(done.error_code.is_none());
        assert_eq!(done.processed_rows, 2);
        assert_eq!(done.total_rows, 2);
        assert_eq!(done.processed_photos, 2);
        assert_eq!(done.total_photos, 2);
        let report = done.result.clone().unwrap();
        let out_path = export_out_path(&guard, "export-happy.zip");
        assert_eq!(report.path, out_path);
        assert_eq!(report.ledger_rows, 2);
        assert_eq!(report.photos_included, 2);
        assert_eq!(report.photos_skipped_missing, 1);
        assert_eq!(report.photos_skipped_unsupported, 0);
        assert_eq!(report.photos_skipped_invalid, 0);
        assert_eq!(
            report.photo_bytes,
            i64::try_from(a.len() + b.len()).unwrap()
        );
        assert_eq!(report.missing_photos.len(), 1);
        let missing = &report.missing_photos[0];
        assert_eq!(missing.data_row, 1);
        assert_eq!(missing.source_order, Some(2));
        assert_eq!(missing.source_index, None);
        assert_eq!(missing.detail_id, ids[0]);
        assert_eq!(missing.source_batch_id, batch_id);
        assert_eq!(missing.key, "book_1/missing.jpg");
        assert_eq!(missing.reason, "missing_file");
        assert!(std::path::Path::new(&out_path).is_file());
        assert!(!std::path::Path::new(&format!("{out_path}.part")).exists());
        assert!(!photo_export_cancel(session.session_id).unwrap());

        // 导出包可被现有图文包校验/导入预检接受（App 侧往返基础）。
        let import_probe = photo_import_probe(out_path.clone()).unwrap();
        assert_eq!(import_probe.total_photos, 2);
        assert_eq!(
            import_probe.total_uncompressed_bytes,
            i64::try_from(a.len() + b.len()).unwrap()
        );
    }

    #[test]
    fn export_space_busy_temp_path_and_independent_sessions() {
        let guard = PhotoTestGuard::new("export-space");
        let a = jpeg(b"export-space-photo");
        export_photo_bytes(&guard, "s.jpg", &a);
        import_standard_csv(&guard, "space.csv", &ledger_csv(1));
        let ids = detail_ids();
        set_detail_img_json(ids[0], r#"{"s":["book_1/s.jpg"]}"#);
        let probe = photo_export_probe(1, TEST_TZ_CN, EXPORT_AT_MS).unwrap();
        assert_eq!(probe.included_photos, 1);

        // 少 1 字节 → insufficient_space，且不分配会话、不建 .part。
        assert_export_error(
            begin_export(
                &guard,
                "space.zip",
                EXPORT_AT_MS,
                probe.required_export_bytes - 1,
            ),
            "insufficient_space",
        );
        assert_export_error(photo_export_poll(1), "session_not_found");
        assert!(!guard.dir.join("space.zip.part").exists());
        assert!(!guard.dir.join("space.zip").exists());

        // 活跃导出会话占用唯一导出槽位 → export_busy。
        {
            let mut table = lock_export_sessions();
            table.sessions.insert(50, ExportSession::new(0, 0));
        }
        assert_export_error(
            begin_export(
                &guard,
                "space.zip",
                EXPORT_AT_MS,
                probe.required_export_bytes,
            ),
            "export_busy",
        );
        reset_export_sessions_for_test();

        // 导入会话表独立：存在活跃导入会话时仍可开始导出。
        {
            let mut table = lock_import_sessions();
            table.sessions.insert(1, ImportSession::new(1));
        }
        let session = begin_export(
            &guard,
            "space.zip",
            EXPORT_AT_MS,
            probe.required_export_bytes,
        )
        .unwrap();
        assert_eq!(session.session_id, 1);
        let done = wait_export_terminal(session.session_id);
        assert_eq!(done.state, PhotoExportStateDto::Done);
        assert!(!photo_export_is_canceled(0));
        reset_import_sessions_for_test();

        // out_path 必须在 App 临时目录且不能落入照片根目录。
        let photo_root_out = guard
            .photo_root
            .join("evil.zip")
            .to_string_lossy()
            .into_owned();
        assert_export_error(
            photo_export_begin(
                1,
                TEST_TZ_CN,
                EXPORT_AT_MS,
                guard.photo_root_string(),
                photo_root_out,
                i64::MAX,
            ),
            "export_write_error",
        );
        for bad_out in ["relative.zip", "not-a-zip.txt"] {
            assert_export_error(
                photo_export_begin(
                    1,
                    TEST_TZ_CN,
                    EXPORT_AT_MS,
                    guard.photo_root_string(),
                    bad_out.to_string(),
                    i64::MAX,
                ),
                "export_write_error",
            );
        }
        let nested_missing = guard
            .dir
            .join("missing-dir")
            .join("out.zip")
            .to_string_lossy()
            .into_owned();
        assert_export_error(
            photo_export_begin(
                1,
                TEST_TZ_CN,
                EXPORT_AT_MS,
                guard.photo_root_string(),
                nested_missing,
                i64::MAX,
            ),
            "export_write_error",
        );
        assert!(!guard.photo_root.join("evil.zip").exists());
        assert!(!guard.dir.join("missing-dir").exists());

        // 账本不存在/已删 → book_not_found。
        assert_export_error(
            photo_export_probe(999, TEST_TZ_CN, EXPORT_AT_MS),
            "book_not_found",
        );
        assert_export_error(
            photo_export_begin(
                999,
                TEST_TZ_CN,
                EXPORT_AT_MS,
                guard.photo_root_string(),
                export_out_path(&guard, "missing-book.zip"),
                i64::MAX,
            ),
            "book_not_found",
        );
    }

    #[test]
    fn export_empty_book_zero_rows_and_zero_photo_package() {
        let guard = PhotoTestGuard::new("export-empty");
        let probe = photo_export_probe(1, TEST_TZ_CN, EXPORT_AT_MS).unwrap();
        assert_eq!(
            probe,
            PhotoExportProbeDto {
                exported_at_ms: EXPORT_AT_MS,
                ledger_rows: 0,
                referenced_photos: 0,
                included_photos: 0,
                missing_photos: 0,
                unsupported_photos: 0,
                invalid_refs: 0,
                included_photo_bytes: 0,
                ledger_csv_bytes: 0,
                required_export_bytes: 0,
                manifest_bytes: 0,
            }
        );
        assert_export_error(
            begin_export(&guard, "empty.zip", EXPORT_AT_MS, i64::MAX),
            "no_ledger_rows",
        );
        assert!(!guard.dir.join("empty.zip").exists());
        assert!(!guard.dir.join("empty.zip.part").exists());
        assert_export_error(photo_export_poll(1), "session_not_found");

        // 有账无图 → 合法零图包。
        import_standard_csv(&guard, "zero.csv", &ledger_csv(1));
        let probe = photo_export_probe(1, TEST_TZ_CN, EXPORT_AT_MS).unwrap();
        assert_eq!(probe.ledger_rows, 1);
        assert_eq!(probe.referenced_photos, 0);
        assert!(probe.ledger_csv_bytes > 0);
        assert!(probe.manifest_bytes > 0);
        let session = begin_export(
            &guard,
            "zero.zip",
            EXPORT_AT_MS,
            probe.required_export_bytes,
        )
        .unwrap();
        let done = wait_export_terminal(session.session_id);
        assert_eq!(done.state, PhotoExportStateDto::Done);
        let report = done.result.unwrap();
        assert_eq!(report.photos_included, 0);
        assert_eq!(report.ledger_rows, 1);
        let import_probe = photo_import_probe(export_out_path(&guard, "zero.zip")).unwrap();
        assert_eq!(import_probe.total_photos, 0);

        // 生成物可被当前导入路径校验：零图包也满足 18 列账单 + 仅表头 photos.csv。
        assert!(guard.dir.join("zero.zip").is_file());
    }

    #[test]
    fn export_cancel_states_panic_expiry_and_limit_errors() {
        let guard = PhotoTestGuard::new("export-states");
        let a = jpeg(b"export-state-photo");
        export_photo_bytes(&guard, "st.jpg", &a);
        import_standard_csv(&guard, "state.csv", &ledger_csv(1));
        let ids = detail_ids();
        set_detail_img_json(ids[0], r#"{"s":["book_1/st.jpg"]}"#);

        let snapshot = crate::api::with_conn(|conn| {
            build_photo_export_snapshot(
                conn,
                PhotoExportOptions {
                    book_id: 1,
                    utc_offset_ms: TEST_TZ_CN,
                    exported_at_ms: EXPORT_AT_MS,
                    photo_root: guard.photo_root.clone(),
                    out_path: guard.dir.join("states.zip"),
                    available_bytes: i64::MAX,
                },
            )
        })
        .unwrap();

        // Running → Canceling 返回 true；重复取消 false；worker 清理后 Canceled。
        {
            let mut table = lock_export_sessions();
            table.sessions.insert(100, ExportSession::new(1, 1));
        }
        assert!(photo_export_cancel(100).unwrap());
        assert_eq!(
            photo_export_poll(100).unwrap().state,
            PhotoExportStateDto::Canceling
        );
        assert!(!photo_export_cancel(100).unwrap());
        photo_export_worker_entry(100, snapshot.clone());
        let canceled = photo_export_poll(100).unwrap();
        assert_eq!(canceled.state, PhotoExportStateDto::Canceled);
        assert_eq!(
            canceled.error_code.as_deref(),
            Some("PHOTO_EXPORT_ERR:canceled")
        );
        assert!(canceled.result.is_none());
        assert!(!guard.dir.join("states.zip").exists());
        assert!(!guard.dir.join("states.zip.part").exists());

        // Finalizing 取消返回 false 且不中断，worker 正常 Done。
        reset_export_sessions_for_test();
        {
            let mut table = lock_export_sessions();
            let mut session = ExportSession::new(1, 1);
            session.state = PhotoExportStateDto::Finalizing;
            table.sessions.insert(200, session);
        }
        assert!(!photo_export_cancel(200).unwrap());
        photo_export_worker_entry(200, snapshot.clone());
        let done = photo_export_poll(200).unwrap();
        assert_eq!(done.state, PhotoExportStateDto::Done);
        assert_eq!(done.result.as_ref().map(|r| r.photos_included), Some(1));
        assert!(!photo_export_cancel(200).unwrap());
        assert!(guard.dir.join("states.zip").is_file());

        // worker panic → Failed + internal_error，清理 .part。
        reset_export_sessions_for_test();
        FORCE_EXPORT_WORKER_PANIC.store(true, Ordering::SeqCst);
        let session = begin_export(&guard, "panic-export.zip", EXPORT_AT_MS, i64::MAX).unwrap();
        let failed = wait_export_terminal(session.session_id);
        assert_eq!(failed.state, PhotoExportStateDto::Failed);
        assert_eq!(
            failed.error_code.as_deref(),
            Some("PHOTO_EXPORT_ERR:internal_error")
        );
        assert!(failed.result.is_none());
        assert!(!guard.dir.join("panic-export.zip").exists());
        assert!(!guard.dir.join("panic-export.zip.part").exists());

        // 终态 10 分钟回收边界。
        let now = Instant::now();
        let mut table = ExportSessionTable::new();
        let mut kept = ExportSession::new(0, 0);
        kept.state = PhotoExportStateDto::Done;
        kept.terminal_at = Some(now - Duration::from_millis(599_999));
        table.sessions.insert(1, kept);
        let mut expired = ExportSession::new(0, 0);
        expired.state = PhotoExportStateDto::Done;
        expired.terminal_at = Some(now - Duration::from_millis(600_000));
        table.sessions.insert(2, expired);
        table.prune_expired(now);
        assert!(table.sessions.contains_key(&1));
        assert!(!table.sessions.contains_key(&2));

        reset_export_sessions_for_test();
        {
            let mut table = lock_export_sessions();
            let mut session = ExportSession::new(0, 0);
            session.state = PhotoExportStateDto::Done;
            session.terminal_at = Some(Instant::now() - Duration::from_millis(600_001));
            table.sessions.insert(300, session);
        }
        assert_export_error(photo_export_poll(300), "session_not_found");
        assert_export_error(photo_export_cancel(300), "session_not_found");
        assert_export_error(photo_export_poll(99_999), "session_not_found");
        assert_export_error(photo_export_cancel(99_999), "session_not_found");

        // 限额/照片代非法同样以 PHOTO_EXPORT_ERR 前缀开头。
        let refs_2001: Vec<&str> = vec!["\"book_1/st.jpg\""; 2001];
        let json_2001 = format!("{{\"s\":[{}]}}", refs_2001.join(","));
        set_detail_img_json(ids[0], &json_2001);
        assert_export_error(
            photo_export_probe(1, TEST_TZ_CN, EXPORT_AT_MS),
            "export_limit_exceeded",
        );
        assert_export_error(
            begin_export(&guard, "too-many.zip", EXPORT_AT_MS, i64::MAX),
            "export_limit_exceeded",
        );
        assert!(!guard.dir.join("too-many.zip").exists());
        assert!(!guard.dir.join("too-many.zip.part").exists());

        set_detail_img_json(ids[0], r#"{"s":["book_1/st.jpg"]}"#);
        std::fs::write(guard.photo_root.join("CURRENT"), "../evil").unwrap();
        assert_export_error(
            photo_export_probe(1, TEST_TZ_CN, EXPORT_AT_MS),
            "invalid_current_generation",
        );
        assert_export_error(
            begin_export(&guard, "bad-gen.zip", EXPORT_AT_MS, i64::MAX),
            "invalid_current_generation",
        );
        assert!(!guard.dir.join("bad-gen.zip").exists());
        assert!(!guard.dir.join("bad-gen.zip.part").exists());
    }
}
