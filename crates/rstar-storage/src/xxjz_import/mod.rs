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
    commit_plan, commit_workbook, import_xls, source_fingerprint, suggest_book_name,
    undo_xxjz_sheet_import, CommitError, CommitOptions, CommitReport, UndoReport, SOURCE_CSV,
    SOURCE_XLS,
};
pub use model::{
    AccountTotal, BorrowRow, EntryRow, ImageReport, ImportPlan, ImportSummary, MappedRow,
    MemberShare, PreflightError, ReimburseState, SheetKind, SkippedRow, SkippedSheet, TransferRow,
    WorkbookPlan,
};
pub use preflight::{
    build_plan, build_plan_with_options, build_workbook_plan_with_options,
    inspect_workbook_with_options, inspect_xls, inspect_xls_with_options, PreflightOptions,
};
pub use xls_read::{
    parse_xls_bytes, parse_xls_bytes_report, parse_xls_file, parse_xls_file_report, Cell,
    ParsedWorkbook, Sheet, XlsError, XlsWarning,
};
