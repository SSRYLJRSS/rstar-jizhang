//! 导入测试夹具：合成 FlatBuffers 值、LMDB 环境与 AES-256 `.lch` 包。
//!
//! 仅供 `#[cfg(test)]` 使用；数据全部合成，不含任何真实账单。
#![allow(clippy::unwrap_used)]

use std::fs::{self, File};
use std::io::BufWriter;
use std::path::{Path, PathBuf};

use flatbuffers::FlatBufferBuilder;
use heed::types::Bytes;
use heed::Database;
use zip::write::SimpleFileOptions;
use zip::{AesMode, CompressionMethod, ZipWriter};

use super::lmdb_reader::{self, RawRecord};
use super::migrate::ent;

/// 临时目录（Drop 时清理）。
pub struct TempDir(PathBuf);

impl TempDir {
    pub fn new(tag: &str) -> Self {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let path =
            std::env::temp_dir().join(format!("rstar-i3-{tag}-{}-{nanos}", std::process::id()));
        fs::create_dir_all(&path).unwrap();
        Self(path)
    }

    pub fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

/// 合成 FlatBuffers 值构造器（槽 = pid−1，与 pipeline/migrate 测试同口径）。
pub struct ValueBuilder {
    i64s: Vec<(u16, i64)>,
    i32s: Vec<(u16, i32)>,
    f32s: Vec<(u16, f32)>,
    f64s: Vec<(u16, f64)>,
    bools: Vec<(u16, bool)>,
    strings: Vec<(u16, String)>,
}

impl ValueBuilder {
    pub fn new() -> Self {
        Self {
            i64s: vec![],
            i32s: vec![],
            f32s: vec![],
            f64s: vec![],
            bools: vec![],
            strings: vec![],
        }
    }

    pub fn i64(mut self, pid: u16, v: i64) -> Self {
        self.i64s.push((pid * 2 + 2, v));
        self
    }

    pub fn i32(mut self, pid: u16, v: i32) -> Self {
        self.i32s.push((pid * 2 + 2, v));
        self
    }

    pub fn f32(mut self, pid: u16, v: f32) -> Self {
        self.f32s.push((pid * 2 + 2, v));
        self
    }

    pub fn f64(mut self, pid: u16, v: f64) -> Self {
        self.f64s.push((pid * 2 + 2, v));
        self
    }

    pub fn boolean(mut self, pid: u16, v: bool) -> Self {
        self.bools.push((pid * 2 + 2, v));
        self
    }

    pub fn string(mut self, pid: u16, v: &str) -> Self {
        self.strings.push((pid * 2 + 2, v.to_string()));
        self
    }

    pub fn build(self) -> Vec<u8> {
        let mut b = FlatBufferBuilder::new();
        let mut strs = Vec::new();
        for (_, s) in &self.strings {
            strs.push(b.create_string(s));
        }
        let start = b.start_table();
        for (off, v) in &self.i64s {
            b.push_slot(*off, *v, 0i64);
        }
        for (off, v) in &self.i32s {
            b.push_slot(*off, *v, 0i32);
        }
        for (off, v) in &self.f32s {
            b.push_slot(*off, *v, 0.0f32);
        }
        for (off, v) in &self.f64s {
            b.push_slot(*off, *v, 0.0f64);
        }
        for (off, v) in &self.bools {
            b.push_slot(*off, *v, false);
        }
        for (i, (off, _)) in self.strings.iter().enumerate() {
            b.push_slot_always(*off, strs[i]);
        }
        let end = b.end_table(start);
        b.finish_minimal(end);
        b.finished_data().to_vec()
    }
}

pub fn raw(entity_id: u16, object_id: u64, value: Vec<u8>) -> RawRecord {
    RawRecord {
        entity_id,
        object_id,
        value,
    }
}

/// 两本（7/9）、两账户、5 条明细（含软删/不计收支）的合成来源。
pub fn sample_records() -> Vec<RawRecord> {
    let mut out = vec![
        raw(
            ent::CURRENCY,
            0,
            ValueBuilder::new()
                .string(2, "人民币")
                .string(3, "CNY")
                .f32(4, 1.0)
                .boolean(8, true)
                .build(),
        ),
        raw(
            ent::ACCOUNT_BOOK,
            7,
            ValueBuilder::new()
                .string(2, "Book7")
                .boolean(10, true)
                .build(),
        ),
        raw(
            ent::ACCOUNT_BOOK,
            9,
            ValueBuilder::new().string(2, "Book9").build(),
        ),
        raw(
            ent::ACCOUNT,
            100,
            ValueBuilder::new()
                .string(2, "Cash7")
                .i32(3, 0)
                .i64(21, 7)
                .build(),
        ),
        raw(
            ent::ACCOUNT,
            101,
            ValueBuilder::new()
                .string(2, "Cash9")
                .i32(3, 0)
                .i64(21, 9)
                .build(),
        ),
    ];
    let detail = |id: u64, book: i64, account: i64, time: i64, ty: i32, amount: f64| {
        raw(
            ent::DETAIL,
            id,
            ValueBuilder::new()
                .i64(2, time)
                .f64(4, amount)
                .i64(11, account)
                .i64(12, book)
                .i32(13, ty)
                .build(),
        )
    };
    out.push(detail(1001, 7, 100, 1_700_000_000_000, 0, 10.0));
    out.push(detail(1002, 9, 101, 1_700_000_100_000, 1, 25.0));
    out.push(raw(
        ent::DETAIL,
        1003,
        ValueBuilder::new()
            .i64(2, 1_700_000_200_000)
            .f64(4, 7.0)
            .i64(11, 101)
            .i64(12, 9)
            .i32(13, 0)
            .boolean(16, true)
            .build(),
    ));
    out
}

fn encode_data_key(entity_id: u16, object_id: u64) -> Vec<u8> {
    let mut k = vec![0x18u8, 0, 0, u8::try_from(entity_id << 2).unwrap_or(0)];
    if object_id <= u64::from(u32::MAX) {
        k.extend_from_slice(&u32::try_from(object_id).unwrap_or(0).to_be_bytes());
    } else {
        k.extend_from_slice(&object_id.to_be_bytes());
    }
    k
}

/// 在 `dir` 造一个含给定记录的 LMDB `data.mdb`（只写合成数据）。
pub fn write_lmdb(dir: &Path, records: &[RawRecord]) {
    fs::create_dir_all(dir).unwrap();
    let env = lmdb_reader::open_env(dir).unwrap();
    let mut wtx = env.write_txn().unwrap();
    let db: Database<Bytes, Bytes> = env.create_database(&mut wtx, None).unwrap();
    for r in records {
        db.put(
            &mut wtx,
            &encode_data_key(r.entity_id, r.object_id),
            &r.value,
        )
        .unwrap();
    }
    wtx.commit().unwrap();
    drop(env);
}

/// 把 `mdb` 以 AES-256 写进 `dest`（条目名固定为小星 v4.0.8 名称）。
pub fn write_aes_lch(dest: &Path, mdb: &Path, password: &str) {
    let out = File::create(dest).unwrap();
    let mut writer = ZipWriter::new(BufWriter::new(out));
    let opts = SimpleFileOptions::default()
        .compression_method(CompressionMethod::Deflated)
        .with_aes_encryption(AesMode::Aes256, password);
    writer.start_file("v4.0.8_db2", opts).unwrap();
    let mut f = File::open(mdb).unwrap();
    std::io::copy(&mut f, &mut writer).unwrap();
    writer.finish().unwrap();
}
