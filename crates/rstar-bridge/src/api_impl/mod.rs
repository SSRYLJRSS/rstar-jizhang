//! `api.rs` 生产实现拆分模块（CT-23）；对外签名/DTO 仍声明在 `crate::api`。

pub(crate) mod account;
pub(crate) mod account_init;
pub(crate) mod auto;
pub(crate) mod backup;
pub(crate) mod book;
pub(crate) mod budget;
pub(crate) mod category;
pub(crate) mod config;
pub(crate) mod core;
pub(crate) mod credit_fee;
pub(crate) mod cycle;
pub(crate) mod detail;
pub(crate) mod ledger_package;
pub(crate) mod link;
pub(crate) mod member;
pub(crate) mod open;
pub(crate) mod photo;
pub(crate) mod reconcile;
pub(crate) mod recycle;
pub(crate) mod report;
pub(crate) mod rules;
