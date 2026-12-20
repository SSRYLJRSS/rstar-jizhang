//! `api_impl::photo` — 由 `api.rs` 薄转发调用；公开 DTO/签名见 [`crate::api`]。

use crate::api::*;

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
