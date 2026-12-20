//! `api_impl::account` — 由 `api.rs` 薄转发调用；公开 DTO/签名见 [`crate::api`]。

use super::core::{with_writable_book_on, with_writable_book_value_on};
use crate::api::*;
use crate::fx;
use rstar_storage::repo::Account;
use rstar_storage::repo::AccountRepo;
use rstar_storage::repo::BookRepo;
use rstar_storage::StorageError;
use rusqlite::Connection;

/// 账本下账户列表（未删，按排序；复用 `AccountRepo::list_by_book`）。
pub(crate) fn list_accounts(book_id: i64) -> Result<Vec<AccountDto>, BridgeError> {
    with_conn(|conn| list_accounts_on(conn, book_id))
}

/// 连接级 [`list_accounts`]。
pub(crate) fn list_accounts_on(
    conn: &Connection,
    book_id: i64,
) -> Result<Vec<AccountDto>, StorageError> {
    let accounts: Vec<Account> = AccountRepo::new(conn).list_by_book(book_id)?;
    Ok(accounts
        .into_iter()
        .map(|a| AccountDto {
            id: a.id,
            name: a.name,
            kind: i64::from(a.kind),
            balance_cents: a.balance_cents,
        })
        .collect())
}

/// 账户页数据（列表 + 净资产合计；复用 `AccountRepo::list_by_book`）。
pub(crate) fn list_accounts_full(book_id: i64) -> Result<AccountsPageDto, BridgeError> {
    with_conn(|conn| list_accounts_full_on(conn, book_id))
}

/// 连接级 [`list_accounts_full`]。
pub(crate) fn list_accounts_full_on(
    conn: &Connection,
    book_id: i64,
) -> Result<AccountsPageDto, StorageError> {
    let accounts: Vec<Account> = AccountRepo::new(conn).list_by_book(book_id)?;
    // 净值合计：仅计入净资产的账户（口径同旧 UI net_total_cents）
    let net_total_cents = accounts
        .iter()
        .filter(|a| a.include_in_net)
        .map(|a| a.balance_cents)
        .sum();
    Ok(AccountsPageDto {
        accounts: accounts.into_iter().map(account_row_of).collect(),
        net_total_cents,
    })
}

/// 共享额度组汇总（按组名聚合；空白组名忽略）。
pub(crate) fn list_shared_limits(book_id: i64) -> Result<Vec<SharedLimitDto>, BridgeError> {
    with_conn(|conn| list_shared_limits_on(conn, book_id))
}

/// 连接级 [`list_shared_limits`]。
pub(crate) fn list_shared_limits_on(
    conn: &Connection,
    book_id: i64,
) -> Result<Vec<SharedLimitDto>, StorageError> {
    let accounts = AccountRepo::new(conn).list_by_book(book_id)?;
    let mut groups: std::collections::BTreeMap<String, SharedLimitDto> =
        std::collections::BTreeMap::new();
    for a in accounts {
        let Some(group) = a
            .shared_limit_group
            .as_deref()
            .map(str::trim)
            .filter(|g| !g.is_empty())
        else {
            continue;
        };
        let item = groups.entry(group.to_string()).or_insert(SharedLimitDto {
            group_name: group.to_string(),
            limit_cents: 0,
            used_cents: 0,
            account_count: 0,
        });
        item.limit_cents = item.limit_cents.max(
            a.max_limit_cents
                .unwrap_or(0)
                .max(a.limit_cents.unwrap_or(0)),
        );
        if a.balance_cents < 0 {
            item.used_cents += -a.balance_cents;
        }
        item.account_count += 1;
    }
    Ok(groups.into_values().collect())
}

/// `Account` → 账户行 DTO（额度 NULL → 0）。
pub(crate) fn account_row_of(a: Account) -> AccountRowDto {
    AccountRowDto {
        id: a.id,
        name: a.name,
        kind: i64::from(a.kind),
        balance_cents: a.balance_cents,
        limit_cents: a.limit_cents.unwrap_or(0),
        max_limit_cents: a.max_limit_cents.unwrap_or(0),
        card_num: a.card_num.clone().unwrap_or_default(),
        icon: a.icon.clone().unwrap_or_default(),
        expire_date_ms: a.expire_date.unwrap_or(0),
        shared_limit_group: a.shared_limit_group.clone().unwrap_or_default(),
        billing_day_mode: i64::from(a.billing_day_mode),
        include_in_net: a.include_in_net,
        billing_date: a.billing_date.map(i64::from).unwrap_or(0),
        repay_date: a.repay_date.map(i64::from).unwrap_or(0),
        repay_day_type: a.repay_day_type.map(i64::from).unwrap_or(0),
        hide_type: i64::from(a.hide_type),
        sort: a.sort,
        currency_id: a.currency_id,
        checked: a.checked,
    }
}

/// 新建账户（口径同旧 UI `save_account_form` 新建分支）：
/// 余额取初始余额、排序接到队尾、币种随当前账本；额度仅信用卡且 > 0 才写入。
/// 连接级 `insert_account`（已移除零调用 FRB 导出，保留内部实现）。
#[allow(clippy::too_many_arguments)]
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn insert_account_on(
    conn: &Connection,
    book_id: i64,
    name: String,
    kind: i64,
    initial_balance_cents: i64,
    limit_cents: i64,
    include_in_net: bool,
) -> Result<i64, StorageError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid("账户名不能为空".into()));
    }
    let kind = u8::try_from(kind)
        .map(i32::from)
        .map_err(|_| StorageError::Invalid(format!("非法账户类型: {kind}")))?;
    with_writable_book_on(conn, book_id, |conn| {
        let repo = AccountRepo::new(conn);
        let rows = repo.list_by_book(book_id)?;
        let sort = rows.last().map_or(0, |a| a.sort + 1);
        // 币种随当前账本（旧 UI 同法：账户余额一律以账本主币种计）
        let currency_id = BookRepo::new(conn).get(book_id)?.currency_id;
        repo.insert(&Account {
            book_id,
            kind,
            name,
            currency_id,
            balance_cents: initial_balance_cents,
            // RP-01：初始余额同时成为期初基线，后续明细重算不会被吞掉。
            opening_balance_cents: initial_balance_cents,
            limit_cents: limit_for_kind(kind, limit_cents),
            include_in_net,
            sort,
            ..Default::default()
        })
    })
}

/// 信用卡额度取值：仅信用卡且 > 0 时写入，其余存 NULL（列语义同旧 UI `limit_cents_of`）。
pub(crate) fn limit_for_kind(kind: i32, limit_cents: i64) -> Option<i64> {
    /// 信用卡账户类型常量（schema accounts.type）
    const KIND_CREDIT_CARD: i32 = 2;
    (kind == KIND_CREDIT_CARD && limit_cents > 0).then_some(limit_cents)
}

/// 编辑账户（只改名称/类型/额度/计入净资产；余额保持缓存值且不重算，
/// 余额由明细驱动——口径同旧 UI `save_account_form` 编辑分支）。
/// 连接级 `update_account`（已移除零调用 FRB 导出，保留内部实现）。
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn update_account_on(
    conn: &Connection,
    id: i64,
    name: String,
    kind: i64,
    limit_cents: i64,
    include_in_net: bool,
) -> Result<(), StorageError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid("账户名不能为空".into()));
    }
    let kind = u8::try_from(kind)
        .map(i32::from)
        .map_err(|_| StorageError::Invalid(format!("非法账户类型: {kind}")))?;
    // 先读旧值全量 update：未在表单面的列（卡号/账单日/最近使用等）原样保留
    let mut a = AccountRepo::new(conn).get(id)?;
    with_writable_book_on(conn, a.book_id, |tx| {
        a.name = name;
        a.kind = kind;
        a.limit_cents = limit_for_kind(kind, limit_cents);
        a.include_in_net = include_in_net;
        AccountRepo::new(tx).update(&a)
    })
}

/// 账户完整保存（F2-01）：新增/编辑共用；编辑不改余额（余额由明细驱动）。
pub(crate) fn save_account_full(input: AccountSaveInput) -> Result<i64, BridgeError> {
    with_conn(|conn| save_account_full_on(conn, input))
}

/// 连接级 [`save_account_full`]。
pub(crate) fn save_account_full_on(
    conn: &Connection,
    input: AccountSaveInput,
) -> Result<i64, StorageError> {
    let name = input.name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid("账户名不能为空".into()));
    }
    let kind = u8::try_from(input.kind)
        .ok()
        .filter(|k| *k <= 7)
        .map(i32::from)
        .ok_or_else(|| StorageError::Invalid(format!("非法账户类型: {}", input.kind)))?;
    let day = |v: i64, label: &str| -> Result<Option<i32>, StorageError> {
        if v == 0 {
            return Ok(None);
        }
        if !(1..=31).contains(&v) {
            return Err(StorageError::Invalid(format!("{label}必须在 1..31")));
        }
        Ok(Some(v as i32))
    };
    if !matches!(input.repay_day_type, 0 | 1) {
        return Err(StorageError::Invalid("非法还款日类型".into()));
    }
    if !matches!(input.hide_type, 0 | 1) {
        return Err(StorageError::Invalid("非法隐藏方式".into()));
    }
    let billing = day(input.billing_date, "账单日")?;
    let repay = day(input.repay_date, "还款日")?;
    if input.max_limit_cents < 0 {
        return Err(StorageError::Invalid("最大额度不能为负".into()));
    }
    if !matches!(input.billing_day_mode, 0 | 1) {
        return Err(StorageError::Invalid("非法账单日归属".into()));
    }
    // A12: 显式三态互斥校验（编辑/新建一律拒绝 clear && Some）
    let validate_opt_str = |field: &Option<String>,
                            clear: bool,
                            max_chars: usize,
                            label: &str|
     -> Result<Option<String>, StorageError> {
        if clear && field.is_some() {
            return Err(StorageError::Invalid(format!(
                "{label}不能同时传更新值与清空标志"
            )));
        }
        match field {
            None => Ok(None),
            Some(raw) => {
                let s = raw.trim().to_string();
                if s.is_empty() {
                    return Err(StorageError::Invalid(format!(
                        "{label}更新值不能为空，请使用清空标志"
                    )));
                }
                if s.chars().count() > max_chars {
                    return Err(StorageError::Invalid(format!("{label}过长")));
                }
                Ok(Some(s))
            }
        }
    };
    let card_num = validate_opt_str(&input.card_num, input.clear_card_num, 32, "卡号")?;
    let icon = validate_opt_str(&input.icon, input.clear_icon, 64, "图标名")?;
    let shared_limit_group = validate_opt_str(
        &input.shared_limit_group,
        input.clear_shared_limit_group,
        64,
        "共享额度组名",
    )?;
    if input.clear_expire_date_ms && input.expire_date_ms.is_some() {
        return Err(StorageError::Invalid(
            "到期时间不能同时传更新值与清空标志".into(),
        ));
    }
    let expire_date_ms = match input.expire_date_ms {
        None => None,
        Some(v) if v > 0 => Some(v),
        Some(_) => return Err(StorageError::Invalid("到期时间非法".into())),
    };
    if input.id > 0 {
        let book_id = AccountRepo::new(conn).get(input.id)?.book_id;
        with_writable_book_value_on(conn, book_id, |book, tx| {
            let repo = AccountRepo::new(tx);
            let mut a = repo.get(input.id)?;
            if input.currency_id > 0 {
                if input.currency_id != book.currency_id {
                    return Err(fx::fx_err(
                        "currency_invalid",
                        format!(
                            "account currency {} must equal book currency {}",
                            input.currency_id, book.currency_id
                        ),
                    ));
                }
                if input.currency_id != a.currency_id {
                    let used: i64 = conn.query_row(
                        "SELECT COUNT(*) FROM details
                     WHERE (account_id = ?1 OR target_account_id = ?1) AND deleted = 0",
                        [input.id],
                        |row| row.get(0),
                    )?;
                    if used > 0 {
                        return Err(StorageError::Invalid(
                            "账户已有历史明细，不能更换币种".into(),
                        ));
                    }
                    a.currency_id = input.currency_id;
                }
            }
            a.name = name;
            a.kind = kind;
            a.limit_cents = limit_for_kind(kind, input.limit_cents);
            a.max_limit_cents = (input.max_limit_cents > 0).then_some(input.max_limit_cents);
            if input.clear_card_num {
                a.card_num = None;
            } else if let Some(v) = card_num {
                a.card_num = Some(v);
            }
            if input.clear_icon {
                a.icon = None;
            } else if let Some(v) = icon {
                a.icon = Some(v);
            }
            if input.clear_expire_date_ms {
                a.expire_date = None;
            } else if let Some(v) = expire_date_ms {
                a.expire_date = Some(v);
            }
            if input.clear_shared_limit_group {
                a.shared_limit_group = None;
            } else if let Some(v) = shared_limit_group {
                a.shared_limit_group = Some(v);
            }
            a.billing_day_mode = input.billing_day_mode as i32;
            if input.sort > 0 {
                a.sort = input.sort;
            }
            a.include_in_net = input.include_in_net;
            a.billing_date = billing;
            a.repay_date = repay;
            a.repay_day_type = Some(input.repay_day_type as i32);
            a.hide_type = input.hide_type as i32;
            repo.update(&a)?;
            Ok(a.id)
        })
    } else {
        with_writable_book_value_on(conn, input.book_id, |book, tx| {
            let repo = AccountRepo::new(tx);
            let rows = repo.list_by_book(input.book_id)?;
            let sort = if input.sort > 0 {
                input.sort
            } else {
                rows.iter().map(|a| a.sort).max().unwrap_or(0) + 1
            };
            if input.currency_id > 0 && input.currency_id != book.currency_id {
                return Err(fx::fx_err(
                    "currency_invalid",
                    format!(
                        "account currency {} must equal book currency {}",
                        input.currency_id, book.currency_id
                    ),
                ));
            }
            let currency_id = book.currency_id;
            repo.insert(&Account {
                book_id: input.book_id,
                kind,
                name,
                currency_id,
                balance_cents: input.initial_balance_cents,
                opening_balance_cents: input.initial_balance_cents,
                limit_cents: limit_for_kind(kind, input.limit_cents),
                max_limit_cents: (input.max_limit_cents > 0).then_some(input.max_limit_cents),
                card_num,
                icon,
                expire_date: expire_date_ms,
                shared_limit_group,
                billing_day_mode: input.billing_day_mode as i32,
                billing_date: billing,
                repay_date: repay,
                repay_day_type: Some(input.repay_day_type as i32),
                include_in_net: input.include_in_net,
                hide_type: input.hide_type as i32,
                sort,
                ..Default::default()
            })
        })
    }
}

/// 账户拖动排序（ADR-0071）：按给定 id 顺序重写这一组账户的 `sort`。
///
/// 只动顺序字段，不读取/重算余额。id 必须存在、未删除、同属一个账本且不重复，
/// 任一不满足即整批拒绝、不部分写入；组外账户的 `sort` 与相对顺序不变。
pub(crate) fn reorder_accounts(account_ids: Vec<i64>) -> Result<(), BridgeError> {
    with_conn(|conn| reorder_accounts_on(conn, account_ids))
}

/// 连接级 [`reorder_accounts`]。
pub(crate) fn reorder_accounts_on(
    conn: &Connection,
    account_ids: Vec<i64>,
) -> Result<(), StorageError> {
    if let Some(&first_id) = account_ids.first() {
        let book_id = AccountRepo::new(conn).get(first_id)?.book_id;
        return with_writable_book_on(conn, book_id, |tx| {
            AccountRepo::new(tx).reorder(&account_ids)
        });
    }
    AccountRepo::new(conn).reorder(&account_ids)
}

/// 软删账户（调用方 UI 负责两击确认；不重算余额，历史明细保留——同旧 UI 语义）。
pub(crate) fn soft_delete_account(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| soft_delete_account_on(conn, id))
}

/// 连接级 [`soft_delete_account`]。
pub(crate) fn soft_delete_account_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    let book_id = AccountRepo::new(conn).get(id)?.book_id;
    with_writable_book_on(conn, book_id, |conn| AccountRepo::new(conn).soft_delete(id))
}
