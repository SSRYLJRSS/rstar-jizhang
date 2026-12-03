//! ObjectBox 导入器（WP-02，feature `host-import`，仅宿主构建）。
//!
//! 职责：读取 ObjectBox (LMDB) `data.mdb` 的**副本**，按 property id 解码
//! FlatBuffers 实体值，转换为 WP-01 SQLite schema。
//!
//! 格式结论（实测证据见 docs/adr/ADR-0011-objectbox-lmdb.md）：
//! - 每个实体一个命名 DBI，名字 = 实体名（如 `DetailEntity`）；
//! - 记录 key = 实体 id 的 8 字节**大端**编码（LMDB 按字节序排序，需数值有序）；
//! - 记录值 = FlatBuffers 表，vtable 槽位 = property id（pid 1 → 槽 0）。

#[cfg(feature = "host-import")]
pub mod flatbuf_decode;
#[cfg(feature = "host-import")]
pub mod legacy_key;
#[cfg(feature = "host-import")]
pub mod lmdb_reader;
#[cfg(feature = "host-import")]
pub mod migrate;
#[cfg(feature = "host-import")]
pub mod pipeline;
#[cfg(feature = "host-import")]
pub mod session;
#[cfg(feature = "host-import")]
pub mod source_package;
#[cfg(all(test, feature = "host-import"))]
mod test_fixture;
