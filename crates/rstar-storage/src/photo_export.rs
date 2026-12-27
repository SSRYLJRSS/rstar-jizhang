//! 账单图片导出：把一个账本的照片目录打包为 ZIP，并附 `manifest.csv` 清单。
//!
//! ZIP 内条目保持 `book_<id>/<文件名>` 相对结构，方便与备份包/恢复包对照；
//! 清单记录相对路径、字节数与 SHA-256，便于导出后核查完整性。

use std::fs::File;
use std::io::{Read, Write};
use std::path::Path;

use sha2::{Digest, Sha256};
use zip::write::SimpleFileOptions;
use zip::ZipWriter;

use crate::StorageError;

/// 图片导出结果。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct PhotoZipReport {
    /// 已打包的图片数
    pub files: usize,
    /// 图片总字节数
    pub bytes: u64,
}

/// 把一个账本的照片目录打包到 `out_path`（覆盖写入），返回文件数与总字节数。
///
/// 目录不存在时仍生成只含 `manifest.csv` 的 ZIP（files=0），调用方可据此提示。
pub fn export_book_photos_zip(
    book_id: i64,
    book_dir: &Path,
    out_path: &Path,
) -> Result<PhotoZipReport, StorageError> {
    let prefix = format!("book_{book_id}");
    let mut files: Vec<(String, std::path::PathBuf)> = Vec::new();
    if book_dir.is_dir() {
        for entry in std::fs::read_dir(book_dir)? {
            let entry = entry?;
            let path = entry.path();
            if !path.is_file() {
                continue;
            }
            let Some(name) = path.file_name().map(|n| n.to_string_lossy().to_string()) else {
                continue;
            };
            if name.starts_with('.') {
                continue;
            }
            files.push((name, path));
        }
    }
    files.sort_by(|a, b| a.0.cmp(&b.0));

    let file = File::create(out_path)?;
    let mut zip = ZipWriter::new(file);
    let options = SimpleFileOptions::default().compression_method(zip::CompressionMethod::Deflated);
    let mut manifest = String::from("\u{FEFF}相对路径,字节数,SHA256\r\n");
    let mut report = PhotoZipReport::default();
    let mut buffer = Vec::new();
    for (name, path) in &files {
        let mut input = File::open(path)?;
        buffer.clear();
        input.read_to_end(&mut buffer)?;
        let mut hasher = Sha256::new();
        hasher.update(&buffer);
        let hash = hex(&hasher.finalize());
        let entry_name = format!("{prefix}/{name}");
        zip.start_file(entry_name.clone(), options)
            .map_err(|e| StorageError::Invalid(format!("写入图片 ZIP 失败: {e}")))?;
        zip.write_all(&buffer)?;
        manifest.push_str(&format!("\"{}\",{},{}\r\n", entry_name, buffer.len(), hash));
        report.files += 1;
        report.bytes += buffer.len() as u64;
    }
    zip.start_file("manifest.csv", options)
        .map_err(|e| StorageError::Invalid(format!("写入图片清单失败: {e}")))?;
    zip.write_all(manifest.as_bytes())?;
    zip.finish()
        .map_err(|e| StorageError::Invalid(format!("完成图片 ZIP 失败: {e}")))?;
    Ok(report)
}

/// 字节数组 → 小写十六进制。
fn hex(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;

    #[test]
    fn exports_photos_with_manifest_and_handles_missing_dir() {
        let root = std::env::temp_dir().join(format!(
            "rstar-photo-export-{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let book_dir = root.join("book_7");
        std::fs::create_dir_all(&book_dir).unwrap();
        std::fs::write(book_dir.join("a.png"), b"png-a").unwrap();
        std::fs::write(book_dir.join("b.jpg"), b"jpg-b").unwrap();
        let out = root.join("photos.zip");
        let report = export_book_photos_zip(7, &book_dir, &out).unwrap();
        assert_eq!(report.files, 2);
        assert_eq!(report.bytes, 10);

        let file = File::open(&out).unwrap();
        let mut zip = zip::ZipArchive::new(file).unwrap();
        assert!(zip.by_name("book_7/a.png").is_ok());
        assert!(zip.by_name("book_7/b.jpg").is_ok());
        let mut manifest = String::new();
        zip.by_name("manifest.csv")
            .unwrap()
            .read_to_string(&mut manifest)
            .unwrap();
        assert!(manifest.contains("book_7/a.png"));
        assert!(manifest.contains("book_7/b.jpg"));

        // 目录不存在也生成 ZIP（只含清单）。
        let empty = root.join("book_8");
        let empty_out = root.join("empty.zip");
        let empty_report = export_book_photos_zip(8, &empty, &empty_out).unwrap();
        assert_eq!(empty_report.files, 0);
        assert!(empty_out.is_file());

        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn exports_photos_copied_for_target_book_via_photo_copier() {
        let root = std::env::temp_dir().join(format!(
            "rstar-photo-export-transfer-{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let photos = root.join("gen-test").join("photos");
        std::fs::create_dir_all(photos.join("book_1")).unwrap();
        std::fs::write(root.join("CURRENT"), "gen-test").unwrap();
        std::fs::write(photos.join("book_1").join("a.jpg"), b"target-photo").unwrap();
        let mut copier = crate::photo_sync::PhotoCopier::new(&root, 7).unwrap();
        let rewritten = copier
            .rewrite_img_json(Some(r#"{"s":["book_1/a.jpg"]}"#))
            .unwrap()
            .unwrap();
        assert_eq!(rewritten, r#"{"s":["book_7/a.jpg"]}"#);
        let out = root.join("book7.zip");
        let report = export_book_photos_zip(7, &photos.join("book_7"), &out).unwrap();
        assert_eq!(report.files, 1);
        let file = File::open(&out).unwrap();
        let mut zip = zip::ZipArchive::new(file).unwrap();
        assert!(zip.by_name("book_7/a.jpg").is_ok());
        let mut manifest = String::new();
        zip.by_name("manifest.csv")
            .unwrap()
            .read_to_string(&mut manifest)
            .unwrap();
        assert!(manifest.contains("book_7/a.jpg"));
        std::fs::remove_dir_all(&root).ok();
    }
}
