//! `api_impl::account_init` — 由 `api.rs` 薄转发调用；公开 DTO/签名见 [`crate::api`]。

use std::io::Write;

use super::core::with_writable_book_resolved_gate;
use crate::api::*;
use rstar_storage::account_init::{
    AccountInitAction, AccountInitPlanItem, AccountInitPreflight, AccountInitReport,
};
use rstar_storage::tabular_import::RowIssue;

fn normalize_account_init_error(e: BridgeError) -> BridgeError {
    let message = e.message;
    if let Some(rest) = message.strip_prefix("非法数据: ") {
        if rest.starts_with("CSV_ERR:")
            || rest.starts_with("FX_ERR:")
            || rest.starts_with("preflight_stale:")
            || rest.starts_with("update_selection_invalid:")
            || rest == "account_export_duplicate_name"
            || rest == "account_export_foreign_currency"
        {
            return BridgeError {
                message: rest.to_string(),
            };
        }
    }
    BridgeError { message }
}

fn row_issue_dto(issue: RowIssue) -> CsvRowIssueDto {
    CsvRowIssueDto {
        line: issue.line,
        code: issue.code,
        reason: issue.reason,
    }
}

fn action_dto(action: AccountInitAction) -> AccountInitActionDto {
    match action {
        AccountInitAction::Create => AccountInitActionDto::Create,
        AccountInitAction::KeepExisting => AccountInitActionDto::KeepExisting,
        AccountInitAction::UpdateCandidate => AccountInitActionDto::UpdateCandidate,
    }
}

fn plan_item_dto(item: AccountInitPlanItem) -> AccountInitPlanItemDto {
    AccountInitPlanItemDto {
        line: item.line,
        name: item.name,
        kind: item.kind,
        icon: item.icon,
        currency_code: item.currency_code,
        opening_balance_cents: item.opening_balance_cents,
        limit_cents: item.limit_cents,
        billing_date: item.billing_date,
        repay_date: item.repay_date,
        include_in_net: item.include_in_net,
        action: action_dto(item.action),
        opening_ignored: item.opening_ignored,
    }
}

fn preflight_dto(pre: AccountInitPreflight) -> AccountInitPreflightDto {
    AccountInitPreflightDto {
        book_id: pre.book_id,
        book_name: pre.book_name,
        format_version: pre.format_version,
        source_sha256: pre.source_sha256,
        total: pre.total,
        create_count: pre.create_count,
        keep_count: pre.keep_count,
        update_candidate_count: pre.update_candidate_count,
        invalid_rows: pre.invalid_rows,
        issues: pre.issues.into_iter().map(row_issue_dto).collect(),
        items: pre.items.into_iter().map(plan_item_dto).collect(),
    }
}

fn report_dto(report: AccountInitReport) -> AccountInitReportDto {
    AccountInitReportDto {
        book_id: report.book_id,
        total: report.total,
        created: report.created,
        updated: report.updated,
        kept: report.kept,
        invalid_rows: report.invalid_rows,
        issues: report.issues.into_iter().map(row_issue_dto).collect(),
    }
}

/// 只读预检账户初始化包（当前账本；不写 DB/config，不取写门）。
pub(crate) fn account_init_preflight(path: String) -> Result<AccountInitPreflightDto, BridgeError> {
    let path = std::path::PathBuf::from(path);
    let result = with_conn(|conn| {
        let book_id = current_book_id(conn);
        let pre = rstar_storage::account_init::account_init_preflight(conn, book_id, &path)?;
        Ok(preflight_dto(pre))
    });
    result.map_err(normalize_account_init_error)
}

/// 写门内单事务提交账户初始化包（当前账本；重读源文件并校验 SHA）。
pub(crate) fn account_init_commit(
    path: String,
    expected_source_sha256: String,
    update_existing_names: Vec<String>,
) -> Result<AccountInitReportDto, BridgeError> {
    let path = std::path::PathBuf::from(path);
    let result = with_writable_book_resolved_gate(
        |conn| Ok(current_book_id(conn)),
        |conn| {
            let book_id = current_book_id(conn);
            let report = rstar_storage::account_init::account_init_commit(
                conn,
                book_id,
                &path,
                &expected_source_sha256,
                &update_existing_names,
            )?;
            Ok(report_dto(report))
        },
    );
    result.map_err(normalize_account_init_error)
}

/// 导出当前账本的账户初始化包到 `dir`（只读预检同名校验后写不覆盖的新文件）。
pub(crate) fn account_init_export(
    dir: String,
    book_id: i64,
) -> Result<AccountInitExportDto, BridgeError> {
    let (content, count) =
        with_conn(|conn| rstar_storage::account_init::account_init_csv(conn, book_id))
            .map_err(normalize_account_init_error)?;
    let dir = std::path::PathBuf::from(dir);
    std::fs::create_dir_all(&dir).map_err(|e| BridgeError {
        message: format!("创建导出目录失败: {e}"),
    })?;
    let stamp = super::backup::now_filename();
    for attempt in 0..1000u32 {
        let name = if attempt == 0 {
            format!("R星记账-账户初始化-{stamp}.csv")
        } else {
            format!("R星记账-账户初始化-{stamp}-{}.csv", attempt + 1)
        };
        let path = dir.join(name);
        match std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&path)
        {
            Ok(mut file) => {
                let write_result = file
                    .write_all(content.as_bytes())
                    .and_then(|_| file.flush());
                if let Err(e) = write_result {
                    drop(file);
                    let _ = std::fs::remove_file(&path);
                    return Err(BridgeError {
                        message: format!("写入账户初始化包失败: {e}"),
                    });
                }
                return Ok(AccountInitExportDto {
                    path: path.to_string_lossy().to_string(),
                    accounts: i64::try_from(count).unwrap_or(0),
                    format_version: rstar_storage::account_init::FORMAT_VERSION.to_string(),
                });
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => {
                return Err(BridgeError {
                    message: format!("创建账户初始化包失败: {e}"),
                });
            }
        }
    }
    Err(BridgeError {
        message: "创建账户初始化包失败: 同名文件过多".to_string(),
    })
}
