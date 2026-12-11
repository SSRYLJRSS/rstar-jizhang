//! 小星记账导入（B1）：只读解析与预检，不写数据库、不碰 bridge。
//!
//! - [`xls_read`]：原生 `.xls`（OLE2/BIFF8）解析；
//! - [`preflight`]：六表表头识别、逐行映射、图片包匹配与汇总；
//! - [`amount`] / [`datetime`]：金额转分与固定 UTC+8 时间换算；
//! - [`images`]：图片 ZIP basename 索引与同名/同内容判定；
//! - [`model`]：预检产出的结构化模型与错误。

pub mod amount;
pub mod commit;
pub mod datetime;
pub mod images;
pub mod model;
pub mod preflight;
pub mod xls_read;

pub use commit::{
    commit_plan, import_xls, undo_xxjz_sheet_import, CommitError, CommitOptions, CommitReport,
    UndoReport,
};
pub use model::{
    AccountTotal, EntryRow, ImageReport, ImportPlan, ImportSummary, MappedRow, MemberShare,
    PreflightError, ReimburseState, SheetKind, TransferRow,
};
pub use preflight::{build_plan, inspect_xls};
pub use xls_read::{parse_xls_bytes, parse_xls_file, Cell, Sheet, XlsError};
