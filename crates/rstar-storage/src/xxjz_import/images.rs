//! 图片 ZIP 索引与 basename 匹配（预检只读）。
//!
//! 只按 ZIP 条目的最终 basename 建索引，不信任目录前缀；同名不同内容会被
//! 识别为冲突。内容用 SHA-256 区分：不同 basename 的相同内容各自保留，
//! 统计时只算一个唯一内容。

use std::collections::{HashMap, HashSet};
use std::io::{Cursor, Read};

use sha2::{Digest, Sha256};
use zip::ZipArchive;

/// ZIP 文件条目上限。
const MAX_ENTRIES: usize = 10_000;
/// ZIP 声明解压总量上限。
const MAX_TOTAL_BYTES: u64 = 4 * 1024 * 1024 * 1024;
/// 单图上限。
const MAX_ENTRY_BYTES: u64 = 32 * 1024 * 1024;
/// 安全 basename 的 UTF-8 字符上限。
const MAX_BASENAME_CHARS: usize = 200;

/// 一个引用名在图片包中的解析结果。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ResolveOutcome {
    /// 命中，返回内容 SHA-256。
    Found([u8; 32]),
    /// ZIP 中没有该 basename。
    Missing,
    /// 同 basename 的多个条目内容不同。
    Conflict,
}

struct ImageEntry {
    basename: String,
    hash: Option<[u8; 32]>,
    content: Option<Vec<u8>>,
}

/// 只读图片 ZIP 索引。
pub struct ImageIndex<'a> {
    archive: ZipArchive<Cursor<&'a [u8]>>,
    entries: Vec<ImageEntry>,
    by_basename: HashMap<String, Vec<usize>>,
}

impl<'a> ImageIndex<'a> {
    /// 打开 ZIP 并建立 basename 索引；只校验条目名与大小，不读内容。
    pub fn open(bytes: &'a [u8]) -> Result<Self, String> {
        let mut archive = ZipArchive::new(Cursor::new(bytes))
            .map_err(|error| format!("图片 ZIP 无法读取: {error}"))?;
        let count = archive.len();
        if count > MAX_ENTRIES {
            return Err(format!("图片 ZIP 条目数 {count} 超过上限 {MAX_ENTRIES}"));
        }
        let mut entries = Vec::new();
        let mut by_basename: HashMap<String, Vec<usize>> = HashMap::new();
        let mut total_bytes = 0u64;
        for index in 0..count {
            let file = archive
                .by_index(index)
                .map_err(|error| format!("读取图片条目 {index} 失败: {error}"))?;
            if file.is_dir() {
                continue;
            }
            if file.encrypted() {
                return Err(format!("图片条目「{}」已加密", file.name()));
            }
            let size = file.size();
            if size > MAX_ENTRY_BYTES {
                return Err(format!(
                    "图片条目「{}」大小 {size} 超过上限 {MAX_ENTRY_BYTES}",
                    file.name()
                ));
            }
            total_bytes = total_bytes
                .checked_add(size)
                .ok_or_else(|| "图片 ZIP 总大小溢出".to_string())?;
            if total_bytes > MAX_TOTAL_BYTES {
                return Err(format!("图片 ZIP 解压总量超过上限 {MAX_TOTAL_BYTES}"));
            }
            let basename = zip_basename(file.name())?;
            let entry_index = entries.len();
            entries.push(ImageEntry {
                basename: basename.clone(),
                hash: None,
                content: None,
            });
            by_basename.entry(basename).or_default().push(entry_index);
        }
        Ok(Self {
            archive,
            entries,
            by_basename,
        })
    }

    /// ZIP 内文件条目数（不含目录）。
    pub fn entry_count(&self) -> usize {
        self.entries.len()
    }

    /// 解析一个引用 basename。
    pub fn resolve(&mut self, basename: &str) -> Result<ResolveOutcome, String> {
        let Some(indices) = self.by_basename.get(basename).cloned() else {
            return Ok(ResolveOutcome::Missing);
        };
        if indices.len() == 1 {
            return Ok(ResolveOutcome::Found(self.hash_entry(indices[0])?));
        }
        let mut first: Option<[u8; 32]> = None;
        for index in indices {
            let hash = self.hash_entry(index)?;
            match first {
                None => first = Some(hash),
                Some(existing) if existing != hash => return Ok(ResolveOutcome::Conflict),
                Some(_) => {}
            }
        }
        match first {
            Some(hash) => Ok(ResolveOutcome::Found(hash)),
            None => Ok(ResolveOutcome::Missing),
        }
    }

    /// 读取一个 basename 的内容，供导入落盘复用。
    ///
    /// - 不存在 → `Ok(None)`；
    /// - 同名多个条目内容相同 → 返回第一条；
    /// - 同名多个条目内容不同 → `Err`（引用有歧义，不替用户猜）。
    pub fn read_entry(&mut self, basename: &str) -> Result<Option<Vec<u8>>, String> {
        let Some(indices) = self.by_basename.get(basename).cloned() else {
            return Ok(None);
        };
        if let Some(content) = &self.entries[indices[0]].content {
            return Ok(Some(content.clone()));
        }
        let first = self.read_bytes(indices[0])?;
        for &index in &indices[1..] {
            let other = self.read_bytes(index)?;
            if other != first {
                return Err(format!("图片「{basename}」在 ZIP 内同名不同内容"));
            }
        }
        self.entries[indices[0]].content = Some(first.clone());
        Ok(Some(first))
    }

    fn read_bytes(&mut self, index: usize) -> Result<Vec<u8>, String> {
        let mut file = self
            .archive
            .by_index(index)
            .map_err(|error| format!("读取图片条目 {index} 失败: {error}"))?;
        let mut bytes = Vec::new();
        file.read_to_end(&mut bytes)
            .map_err(|error| format!("读取图片条目 {index} 失败: {error}"))?;
        Ok(bytes)
    }

    /// ZIP 内 basename 未被 `referenced` 包含的文件条目数。
    pub fn unreferenced(&self, referenced: &HashSet<&str>) -> usize {
        self.entries
            .iter()
            .filter(|entry| !referenced.contains(entry.basename.as_str()))
            .count()
    }

    fn hash_entry(&mut self, index: usize) -> Result<[u8; 32], String> {
        if let Some(hash) = self.entries[index].hash {
            return Ok(hash);
        }
        let hash: [u8; 32] = {
            let mut file = self
                .archive
                .by_index(index)
                .map_err(|error| format!("读取图片条目 {index} 失败: {error}"))?;
            let mut hasher = Sha256::new();
            let mut buffer = [0u8; 16 * 1024];
            loop {
                let read = file
                    .read(&mut buffer)
                    .map_err(|error| format!("读取图片条目 {index} 失败: {error}"))?;
                if read == 0 {
                    break;
                }
                hasher.update(&buffer[..read]);
            }
            hasher.finalize().into()
        };
        self.entries[index].hash = Some(hash);
        Ok(hash)
    }
}

/// 校验一个图片引用/条目 basename 是否安全。
pub fn validate_basename(name: &str) -> Result<(), String> {
    if name.is_empty() {
        return Err("basename 为空".to_string());
    }
    if name == "." || name == ".." {
        return Err("basename 不能是 . 或 ..".to_string());
    }
    if name.starts_with('.') {
        return Err("basename 不能以 . 开头".to_string());
    }
    if name.contains('/') || name.contains('\\') {
        return Err("basename 不能包含路径分隔符".to_string());
    }
    if name.chars().any(|c| c == '\0' || c.is_control()) {
        return Err("basename 不能包含控制字符".to_string());
    }
    if name.chars().count() > MAX_BASENAME_CHARS {
        return Err(format!("basename 超过 {MAX_BASENAME_CHARS} 字符"));
    }
    Ok(())
}

fn zip_basename(raw: &str) -> Result<String, String> {
    if raw.is_empty() {
        return Err("图片条目名为空".to_string());
    }
    if raw.starts_with('/') || raw.starts_with('\\') {
        return Err(format!("图片条目「{raw}」是绝对路径"));
    }
    if raw.as_bytes().get(1) == Some(&b':') {
        return Err(format!("图片条目「{raw}」带盘符"));
    }
    if raw.chars().any(|c| c == '\0' || c.is_control()) {
        return Err(format!("图片条目「{raw}」含控制字符"));
    }
    let normalized = raw.replace('\\', "/");
    for part in normalized.split('/') {
        if part == "." || part == ".." {
            return Err(format!("图片条目「{raw}」含路径穿越"));
        }
    }
    let basename = normalized.rsplit('/').next().unwrap_or("");
    validate_basename(basename)?;
    Ok(basename.to_string())
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use super::*;

    #[test]
    fn validates_safe_basenames() {
        assert!(validate_basename("a.jpg").is_ok());
        assert!(validate_basename("带空格 的图.png").is_ok());
        assert!(validate_basename("").is_err());
        assert!(validate_basename(".").is_err());
        assert!(validate_basename("..").is_err());
        assert!(validate_basename(".hidden").is_err());
        assert!(validate_basename("a/b.jpg").is_err());
        assert!(validate_basename("a\\b.jpg").is_err());
        assert!(validate_basename("a\u{0}b.jpg").is_err());
        assert!(validate_basename(&"x".repeat(201)).is_err());
    }

    #[test]
    fn extracts_basename_and_rejects_traversal() {
        assert_eq!(zip_basename("dir/a.jpg").unwrap(), "a.jpg");
        assert_eq!(zip_basename("dir\\sub\\a.jpg").unwrap(), "a.jpg");
        assert!(zip_basename("../a.jpg").is_err());
        assert!(zip_basename("/a.jpg").is_err());
        assert!(zip_basename("C:/a.jpg").is_err());
        assert!(zip_basename("dir/.hidden.jpg").is_err());
    }
}
