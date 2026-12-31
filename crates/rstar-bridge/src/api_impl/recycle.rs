//! `api_impl::recycle` — 由 `api.rs` 薄转发调用；公开 DTO/签名见 [`crate::api`]。

use super::core::{with_checked_gate_on, with_checked_tx_on, with_checked_tx_value_on};
use crate::api::*;
use crate::fx;
use rstar_core::detail_type;
use rstar_core::source;
use rstar_storage::repo::AccountRepo;
use rstar_storage::repo::BookRepo;
use rstar_storage::repo::BudgetRepo;
use rstar_storage::repo::CategoryRepo;
use rstar_storage::repo::CycleRepo;
use rstar_storage::repo::Detail;
use rstar_storage::repo::DetailRepo;
use rstar_storage::StorageError;
use rusqlite::Connection;

/// 回收站数据（六档软删对象一次取全；加载失败整页报错，单档失败为空表）。
pub(crate) fn list_recycle(book_id: i64) -> Result<RecycleDto, BridgeError> {
    with_conn(|conn| list_recycle_on(conn, book_id))
}

/// 连接级 [`list_recycle`]。
pub(crate) fn list_recycle_on(conn: &Connection, book_id: i64) -> Result<RecycleDto, StorageError> {
    let c_repo = CategoryRepo::new(conn);
    // 金额文本按账本有效显示币种小数位预格式化（旧非 RMB 待审计账本仍为 CNY 两位），
    // 与 Dart `moneyTextOf` 的纯数字格式保持一致。
    let book = BookRepo::new(conn).get(book_id)?;
    let audit = fx::book_currency_audit(conn, book_id)?;
    let currencies = fx::currency_map(conn)?;
    let display = fx::display_currency_for_book(book.currency_id, audit, &currencies);
    let decimals = display.decimals;
    // 明细：行名 = 分类名（同明细列表口径）、金额带方向符号（符号在 Rust 侧解析）
    let deleted_details = DetailRepo::new(conn).list_deleted(book_id)?;
    let deleted_dtos = detail_dtos(conn, &deleted_details)?;
    let details = deleted_details
        .iter()
        .zip(deleted_dtos)
        .map(|(d, dto)| RecycleRowDto {
            tab: RECYCLE_TAB_DETAIL,
            id: d.id,
            title: dto.category_name.clone(),
            amount_text: format!(
                "{}{}",
                dto.sign,
                format_cents_for_decimals(dto.amount_cents.abs(), decimals)
            ),
            time_ms: dto.time_ms,
            detail_type: dto.detail_type,
            remark: dto.remark.clone(),
            kind: 0,
            month_start: 0,
            is_pause: false,
            period: 0,
            imported: false,
        })
        .collect();
    let accounts = AccountRepo::new(conn)
        .list_deleted(book_id)?
        .into_iter()
        .map(|a| RecycleRowDto {
            tab: RECYCLE_TAB_ACCOUNT,
            id: a.id,
            title: a.name,
            amount_text: format_cents_for_decimals(a.balance_cents, decimals),
            time_ms: 0,
            detail_type: 0,
            remark: String::new(),
            kind: i64::from(a.kind),
            month_start: 0,
            is_pause: false,
            period: 0,
            imported: false,
        })
        .collect();
    let groups = c_repo
        .list_deleted_groups(book_id)?
        .into_iter()
        .map(|g| RecycleRowDto {
            tab: RECYCLE_TAB_GROUP,
            id: g.id,
            title: g.name,
            amount_text: String::new(),
            time_ms: 0,
            detail_type: 0,
            remark: String::new(),
            kind: 0,
            month_start: 0,
            is_pause: false,
            period: 0,
            imported: false,
        })
        .collect();
    let categories = c_repo
        .list_deleted_categories(book_id)?
        .into_iter()
        .map(|c| RecycleRowDto {
            tab: RECYCLE_TAB_CATEGORY,
            id: c.id,
            title: c.name,
            amount_text: String::new(),
            time_ms: 0,
            detail_type: 0,
            remark: String::new(),
            kind: 0,
            month_start: 0,
            is_pause: false,
            period: 0,
            imported: false,
        })
        .collect();
    let books = BookRepo::new(conn)
        .list_deleted()?
        .into_iter()
        .map(|b| RecycleRowDto {
            tab: RECYCLE_TAB_BOOK,
            id: b.id,
            title: b.name,
            amount_text: String::new(),
            time_ms: 0,
            detail_type: 0,
            remark: String::new(),
            kind: 0,
            month_start: b.month_start.max(1).into(),
            is_pause: false,
            period: 0,
            imported: false,
        })
        .collect();
    let b_repo = BudgetRepo::new(conn);
    let budget_groups = b_repo
        .list_deleted_groups(book_id)?
        .into_iter()
        .map(|g| RecycleRowDto {
            tab: RECYCLE_TAB_BUDGET_GROUP,
            id: g.id,
            title: g.name,
            amount_text: String::new(),
            time_ms: 0,
            detail_type: 0,
            remark: String::new(),
            kind: 0,
            month_start: 0,
            is_pause: false,
            period: 0,
            imported: false,
        })
        .collect();
    let budgets = b_repo
        .list_deleted_budgets(book_id)?
        .into_iter()
        .map(|b| RecycleRowDto {
            tab: RECYCLE_TAB_BUDGET,
            id: b.id,
            title: b.month.clone(),
            amount_text: format_cents_for_decimals(b.limit_cents, decimals),
            time_ms: 0,
            detail_type: 0,
            remark: String::new(),
            kind: i64::from(b.kind),
            month_start: 0,
            is_pause: false,
            period: 0,
            imported: false,
        })
        .collect();
    let cycles = CycleRepo::new(conn)
        .list_deleted(book_id)?
        .into_iter()
        .map(|c| {
            let row = cycle_row_of(c);
            RecycleRowDto {
                tab: RECYCLE_TAB_CYCLE,
                id: row.id,
                title: row.name,
                amount_text: format_cents_for_decimals(row.amount_cents, decimals),
                time_ms: row.next_create_ms,
                detail_type: row.detail_type,
                remark: row.remark,
                kind: 0,
                month_start: 0,
                is_pause: row.is_pause,
                period: row.period,
                imported: row.imported,
            }
        })
        .collect();
    Ok(RecycleDto {
        details,
        accounts,
        groups,
        categories,
        books,
        budget_groups,
        budgets,
        cycles,
    })
}

/// 回收站恢复（`tab` 见 [`RECYCLE_TAB_DETAIL`] 等常量）。
///
/// 口径同旧 `restore_recycle_item`：
/// - 明细恢复后重算关联账户余额（转账双向）；
/// - 分类/预算按「先二级/预算再一级/预算组」的存在性区分（id 空间重叠）；
/// - 账户/账本/周期直接 restore。
pub(crate) fn restore_recycle(tab: i64, id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| restore_recycle_on(conn, tab, id))
}

/// 校验回收站条目所属账本可写（`RECYCLE_TAB_BOOK` 豁免：否则无法恢复/清空已删账本）。
pub(crate) fn ensure_recycle_target_writable(
    conn: &Connection,
    tab: i64,
    id: i64,
) -> Result<(), StorageError> {
    let book_id = match tab {
        RECYCLE_TAB_BOOK => return Ok(()),
        RECYCLE_TAB_DETAIL => DetailRepo::new(conn).get(id)?.book_id,
        RECYCLE_TAB_ACCOUNT => AccountRepo::new(conn).get(id)?.book_id,
        RECYCLE_TAB_GROUP => CategoryRepo::new(conn).get_group(id)?.book_id,
        RECYCLE_TAB_CATEGORY => CategoryRepo::new(conn).get_category(id)?.book_id,
        RECYCLE_TAB_BUDGET_GROUP => BudgetRepo::new(conn).get_group(id)?.book_id,
        RECYCLE_TAB_BUDGET => BudgetRepo::new(conn).get_budget(id)?.book_id,
        RECYCLE_TAB_CYCLE => CycleRepo::new(conn).get(id)?.book_id,
        other => return Err(StorageError::Invalid(format!("未知回收站分档: {other}"))),
    };
    fx::ensure_book_writable(conn, book_id)?;
    Ok(())
}

pub(crate) fn validate_scope1_internal_tabs(tabs: &[i64]) -> Result<Vec<i64>, StorageError> {
    if tabs.is_empty() {
        return Err(StorageError::Invalid("回收站页签集合不能为空".into()));
    }
    let mut sorted = tabs.to_vec();
    sorted.sort_unstable();
    let mut dedup = sorted.clone();
    dedup.dedup();
    if dedup.len() != sorted.len() {
        return Err(StorageError::Invalid("回收站页签集合含重复项".into()));
    }
    let ok = matches!(
        sorted.as_slice(),
        [0] | [1] | [2] | [3] | [2, 3] | [4] | [5] | [6] | [5, 6] | [7]
    );
    if !ok {
        return Err(StorageError::Invalid("非法回收站页签集合".into()));
    }
    Ok(sorted)
}

pub(crate) fn check_detail_split_merge_restore_guard(
    tx: &Connection,
    old: &Detail,
) -> Result<(), StorageError> {
    if old.split_parent_id.is_some() {
        return Err(StorageError::Invalid(
            "拆分父单不能单独恢复：请先处理其子单".into(),
        ));
    }
    if old.merged_into_id.is_some() {
        return Err(StorageError::Invalid(
            "已合并的原单不能恢复：合并后的新单仍占用金额".into(),
        ));
    }
    let active_children: i64 = tx.query_row(
        "SELECT COUNT(*) FROM details WHERE split_parent_id = ?1 AND deleted = 0",
        [old.id],
        |row| row.get(0),
    )?;
    if active_children > 0 {
        return Err(StorageError::Invalid(
            "该账单已拆分出子单，不能直接恢复（会重复记账）".into(),
        ));
    }
    Ok(())
}

/// 在调用方事务内恢复单笔明细（A11）：
/// - 组合任一分片：单事务整组原子恢复（保留 split/merge 守卫）；
/// - 退款差额行：禁单独恢复；
/// - 退款子单：校验父单未删并联动恢复关联差额行，重算父单 `refund_amount_cents` 与余额。
///
/// 返回 `(本次实际恢复的组合分片 id 列表, 额外组合分片数)`。
pub(crate) fn restore_recycle_detail_in_tx(
    tx: &Connection,
    id: i64,
) -> Result<(Vec<i64>, i64), StorageError> {
    let repo = DetailRepo::new(tx);
    let old = repo.get(id)?;
    if !old.deleted {
        return Err(StorageError::Invalid("该明细不在回收站中".into()));
    }
    // A11: 组合任一分片整组原子恢复
    if let Some(gid) = old.combo_group_id {
        let mut stmt =
            tx.prepare("SELECT id FROM details WHERE combo_group_id = ?1 ORDER BY id")?;
        let member_ids: Vec<i64> = stmt
            .query_map([gid], |r| r.get::<_, i64>(0))?
            .collect::<Result<Vec<_>, _>>()?;
        let mut members: Vec<Detail> = Vec::with_capacity(member_ids.len());
        for mid in member_ids {
            members.push(repo.get(mid)?);
        }
        let deleted_members: Vec<&Detail> = members.iter().filter(|m| m.deleted).collect();
        let mut accounts = Vec::new();
        let mut restored_ids = Vec::with_capacity(deleted_members.len());
        for m in &deleted_members {
            check_detail_split_merge_restore_guard(tx, m)?;
        }
        for m in &deleted_members {
            repo.restore(m.id)?;
            restored_ids.push(m.id);
            accounts.push(m.account_id.unwrap_or(0));
            accounts.push(m.target_account_id.unwrap_or(0));
        }
        recalc_accounts_checked(tx, &accounts)?;
        let extra = i64::try_from(deleted_members.len().saturating_sub(1)).unwrap_or(0);
        return Ok((restored_ids, extra));
    }

    // A11: 退款差额行禁单独恢复
    if old.from_src == source::REFUND && old.detail_type != detail_type::SYSTEM {
        return Err(StorageError::Invalid(
            "退款差额行不能单独恢复，请恢复对应的退款子单".into(),
        ));
    }

    check_detail_split_merge_restore_guard(tx, &old)?;

    // A11: 退款子单校验父单 deleted=0 并联动恢复关联差额行 + 重算父单 refund_amount_cents
    if old.from_src == source::REFUND && old.detail_type == detail_type::SYSTEM {
        let parent_id = old
            .refund_parent_id
            .ok_or_else(|| StorageError::Invalid("退款子单缺少父单引用".into()))?;
        let mut parent = repo.get(parent_id)?;
        if parent.book_id != old.book_id {
            return Err(StorageError::Invalid("退款父单与子单不属于同一账本".into()));
        }
        fx::ensure_book_writable(tx, parent.book_id)?;
        if parent.deleted {
            return Err(StorageError::Invalid(
                "退款父单仍在回收站，请先恢复父单".into(),
            ));
        }
        // 待报销父单挂账不扣余额，恢复旧退款子单会独立 +退款额，父子并存让
        // 余额凭空多钱；与新建退款/置待报销的互斥守卫同口径（ADR-0109）。
        // 校验在恢复子单与联动差额行之前，拒绝时不留任何半恢复状态。
        if parent.detail_type == detail_type::EXPENSE && parent.bx_state == 1 {
            return Err(StorageError::Invalid("待报销账单不能退款".into()));
        }
        let mut accounts = vec![
            old.account_id.unwrap_or(0),
            old.target_account_id.unwrap_or(0),
            parent.account_id.unwrap_or(0),
            parent.target_account_id.unwrap_or(0),
        ];
        repo.restore(id)?;
        let mut restored_ids = vec![id];
        let mut diff_stmt = tx.prepare(
            "SELECT id, account_id, target_account_id FROM details
             WHERE from_src = ?1 AND detail_type <> ?2 AND refund_parent_id = ?3 AND deleted = 1",
        )?;
        let diffs: Vec<(i64, Option<i64>, Option<i64>)> = diff_stmt
            .query_map(
                rusqlite::params![source::REFUND, detail_type::SYSTEM, parent_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )?
            .collect::<Result<Vec<_>, _>>()?;
        for (diff_id, acc, target) in diffs {
            repo.restore(diff_id)?;
            restored_ids.push(diff_id);
            accounts.push(acc.unwrap_or(0));
            accounts.push(target.unwrap_or(0));
        }
        // 使用 SUM(ABS(amount_cents))，与 save/delete 同口径（收入退款子单金额为负）
        let total_refund = repo.refund_sum(parent_id)?;
        parent.refund_amount_cents = (total_refund > 0).then_some(total_refund);
        repo.update(&parent)?;
        recalc_accounts_checked(tx, &accounts)?;
        return Ok((restored_ids, 0));
    }

    repo.restore(id)?;
    recalc_accounts_checked(
        tx,
        &[
            old.account_id.unwrap_or(0),
            old.target_account_id.unwrap_or(0),
        ],
    )?;
    Ok((vec![id], 0))
}

/// 在调用方事务内物理删除单笔明细，返回删前 `img_json` 供外层提交后记墓碑。
pub(crate) fn purge_recycle_detail_in_tx(
    tx: &Connection,
    id: i64,
) -> Result<Option<String>, StorageError> {
    let old = DetailRepo::new(tx).get(id)?;
    if !old.deleted {
        return Err(StorageError::Invalid("该明细不在回收站中".into()));
    }
    let previous_img = old.img_json;
    let combo_group_id = old.combo_group_id;
    tx.execute(
        "UPDATE details SET split_parent_id = NULL WHERE split_parent_id = ?1",
        [id],
    )?;
    tx.execute(
        "UPDATE details SET merged_into_id = NULL WHERE merged_into_id = ?1",
        [id],
    )?;
    tx.execute(
        "UPDATE details SET combo_group_id = NULL, combo_name = NULL WHERE combo_group_id = ?1",
        [id],
    )?;
    DetailRepo::new(tx).purge(id)?;
    if let Some(gid) = combo_group_id.filter(|&g| g != id) {
        let remaining: i64 = tx.query_row(
            "SELECT COUNT(*) FROM details WHERE combo_group_id = ?1 AND deleted = 0",
            [gid],
            |r| r.get(0),
        )?;
        if remaining <= 1 {
            tx.execute(
                "UPDATE details SET combo_group_id = NULL, combo_name = NULL WHERE combo_group_id = ?1",
                [gid],
            )?;
        }
    }
    Ok(previous_img)
}

pub(crate) fn ensure_recycle_row_deleted(
    conn: &Connection,
    tab: i64,
    id: i64,
) -> Result<(), StorageError> {
    let deleted: bool = match tab {
        RECYCLE_TAB_DETAIL => DetailRepo::new(conn).get(id)?.deleted,
        RECYCLE_TAB_ACCOUNT => AccountRepo::new(conn).get(id)?.deleted,
        RECYCLE_TAB_GROUP => CategoryRepo::new(conn).get_group(id)?.deleted,
        RECYCLE_TAB_CATEGORY => CategoryRepo::new(conn).get_category(id)?.deleted,
        RECYCLE_TAB_BOOK => BookRepo::new(conn).get(id)?.deleted,
        RECYCLE_TAB_BUDGET_GROUP => BudgetRepo::new(conn).get_group(id)?.deleted,
        RECYCLE_TAB_BUDGET => BudgetRepo::new(conn).get_budget(id)?.deleted,
        RECYCLE_TAB_CYCLE => CycleRepo::new(conn).get(id)?.deleted,
        other => return Err(StorageError::Invalid(format!("未知回收站分档: {other}"))),
    };
    if !deleted {
        return Err(StorageError::Invalid("目标不在回收站中".into()));
    }
    Ok(())
}

pub(crate) fn recycle_target_book_id(
    conn: &Connection,
    tab: i64,
    id: i64,
) -> Result<i64, StorageError> {
    match tab {
        RECYCLE_TAB_DETAIL => Ok(DetailRepo::new(conn).get(id)?.book_id),
        RECYCLE_TAB_ACCOUNT => Ok(AccountRepo::new(conn).get(id)?.book_id),
        RECYCLE_TAB_GROUP => Ok(CategoryRepo::new(conn).get_group(id)?.book_id),
        RECYCLE_TAB_CATEGORY => Ok(CategoryRepo::new(conn).get_category(id)?.book_id),
        RECYCLE_TAB_BOOK => Ok(id),
        RECYCLE_TAB_BUDGET_GROUP => Ok(BudgetRepo::new(conn).get_group(id)?.book_id),
        RECYCLE_TAB_BUDGET => Ok(BudgetRepo::new(conn).get_budget(id)?.book_id),
        RECYCLE_TAB_CYCLE => Ok(CycleRepo::new(conn).get(id)?.book_id),
        other => Err(StorageError::Invalid(format!("未知回收站分档: {other}"))),
    }
}

pub(crate) fn list_deleted_ids_for_tab(
    conn: &Connection,
    book_id: i64,
    tab: i64,
) -> Result<Vec<i64>, StorageError> {
    let (sql, scoped) = match tab {
        RECYCLE_TAB_DETAIL => (
            "SELECT id FROM details WHERE book_id = ?1 AND deleted = 1 ORDER BY id",
            true,
        ),
        RECYCLE_TAB_ACCOUNT => (
            "SELECT id FROM accounts WHERE book_id = ?1 AND deleted = 1 ORDER BY id",
            true,
        ),
        RECYCLE_TAB_GROUP => (
            "SELECT id FROM type_groups WHERE book_id = ?1 AND deleted = 1 ORDER BY id",
            true,
        ),
        RECYCLE_TAB_CATEGORY => (
            "SELECT id FROM categories WHERE book_id = ?1 AND deleted = 1 ORDER BY id",
            true,
        ),
        RECYCLE_TAB_BOOK => ("SELECT id FROM books WHERE deleted = 1 ORDER BY id", false),
        RECYCLE_TAB_BUDGET_GROUP => (
            "SELECT id FROM budget_groups WHERE book_id = ?1 AND deleted = 1 ORDER BY id",
            true,
        ),
        RECYCLE_TAB_BUDGET => (
            "SELECT id FROM budgets WHERE book_id = ?1 AND deleted = 1 ORDER BY id",
            true,
        ),
        RECYCLE_TAB_CYCLE => (
            "SELECT id FROM cycles WHERE book_id = ?1 AND deleted = 1 ORDER BY id",
            true,
        ),
        other => return Err(StorageError::Invalid(format!("未知回收站分档: {other}"))),
    };
    let mut stmt = conn.prepare(sql)?;
    let rows = if scoped {
        stmt.query_map([book_id], |r| r.get::<_, i64>(0))?
            .collect::<Result<Vec<_>, _>>()?
    } else {
        stmt.query_map([], |r| r.get::<_, i64>(0))?
            .collect::<Result<Vec<_>, _>>()?
    };
    Ok(rows)
}

pub(crate) fn expand_batch_recycle_targets(
    conn: &Connection,
    input: &BatchRecycleInput,
    is_purge: bool,
) -> Result<(i64, Vec<RecycleTargetRef>), StorageError> {
    match input.scope {
        0 => {
            if input.targets.is_empty() {
                return Err(StorageError::Invalid("未选择回收站条目".into()));
            }
            let mut seen = std::collections::HashSet::with_capacity(input.targets.len());
            for t in &input.targets {
                if !(0..=7).contains(&t.tab) {
                    return Err(StorageError::Invalid(format!("未知回收站分档: {}", t.tab)));
                }
                if !seen.insert((t.tab, t.id)) {
                    return Err(StorageError::Invalid("回收站批量目标含重复项".into()));
                }
                if t.tab != RECYCLE_TAB_BOOK {
                    let actual_book = recycle_target_book_id(conn, t.tab, t.id)?;
                    if actual_book != input.book_id {
                        return Err(StorageError::Invalid("回收站目标不属于当前账本".into()));
                    }
                }
                ensure_recycle_target_writable(conn, t.tab, t.id)?;
                ensure_recycle_row_deleted(conn, t.tab, t.id)?;
            }
            let requested = i64::try_from(input.targets.len()).unwrap_or(0);
            let order: &[i64] = if is_purge {
                &RECYCLE_PURGE_ORDER
            } else {
                &RECYCLE_RESTORE_ORDER
            };
            let tab_rank = |tab: i64| order.iter().position(|&o| o == tab).unwrap_or(order.len());
            if is_purge {
                let mut sorted = input.targets.clone();
                sorted.sort_by_key(|t| (tab_rank(t.tab), t.id));
                return Ok((requested, sorted));
            }
            // scope=0 恢复：确定性拓扑归一化，消除输入顺序依赖。
            // 退款差额行同批含对应退款子单时归并由子单联动恢复；单独出现则在展开阶段即拒绝。
            let d_repo = DetailRepo::new(conn);
            let mut detail_map = std::collections::HashMap::new();
            let mut refund_child_parents = std::collections::HashSet::new();
            for t in &input.targets {
                if t.tab == RECYCLE_TAB_DETAIL {
                    let d = d_repo.get(t.id)?;
                    if d.from_src == source::REFUND && d.detail_type == detail_type::SYSTEM {
                        if let Some(pid) = d.refund_parent_id {
                            refund_child_parents.insert(pid);
                        }
                    }
                    detail_map.insert(t.id, d);
                }
            }
            let mut normalized = Vec::with_capacity(input.targets.len());
            for t in &input.targets {
                if t.tab == RECYCLE_TAB_DETAIL {
                    let d = &detail_map[&t.id];
                    if d.from_src == source::REFUND && d.detail_type != detail_type::SYSTEM {
                        let linked = d
                            .refund_parent_id
                            .is_some_and(|pid| refund_child_parents.contains(&pid));
                        if !linked {
                            return Err(StorageError::Invalid(
                                "退款差额行不能单独恢复，请恢复对应的退款子单".into(),
                            ));
                        }
                        continue;
                    }
                }
                normalized.push(t.clone());
            }
            // 明细内非退款/父单/组合行先于退款子单，保证 [child, parent] 与 [parent, child] 一致。
            normalized.sort_by_key(|t| {
                let sub_rank = if t.tab == RECYCLE_TAB_DETAIL {
                    let d = &detail_map[&t.id];
                    if d.from_src == source::REFUND && d.detail_type == detail_type::SYSTEM {
                        1usize
                    } else {
                        0usize
                    }
                } else {
                    0usize
                };
                (tab_rank(t.tab), sub_rank, t.id)
            });
            Ok((requested, normalized))
        }
        1 => {
            let valid_tabs = validate_scope1_internal_tabs(&input.internal_tabs)?;
            let order: &[i64] = if is_purge {
                &RECYCLE_PURGE_ORDER
            } else {
                &RECYCLE_RESTORE_ORDER
            };
            let mut out = Vec::new();
            for &tab in order {
                if !valid_tabs.contains(&tab) {
                    continue;
                }
                if tab != RECYCLE_TAB_BOOK {
                    fx::ensure_book_writable(conn, input.book_id)?;
                }
                for id in list_deleted_ids_for_tab(conn, input.book_id, tab)? {
                    out.push(RecycleTargetRef { tab, id });
                }
            }
            let requested = i64::try_from(out.len()).unwrap_or(0);
            Ok((requested, out))
        }
        2 => {
            let order: &[i64] = if is_purge {
                &RECYCLE_PURGE_ORDER
            } else {
                &RECYCLE_RESTORE_ORDER
            };
            let mut out = Vec::new();
            let mut checked_book_gate = false;
            for &tab in order {
                if tab != RECYCLE_TAB_BOOK && !checked_book_gate {
                    let ids = list_deleted_ids_for_tab(conn, input.book_id, tab)?;
                    if !ids.is_empty() {
                        fx::ensure_book_writable(conn, input.book_id)?;
                        checked_book_gate = true;
                    }
                    for id in ids {
                        out.push(RecycleTargetRef { tab, id });
                    }
                } else {
                    for id in list_deleted_ids_for_tab(conn, input.book_id, tab)? {
                        out.push(RecycleTargetRef { tab, id });
                    }
                }
            }
            let requested = i64::try_from(out.len()).unwrap_or(0);
            Ok((requested, out))
        }
        other => Err(StorageError::Invalid(format!(
            "非法回收站批量范围: {other}"
        ))),
    }
}

/// 回收站多 scope 严格 All-or-Nothing 批量恢复（B10 / ADR-0089 §6）。
pub(crate) fn restore_recycle_batch(
    input: BatchRecycleInput,
) -> Result<BatchRecycleReportDto, BridgeError> {
    with_conn(|conn| restore_recycle_batch_on(conn, &input))
}

pub(crate) fn restore_recycle_batch_on(
    conn: &Connection,
    input: &BatchRecycleInput,
) -> Result<BatchRecycleReportDto, StorageError> {
    with_checked_tx_value_on(
        conn,
        |conn| expand_batch_recycle_targets(conn, input, false),
        |(requested, targets), tx| {
            let explicit_details: std::collections::HashSet<i64> = if input.scope == 0 {
                input
                    .targets
                    .iter()
                    .filter(|t| t.tab == RECYCLE_TAB_DETAIL)
                    .map(|t| t.id)
                    .collect()
            } else {
                targets
                    .iter()
                    .filter(|t| t.tab == RECYCLE_TAB_DETAIL)
                    .map(|t| t.id)
                    .collect()
            };
            let mut affected = 0i64;
            let mut extra_combo_members = 0i64;
            let mut already_restored_details = std::collections::HashSet::new();

            for t in targets {
                #[cfg(test)]
                {
                    TEST_RESTORE_ORDER_TRACE.with(|v| v.borrow_mut().push(t.tab));
                    if TEST_RESTORE_FAIL_AT_TAB.with(|c| c.get()) == Some(t.tab) {
                        return Err(StorageError::Invalid(format!(
                            "injected restore failure at tab {}",
                            t.tab
                        )));
                    }
                }
                match t.tab {
                    RECYCLE_TAB_DETAIL => {
                        if already_restored_details.contains(&t.id) {
                            continue;
                        }
                        let is_combo = DetailRepo::new(tx).get(t.id)?.combo_group_id.is_some();
                        let (restored_ids, _) = restore_recycle_detail_in_tx(tx, t.id)?;
                        let mut explicit_hit = 0i64;
                        let mut non_explicit_hit = 0i64;
                        for rid in restored_ids {
                            already_restored_details.insert(rid);
                            if explicit_details.contains(&rid) {
                                explicit_hit += 1;
                            } else {
                                non_explicit_hit += 1;
                            }
                        }
                        affected += explicit_hit;
                        if is_combo {
                            extra_combo_members += non_explicit_hit;
                        }
                    }
                    RECYCLE_TAB_ACCOUNT => {
                        AccountRepo::new(tx).restore(t.id)?;
                        affected += 1;
                    }
                    RECYCLE_TAB_GROUP => {
                        CategoryRepo::new(tx).restore_group(t.id)?;
                        affected += 1;
                    }
                    RECYCLE_TAB_CATEGORY => {
                        CategoryRepo::new(tx).restore_category(t.id)?;
                        affected += 1;
                    }
                    RECYCLE_TAB_BOOK => {
                        BookRepo::new(tx).restore(t.id)?;
                        affected += 1;
                    }
                    RECYCLE_TAB_BUDGET_GROUP => {
                        BudgetRepo::new(tx).restore_group(t.id)?;
                        affected += 1;
                    }
                    RECYCLE_TAB_BUDGET => {
                        BudgetRepo::new(tx).restore_budget(t.id)?;
                        affected += 1;
                    }
                    RECYCLE_TAB_CYCLE => {
                        CycleRepo::new(tx).restore(t.id)?;
                        affected += 1;
                    }
                    other => return Err(StorageError::Invalid(format!("未知回收站分档: {other}"))),
                }
            }
            Ok(BatchRecycleReportDto {
                requested,
                affected,
                extra_combo_members,
            })
        },
    )
}

/// 回收站多 scope 严格 All-or-Nothing 批量彻底删除（B10 / ADR-0089 §6）。
pub(crate) fn purge_recycle_batch(
    input: BatchRecycleInput,
) -> Result<BatchRecycleReportDto, BridgeError> {
    let (_, _, photo_root) = rstar_paths()?;
    with_conn(|conn| purge_recycle_batch_on(conn, &input, &photo_root))
}

pub(crate) fn purge_recycle_batch_on(
    conn: &Connection,
    input: &BatchRecycleInput,
    photo_root: &std::path::Path,
) -> Result<BatchRecycleReportDto, StorageError> {
    let (requested, targets_len, all_photo_ops, purged_books, affected) = with_checked_tx_value_on(
        conn,
        |conn| expand_batch_recycle_targets(conn, input, true),
        |(requested, targets), tx| {
            let now = wall_clock_ms();
            let mut affected = 0i64;
            let mut all_photo_ops: Vec<rstar_storage::photo_sync::DeleteOp> = Vec::new();
            let mut purged_books: Vec<i64> = Vec::new();

            for t in &targets {
                #[cfg(test)]
                if TEST_PURGE_FAIL_AT_TAB.with(|c| c.get()) == Some(t.tab) {
                    return Err(StorageError::Invalid(format!(
                        "injected purge failure at tab {}",
                        t.tab
                    )));
                }
                match t.tab {
                    RECYCLE_TAB_DETAIL => {
                        let prev = purge_recycle_detail_in_tx(tx, t.id)?;
                        let ops = collect_photo_removal_ops(
                            tx,
                            prev.as_deref(),
                            None,
                            rstar_storage::photo_sync::DeleteSource::Purge,
                            t.id,
                            now,
                        )?;
                        all_photo_ops.extend(ops);
                        affected += 1;
                    }
                    RECYCLE_TAB_ACCOUNT => {
                        AccountRepo::new(tx).purge(t.id)?;
                        affected += 1;
                    }
                    RECYCLE_TAB_GROUP => {
                        CategoryRepo::new(tx).purge_group(t.id)?;
                        affected += 1;
                    }
                    RECYCLE_TAB_CATEGORY => {
                        CategoryRepo::new(tx).purge_category(t.id)?;
                        affected += 1;
                    }
                    RECYCLE_TAB_BOOK => {
                        rstar_storage::repo::book::purge_in_tx(tx, t.id)?;
                        purged_books.push(t.id);
                        affected += 1;
                    }
                    RECYCLE_TAB_BUDGET_GROUP => {
                        BudgetRepo::new(tx).purge_group(t.id)?;
                        affected += 1;
                    }
                    RECYCLE_TAB_BUDGET => {
                        BudgetRepo::new(tx).purge_budget(t.id)?;
                        affected += 1;
                    }
                    RECYCLE_TAB_CYCLE => {
                        CycleRepo::new(tx).purge(t.id)?;
                        affected += 1;
                    }
                    other => {
                        return Err(StorageError::Invalid(format!("未知回收站分档: {other}")));
                    }
                }
            }
            Ok((
                requested,
                targets.len(),
                all_photo_ops,
                purged_books,
                affected,
            ))
        },
    )?;
    let _ = targets_len;
    // 边车墓碑文件无法纳入 SQLite 事务：只在 commit 成功后一次性写入；
    // 若边车追加失败，仅记错误日志，绝不把已提交的 DB 彻底删除回报为失败。
    if !all_photo_ops.is_empty() {
        if let Some(db_path) = photo_sync_db_path() {
            if let Err(e) = rstar_storage::photo_sync::append_delete_ops(&db_path, &all_photo_ops) {
                log::error!("批量彻底删除提交后追加照片墓碑失败: {e}");
            }
        }
    }
    for book_id in purged_books {
        rstar_storage::photo_sync::remove_unreferenced_book_photos(conn, photo_root, book_id)?;
    }
    Ok(BatchRecycleReportDto {
        requested,
        affected,
        extra_combo_members: 0,
    })
}

/// 连接级 [`restore_recycle`]。
pub(crate) fn restore_recycle_on(conn: &Connection, tab: i64, id: i64) -> Result<(), StorageError> {
    with_checked_tx_on(
        conn,
        |conn| ensure_recycle_target_writable(conn, tab, id),
        |tx| match tab {
            RECYCLE_TAB_DETAIL => {
                restore_recycle_detail_in_tx(tx, id)?;
                Ok(())
            }
            RECYCLE_TAB_ACCOUNT => AccountRepo::new(tx).restore(id),
            RECYCLE_TAB_GROUP => CategoryRepo::new(tx).restore_group(id),
            RECYCLE_TAB_CATEGORY => CategoryRepo::new(tx).restore_category(id),
            RECYCLE_TAB_BOOK => BookRepo::new(tx).restore(id),
            RECYCLE_TAB_BUDGET_GROUP => BudgetRepo::new(tx).restore_group(id),
            RECYCLE_TAB_BUDGET => BudgetRepo::new(tx).restore_budget(id),
            RECYCLE_TAB_CYCLE => CycleRepo::new(tx).restore(id),
            other => Err(StorageError::Invalid(format!("未知回收站分档: {other}"))),
        },
    )
}

/// 回收站彻底删除（物理 DELETE；调用方 UI 负责两击确认）。
///
/// 口径同旧 `purge_recycle_item`：分类/预算按存在性区分二级/一级、预算/预算组；
/// 周期 purge 先把 `details.cycle_id` 置 NULL（历史账单保留）。
pub(crate) fn purge_recycle(tab: i64, id: i64) -> Result<(), BridgeError> {
    let (_, _, photo_root) = rstar_paths()?;
    with_conn(|conn| purge_recycle_on(conn, tab, id, &photo_root))
}

/// 连接级 [`purge_recycle`]。
pub(crate) fn purge_recycle_on(
    conn: &Connection,
    tab: i64,
    id: i64,
    photo_root: &std::path::Path,
) -> Result<(), StorageError> {
    if tab == RECYCLE_TAB_BOOK {
        // 账本 purge 自带事务与提交后的照片清理，外层不再包事务以免改变
        // 「DB 提交成功后清理照片失败」的既有语义。
        return with_checked_gate_on(
            conn,
            |conn| ensure_recycle_target_writable(conn, tab, id),
            |conn| BookRepo::new(conn).purge(id, photo_root),
        );
    }
    if tab == RECYCLE_TAB_DETAIL {
        let ops = with_checked_tx_on(
            conn,
            |conn| ensure_recycle_target_writable(conn, tab, id),
            |tx| {
                let previous_img = purge_recycle_detail_in_tx(tx, id)?;
                collect_photo_removal_ops(
                    tx,
                    previous_img.as_deref(),
                    None,
                    rstar_storage::photo_sync::DeleteSource::Purge,
                    id,
                    wall_clock_ms(),
                )
            },
        )?;
        // 边车墓碑文件无法纳入 SQLite 事务：提交后失败仅记日志，不回滚/误报失败。
        if !ops.is_empty() {
            if let Some(db_path) = photo_sync_db_path() {
                if let Err(e) = rstar_storage::photo_sync::append_delete_ops(&db_path, &ops) {
                    log::error!("彻底删除提交后追加照片墓碑失败 detail_id={id}: {e}");
                }
            }
        }
        return Ok(());
    }
    with_checked_tx_on(
        conn,
        |conn| ensure_recycle_target_writable(conn, tab, id),
        |tx| match tab {
            RECYCLE_TAB_ACCOUNT => AccountRepo::new(tx).purge(id),
            RECYCLE_TAB_GROUP => CategoryRepo::new(tx).purge_group(id),
            RECYCLE_TAB_CATEGORY => CategoryRepo::new(tx).purge_category(id),
            RECYCLE_TAB_BUDGET_GROUP => BudgetRepo::new(tx).purge_group(id),
            RECYCLE_TAB_BUDGET => BudgetRepo::new(tx).purge_budget(id),
            RECYCLE_TAB_CYCLE => CycleRepo::new(tx).purge(id),
            other => Err(StorageError::Invalid(format!("未知回收站分档: {other}"))),
        },
    )
}
