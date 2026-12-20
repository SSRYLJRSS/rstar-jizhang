//! `api_impl::budget` — 由 `api.rs` 薄转发调用；公开 DTO/签名见 [`crate::api`]。

use super::core::{with_writable_book_on, with_writable_book_resolved};
use crate::api::*;
use rstar_core::detail_type;
use rstar_storage::repo::Budget;
use rstar_storage::repo::BudgetGroup;
use rstar_storage::repo::BudgetItem;
use rstar_storage::repo::BudgetRepo;
use rstar_storage::repo::BudgetScope;
use rstar_storage::repo::CategoryRepo;
use rstar_storage::repo::Detail;
use rstar_storage::repo::DetailRepo;
use rstar_storage::StorageError;
use rusqlite::Connection;
use std::collections::HashMap;

/// 预算页数据：`anchor_ms` 所在账单月的预算 + 当期已花聚合（口径同旧 ui/budgets.rs）。
/// 预算页数据（RP-02，显式本地窗口 + 显式月份标签版）。
///
/// `month_text` 为 `YYYY-MM`，由 Dart 从本地账单月窗口起点取得；避免 Rust 用
/// UTC 反推月份导致月起算日非 1 时标签错位。
pub(crate) fn list_budgets_window(
    book_id: i64,
    month_start_ms: i64,
    month_end_ms: i64,
    month_text: String,
) -> Result<BudgetsPageDto, BridgeError> {
    with_conn(|conn| {
        list_budgets_range_on(conn, book_id, month_start_ms, month_end_ms, &month_text)
    })
}

/// 连接级 [`list_budgets`]。
///
/// `month_start_ms` 传当前账单月窗口起点（Dart 由 [`billing_month_window`] 取得）；
/// `utc_offset_ms` 预留（预算已花按窗口聚合，不需本地日换算，保留入参以对齐 WP 规格）。
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn list_budgets_on(
    conn: &Connection,
    book_id: i64,
    month_start_ms: i64,
    _utc_offset_ms: i64,
) -> Result<BudgetsPageDto, StorageError> {
    let month = month_text_of(month_start_ms);
    let month_end = next_window_start(month_start_ms);
    list_budgets_range_on(conn, book_id, month_start_ms, month_end, &month)
}

/// [`list_budgets`] / [`list_budgets_window`] 的共享实现。
pub(crate) fn list_budgets_range_on(
    conn: &Connection,
    book_id: i64,
    month_start_ms: i64,
    month_end_ms: i64,
    month: &str,
) -> Result<BudgetsPageDto, StorageError> {
    if month_start_ms >= month_end_ms {
        return Err(StorageError::Invalid("时间窗口必须左闭右开且非空".into()));
    }
    let month = month.trim();
    if month.is_empty() {
        return Err(StorageError::Invalid("预算月份不能为空".into()));
    }
    // 当月全量明细（软删已在 SQL 过滤）→ 每条预算的已花（纯函数聚合，同旧 UI）
    let details = DetailRepo::new(conn).list_by_range(book_id, month_start_ms, month_end_ms)?;
    let c_repo = CategoryRepo::new(conn);
    let mut group_names: HashMap<i64, String> = HashMap::new();
    let mut cat_names: HashMap<i64, String> = HashMap::new();
    let budgets = BudgetRepo::new(conn).list_budgets_by_month(book_id, month)?;
    // RP-32：总预算与本月已支出各聚合一次，避免把嵌套预算行的 spent 相加。
    let total_limit_cents = budgets
        .iter()
        .filter(|b| b.kind == 0)
        .map(|b| b.limit_cents)
        .sum();
    let has_total_budget = budgets.iter().any(|b| b.kind == 0);
    let month_spent_cents = details.iter().map(Detail::budget_spent_delta).sum();
    let rows = budgets
        .into_iter()
        .map(|b| {
            let name = match b.kind {
                1 => b.class_group_id.map_or_else(String::new, |gid| {
                    group_names
                        .entry(gid)
                        .or_insert_with(|| {
                            c_repo.get_group(gid).map(|g| g.name).unwrap_or_default()
                        })
                        .clone()
                }),
                2 => b.class_category_id.map_or_else(String::new, |cid| {
                    cat_names
                        .entry(cid)
                        .or_insert_with(|| {
                            c_repo.get_category(cid).map(|c| c.name).unwrap_or_default()
                        })
                        .clone()
                }),
                _ => String::new(), // 总预算：名称文案由 Dart l10n 渲染
            };
            budget_row_of(&b, name, &details)
        })
        .collect();
    Ok(BudgetsPageDto {
        month: month.to_string(),
        rows,
        total_limit_cents,
        month_spent_cents,
        has_total_budget,
        groups: list_groups_on(conn, book_id, i64::from(detail_type::EXPENSE))?,
        categories: CategoryRepo::new(conn)
            .list_categories_by_book(book_id, detail_type::EXPENSE)?
            .into_iter()
            .map(|c| CategoryDto {
                id: c.id,
                group_id: c.group_id,
                name: c.name,
            })
            .collect(),
    })
}

/// `Budget` + 行名 + 当月明细 → 预算行 DTO（已花/剩余/超支在 Rust 侧判定）。
pub(crate) fn budget_row_of(b: &Budget, name: String, details: &[Detail]) -> BudgetRowDto {
    let spent = budget_spent_cents(details, b.kind, b.class_group_id, b.class_category_id);
    BudgetRowDto {
        id: b.id,
        month: b.month.clone(),
        kind: i64::from(b.kind),
        limit_cents: b.limit_cents,
        spent_cents: spent,
        remaining_cents: b.limit_cents - spent,
        overspent: spent > b.limit_cents,
        class_group_id: b.class_group_id.unwrap_or(0),
        class_category_id: b.class_category_id.unwrap_or(0),
        name,
    }
}

/// 预算当期已花聚合（ADR-0039 D5；I1.3 源 `q.h` 口径）：
/// 只计支出；**计入 `not_include`**，排软删、未结算 pre、`bx_state != 0`、
/// `is_reimburse`；按退款净额 `amount - refundAmount`。
/// kind 0 = 全部支出、1 = 限定一级分类、2 = 限定二级分类。
pub(crate) fn budget_spent_cents(
    details: &[Detail],
    kind: i32,
    class_group_id: Option<i64>,
    class_category_id: Option<i64>,
) -> i64 {
    let mut sum = 0i64;
    for d in details {
        let delta = d.budget_spent_delta();
        if delta == 0 {
            continue;
        }
        let hit = match kind {
            1 => d.group_id == class_group_id,
            2 => d.category_id == class_category_id,
            _ => true,
        };
        if hit {
            sum += delta;
        }
    }
    sum
}

/// 新建预算（挂 `month_start_ms` 所在账单月；排序接到队尾——口径同旧 `save_budget_form`）。
/// 连接级 `insert_budget`（已移除零调用 FRB 导出，保留内部实现）。
#[allow(clippy::too_many_arguments)]
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn insert_budget_on(
    conn: &Connection,
    book_id: i64,
    month_start_ms: i64,
    kind: i64,
    limit_cents: i64,
    class_group_id: i64,
    class_category_id: i64,
) -> Result<i64, StorageError> {
    with_writable_book_on(conn, book_id, |conn| {
        if limit_cents <= 0 {
            return Err(StorageError::Invalid("金额必须大于 0".into()));
        }
        let kind = i32::try_from(kind)
            .map_err(|_| StorageError::Invalid(format!("非法预算档位: {kind}")))?;
        // 绑定校验：一级/二级档位必须选中对应分类（同旧 UI）
        let (group_id, category_id) = match kind {
            1 if class_group_id <= 0 => {
                return Err(StorageError::Invalid("请选择一级分类".into()));
            }
            2 if class_category_id <= 0 => {
                return Err(StorageError::Invalid("请选择二级分类".into()));
            }
            _ => (
                (class_group_id > 0).then_some(class_group_id),
                (class_category_id > 0).then_some(class_category_id),
            ),
        };
        let month = month_text_of(month_start_ms);
        insert_budget_in_month_on(
            conn,
            book_id,
            &month,
            kind,
            limit_cents,
            group_id,
            category_id,
        )
    })
}

/// 新建预算（RP-02：显式 `YYYY-MM`，避免 Rust 用 UTC 反推月份）。
pub(crate) fn insert_budget_at(
    book_id: i64,
    month_text: String,
    kind: i64,
    limit_cents: i64,
    class_group_id: i64,
    class_category_id: i64,
) -> Result<i64, BridgeError> {
    with_conn(|conn| {
        if limit_cents <= 0 {
            return Err(StorageError::Invalid("金额必须大于 0".into()));
        }
        let kind = i32::try_from(kind)
            .map_err(|_| StorageError::Invalid(format!("非法预算档位: {kind}")))?;
        let (group_id, category_id) = budget_bindings(kind, class_group_id, class_category_id)?;
        let month = month_text.trim();
        if month.is_empty() {
            return Err(StorageError::Invalid("预算月份不能为空".into()));
        }
        insert_budget_in_month_on(
            conn,
            book_id,
            month,
            kind,
            limit_cents,
            group_id,
            category_id,
        )
    })
}

/// 预算档位/绑定校验（旧 UI 口径）。
pub(crate) fn budget_bindings(
    kind: i32,
    class_group_id: i64,
    class_category_id: i64,
) -> Result<(Option<i64>, Option<i64>), StorageError> {
    match kind {
        1 if class_group_id <= 0 => Err(StorageError::Invalid("请选择一级分类".into())),
        2 if class_category_id <= 0 => Err(StorageError::Invalid("请选择二级分类".into())),
        _ => Ok((
            (class_group_id > 0).then_some(class_group_id),
            (class_category_id > 0).then_some(class_category_id),
        )),
    }
}

/// [`insert_budget`] / [`insert_budget_at`] 的共享写入。
pub(crate) fn insert_budget_in_month_on(
    conn: &Connection,
    book_id: i64,
    month: &str,
    kind: i32,
    limit_cents: i64,
    group_id: Option<i64>,
    category_id: Option<i64>,
) -> Result<i64, StorageError> {
    with_writable_book_on(conn, book_id, |conn| {
        let repo = BudgetRepo::new(conn);
        let sort = repo
            .list_budgets_by_month(book_id, month)?
            .last()
            .map_or(0, |b| b.sort + 1);
        repo.insert_budget(&Budget {
            book_id,
            month: month.to_string(),
            kind,
            limit_cents,
            class_group_id: group_id,
            class_category_id: category_id,
            sort,
            ..Default::default()
        })
    })
}

/// 编辑预算（仅覆盖档位/绑定/限额；月份/排序保持原值——口径同旧 UI 编辑分支）。
pub(crate) fn update_budget(
    id: i64,
    kind: i64,
    limit_cents: i64,
    class_group_id: i64,
    class_category_id: i64,
) -> Result<(), BridgeError> {
    with_conn(|conn| {
        update_budget_on(
            conn,
            id,
            kind,
            limit_cents,
            class_group_id,
            class_category_id,
        )
    })
}

/// 连接级 [`update_budget`]。
pub(crate) fn update_budget_on(
    conn: &Connection,
    id: i64,
    kind: i64,
    limit_cents: i64,
    class_group_id: i64,
    class_category_id: i64,
) -> Result<(), StorageError> {
    let book_id: i64 = conn.query_row("SELECT book_id FROM budgets WHERE id = ?1", [id], |r| {
        r.get(0)
    })?;
    with_writable_book_on(conn, book_id, |conn| {
        if limit_cents <= 0 {
            return Err(StorageError::Invalid("金额必须大于 0".into()));
        }
        let kind = i32::try_from(kind)
            .map_err(|_| StorageError::Invalid(format!("非法预算档位: {kind}")))?;
        let (group_id, category_id) = match kind {
            1 if class_group_id <= 0 => {
                return Err(StorageError::Invalid("请选择一级分类".into()));
            }
            2 if class_category_id <= 0 => {
                return Err(StorageError::Invalid("请选择二级分类".into()));
            }
            _ => (
                (class_group_id > 0).then_some(class_group_id),
                (class_category_id > 0).then_some(class_category_id),
            ),
        };
        let repo = BudgetRepo::new(conn);
        let mut b = repo.get_budget(id)?;
        b.kind = kind;
        b.limit_cents = limit_cents;
        b.class_group_id = group_id;
        b.class_category_id = category_id;
        repo.update_budget(&b)
    })
}

/// 软删预算（调用方 UI 负责两击确认；回收站预算档可恢复）。
pub(crate) fn soft_delete_budget(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| soft_delete_budget_on(conn, id))
}

/// 连接级 [`soft_delete_budget`]。
pub(crate) fn soft_delete_budget_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    let book_id = BudgetRepo::new(conn).get_budget(id)?.book_id;
    with_writable_book_on(conn, book_id, |conn| {
        BudgetRepo::new(conn).soft_delete_budget(id)
    })
}

/// 某账本预算分组（按 sort、id）。
pub(crate) fn list_budget_groups(book_id: i64) -> Result<Vec<BudgetGroupDto>, BridgeError> {
    with_conn(|conn| {
        Ok(BudgetRepo::new(conn)
            .list_groups(book_id)?
            .into_iter()
            .map(|g| BudgetGroupDto {
                id: g.id,
                book_id: g.book_id,
                name: g.name,
                sort: g.sort,
            })
            .collect())
    })
}

/// 新建/编辑预算分组（单行，返回 id）。
pub(crate) fn save_budget_group(input: BudgetGroupSaveInput) -> Result<i64, BridgeError> {
    let name = input.name.trim();
    if name.is_empty() {
        return Err(StorageError::Invalid("预算分组名不能为空".into()).into());
    }
    with_writable_book_resolved(
        |conn| {
            if input.id > 0 {
                Ok(BudgetRepo::new(conn).get_group(input.id)?.book_id)
            } else {
                Ok(input.book_id)
            }
        },
        |tx| {
            let repo = BudgetRepo::new(tx);
            if input.id > 0 {
                let mut g = repo.get_group(input.id)?;
                g.name = name.to_string();
                g.sort = input.sort;
                repo.update_group(&g)?;
                Ok(g.id)
            } else {
                repo.insert_group(&BudgetGroup {
                    book_id: input.book_id,
                    name: name.to_string(),
                    sort: input.sort,
                    ..Default::default()
                })
            }
        },
    )
}

/// 软删预算分组（成员 `group_id` 由 purge 或后续编辑处理）。
pub(crate) fn delete_budget_group(id: i64) -> Result<(), BridgeError> {
    with_writable_book_resolved(
        |conn| Ok(BudgetRepo::new(conn).get_group(id)?.book_id),
        |tx| BudgetRepo::new(tx).soft_delete_group(id),
    )
}

/// 新建/编辑周期预算项（单行，返回 id）。
pub(crate) fn save_budget_item(input: BudgetItemSaveInput) -> Result<i64, BridgeError> {
    let name = input.name.trim();
    if name.is_empty() {
        return Err(StorageError::Invalid("预算项名称不能为空".into()).into());
    }
    if !(0..=2).contains(&input.detail_type) {
        return Err(StorageError::Invalid("预算目标类型必须是 0/1/2".into()).into());
    }
    if !(0..=4).contains(&input.period_type) {
        return Err(StorageError::Invalid("预算周期类型必须是 0..4".into()).into());
    }
    if input.amount_cents < 0 {
        return Err(StorageError::Invalid("预算额不能为负".into()).into());
    }
    let period_num = if input.period_type == 4 {
        i32::try_from(input.period_num)
            .ok()
            .filter(|v| *v > 0)
            .ok_or_else(|| StorageError::Invalid("自定义周期必须大于 0 天".into()))?
    } else {
        0
    };
    let scope = input.scope_json.trim();
    if !scope.is_empty() {
        BudgetScope::parse(Some(scope))?;
    }
    with_writable_book_resolved(
        |conn| {
            if input.id > 0 {
                Ok(BudgetRepo::new(conn).get_item(input.id)?.book_id)
            } else {
                Ok(input.book_id)
            }
        },
        |tx| {
            let repo = BudgetRepo::new(tx);
            if input.id > 0 {
                let mut item = repo.get_item(input.id)?;
                item.group_id = (input.group_id > 0).then_some(input.group_id);
                item.name = name.to_string();
                item.icon = (!input.icon.is_empty()).then(|| input.icon.clone());
                item.amount_cents = input.amount_cents;
                item.detail_type = input.detail_type as i32;
                item.period_type = input.period_type as i32;
                item.period_num = period_num;
                item.start_ms = (input.start_ms > 0).then_some(input.start_ms);
                item.end_ms = (input.end_ms > 0).then_some(input.end_ms);
                item.is_repeat = input.is_repeat;
                item.is_carry_over = input.is_carry_over;
                item.next_carry_over_ms =
                    (input.next_carry_over_ms > 0).then_some(input.next_carry_over_ms);
                item.carry_over_cents = input.carry_over_cents;
                item.scope_json = (!scope.is_empty()).then(|| scope.to_string());
                item.sort = input.sort;
                item.show_home = input.show_home;
                repo.update_item(&item)?;
                Ok(item.id)
            } else {
                repo.insert_item(&BudgetItem {
                    book_id: input.book_id,
                    group_id: (input.group_id > 0).then_some(input.group_id),
                    name: name.to_string(),
                    icon: (!input.icon.is_empty()).then(|| input.icon.clone()),
                    amount_cents: input.amount_cents,
                    detail_type: input.detail_type as i32,
                    period_type: input.period_type as i32,
                    period_num,
                    start_ms: (input.start_ms > 0).then_some(input.start_ms),
                    end_ms: (input.end_ms > 0).then_some(input.end_ms),
                    is_repeat: input.is_repeat,
                    is_carry_over: input.is_carry_over,
                    next_carry_over_ms: (input.next_carry_over_ms > 0)
                        .then_some(input.next_carry_over_ms),
                    carry_over_cents: input.carry_over_cents,
                    scope_json: (!scope.is_empty()).then(|| scope.to_string()),
                    sort: input.sort,
                    show_home: input.show_home,
                    ..Default::default()
                })
            }
        },
    )
}

/// 软删周期预算项。
pub(crate) fn delete_budget_item(id: i64) -> Result<(), BridgeError> {
    with_writable_book_resolved(
        |conn| Ok(BudgetRepo::new(conn).get_item(id)?.book_id),
        |tx| BudgetRepo::new(tx).soft_delete_item(id),
    )
}

/// 预算项区间统计（按保存的五维范围）。
pub(crate) fn budget_item_stats(
    item_id: i64,
    start_ms: i64,
    end_ms: i64,
) -> Result<BudgetStatsDto, BridgeError> {
    with_conn(|conn| {
        let repo = BudgetRepo::new(conn);
        let item = repo.get_item(item_id)?;
        if item.deleted {
            return Err(StorageError::Invalid("预算项已删除".into()));
        }
        let scope = BudgetScope::parse(item.scope_json.as_deref())?;
        let s = repo.stats(item.book_id, &scope, start_ms, end_ms)?;
        Ok(BudgetStatsDto {
            expense_cents: s.expense_cents,
            income_cents: s.income_cents,
            balance_cents: s.balance_cents,
            detail_count: s.detail_count,
        })
    })
}

/// 结转落库（乐观并发：当前 `next_carry_over_ms` 必须等于期望旧值）。
pub(crate) fn apply_budget_carry(
    item_id: i64,
    expected_next_ms: i64,
    carry_over_cents: i64,
    next_ms: i64,
) -> Result<(), BridgeError> {
    if next_ms <= 0 {
        return Err(StorageError::Invalid("下次结转时间必须大于 0".into()).into());
    }
    with_writable_book_resolved(
        |conn| Ok(BudgetRepo::new(conn).get_item(item_id)?.book_id),
        |tx| {
            let repo = BudgetRepo::new(tx);
            let mut item = repo.get_item(item_id)?;
            let current = item.next_carry_over_ms.unwrap_or(0);
            if current != expected_next_ms {
                return Err(StorageError::Invalid(
                    "预算结转已被其他操作更新，请刷新".into(),
                ));
            }
            if item.detail_type != 0 || !item.is_carry_over {
                return Err(StorageError::Invalid(
                    "只有启用了结转的支出预算可结转".into(),
                ));
            }
            item.carry_over_cents = carry_over_cents;
            item.next_carry_over_ms = Some(next_ms);
            repo.update_item(&item)
        },
    )
}

/// 某账本下周期预算项。
pub(crate) fn list_budget_items(book_id: i64) -> Result<Vec<BudgetItemDto>, BridgeError> {
    with_conn(|conn| {
        Ok(BudgetRepo::new(conn)
            .list_items_by_book(book_id)?
            .into_iter()
            .map(|i| BudgetItemDto {
                id: i.id,
                book_id: i.book_id,
                group_id: i.group_id.unwrap_or(0),
                name: i.name,
                icon: i.icon.unwrap_or_default(),
                amount_cents: i.amount_cents,
                carry_over_cents: i.carry_over_cents,
                next_carry_over_ms: i.next_carry_over_ms.unwrap_or(0),
                transfer_amount_cents: i.transfer_amount_cents,
                detail_type: i64::from(i.detail_type),
                period_type: i64::from(i.period_type),
                period_num: i64::from(i.period_num),
                start_ms: i.start_ms.unwrap_or(0),
                end_ms: i.end_ms.unwrap_or(0),
                is_repeat: i.is_repeat,
                is_carry_over: i.is_carry_over,
                scope_json: i.scope_json.unwrap_or_default(),
                sort: i.sort,
                show_home: i.show_home,
            })
            .collect())
    })
}

/// 预算转移：从 `from_item_id` 转出 `amount_cents` 到 `to_item_id`（单事务）。
///
/// 只调整 `transfer_amount_cents`（正转出/负转入），不改原预算额，
/// 便于撤销与对账；转出不得超过可用额（预算额 + 结转 − 已转出）。
pub(crate) fn transfer_budget(
    from_item_id: i64,
    to_item_id: i64,
    amount_cents: i64,
    now_ms: i64,
) -> Result<(), BridgeError> {
    with_conn(|conn| transfer_budget_on(conn, from_item_id, to_item_id, amount_cents, now_ms))
}

/// 连接级 [`transfer_budget`]。
pub(crate) fn transfer_budget_on(
    conn: &Connection,
    from_item_id: i64,
    to_item_id: i64,
    amount_cents: i64,
    now_ms: i64,
) -> Result<(), StorageError> {
    if amount_cents <= 0 {
        return Err(StorageError::Invalid("转移金额必须大于 0".into()));
    }
    if from_item_id == to_item_id {
        return Err(StorageError::Invalid("不能转给同一个预算".into()));
    }
    let repo = BudgetRepo::new(conn);
    let from = repo.get_item(from_item_id)?;
    let to = repo.get_item(to_item_id)?;
    if from.deleted || to.deleted {
        return Err(StorageError::Invalid("预算已删除".into()));
    }
    if from.book_id != to.book_id {
        return Err(StorageError::Invalid("预算不属于同一账本".into()));
    }
    with_writable_book_on(conn, from.book_id, |tx| {
        let available = from.amount_cents + from.carry_over_cents - from.transfer_amount_cents;
        if amount_cents > available {
            return Err(StorageError::Invalid(format!(
                "转出金额 {amount_cents} 超过可用预算 {available}"
            )));
        }
        tx.execute(
            "UPDATE budget_items
             SET transfer_amount_cents = transfer_amount_cents + ?1,
                 transfer_valid_ms = ?2
             WHERE id = ?3",
            rusqlite::params![amount_cents, now_ms, from_item_id],
        )?;
        tx.execute(
            "UPDATE budget_items
             SET transfer_amount_cents = transfer_amount_cents - ?1,
                 transfer_valid_ms = ?2
             WHERE id = ?3",
            rusqlite::params![amount_cents, now_ms, to_item_id],
        )?;
        Ok(())
    })
}
