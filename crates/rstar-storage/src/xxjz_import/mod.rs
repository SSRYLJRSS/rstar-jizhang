//! 小星记账导入（B1）：只读解析源文件，不写数据库、不碰 bridge。
//!
//! 目前只有原生 `.xls`（BIFF8）读取器；后续的六表映射、预检与合并事务
//! 在各自卡片里追加到本模块。

pub mod xls_read;

pub use xls_read::{parse_xls_bytes, parse_xls_file, Cell, Sheet, XlsError};
