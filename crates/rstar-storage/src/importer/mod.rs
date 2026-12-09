//! ObjectBox 导入器（WP-02，feature `host-import`，仅宿主构建）。
//!
//! 职责：读取 ObjectBox (LMDB) `data.mdb` 的**副本**，按 property id 解码
//! FlatBuffers 实体值，转换为 WP-01 SQLite schema。
//!
//! 格式结论（实测证据见 docs/adr/ADR-0011-objectbox-lmdb.md）：
//! - ObjectBox 不用按实体命名的 DBI；数据全部在 LMDB 默认库；
//! - key 首字节区分类别：0x18 数据记录 / 0x08 ToMany 关系 / 0x20 辅助索引；
//! - 数据 key = `[0x18][00][00][entity_id<<2][id]`，id 为 4 或 8 字节大端
//!   （id ≥ 2^32 时用 8 字节，如周期账单的时间戳 id）；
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
