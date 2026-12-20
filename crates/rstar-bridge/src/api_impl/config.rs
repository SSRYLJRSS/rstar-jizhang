//! `api_impl::config` — 由 `api.rs` 薄转发调用；公开 DTO/签名见 [`crate::api`]。

use crate::api::*;
use rstar_storage::repo::AccountRepo;
use rstar_storage::repo::CategoryRepo;
use rstar_storage::repo::ConfigRepo;
use rstar_storage::repo::SearchFilter;
use rstar_storage::repo::SearchRepo;
use rstar_storage::repo::SearchSort;
use rstar_storage::StorageError;
use rusqlite::Connection;

/// 读取字符串配置；键不存在返回空串。
pub(crate) fn get_config(key: String) -> Result<String, BridgeError> {
    with_conn(|conn| get_config_on(conn, key))
}

/// 连接级 [`get_config`]。
pub(crate) fn get_config_on(conn: &Connection, key: String) -> Result<String, StorageError> {
    Ok(ConfigRepo::new(conn).get(&key)?.unwrap_or_default())
}

/// 写入字符串配置（存在则覆盖）。
pub(crate) fn set_config(key: String, value: String) -> Result<(), BridgeError> {
    with_conn(|conn| set_config_on(conn, key, value))
}

/// 连接级 [`set_config`]。
pub(crate) fn set_config_on(
    conn: &Connection,
    key: String,
    value: String,
) -> Result<(), StorageError> {
    ConfigRepo::new(conn).set(&key, &value)
}

/// 最近使用的备注：非空去重，按最近一次使用时间倒序。
pub(crate) fn recent_remarks(book_id: i64, limit: i64) -> Result<Vec<String>, BridgeError> {
    with_conn(|conn| recent_remarks_on(conn, book_id, limit))
}

/// 连接级 [`recent_remarks`]。
pub(crate) fn recent_remarks_on(
    conn: &Connection,
    book_id: i64,
    limit: i64,
) -> Result<Vec<String>, StorageError> {
    SearchRepo::new(conn).recent_remarks(book_id, limit)
}

/// 分页搜索（RP-33 / A05）：`offset` 翻页，全量计数与分项合计由 Rust 对全部匹配行计算。
pub(crate) fn search_details_page(
    book_id: i64,
    keyword: String,
    filter: SearchFilterDto,
    limit: i64,
    offset: i64,
) -> Result<SearchPageDto, BridgeError> {
    with_conn(|conn| search_details_page_on(conn, book_id, keyword, filter, limit, offset))
}

/// 连接级 [`search_details_page`]。
pub(crate) fn search_details_page_on(
    conn: &Connection,
    book_id: i64,
    keyword: String,
    filter: SearchFilterDto,
    limit: i64,
    offset: i64,
) -> Result<SearchPageDto, StorageError> {
    let f = search_filter_of(
        book_id,
        keyword,
        &filter,
        limit,
        offset,
        hide_system_bills(conn),
    )?;
    let (details, totals) = SearchRepo::new(conn).search_page_with_totals(&f)?;
    let c_repo = CategoryRepo::new(conn);
    let a_repo = AccountRepo::new(conn);
    let codes = currency_codes(conn);
    let rows: Vec<DetailDto> = details
        .iter()
        .map(|d| detail_dto_of(d, &c_repo, &a_repo, &codes, conn))
        .collect();
    let has_more = offset.max(0) + (rows.len() as i64) < totals.total_count;
    Ok(SearchPageDto {
        rows,
        has_more,
        total_count: totals.total_count,
        expense_cents: totals.expense_cents,
        income_cents: totals.income_cents,
        matched_net_cents: totals.matched_net_cents,
    })
}

/// bridge 过滤器 DTO → storage 搜索条件（哨兵值在这里统一翻译）。
pub(crate) fn search_filter_of(
    book_id: i64,
    keyword: String,
    filter: &SearchFilterDto,
    limit: i64,
    offset: i64,
    hide_system: bool,
) -> Result<SearchFilter, StorageError> {
    let bx_state = if filter.bx_state < 0 {
        None
    } else {
        Some(
            i32::try_from(filter.bx_state)
                .map_err(|_| StorageError::Invalid(format!("非法报销状态: {}", filter.bx_state)))?,
        )
    };
    Ok(SearchFilter {
        book_id,
        keyword,
        min_cents: (filter.min_cents > 0).then_some(filter.min_cents),
        max_cents: (filter.max_cents > 0).then_some(filter.max_cents),
        start_ms: (filter.start_ms > 0).then_some(filter.start_ms),
        end_ms: (filter.end_ms > 0).then_some(filter.end_ms),
        group_id: (filter.group_id > 0).then_some(filter.group_id),
        category_id: (filter.category_id > 0).then_some(filter.category_id),
        account_id: (filter.account_id > 0).then_some(filter.account_id),
        currency_id: (filter.currency_id >= 0).then_some(filter.currency_id),
        bx_state,
        has_photo: filter.has_photo,
        has_refund: filter.has_refund,
        has_preferential: filter.has_preferential,
        not_include_only: filter.not_include_only,
        hide_system,
        sort: match filter.sort_by_amount {
            1 => SearchSort::AmountAsc,
            2 => SearchSort::AmountDesc,
            _ => SearchSort::TimeDesc,
        },
        limit,
        offset,
    })
}
