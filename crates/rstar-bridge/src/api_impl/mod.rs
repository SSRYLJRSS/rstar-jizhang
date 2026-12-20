//! `api.rs` 生产实现拆分模块（CT-23）；对外签名/DTO 仍声明在 `crate::api`。

pub(crate) mod core;
pub(crate) mod report;
