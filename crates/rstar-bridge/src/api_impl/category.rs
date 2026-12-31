//! `api_impl::category` — 由 `api.rs` 薄转发调用；公开 DTO/签名见 [`crate::api`]。

use super::core::with_writable_book_on;
use crate::api::*;
use crate::fx;
use rstar_storage::repo::Category;
use rstar_storage::repo::CategoryGroup;
use rstar_storage::repo::CategoryRepo;
use rstar_storage::StorageError;
use rusqlite::Connection;

/// 某账单类型下的一级分类组列表（复用 `CategoryRepo::list_groups`，无新增 SQL）。
pub(crate) fn list_groups(
    book_id: i64,
    detail_type: i64,
) -> Result<Vec<CategoryGroupDto>, BridgeError> {
    with_conn(|conn| list_groups_on(conn, book_id, detail_type))
}

/// 连接级 [`list_groups`]。
pub(crate) fn list_groups_on(
    conn: &Connection,
    book_id: i64,
    detail_type: i64,
) -> Result<Vec<CategoryGroupDto>, StorageError> {
    let dt = i32::try_from(detail_type)
        .map_err(|_| StorageError::Invalid(format!("非法账单类型: {detail_type}")))?;
    let groups = CategoryRepo::new(conn).list_groups(book_id, dt)?;
    Ok(groups
        .into_iter()
        .map(|g| CategoryGroupDto {
            id: g.id,
            name: g.name,
            detail_type: i64::from(g.detail_type),
        })
        .collect())
}

/// 某一级组下的二级分类列表。
pub(crate) fn list_categories_by_group(group_id: i64) -> Result<Vec<CategoryDto>, BridgeError> {
    with_conn(|conn| list_categories_by_group_on(conn, group_id))
}

/// 连接级 [`list_categories_by_group`]。
pub(crate) fn list_categories_by_group_on(
    conn: &Connection,
    group_id: i64,
) -> Result<Vec<CategoryDto>, StorageError> {
    let cats = CategoryRepo::new(conn).list_categories_by_group(group_id)?;
    Ok(cats
        .into_iter()
        .map(|c: Category| CategoryDto {
            id: c.id,
            group_id: c.group_id,
            name: c.name,
        })
        .collect())
}

/// 某账本全部未删分类的图标/颜色（一次取全；分类页/记账页共用）。
pub(crate) fn list_category_styles(book_id: i64) -> Result<Vec<CategoryStyleDto>, BridgeError> {
    with_conn(|conn| list_category_styles_on(conn, book_id))
}

/// 连接级 [`list_category_styles`]。
pub(crate) fn list_category_styles_on(
    conn: &Connection,
    book_id: i64,
) -> Result<Vec<CategoryStyleDto>, StorageError> {
    Ok(CategoryRepo::new(conn)
        .list_styles(book_id)?
        .into_iter()
        .map(|c| CategoryStyleDto {
            id: c.id,
            icon: c.icon.unwrap_or_default(),
            color: c.color.unwrap_or_default(),
        })
        .collect())
}

/// 设置二级分类图标/颜色（只改展示属性；空串表示清空）。
pub(crate) fn set_category_style(
    category_id: i64,
    icon: String,
    color: String,
) -> Result<(), BridgeError> {
    with_conn(|conn| set_category_style_on(conn, category_id, icon, color))
}

/// 连接级 [`set_category_style`]。
pub(crate) fn set_category_style_on(
    conn: &Connection,
    category_id: i64,
    icon: String,
    color: String,
) -> Result<(), StorageError> {
    if icon.len() > 64 || color.len() > 64 {
        return Err(StorageError::Invalid("图标/颜色标识过长".into()));
    }
    let book_id = CategoryRepo::new(conn).get_category(category_id)?.book_id;
    with_writable_book_on(conn, book_id, |tx| {
        CategoryRepo::new(tx).set_style(category_id, icon.trim(), color.trim())
    })
}

/// 分类页数据：某账单类型下的一级组 + 各组二级分类（分类页 ExpansionTile 一次取全）。
pub(crate) fn list_category_tree(
    book_id: i64,
    storage_type: i64,
) -> Result<Vec<CategoryGroupTreeDto>, BridgeError> {
    with_conn(|conn| list_category_tree_on(conn, book_id, storage_type))
}

/// 连接级 [`list_category_tree`]。
pub(crate) fn list_category_tree_on(
    conn: &Connection,
    book_id: i64,
    storage_type: i64,
) -> Result<Vec<CategoryGroupTreeDto>, StorageError> {
    let dt = i32::try_from(storage_type)
        .map_err(|_| StorageError::Invalid(format!("非法账单类型: {storage_type}")))?;
    let repo = CategoryRepo::new(conn);
    let groups = repo.list_groups(book_id, dt)?;
    let mut out = Vec::with_capacity(groups.len());
    for g in groups {
        let categories = repo
            .list_categories_by_group(g.id)?
            .into_iter()
            .map(|c| CategoryDto {
                id: c.id,
                group_id: c.group_id,
                name: c.name,
            })
            .collect();
        out.push(CategoryGroupTreeDto {
            id: g.id,
            name: g.name,
            detail_type: i64::from(g.detail_type),
            categories,
        });
    }
    Ok(out)
}

/// 新建一级分类（类型随当前 Tab；排序接到队尾）。
pub(crate) fn insert_group(
    book_id: i64,
    detail_type: i64,
    name: String,
) -> Result<i64, BridgeError> {
    with_conn(|conn| insert_group_on(conn, book_id, detail_type, name))
}

/// 连接级 [`insert_group`]（面板 JNI 复用，ADR-0073）。
///
/// 同一 `book_id + detail_type` 下已有同名未删一级分类时拒绝（ADR-0072）；
/// 导入链路的 find-or-create 走 `CategoryRepo` 而非本函数，不受查重影响。
pub(crate) fn insert_group_on(
    conn: &Connection,
    book_id: i64,
    detail_type: i64,
    name: String,
) -> Result<i64, StorageError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid(CATEGORY_NAME_EMPTY.into()));
    }
    let dt = i32::try_from(detail_type)
        .map_err(|_| StorageError::Invalid(format!("非法账单类型: {detail_type}")))?;
    with_writable_book_on(conn, book_id, |conn| {
        let repo = CategoryRepo::new(conn);
        if repo.group_name_exists(book_id, dt, &name, None)? {
            return Err(StorageError::Invalid(CATEGORY_NAME_DUPLICATE.into()));
        }
        let sort = repo.next_group_sort(book_id, dt)?;
        repo.insert_group(&CategoryGroup {
            book_id,
            detail_type: dt,
            name,
            sort,
            ..Default::default()
        })
    })
}

/// 新建二级分类（类型随父组；排序接到该组队尾）。
pub(crate) fn insert_category(
    book_id: i64,
    group_id: i64,
    name: String,
) -> Result<i64, BridgeError> {
    with_conn(|conn| insert_category_on(conn, book_id, group_id, name))
}

/// 连接级 [`insert_category`]（面板 JNI 复用，ADR-0073）。
///
/// 同一 `book_id + detail_type`（可见性以一级组为准）下已有同名未删二级分类时
/// 拒绝（ADR-0072）；`sort` 与 `common_sort` 都写队尾值，避免在
/// `move_category` 重编号过的组里新分类跳到最前。导入链路的 find-or-create 走
/// `CategoryRepo` 而非本函数，不受查重影响。
pub(crate) fn insert_category_on(
    conn: &Connection,
    book_id: i64,
    group_id: i64,
    name: String,
) -> Result<i64, StorageError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid(CATEGORY_NAME_EMPTY.into()));
    }
    let parent = CategoryRepo::new(conn).get_group(group_id)?;
    if book_id != parent.book_id {
        return Err(StorageError::Invalid("分类组不属于当前账本".into()));
    }
    with_writable_book_on(conn, parent.book_id, |tx| {
        let repo = CategoryRepo::new(tx);
        if repo.category_name_exists(parent.book_id, parent.detail_type, &name, None)? {
            return Err(StorageError::Invalid(CATEGORY_NAME_DUPLICATE.into()));
        }
        let sort = repo.next_category_sort(group_id)?;
        repo.insert_category(&Category {
            book_id,
            detail_type: parent.detail_type,
            group_id,
            name,
            sort,
            common_sort: sort,
            ..Default::default()
        })
    })
}

/// 一级分类改名。
pub(crate) fn rename_group(id: i64, name: String) -> Result<(), BridgeError> {
    with_conn(|conn| rename_group_on(conn, id, name))
}

/// 连接级 [`rename_group`]。
///
/// 同一 `book_id + detail_type` 下已有同名未删一级分类时拒绝；排除自身，
/// 因此只调整首尾空白（`trim` 后与原名相同）时仍可保存（ADR-0072）。
pub(crate) fn rename_group_on(
    conn: &Connection,
    id: i64,
    name: String,
) -> Result<(), StorageError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid(CATEGORY_NAME_EMPTY.into()));
    }
    let mut g = CategoryRepo::new(conn).get_group(id)?;
    with_writable_book_on(conn, g.book_id, |tx| {
        let repo = CategoryRepo::new(tx);
        if repo.group_name_exists(g.book_id, g.detail_type, &name, Some(id))? {
            return Err(StorageError::Invalid(CATEGORY_NAME_DUPLICATE.into()));
        }
        g.name = name;
        repo.update_group(&g)
    })
}

/// 二级分类改名。
pub(crate) fn rename_category(id: i64, name: String) -> Result<(), BridgeError> {
    with_conn(|conn| rename_category_on(conn, id, name))
}

/// 连接级 [`rename_category`]。
///
/// 同一 `book_id + detail_type`（可见性以一级组为准）下已有同名未删二级分类时
/// 拒绝；排除自身（ADR-0072）。
pub(crate) fn rename_category_on(
    conn: &Connection,
    id: i64,
    name: String,
) -> Result<(), StorageError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid(CATEGORY_NAME_EMPTY.into()));
    }
    let repo = CategoryRepo::new(conn);
    let mut c = repo.get_category(id)?;
    let parent = repo.get_group(c.group_id)?;
    with_writable_book_on(conn, parent.book_id, |tx| {
        let repo = CategoryRepo::new(tx);
        if repo.category_name_exists(parent.book_id, parent.detail_type, &name, Some(id))? {
            return Err(StorageError::Invalid(CATEGORY_NAME_DUPLICATE.into()));
        }
        c.name = name;
        repo.update_category(&c)
    })
}

/// 排序重编号方案：把第 `idx` 项上移/下移一位后，整段按 0..len 连续编号。
///
/// 返回 `(原下标, 新 sort)` 列表；越界或已在端点返回 None。与旧 UI
/// `categories::move_plan` 完全同法（整段重编号——种子/导入数据 sort 可能并列，
/// 只交换两个值未必生效）。
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn move_plan(len: usize, idx: usize, up: bool) -> Option<Vec<(usize, i64)>> {
    if idx >= len || (up && idx == 0) || (!up && idx + 1 == len) {
        return None;
    }
    let other = if up { idx - 1 } else { idx + 1 };
    let mut order: Vec<usize> = (0..len).collect();
    order.swap(idx, other);
    Some(
        order
            .iter()
            .enumerate()
            .map(|(pos, orig)| (*orig, pos as i64))
            .collect(),
    )
}

/// 一级分类上移/下移（整段重编号后逐项 update；口径同旧 UI `move_group`）。
/// 连接级 `move_group`（已移除零调用 FRB 导出，保留内部实现）。
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn move_group_on(conn: &Connection, id: i64, up: bool) -> Result<(), StorageError> {
    let cur = CategoryRepo::new(conn).get_group(id)?;
    with_writable_book_on(conn, cur.book_id, |tx| {
        let repo = CategoryRepo::new(tx);
        let groups = repo.list_groups(cur.book_id, cur.detail_type)?;
        let Some(idx) = groups.iter().position(|g| g.id == id) else {
            return Ok(());
        };
        let Some(plan) = move_plan(groups.len(), idx, up) else {
            return Ok(()); // 已在端点：无操作（不报错，同旧 UI）
        };
        for (orig, sort) in plan {
            let Some(mut g) = groups.get(orig).cloned() else {
                continue;
            };
            if g.sort == sort {
                continue; // 未变化，跳过写入
            }
            g.sort = sort;
            repo.update_group(&g)?;
        }
        Ok(())
    })
}

/// 二级分类上移/下移（`sort` 与 `common_sort` 同步重编号，保证 `ORDER BY common_sort, sort`
/// 下顺序可见、记账页分类网格同步生效——口径同旧 UI `move_category`）。
/// 连接级 `move_category`（已移除零调用 FRB 导出，保留内部实现）。
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn move_category_on(conn: &Connection, id: i64, up: bool) -> Result<(), StorageError> {
    let cur = CategoryRepo::new(conn).get_category(id)?;
    with_writable_book_on(conn, cur.book_id, |tx| {
        let repo = CategoryRepo::new(tx);
        let cats = repo.list_categories_by_group(cur.group_id)?;
        let Some(idx) = cats.iter().position(|c| c.id == id) else {
            return Ok(());
        };
        let Some(plan) = move_plan(cats.len(), idx, up) else {
            return Ok(());
        };
        for (orig, sort) in plan {
            let Some(mut c) = cats.get(orig).cloned() else {
                continue;
            };
            if c.sort == sort && c.common_sort == sort {
                continue;
            }
            c.sort = sort;
            c.common_sort = sort;
            repo.update_category(&c)?;
        }
        Ok(())
    })
}

/// 一级分类整批重排（ADR-0072）：按 `group_ids` 的顺序重写同一
/// `book_id + detail_type` 下全部一级组的 `sort`。
///
/// `group_ids` 必须恰好覆盖该范围内全部未删一级组；重复、不存在、已软删、
/// 跨账本/类型、少传或多传都整批拒绝，不部分写入。只改 `sort`，组外与金额
/// 明细不动；全部写入同一事务。
pub(crate) fn reorder_groups(group_ids: Vec<i64>) -> Result<(), BridgeError> {
    with_conn(|conn| reorder_groups_on(conn, &group_ids))
}

/// 连接级 [`reorder_groups`]。
pub(crate) fn reorder_groups_on(conn: &Connection, group_ids: &[i64]) -> Result<(), StorageError> {
    if let Some(&first_id) = group_ids.first() {
        let book_id = CategoryRepo::new(conn).get_group(first_id)?.book_id;
        return with_writable_book_on(conn, book_id, |tx| {
            CategoryRepo::new(tx).reorder_groups(group_ids)
        });
    }
    CategoryRepo::new(conn).reorder_groups(group_ids)
}

/// 二级分类整批重排（ADR-0072）：按 `category_ids` 的顺序重写同一一级组下
/// 全部二级分类的 `sort` 与 `common_sort`。
///
/// `category_ids` 必须恰好覆盖该组全部未删二级分类；重复、不存在、已软删、
/// 跨组、少传或多传都整批拒绝，不部分写入。读取顺序是
/// `common_sort, sort, id`，两个字段同步重编号 0..N；使用次数与组外顺序不动。
pub(crate) fn reorder_categories(category_ids: Vec<i64>) -> Result<(), BridgeError> {
    with_conn(|conn| reorder_categories_on(conn, &category_ids))
}

/// 连接级 [`reorder_categories`]。
pub(crate) fn reorder_categories_on(
    conn: &Connection,
    category_ids: &[i64],
) -> Result<(), StorageError> {
    if let Some(&first_id) = category_ids.first() {
        let book_id = CategoryRepo::new(conn).get_category(first_id)?.book_id;
        return with_writable_book_on(conn, book_id, |tx| {
            CategoryRepo::new(tx).reorder_categories(category_ids)
        });
    }
    CategoryRepo::new(conn).reorder_categories(category_ids)
}

/// 软删一级分类（repo 级联软删其下全部二级分类；调用方 UI 负责两击确认）。
pub(crate) fn soft_delete_group(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| soft_delete_group_on(conn, id))
}

/// 连接级 [`soft_delete_group`]。
pub(crate) fn soft_delete_group_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    let book_id = CategoryRepo::new(conn).get_group(id)?.book_id;
    with_writable_book_on(conn, book_id, |conn| {
        CategoryRepo::new(conn).soft_delete_group(id)
    })
}

/// 软删二级分类（调用方 UI 负责两击确认）。
pub(crate) fn soft_delete_category(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| soft_delete_category_on(conn, id))
}

/// 连接级 [`soft_delete_category`]。
pub(crate) fn soft_delete_category_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    let book_id = CategoryRepo::new(conn).get_category(id)?.book_id;
    with_writable_book_on(conn, book_id, |conn| {
        CategoryRepo::new(conn).soft_delete_category(id)
    })
}

/// 写门只读错误（已删/旧非 RMB 待审计账本）：检查返回只读报告，删除整批拒绝。
fn is_readonly_scope_error(e: &StorageError) -> bool {
    let message = e.to_string();
    message.contains("FX_ERR:book_deleted:") || message.contains("FX_ERR:legacy_audit_pending:")
}

/// 检查当前账本全部类型的分类问题（统一连接/恢复门/待迁移闸门）。
pub(crate) fn inspect_categories(
    scope_book_id: i64,
) -> Result<CategoryCheckReportDto, BridgeError> {
    with_conn(|conn| inspect_categories_on(conn, scope_book_id))
}

/// 连接级 [`inspect_categories`]。
///
/// 写门仅用来判定 `scope_writable`：已删/旧非 RMB 待审计账本不报错而返回只读
/// 报告；只有 `book_not_found` 等门禁错误才向上返回。
pub(crate) fn inspect_categories_on(
    conn: &Connection,
    scope_book_id: i64,
) -> Result<CategoryCheckReportDto, StorageError> {
    let scope_writable = match fx::ensure_book_writable(conn, scope_book_id) {
        Ok(_) => true,
        Err(e) if is_readonly_scope_error(&e) => false,
        Err(e) => return Err(e),
    };
    let report = CategoryRepo::new(conn).inspect_check(scope_book_id, scope_writable)?;
    Ok(CategoryCheckReportDto {
        scope_book_id: report.scope_book_id,
        scope_writable: report.scope_writable,
        nodes: report
            .nodes
            .into_iter()
            .map(|n| CategoryCheckNodeDto {
                node_kind: n.node_kind,
                id: n.id,
                name: n.name,
                stored_book_id: n.stored_book_id,
                stored_detail_type: i64::from(n.stored_detail_type),
                scope_book_id: n.scope_book_id,
                effective_detail_type: i64::from(n.effective_detail_type),
                parent_group_id: n.parent_group_id,
                parent_group_name: n.parent_group_name,
                parent_exists: n.parent_exists,
                parent_deleted: n.parent_deleted,
                issues: n.issues,
                duplicate_group_key: n.duplicate_group_key,
                descendant_live_count: n.descendant_live_count,
                used_detail_count: n.used_detail_count,
                sample_children: n.sample_children,
                deletable: n.deletable,
            })
            .collect(),
    })
}

fn dedupe_ids(ids: &[i64]) -> Vec<i64> {
    let mut seen = std::collections::HashSet::with_capacity(ids.len());
    let mut out = Vec::with_capacity(ids.len());
    for &id in ids {
        if seen.insert(id) {
            out.push(id);
        }
    }
    out
}

/// 批量软删分类检查项（统一连接/恢复门/待迁移闸门 + 写门 + IMMEDIATE 单事务）。
pub(crate) fn soft_delete_category_items(
    request: CategoryCleanupRequestDto,
) -> Result<CategoryCleanupResultDto, BridgeError> {
    with_conn(|conn| soft_delete_category_items_on(conn, request))
}

// 测试钩子：在 `IMMEDIATE` 事务已开启、进入仓储二次校验前触发，用于验证
// 清理调用确实先取得写锁（而不是 DEFERRED 事务）。
#[cfg(test)]
thread_local! {
    pub(crate) static CATEGORY_CLEANUP_AFTER_BEGIN_HOOK:
        std::cell::RefCell<Option<Box<dyn FnOnce()>>> = const { std::cell::RefCell::new(None) };
}

// 测试钩子：在事务外写门通过后、`IMMEDIATE` 写锁取得前触发，用于模拟
// 第二连接把账本改为只读态后再由本次清理事务重新校验写门。
#[cfg(test)]
thread_local! {
    pub(crate) static CATEGORY_CLEANUP_BEFORE_IMMEDIATE_HOOK:
        std::cell::RefCell<Option<Box<dyn FnOnce()>>> = const { std::cell::RefCell::new(None) };
}

/// 连接级 [`soft_delete_category_items`]。
///
/// 空选择（同列表去重后两类均为空）直接返回零结果、不开事务也不报错；随后
/// 先过 `ensure_book_writable(scope_book_id)`，再在 `IMMEDIATE` 事务内二次校验
/// （先在同一事务内重新执行完整写门，再把实际 `scope_writable` 传给
/// `inspect_categories` 同一套检查规则重算选中节点，仍存在 issue 且
/// `deletable` 才允许删除）并写入；任一校验失败由事务守卫回滚，零写入并
/// 返回稳定错误（写门变化保留 `FX_ERR:*` 稳定码，问题变化返回可重检码
/// `CATEGORY_CHECK_ERR:stale:`）。不复用 `with_writable_book_on` 的 DEFERRED
/// 事务，避免并发写入时升级写锁失败。
pub(crate) fn soft_delete_category_items_on(
    conn: &Connection,
    request: CategoryCleanupRequestDto,
) -> Result<CategoryCleanupResultDto, StorageError> {
    let group_ids = dedupe_ids(&request.group_ids);
    let category_ids = dedupe_ids(&request.category_ids);
    if group_ids.is_empty() && category_ids.is_empty() {
        return Ok(CategoryCleanupResultDto {
            affected_group_ids: Vec::new(),
            affected_category_ids: Vec::new(),
            affected_groups: 0,
            affected_categories: 0,
        });
    }
    let outer_scope_writable = match fx::ensure_book_writable(conn, request.scope_book_id) {
        Ok(_) => true,
        Err(e) => return Err(e),
    };
    let outcome = if conn.is_autocommit() {
        #[cfg(test)]
        CATEGORY_CLEANUP_BEFORE_IMMEDIATE_HOOK.with(|slot| {
            if let Some(hook) = slot.borrow_mut().take() {
                hook();
            }
        });
        let tx =
            rusqlite::Transaction::new_unchecked(conn, rusqlite::TransactionBehavior::Immediate)?;
        #[cfg(test)]
        CATEGORY_CLEANUP_AFTER_BEGIN_HOOK.with(|slot| {
            if let Some(hook) = slot.borrow_mut().take() {
                hook();
            }
        });
        let scope_writable = match fx::ensure_book_writable(&tx, request.scope_book_id) {
            Ok(_) => true,
            Err(e) => return Err(e),
        };
        let outcome = CategoryRepo::new(&tx).soft_delete_check_items(
            request.scope_book_id,
            scope_writable,
            &group_ids,
            &category_ids,
        )?;
        tx.commit()?;
        outcome
    } else {
        CategoryRepo::new(conn).soft_delete_check_items(
            request.scope_book_id,
            outer_scope_writable,
            &group_ids,
            &category_ids,
        )?
    };
    Ok(CategoryCleanupResultDto {
        affected_groups: outcome.affected_group_ids.len() as i64,
        affected_categories: outcome.affected_category_ids.len() as i64,
        affected_group_ids: outcome.affected_group_ids,
        affected_category_ids: outcome.affected_category_ids,
    })
}
