//! I3：小星 `.lch` 导入会话（预检 → 提交/取消）。
//!
//! 只做编排：解包/读取（`source_package`）、冻结预检与候选发布（`pipeline`）。
//! 会话把解出的 LMDB 留在调用方给定的私有暂存目录；提交时重新读取暂存并
//! 核对字节摘要，保证预检后暂存未变化。口令不落盘、不写日志、不进报告。
//!
//! 调用方（bridge）负责一次性票据、TTL 与并发锁；本模块的函数可在测试中
//! 直接以连接调用。

use std::fs;
use std::path::{Path, PathBuf};

use rusqlite::Connection;

use super::pipeline::{
    self, Candidate, PreflightOptions, PreflightReport, PublishReport, Reconciliation,
};
use super::source_package::{self, ExtractedSource, STAGED_DB_NAME};
use crate::StorageError;

/// 会话默认有效期（与 `.rstar` 恢复票据一致）。
pub const SESSION_TTL_MS: i64 = 30 * 60 * 1000;
/// 暂存目录前缀（只清理该前缀）。
pub const STAGING_PREFIX: &str = "lch-";
/// 暂存最大保留时间（崩溃/异常退出后的自清理）。
pub const STAGING_TTL_MS: i64 = 24 * 60 * 60 * 1000;

/// 一个来源导入会话：暂存 + 冻结预检。
#[derive(Debug, Clone)]
pub struct SourceSession {
    /// 私有暂存目录（含解出的 `data.mdb`）
    pub staging_dir: PathBuf,
    /// 解包结果（条目名/字节数/摘要）
    pub source: ExtractedSource,
    /// 冻结预检（token 绑定输入/活动本/目标修订）
    pub preflight: PreflightReport,
    /// 创建时间（毫秒 UTC）
    pub created_ms: i64,
    /// 过期时间（毫秒 UTC）
    pub expires_ms: i64,
}

/// 提交结果（不含任何账单内容）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CommitReport {
    /// 发布（安全副本/是否替换/幂等）
    pub publish: PublishReport,
    /// 导入后明细条数（含软删）
    pub detail_count: i64,
    /// 导入后明细金额合计（分）
    pub amount_sum_cents: i64,
    /// 导入后账本数
    pub book_count: i64,
    /// 硬对账结果
    pub reconciliation: Reconciliation,
    /// 面向用户的提示（脱敏）
    pub warnings: Vec<String>,
}

fn unique_staging_dir(root: &Path, now_ms: i64) -> Result<PathBuf, StorageError> {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    for attempt in 0..16u32 {
        let name = format!("{STAGING_PREFIX}{now_ms}-{nanos}-{attempt}");
        let dir = root.join(&name);
        match fs::create_dir(&dir) {
            Ok(()) => return Ok(dir),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(StorageError::Io(e)),
        }
    }
    Err(StorageError::Invalid("无法创建导入暂存目录".into()))
}

fn staged_digest(staging: &Path) -> Result<String, StorageError> {
    source_package::file_sha256(&staging.join(STAGED_DB_NAME))
}

/// 开始会话：解包到私有暂存、读取 LMDB、冻结预检。
///
/// 预检 blocker 不当作函数错误返回（页面需要展示）；只有包损坏/口令错误/
/// 无法读取来源时返回 `Err`。失败时删除本次暂存。
pub fn begin_session(
    archive: &Path,
    password: &str,
    active_book_id: Option<i64>,
    target: Option<&Connection>,
    staging_root: &Path,
    state_dir: &Path,
    now_ms: i64,
) -> Result<SourceSession, StorageError> {
    fs::create_dir_all(staging_root)?;
    source_package::cleanup_stale_staging(staging_root, now_ms, STAGING_TTL_MS);
    let staging_dir = unique_staging_dir(staging_root, now_ms)?;
    // 空口令 = 旧版兼容口令（ADR-0044）；显式输入则原样使用。
    let resolved = super::legacy_key::resolve_password(password);
    let (dump, source) = match source_package::read_lch_dump(archive, &resolved, &staging_dir) {
        Ok(v) => v,
        Err(e) => {
            let _ = fs::remove_dir_all(&staging_dir);
            // 空口令用了本版本的内置兼容口令仍失败：很可能是另一台手机/另一个
            // 旧版导出的包（实测 23127PN0CC 的云端包与本机 23049RAD8C 的包
            // 口令不同）。给出可行动提示，不暴露任何口令信息。
            if password.is_empty() && e.to_string().contains("解密失败") {
                return Err(StorageError::Invalid(
                    "兼容口令不匹配：该备份可能来自另一台手机或另一个旧版。请在原手机上恢复后重新导出，或提供该包的导出文件口令".into(),
                ));
            }
            return Err(e);
        }
    };
    let options = PreflightOptions { active_book_id };
    let mut preflight = match pipeline::preflight(&dump, target, state_dir, &options) {
        Ok(p) => p,
        Err(e) => {
            let _ = fs::remove_dir_all(&staging_dir);
            return Err(e);
        }
    };
    if !preflight.warnings.iter().any(|w| w.contains("照片")) {
        preflight
            .warnings
            .push("来源包只含账本数据库：旧版图片备份暂不支持导入，现有照片会保留".into());
    }
    Ok(SourceSession {
        staging_dir,
        source,
        preflight,
        created_ms: now_ms,
        expires_ms: now_ms.saturating_add(SESSION_TTL_MS),
    })
}

/// 用同一暂存重新预检（切换活动本）；暂存字节变化即拒绝。
pub fn reprepare_session(
    session: &mut SourceSession,
    active_book_id: Option<i64>,
    target: Option<&Connection>,
    state_dir: &Path,
) -> Result<(), StorageError> {
    let actual = staged_digest(&session.staging_dir)?;
    if actual != session.source.db_sha256 {
        return Err(StorageError::Invalid(
            "导入暂存已被修改，请重新选择来源".into(),
        ));
    }
    let dump = source_package::read_staged_dump(&session.staging_dir)?;
    if pipeline::input_digest(&dump) != session.preflight.input_digest {
        return Err(StorageError::Invalid(
            "导入暂存内容与预检不一致，请重新选择来源".into(),
        ));
    }
    let options = PreflightOptions { active_book_id };
    session.preflight = pipeline::preflight(&dump, target, state_dir, &options)?;
    Ok(())
}

/// 提交会话：重读暂存 → 核对 → 构建候选 → 原子发布。
///
/// 失败时删除候选与会话暂存；目标库保持不变（由 `publish_candidate` 保证）。
pub fn commit_session(
    slot: &mut Option<Connection>,
    db_path: &Path,
    session: &SourceSession,
    state_dir: &Path,
    safety_dir: &Path,
    now_ms: i64,
) -> Result<CommitReport, StorageError> {
    if session.preflight.already_imported {
        // 目标与回执一致：这是幂等重放，不再构建候选/替换目标。`publish_candidate`
        // 也会短路，但 `build_candidate` 会拒绝已导入，所以必须在这里返回。
        return Ok(CommitReport {
            publish: PublishReport {
                safety_copy: None,
                replaced: false,
                already_imported: true,
                receipt_path: None,
                receipt_written: true,
            },
            detail_count: session.preflight.total_details,
            amount_sum_cents: session.preflight.amount_sum_cents,
            book_count: i64::try_from(session.preflight.books.len()).unwrap_or(i64::MAX),
            reconciliation: Reconciliation::default(),
            warnings: session.preflight.warnings.clone(),
        });
    }
    if !session.preflight.is_importable() {
        return Err(StorageError::Invalid(
            "预检未通过或来源为空，不能提交".into(),
        ));
    }
    let actual = staged_digest(&session.staging_dir)?;
    if actual != session.source.db_sha256 {
        return Err(StorageError::Invalid(
            "导入暂存已被修改，请重新选择来源".into(),
        ));
    }
    let dump = source_package::read_staged_dump(&session.staging_dir)?;
    if pipeline::input_digest(&dump) != session.preflight.input_digest {
        return Err(StorageError::Invalid(
            "导入暂存内容与预检不一致，请重新选择来源".into(),
        ));
    }

    let candidate: Candidate =
        pipeline::build_candidate(db_path, &dump, slot.as_ref(), &session.preflight, now_ms)?;
    let publish = match pipeline::publish_candidate(
        slot,
        db_path,
        &candidate,
        safety_dir,
        state_dir,
        &session.preflight,
        now_ms,
    ) {
        Ok(p) => p,
        Err(e) => {
            pipeline::discard_candidate(&candidate);
            return Err(e);
        }
    };
    let reconciliation = candidate.reconciliation;
    let report = candidate.report;
    let detail_count = report.db_detail_count;
    let amount_sum_cents = report.db_amount_sum_cents;
    Ok(CommitReport {
        publish,
        detail_count,
        amount_sum_cents,
        book_count: i64::try_from(session.preflight.books.len()).unwrap_or(i64::MAX),
        reconciliation,
        warnings: session.preflight.warnings.clone(),
    })
}

/// 取消/结束后删除暂存（幂等；不存在视为成功）。
pub fn discard_session(session: &SourceSession) {
    let _ = fs::remove_dir_all(&session.staging_dir);
}

/// 校验活动本选项是否在预检结果里可用（页面二次确认前调用）。
pub fn session_selectable_books(session: &SourceSession) -> Vec<i64> {
    session
        .preflight
        .books
        .iter()
        .filter(|b| !b.deleted)
        .map(|b| b.id)
        .collect()
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use super::*;
    use crate::importer::test_fixture::{sample_records, write_aes_lch, write_lmdb, TempDir};

    const PW: &str = "synthetic test password";

    fn package(tmp: &TempDir) -> std::path::PathBuf {
        let lmdb = tmp.path().join("lmdb");
        write_lmdb(&lmdb, &sample_records());
        let archive = tmp.path().join("sample.lch");
        write_aes_lch(&archive, &lmdb.join("data.mdb"), PW);
        archive
    }

    #[test]
    fn full_lch_import_publishes_books_and_details() {
        let tmp = TempDir::new("commit");
        let archive = package(&tmp);
        let db_path = tmp.path().join("ledger.db");
        let staging = tmp.path().join("staging");
        let state = tmp.path().join("state");
        let safety = tmp.path().join("safety");
        fs::create_dir_all(&state).unwrap();

        let session = begin_session(&archive, PW, None, None, &staging, &state, 1_000).unwrap();
        assert_eq!(session.preflight.books.len(), 2);
        assert_eq!(session.preflight.selected_book_id, Some(7));
        assert_eq!(session.preflight.total_details, 3);
        assert_eq!(session.preflight.amount_sum_cents, 4_200);
        assert!(session.preflight.blockers.is_empty());

        let mut slot: Option<Connection> = None;
        let report = commit_session(&mut slot, &db_path, &session, &state, &safety, 2_000).unwrap();
        assert!(!report.publish.replaced);
        assert!(report.publish.safety_copy.is_none());
        assert_eq!(report.detail_count, 3);
        assert_eq!(report.amount_sum_cents, 4_200);
        assert_eq!(report.book_count, 2);
        assert!(report.reconciliation.checks > 0);

        let conn = slot.as_ref().unwrap();
        let books: i64 = conn
            .query_row("SELECT COUNT(*) FROM books", [], |r| r.get(0))
            .unwrap();
        let details: i64 = conn
            .query_row("SELECT COUNT(*) FROM details", [], |r| r.get(0))
            .unwrap();
        let active: String = conn
            .query_row(
                "SELECT value FROM configs WHERE key = 'current_book_id'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!((books, details, active.as_str()), (2, 3, "7"));
        discard_session(&session);
        assert!(!session.staging_dir.exists());
        let _ = slot.take();
        let _ = fs::remove_dir_all(&db_path);
    }

    #[test]
    fn repeated_import_returns_idempotent_without_rewriting() {
        let tmp = TempDir::new("idempotent");
        let archive = package(&tmp);
        let db_path = tmp.path().join("ledger.db");
        let staging = tmp.path().join("staging");
        let state = tmp.path().join("state");
        let safety = tmp.path().join("safety");
        fs::create_dir_all(&state).unwrap();

        let first = begin_session(&archive, PW, None, None, &staging, &state, 1_000).unwrap();
        let mut slot: Option<Connection> = None;
        let report = commit_session(&mut slot, &db_path, &first, &state, &safety, 2_000).unwrap();
        assert!(!report.publish.already_imported);
        let published = fs::read(&db_path).unwrap();
        discard_session(&first);

        // 同一来源、目标未变化：新会话预检标记已导入，提交必须幂等返回而不是
        // 报“预检未通过”，也不能重写目标库。
        let again = begin_session(
            &archive,
            PW,
            None,
            Some(slot.as_ref().unwrap()),
            &staging,
            &state,
            3_000,
        )
        .unwrap();
        assert!(again.preflight.already_imported);
        let report = commit_session(&mut slot, &db_path, &again, &state, &safety, 4_000).unwrap();
        assert!(report.publish.already_imported);
        assert!(!report.publish.replaced);
        assert!(report.publish.safety_copy.is_none());
        assert_eq!(report.detail_count, 3);
        assert_eq!(fs::read(&db_path).unwrap(), published);
        discard_session(&again);
    }

    #[test]
    fn switching_active_book_repreflights_without_reextracting() {
        let tmp = TempDir::new("reprepare");
        let archive = package(&tmp);
        let staging = tmp.path().join("staging");
        let state = tmp.path().join("state");
        fs::create_dir_all(&state).unwrap();
        let mut session = begin_session(&archive, PW, None, None, &staging, &state, 1_000).unwrap();
        assert_eq!(session.preflight.selected_book_id, Some(7));

        reprepare_session(&mut session, Some(9), None, &state).unwrap();
        assert_eq!(session.preflight.selected_book_id, Some(9));
        assert_eq!(session.preflight.total_details, 3);

        // 不存在的账本被预检阻断，不静默回退。
        reprepare_session(&mut session, Some(999), None, &state).unwrap();
        assert!(!session.preflight.blockers.is_empty());
        assert_eq!(session.preflight.selected_book_id, None);
        discard_session(&session);
    }

    #[test]
    fn wrong_password_cleans_staging() {
        let tmp = TempDir::new("wrong");
        let archive = package(&tmp);
        let staging = tmp.path().join("staging");
        let state = tmp.path().join("state");
        fs::create_dir_all(&state).unwrap();
        let err = begin_session(&archive, "nope", None, None, &staging, &state, 1_000).unwrap_err();
        assert!(err.to_string().contains("解密失败"), "{err}");
        let leftovers = fs::read_dir(&staging)
            .map(|d| d.flatten().count())
            .unwrap_or(0);
        assert_eq!(leftovers, 0);
    }

    #[test]
    fn empty_password_opens_legacy_export() {
        let tmp = TempDir::new("legacy");
        let lmdb = tmp.path().join("lmdb");
        write_lmdb(&lmdb, &sample_records());
        let archive = tmp.path().join("legacy.lch");
        write_aes_lch(
            &archive,
            &lmdb.join("data.mdb"),
            &crate::importer::legacy_key::legacy_export_password(),
        );
        let staging = tmp.path().join("staging");
        let state = tmp.path().join("state");
        fs::create_dir_all(&state).unwrap();
        let session = begin_session(&archive, "", None, None, &staging, &state, 1_000).unwrap();
        assert_eq!(session.preflight.total_details, 3);
        assert!(session.preflight.blockers.is_empty());
        discard_session(&session);
    }

    #[test]
    fn empty_password_does_not_open_user_encrypted_export() {
        let tmp = TempDir::new("legacy-not");
        let archive = package(&tmp);
        let staging = tmp.path().join("staging");
        let state = tmp.path().join("state");
        fs::create_dir_all(&state).unwrap();
        let err = begin_session(&archive, "", None, None, &staging, &state, 1_000).unwrap_err();
        assert!(err.to_string().contains("兼容口令不匹配"), "{err}");
        // 显式输入错口令仍保留“解密失败”口径，提示用户检查输入。
        let err = begin_session(&archive, "nope", None, None, &staging, &state, 1_000).unwrap_err();
        assert!(err.to_string().contains("解密失败"), "{err}");
    }

    /// 手工真机/模拟器演练用：把合成 `.lch` 写到 `RSTAR_I3_FIXTURE` 指定路径。
    /// 默认 ignore，不参与常规测试；口令仅用于合成数据。
    #[test]
    #[ignore = "manual fixture emitter"]
    fn emit_synthetic_lch_for_manual_test() {
        let Ok(out) = std::env::var("RSTAR_I3_FIXTURE") else {
            return;
        };
        let tmp = TempDir::new("emit");
        let lmdb = tmp.path().join("lmdb");
        write_lmdb(&lmdb, &sample_records());
        write_aes_lch(
            std::path::Path::new(&out),
            &lmdb.join("data.mdb"),
            "synthetic-password",
        );
    }

    /// 手工演练兼容路径：用旧版固定口令加密写到 `RSTAR_I3_LEGACY_FIXTURE`。
    #[test]
    #[ignore = "manual fixture emitter"]
    fn emit_legacy_password_lch_for_manual_test() {
        let Ok(out) = std::env::var("RSTAR_I3_LEGACY_FIXTURE") else {
            return;
        };
        let tmp = TempDir::new("emit-legacy");
        let lmdb = tmp.path().join("lmdb");
        write_lmdb(&lmdb, &sample_records());
        write_aes_lch(
            std::path::Path::new(&out),
            &lmdb.join("data.mdb"),
            &crate::importer::legacy_key::legacy_export_password(),
        );
    }

    #[test]
    fn tampered_staging_is_rejected_before_commit() {
        let tmp = TempDir::new("tamper");
        let archive = package(&tmp);
        let db_path = tmp.path().join("ledger.db");
        let staging = tmp.path().join("staging");
        let state = tmp.path().join("state");
        let safety = tmp.path().join("safety");
        fs::create_dir_all(&state).unwrap();
        let session = begin_session(&archive, PW, None, None, &staging, &state, 1_000).unwrap();
        fs::write(session.staging_dir.join(STAGED_DB_NAME), b"tampered").unwrap();
        let mut slot: Option<Connection> = None;
        let err =
            commit_session(&mut slot, &db_path, &session, &state, &safety, 2_000).unwrap_err();
        assert!(err.to_string().contains("暂存已被修改"), "{err}");
        assert!(!db_path.exists());
        assert!(slot.is_none());
        discard_session(&session);
    }

    #[test]
    fn selectable_books_excludes_deleted() {
        let session = SourceSession {
            staging_dir: PathBuf::new(),
            source: ExtractedSource {
                entry: String::new(),
                db_bytes: 0,
                db_sha256: String::new(),
                archive_sha256: String::new(),
            },
            preflight: PreflightReport {
                token: String::new(),
                input_digest: String::new(),
                source_model_version: pipeline::SOURCE_MODEL_VERSION,
                conversion_version: pipeline::CONVERSION_VERSION,
                target_revision: String::new(),
                target_exists: false,
                target_summary: pipeline::TargetSummary::default(),
                books: vec![
                    super::super::pipeline::BookPreview {
                        id: 3,
                        name: String::new(),
                        hidden: false,
                        deleted: false,
                        detail_count: 0,
                        amount_sum_cents: 0,
                        min_time_ms: None,
                        max_time_ms: None,
                        currency_ids: Vec::new(),
                    },
                    super::super::pipeline::BookPreview {
                        id: 5,
                        name: String::new(),
                        hidden: false,
                        deleted: true,
                        detail_count: 0,
                        amount_sum_cents: 0,
                        min_time_ms: None,
                        max_time_ms: None,
                        currency_ids: Vec::new(),
                    },
                ],
                selected_book_id: Some(3),
                total_details: 0,
                amount_sum_cents: 0,
                min_time_ms: None,
                max_time_ms: None,
                currency_ids: Vec::new(),
                deleted_details: 0,
                repaired_mask_rows: 0,
                unsupported_detail_rows: 0,
                empty_source: true,
                already_imported: false,
                blockers: Vec::new(),
                warnings: Vec::new(),
            },
            created_ms: 0,
            expires_ms: 0,
        };
        assert_eq!(session_selectable_books(&session), vec![3]);
    }
}
