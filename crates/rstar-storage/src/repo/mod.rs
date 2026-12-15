//! 仓储层：每个聚合一个 repository，基于 `rusqlite::Connection`。
//!
//! 约定：全部金额 `i64` 分、时间 `i64` 毫秒 UTC；软删列 `deleted`（0/1）；
//! 余额与月度统计不做缓存，用 SQL 聚合实时计算（调研报告 §4）。

pub mod account;
pub mod automap;
pub mod book;
pub mod budget;
pub mod category;
pub mod config;
pub mod credit_fee;
pub mod currency;
pub mod cycle;
pub mod detail;
pub mod exchange_rate;
pub mod link;
pub mod member;
pub mod search;
pub mod shop;
pub mod tag;
pub mod template;

pub use account::{Account, AccountRepo};
pub use automap::{AutoMap, AutoMapRepo};
pub use book::{Book, BookRepo};
pub use budget::{Budget, BudgetGroup, BudgetItem, BudgetRepo, BudgetScope, BudgetStats};
pub use category::{Category, CategoryGroup, CategoryMatch, CategoryRepo};
pub use config::ConfigRepo;
pub use credit_fee::{CreditFee, CreditFeeRepo};
pub use currency::{Currency, CurrencyRepo};
pub use cycle::{Cycle, CycleRepo};
pub use detail::{Detail, DetailRepo, MonthSummary};
pub use exchange_rate::{ExchangeRate, ExchangeRateRepo, ResolvedRate};
pub use link::{DetailLink, DetailLinkRepo};
pub use member::{DetailMemberShare, Member, MemberRepo};
pub use search::{AmountOp, SearchFilter, SearchRepo, SearchSort};
pub use shop::{Shop, ShopGroup, ShopRepo};
pub use tag::{Tag, TagGroup, TagRepo};
pub use template::{
    fields_from_detail, fields_from_json, fields_to_json, Template, TemplateFields, TemplateRepo,
};

/// 构造「记录不存在」错误。
pub(crate) fn not_found(id: i64, table: &'static str) -> crate::StorageError {
    crate::StorageError::NotFound(id, table)
}

/// 把 rusqlite 的「无行」错误转成 NotFound。
pub(crate) fn map_no_row(e: rusqlite::Error, id: i64, table: &'static str) -> crate::StorageError {
    if matches!(e, rusqlite::Error::QueryReturnedNoRows) {
        not_found(id, table)
    } else {
        crate::StorageError::from(e)
    }
}
