//! `api_impl::cycle` — 由 `api.rs` 薄转发调用；公开 DTO/签名见 [`crate::api`]。

use super::core::with_writable_book_on;
use crate::api::*;
use crate::fx;
use rstar_core::detail_type;
use rstar_storage::repo::cycle::encode_template;
use rstar_storage::repo::cycle::parse_template;
use rstar_storage::repo::cycle::run_cycles_with_schedule as run_schedule_engine;
use rstar_storage::repo::cycle::run_due_cycles as run_due_cycles_engine;
use rstar_storage::repo::cycle::CycleSchedule;
use rstar_storage::repo::cycle::CycleTemplate;
use rstar_storage::repo::cycle::END_COUNT;
use rstar_storage::repo::cycle::END_DATE;
use rstar_storage::repo::cycle::END_NEVER;
use rstar_storage::repo::cycle::PERIOD_CUSTOM;
use rstar_storage::repo::cycle::PERIOD_DAY;
use rstar_storage::repo::AccountRepo;
use rstar_storage::repo::BookRepo;
use rstar_storage::repo::CategoryRepo;
use rstar_storage::repo::Cycle;
use rstar_storage::repo::CycleRepo;
use rstar_storage::repo::Detail;
use rstar_storage::repo::DetailRepo;
use rstar_storage::seed::RMB_ID;
use rstar_storage::StorageError;
use rusqlite::Connection;

/// 周期账单页数据（口径同旧 ui/cycles.rs：模板解析失败 = 导入历史行）。
pub(crate) fn list_cycles(book_id: i64) -> Result<CyclesPageDto, BridgeError> {
    with_conn(|conn| list_cycles_on(conn, book_id))
}

/// 连接级 [`list_cycles`]。
pub(crate) fn list_cycles_on(
    conn: &Connection,
    book_id: i64,
) -> Result<CyclesPageDto, StorageError> {
    let rows = CycleRepo::new(conn)
        .list_by_book(book_id)?
        .into_iter()
        .map(cycle_row_of)
        .collect();
    Ok(CyclesPageDto {
        rows,
        accounts: list_accounts_on(conn, book_id)?,
    })
}

/// `Cycle` → 行 DTO（模板解析 + 导入历史判定，逐字对齐旧 `CycleRow::imported`）。
pub(crate) fn cycle_row_of(c: Cycle) -> CycleRowDto {
    let tmpl = c.data_json.as_deref().and_then(parse_template);
    let imported = tmpl.is_none() || (c.amount_cents <= 0 && c.cycle_type != 3);
    let t = tmpl.unwrap_or_default();
    CycleRowDto {
        id: c.id,
        name: t.name,
        detail_type: i64::from(c.detail_type),
        amount_cents: c.amount_cents,
        period: if imported { -1 } else { i64::from(t.period) },
        workday: i64::from(t.workday),
        cycle_type: i64::from(c.cycle_type),
        sort: c.sort,
        is_error: c.error,
        error_msg: c.error_msg.clone().unwrap_or_default(),
        plan_id: t.plan_id.unwrap_or(0),
        plan_seq: i64::from(t.plan_seq),
        plan_kind: i64::from(t.plan_kind),
        family_target_cents: t.family_target_cents,
        family_from_account_id: t.family_from_account_id.unwrap_or(0),
        num: i64::from(c.num),
        next_create_ms: c.next_create_ms.unwrap_or(0),
        start_ms: c.start_ms.unwrap_or(0),
        end_ms: c.end_ms.unwrap_or(0),
        is_pause: c.is_pause,
        imported,
        account_id: c.account_id.unwrap_or(0),
        group_id: t.group_id.unwrap_or(0),
        category_id: t.category_id.unwrap_or(0),
        remark: t.remark.unwrap_or_default(),
        end_mode: i64::from(c.end_mode),
        add_count: i64::from(c.add_count),
        execute_count: i64::from(c.execute_count),
    }
}

/// 新建周期账单（模板写 `data_json` v1；`start_ms == next_create_ms`，同旧 UI 构造语义）。
/// 连接级 `insert_cycle`（已移除零调用 FRB 导出，保留内部实现）。
#[allow(clippy::too_many_arguments)]
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn insert_cycle_on(
    conn: &Connection,
    book_id: i64,
    name: String,
    detail_type: i64,
    amount_cents: i64,
    period: i64,
    first_run_ms: i64,
    account_id: i64,
    group_id: i64,
    category_id: i64,
    remark: String,
) -> Result<i64, StorageError> {
    let (_name, dtype, _period, tmpl) = cycle_fields_checked(
        conn,
        name,
        detail_type,
        amount_cents,
        period,
        account_id,
        group_id,
        category_id,
        remark,
    )?;
    with_writable_book_on(conn, book_id, |conn| {
        let repo = CycleRepo::new(conn);
        // 排序接队尾（导入行 sort 可能相同，取 max 更稳——同旧 UI）
        let sort = repo
            .list_by_book(book_id)?
            .iter()
            .map(|c| c.sort)
            .max()
            .unwrap_or(0)
            + 1;
        repo.insert(&Cycle {
            book_id,
            account_id: Some(account_id),
            amount_cents,
            data_json: Some(encode_template(&tmpl)),
            cycle_type: rstar_storage::repo::cycle::CYCLE_TYPE_NORMAL,
            start_ms: Some(first_run_ms),
            next_create_ms: Some(first_run_ms),
            num: 1,
            detail_type: dtype,
            end_mode: END_NEVER,
            execute_count: 1,
            sort,
            ..Default::default()
        })
    })
}

/// 周期表单字段校验 + 模板构造（新建/编辑共用；逐字对齐旧 `save_cycle_form`）。
///
/// 返回 `(名称, 账单类型, 周期单位, 模板)`；`name` 已 trim。
#[allow(clippy::too_many_arguments)]
pub(crate) fn cycle_fields_checked(
    conn: &Connection,
    name: String,
    detail_type: i64,
    amount_cents: i64,
    period: i64,
    account_id: i64,
    group_id: i64,
    category_id: i64,
    remark: String,
) -> Result<(String, i32, i32, CycleTemplate), StorageError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid("名称不能为空".into()));
    }
    if amount_cents <= 0 {
        return Err(StorageError::Invalid("金额必须大于 0".into()));
    }
    if account_id <= 0 {
        return Err(StorageError::Invalid("请选择账户".into()));
    }
    let dtype = i32::try_from(detail_type)
        .map_err(|_| StorageError::Invalid(format!("非法账单类型: {detail_type}")))?;
    // 本包只支持支出/收入（转账需对方账户，周期不做——同旧 UI 防御性兜底）
    if !matches!(dtype, detail_type::EXPENSE | detail_type::INCOME) {
        return Err(StorageError::Invalid(format!(
            "周期账单仅支持支出/收入 detail_type={dtype}"
        )));
    }
    let period = i32::try_from(period)
        .map_err(|_| StorageError::Invalid(format!("非法周期单位: {period}")))?;
    if !(PERIOD_DAY..=PERIOD_CUSTOM).contains(&period) {
        return Err(StorageError::Invalid(format!("非法周期单位: {period}")));
    }
    // 分类自洽：只选二级分类不选一级组时，按分类反查其所属组补全。
    //
    // 周期模板缺 group_id 会让生成的明细也缺组，编辑回填时按 groupId 找不到组、
    // 落到第一组第一分类（实测：孝敬 行回填成 餐饮/早餐）。旧 egui 版靠「不选组就
    // 列不出分类」隐式保证，Flutter 版允许先点分类，故在入库口径上兜住。
    let mut group_id = group_id;
    if category_id > 0 {
        let c = CategoryRepo::new(conn).get_category(category_id)?;
        if group_id > 0 && group_id != c.group_id {
            return Err(StorageError::Invalid(format!(
                "分类 {category_id} 不属于分类组 {group_id}"
            )));
        }
        group_id = c.group_id;
    }
    let tmpl = CycleTemplate {
        v: 1,
        name: name.clone(),
        period,
        workday: 0,
        plan_id: None,
        plan_seq: 0,
        plan_kind: 0,
        group_id: (group_id > 0).then_some(group_id),
        category_id: (category_id > 0).then_some(category_id),
        remark: (!remark.trim().is_empty()).then(|| remark.trim().to_string()),
        ..Default::default()
    };
    Ok((name, dtype, period, tmpl))
}

/// 编辑周期账单（模板全量重写；`start/next` 重置为 `first_run_ms`、`add_count` 归零
/// ——编辑即重置执行进度，同旧 UI）。
/// 连接级 `update_cycle`（已移除零调用 FRB 导出，保留内部实现）。
#[allow(clippy::too_many_arguments)]
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn update_cycle_on(
    conn: &Connection,
    id: i64,
    name: String,
    detail_type: i64,
    amount_cents: i64,
    period: i64,
    first_run_ms: i64,
    account_id: i64,
    group_id: i64,
    category_id: i64,
    remark: String,
) -> Result<(), StorageError> {
    let (_name, dtype, _period, tmpl) = cycle_fields_checked(
        conn,
        name,
        detail_type,
        amount_cents,
        period,
        account_id,
        group_id,
        category_id,
        remark,
    )?;
    let mut c = CycleRepo::new(conn).get(id)?;
    with_writable_book_on(conn, c.book_id, |tx| {
        // 导入历史行禁编辑（模板不可解析 = 需重建，同旧 UI）
        let Some(old_tmpl) = c.data_json.as_deref().and_then(parse_template) else {
            return Err(StorageError::Invalid("导入历史行需重建，不可编辑".into()));
        };
        // 只有调度字段变化才重置游标：旧实现无条件重置，导致「改备注」把已完成
        // 历史期重新生成一遍（R1b B5）。首次执行时间未变时保留 start/next/add_count。
        let schedule_changed =
            c.start_ms != Some(first_run_ms) || i64::from(old_tmpl.period) != period;
        c.account_id = Some(account_id);
        c.amount_cents = amount_cents;
        c.data_json = Some(encode_template(&tmpl));
        c.cycle_type = rstar_storage::repo::cycle::CYCLE_TYPE_NORMAL;
        if schedule_changed {
            c.start_ms = Some(first_run_ms);
            c.next_create_ms = Some(first_run_ms);
            c.add_count = 0;
            c.end_mode = END_NEVER;
        }
        c.detail_type = dtype;
        c.error = false;
        c.error_msg = None;
        CycleRepo::new(tx).update(&c)
    })
}

/// 周期账单保存（v2；新建返回新 id，编辑返回原 id）。
pub(crate) fn save_cycle_v2(input: CycleSaveInput) -> Result<i64, BridgeError> {
    with_conn(|conn| save_cycle_v2_on(conn, &input))
}

/// 连接级 [`save_cycle_v2`]。
pub(crate) fn save_cycle_v2_on(
    conn: &Connection,
    input: &CycleSaveInput,
) -> Result<i64, StorageError> {
    let (_name, dtype, period, mut tmpl) = cycle_fields_checked(
        conn,
        input.name.clone(),
        input.detail_type,
        input.amount_cents,
        input.period,
        input.account_id,
        input.group_id,
        input.category_id,
        input.remark.clone(),
    )?;
    let workday = i32::try_from(input.workday)
        .map_err(|_| StorageError::Invalid(format!("非法工作日规则: {}", input.workday)))?;
    if !(0..=2).contains(&workday) {
        return Err(StorageError::Invalid(format!("非法工作日规则: {workday}")));
    }
    if workday != 0 && period != PERIOD_DAY {
        return Err(StorageError::Invalid("仅「每天」支持工作日规则".into()));
    }
    let num = i32::try_from(input.num)
        .map_err(|_| StorageError::Invalid(format!("非法周期天数: {}", input.num)))?;
    if !(1..=3650).contains(&num) {
        return Err(StorageError::Invalid(format!("非法周期天数: {num}")));
    }
    let cycle_type = i32::try_from(input.cycle_type)
        .map_err(|_| StorageError::Invalid(format!("非法周期类型: {}", input.cycle_type)))?;
    if !(0..=1).contains(&cycle_type) {
        return Err(StorageError::Invalid(format!("非法周期类型: {cycle_type}")));
    }
    let end_mode = i32::try_from(input.end_mode)
        .map_err(|_| StorageError::Invalid(format!("非法结束模式: {}", input.end_mode)))?;
    if !(END_NEVER..=END_COUNT).contains(&end_mode) {
        return Err(StorageError::Invalid(format!("非法结束模式: {end_mode}")));
    }
    if input.first_run_ms <= 0 {
        return Err(StorageError::Invalid("请选择首次执行时间".into()));
    }
    let end_ms = (input.end_ms > 0).then_some(input.end_ms);
    let execute_count = i32::try_from(input.execute_count)
        .map_err(|_| StorageError::Invalid(format!("非法执行次数: {}", input.execute_count)))?;
    match end_mode {
        END_DATE => match end_ms {
            Some(end) if end >= input.first_run_ms => {}
            _ => return Err(StorageError::Invalid("到期日必须晚于首次执行".into())),
        },
        END_COUNT if execute_count < 1 => {
            return Err(StorageError::Invalid("期数必须大于 0".into()));
        }
        _ => {}
    }
    let plan_id = (input.plan_id > 0).then_some(input.plan_id);
    let plan_seq = i32::try_from(input.plan_seq)
        .map_err(|_| StorageError::Invalid(format!("非法分期期号: {}", input.plan_seq)))?;
    let plan_kind = i32::try_from(input.plan_kind)
        .map_err(|_| StorageError::Invalid(format!("非法分期类型: {}", input.plan_kind)))?;
    if cycle_type == 1 && (plan_id.is_none() || plan_seq < 1 || !(0..=1).contains(&plan_kind)) {
        return Err(StorageError::Invalid("分期周期缺少计划/期号".into()));
    }
    tmpl.workday = workday;
    tmpl.plan_id = if cycle_type == 1 { plan_id } else { None };
    tmpl.plan_seq = if cycle_type == 1 { plan_seq } else { 0 };
    tmpl.plan_kind = if cycle_type == 1 { plan_kind } else { 0 };

    if input.id > 0 {
        let mut c = CycleRepo::new(conn).get(input.id)?;
        if c.book_id != input.book_id {
            return Err(StorageError::Invalid("周期账单不属于当前账本".into()));
        }
        with_writable_book_on(conn, c.book_id, |tx| {
            let repo = CycleRepo::new(tx);
            let Some(old_tmpl) = c.data_json.as_deref().and_then(parse_template) else {
                return Err(StorageError::Invalid("导入历史行需重建，不可编辑".into()));
            };
            let schedule_changed = c.start_ms != Some(input.first_run_ms)
                || i64::from(old_tmpl.period) != input.period
                || old_tmpl.workday != workday
                || c.num != num
                || c.end_mode != end_mode
                || c.end_ms != end_ms
                || c.execute_count != execute_count
                || c.cycle_type != cycle_type;
            c.account_id = Some(input.account_id);
            c.amount_cents = input.amount_cents;
            c.data_json = Some(encode_template(&tmpl));
            c.detail_type = dtype;
            c.num = num;
            c.end_mode = end_mode;
            c.end_ms = end_ms;
            c.execute_count = execute_count;
            c.cycle_type = cycle_type;
            c.error = false;
            c.error_msg = None;
            if schedule_changed {
                c.start_ms = Some(input.first_run_ms);
                c.next_create_ms = Some(input.first_run_ms);
                c.add_count = 0;
            }
            repo.update(&c)?;
            Ok(input.id)
        })
    } else {
        if input.book_id <= 0 {
            return Err(StorageError::Invalid("请选择账本".into()));
        }
        with_writable_book_on(conn, input.book_id, |tx| {
            let repo = CycleRepo::new(tx);
            let sort = repo
                .list_by_book(input.book_id)?
                .iter()
                .map(|c| c.sort)
                .max()
                .unwrap_or(0)
                + 1;
            repo.insert(&Cycle {
                book_id: input.book_id,
                account_id: Some(input.account_id),
                amount_cents: input.amount_cents,
                data_json: Some(encode_template(&tmpl)),
                cycle_type,
                start_ms: Some(input.first_run_ms),
                end_ms,
                next_create_ms: Some(input.first_run_ms),
                num,
                detail_type: dtype,
                end_mode,
                execute_count,
                sort,
                ..Default::default()
            })
        })
    }
}

/// 新建/编辑亲情卡补差周期。
pub(crate) fn save_family_cycle(input: FamilyCycleInput) -> Result<i64, BridgeError> {
    with_conn(|conn| save_family_cycle_on(conn, &input))
}

/// 连接级 [`save_family_cycle`]。
pub(crate) fn save_family_cycle_on(
    conn: &Connection,
    input: &FamilyCycleInput,
) -> Result<i64, StorageError> {
    let name = input.name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid("请填写周期名称".into()));
    }
    if input.target_cents <= 0 {
        return Err(StorageError::Invalid("目标余额必须大于 0".into()));
    }
    if input.account_id == input.from_account_id {
        return Err(StorageError::Invalid("亲情卡与来源账户不能相同".into()));
    }
    let accounts = AccountRepo::new(conn).list_by_book(input.book_id)?;
    let card = accounts.iter().find(|a| a.id == input.account_id);
    let from = accounts.iter().find(|a| a.id == input.from_account_id);
    if card.is_none() || from.is_none() {
        return Err(StorageError::Invalid("亲情卡或来源账户不存在".into()));
    }
    if !(0..=5).contains(&input.period) {
        return Err(StorageError::Invalid("非法周期单位".into()));
    }
    let num = i32::try_from(input.num).map_err(|_| StorageError::Invalid("非法周期天数".into()))?;
    if !(1..=3650).contains(&num) {
        return Err(StorageError::Invalid("非法周期天数".into()));
    }
    if input.first_run_ms <= 0 {
        return Err(StorageError::Invalid("请选择首次执行时间".into()));
    }
    let end_ms = (input.end_ms > 0).then_some(input.end_ms);
    let execute_count = i32::try_from(input.execute_count)
        .map_err(|_| StorageError::Invalid("非法执行次数".into()))?;
    let end_mode =
        i32::try_from(input.end_mode).map_err(|_| StorageError::Invalid("非法结束模式".into()))?;
    match end_mode {
        END_DATE if end_ms.is_none_or(|end| end < input.first_run_ms) => {
            return Err(StorageError::Invalid("到期日必须晚于首次执行".into()));
        }
        END_COUNT if execute_count < 1 => {
            return Err(StorageError::Invalid("期数必须大于 0".into()));
        }
        END_NEVER | END_DATE | END_COUNT => {}
        _ => return Err(StorageError::Invalid("非法结束模式".into())),
    }
    let tmpl = CycleTemplate {
        v: 1,
        name: name.clone(),
        period: input.period as i32,
        workday: 0,
        family_target_cents: input.target_cents,
        family_from_account_id: Some(input.from_account_id),
        ..Default::default()
    };
    if input.id > 0 {
        let mut c = CycleRepo::new(conn).get(input.id)?;
        if c.book_id != input.book_id || c.cycle_type != 3 {
            return Err(StorageError::Invalid("亲情卡周期不存在".into()));
        }
        with_writable_book_on(conn, c.book_id, |tx| {
            let Some(old) = c.data_json.as_deref().and_then(parse_template) else {
                return Err(StorageError::Invalid("导入历史行需重建，不可编辑".into()));
            };
            let schedule_changed = c.start_ms != Some(input.first_run_ms)
                || i64::from(old.period) != input.period
                || c.num != num
                || c.end_mode != end_mode
                || c.end_ms != end_ms
                || c.execute_count != execute_count;
            c.account_id = Some(input.account_id);
            c.amount_cents = 0;
            c.data_json = Some(encode_template(&tmpl));
            c.detail_type = detail_type::TRANSFER;
            c.num = num;
            c.end_mode = end_mode;
            c.end_ms = end_ms;
            c.execute_count = execute_count;
            c.error = false;
            c.error_msg = None;
            if schedule_changed {
                c.start_ms = Some(input.first_run_ms);
                c.next_create_ms = Some(input.first_run_ms);
                c.add_count = 0;
            }
            CycleRepo::new(tx).update(&c)?;
            Ok(input.id)
        })
    } else {
        with_writable_book_on(conn, input.book_id, |tx| {
            let repo = CycleRepo::new(tx);
            let sort = repo
                .list_by_book(input.book_id)?
                .iter()
                .map(|c| c.sort)
                .max()
                .unwrap_or(0)
                + 1;
            let id = repo.insert(&Cycle {
                book_id: input.book_id,
                account_id: Some(input.account_id),
                amount_cents: 0,
                data_json: Some(encode_template(&tmpl)),
                cycle_type: 3,
                start_ms: Some(input.first_run_ms),
                end_ms,
                next_create_ms: Some(input.first_run_ms),
                num,
                detail_type: detail_type::TRANSFER,
                end_mode,
                execute_count,
                sort,
                ..Default::default()
            })?;
            Ok(id)
        })
    }
}

/// 执行一次亲情卡补差：只生成「来源 → 卡」或「卡 → 来源」的差额转账。
///
/// 返回生成的明细 id（0 = 余额已达标，无需转账）；`next_after_ms` 写回游标。
pub(crate) fn run_family_cycle(
    id: i64,
    now_ms: i64,
    next_after_ms: i64,
) -> Result<i64, BridgeError> {
    with_conn(|conn| run_family_cycle_on(conn, id, now_ms, next_after_ms))
}

/// 连接级 [`run_family_cycle`]。
pub(crate) fn run_family_cycle_on(
    conn: &Connection,
    id: i64,
    now_ms: i64,
    next_after_ms: i64,
) -> Result<i64, StorageError> {
    let c = CycleRepo::new(conn).get(id)?;
    if c.cycle_type != 3 {
        return Err(StorageError::Invalid("不是亲情卡周期".into()));
    }
    let tmpl = c
        .data_json
        .as_deref()
        .and_then(parse_template)
        .ok_or_else(|| StorageError::Invalid("亲情卡模板不可解析".into()))?;
    let card_id = c
        .account_id
        .ok_or_else(|| StorageError::Invalid("亲情卡账户缺失".into()))?;
    let from_id = tmpl
        .family_from_account_id
        .ok_or_else(|| StorageError::Invalid("补差来源账户缺失".into()))?;
    if tmpl.family_target_cents <= 0 {
        return Err(StorageError::Invalid("目标余额必须大于 0".into()));
    }
    with_writable_book_on(conn, c.book_id, |tx| {
        // 期次由持久化游标推进：同一期只能执行一次；中断后重入从游标处继续，
        // 不会因为重复触发把计数加两次。
        let c = CycleRepo::new(tx).get(id)?;
        if now_ms < c.next_create_ms.unwrap_or(i64::MAX) {
            return Err(StorageError::Invalid("周期已推进，忽略重复执行".into()));
        }
        let card = AccountRepo::new(tx).get(card_id)?;
        if card.book_id != c.book_id {
            return Err(StorageError::Invalid("亲情卡不属于当前账本".into()));
        }
        if next_after_ms <= now_ms {
            return Err(StorageError::Invalid("缺少有效的下期时间".into()));
        }
        let diff = tmpl.family_target_cents - card.balance_cents;
        let mut detail_id = 0;
        if diff != 0 {
            let (from, to) = if diff > 0 {
                (from_id, card_id)
            } else {
                (card_id, from_id)
            };
            let detail = Detail {
                book_id: c.book_id,
                detail_type: detail_type::TRANSFER,
                from_src: rstar_core::source::CYCLE,
                time_ms: now_ms,
                amount_cents: diff.abs(),
                currency_id: RMB_ID,
                currency_rate_x1000: 1000,
                account_id: Some(from),
                target_account_id: Some(to),
                remark: Some(format!("{}：补足目标余额", tmpl.name)),
                last_update_ms: now_ms,
                cycle_id: Some(c.id),
                ..Default::default()
            };
            detail_id = DetailRepo::new(tx).insert(&detail)?;
            DetailRepo::new(tx).set_currency_snapshot(
                detail_id,
                100_000_000,
                "",
                "identity",
                false,
            )?;
            recalc_accounts_checked(tx, &[from, to])?;
        }
        let mut updated = c.clone();
        updated.add_count = c.add_count + 1;
        updated.execute_count = c.execute_count;
        updated.next_create_ms = Some(next_after_ms);
        CycleRepo::new(tx).update(&updated)?;
        Ok(detail_id)
    })
}

/// 创建分期计划（拆成 N 个 `cycle_type=1` 的一次性周期行，尾差归最后一期）。
pub(crate) fn save_installment_plan(input: InstallmentPlanInput) -> Result<i64, BridgeError> {
    with_conn(|conn| save_installment_plan_on(conn, &input))
}

/// 连接级 [`save_installment_plan`]。
pub(crate) fn save_installment_plan_on(
    conn: &Connection,
    input: &InstallmentPlanInput,
) -> Result<i64, StorageError> {
    let periods =
        usize::try_from(input.periods).map_err(|_| StorageError::Invalid("期数非法".into()))?;
    if !(2..=120).contains(&periods) {
        return Err(StorageError::Invalid("分期期数必须在 2..120".into()));
    }
    if input.total_cents <= 0 {
        return Err(StorageError::Invalid("分期总额必须大于 0".into()));
    }
    if input.due_ms.len() != periods {
        return Err(StorageError::Invalid("分期日期数量与期数不一致".into()));
    }
    let mut last = 0;
    for (i, ms) in input.due_ms.iter().enumerate() {
        if *ms <= last {
            return Err(StorageError::Invalid(format!(
                "第 {} 期日期必须严格递增",
                i + 1
            )));
        }
        last = *ms;
    }
    let plan_kind =
        i32::try_from(input.plan_kind).map_err(|_| StorageError::Invalid("分期类型非法".into()))?;
    if !(0..=1).contains(&plan_kind) {
        return Err(StorageError::Invalid("分期类型非法".into()));
    }
    with_writable_book_on(conn, input.book_id, |tx| {
        let repo = CycleRepo::new(tx);
        let existing = repo.list_by_book(input.book_id)?;
        let plan_id = existing
            .iter()
            .filter_map(|c| c.data_json.as_deref().and_then(parse_template))
            .filter_map(|t| t.plan_id)
            .max()
            .unwrap_or(0)
            + 1;
        let first_sort = existing.iter().map(|c| c.sort).max().unwrap_or(0) + 1;
        // 0 位小数币种（如 JPY）以 100 分（1 元/日元）为步进，避免产生不可展示的分数尾数；
        // 2 位小数币种按 1 分步进，余数统一归末期。
        let book_decimals = {
            let book = BookRepo::new(tx).get(input.book_id)?;
            let audit = fx::book_currency_audit(tx, input.book_id)?;
            let currencies = fx::currency_map(tx)?;
            fx::display_currency_for_book(book.currency_id, audit, &currencies).decimals
        };
        let step = if book_decimals == 0 { 100i64 } else { 1i64 };
        let units = input.total_cents / step;
        let base = (units / input.periods) * step;
        let remainder = input.total_cents - base * input.periods;
        let mut first_id = 0i64;
        for (sort, (index, due_ms)) in (first_sort..).zip(input.due_ms.iter().enumerate()) {
            let seq = index as i64 + 1;
            let amount = if seq == input.periods {
                base + remainder
            } else {
                base
            };
            let slice_name = format!("{} {seq}/{}", input.name.trim(), input.periods);
            let (_, dtype, _period, mut tmpl) = cycle_fields_checked(
                tx,
                slice_name,
                input.detail_type,
                amount,
                input.period,
                input.account_id,
                input.group_id,
                input.category_id,
                input.remark.clone(),
            )?;
            tmpl.plan_id = Some(plan_id);
            tmpl.plan_seq =
                i32::try_from(seq).map_err(|_| StorageError::Invalid("期号非法".into()))?;
            tmpl.plan_kind = plan_kind;
            let id = repo.insert(&Cycle {
                book_id: input.book_id,
                account_id: Some(input.account_id),
                amount_cents: amount,
                data_json: Some(encode_template(&tmpl)),
                cycle_type: 1,
                start_ms: Some(*due_ms),
                next_create_ms: Some(*due_ms),
                num: 1,
                detail_type: dtype,
                end_mode: END_COUNT,
                execute_count: 1,
                sort,
                ..Default::default()
            })?;
            if first_id == 0 {
                first_id = id;
            }
        }
        Ok(first_id)
    })
}

/// 周期账单启用/暂停开关（`is_pause = !enabled`，口径同旧 UI `toggle_cycle`）。
pub(crate) fn set_cycle_enabled(id: i64, enabled: bool) -> Result<(), BridgeError> {
    with_conn(|conn| set_cycle_enabled_on(conn, id, enabled))
}

/// 连接级 [`set_cycle_enabled`]。
pub(crate) fn set_cycle_enabled_on(
    conn: &Connection,
    id: i64,
    enabled: bool,
) -> Result<(), StorageError> {
    let mut c = CycleRepo::new(conn).get(id)?;
    with_writable_book_on(conn, c.book_id, |tx| {
        c.is_pause = !enabled;
        CycleRepo::new(tx).update(&c)
    })
}

/// 软删周期账单（调用方 UI 负责两击确认；回收站周期档可恢复）。
/// 连接级 `soft_delete_cycle`（已移除零调用 FRB 导出，保留内部实现）。
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn soft_delete_cycle_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    let book_id = CycleRepo::new(conn).get(id)?.book_id;
    with_writable_book_on(conn, book_id, |conn| CycleRepo::new(conn).soft_delete(id))
}

/// 删除周期账单（可选连带软删它生成的明细并重算余额）。
///
/// 返回被连带软删的明细数。周期本身与明细在同一事务，失败整体回滚。
pub(crate) fn delete_cycle_v2(id: i64, delete_details: bool) -> Result<i64, BridgeError> {
    with_conn(|conn| delete_cycle_v2_on(conn, id, delete_details))
}

/// 连接级 [`delete_cycle_v2`]。
pub(crate) fn delete_cycle_v2_on(
    conn: &Connection,
    id: i64,
    delete_details: bool,
) -> Result<i64, StorageError> {
    use rstar_storage::repo::detail::DetailRepo;

    let book_id = CycleRepo::new(conn).get(id)?.book_id;
    with_writable_book_on(conn, book_id, |tx| {
        let cycle = CycleRepo::new(tx).get(id)?;
        let mut removed = 0i64;
        if delete_details {
            let d_repo = DetailRepo::new(tx);
            let rows = d_repo.list_by_cycle(id)?;
            let ids: Vec<i64> = rows.iter().map(|d| d.id).collect();
            ensure_deletable_details(&d_repo, &ids)?;
            let mut accounts = Vec::<i64>::new();
            for d in &rows {
                for acc in [d.account_id, d.target_account_id].into_iter().flatten() {
                    if !accounts.contains(&acc) {
                        accounts.push(acc);
                    }
                }
                d_repo.soft_delete(d.id)?;
                removed += 1;
            }
            recalc_accounts_checked(tx, &accounts)?;
        }
        CycleRepo::new(tx).soft_delete(cycle.id)?;
        Ok(removed)
    })
}

/// 周期任务上移/下移一格（`delta = -1 / +1`；同账本内按 sort 重排）。
pub(crate) fn move_cycle(id: i64, delta: i64) -> Result<(), BridgeError> {
    with_conn(|conn| move_cycle_on(conn, id, delta))
}

/// 连接级 [`move_cycle`]。
pub(crate) fn move_cycle_on(conn: &Connection, id: i64, delta: i64) -> Result<(), StorageError> {
    if delta != -1 && delta != 1 {
        return Err(StorageError::Invalid("排序方向只能是 -1 或 +1".into()));
    }
    let book_id = CycleRepo::new(conn).get(id)?.book_id;
    with_writable_book_on(conn, book_id, |tx| {
        let repo = CycleRepo::new(tx);
        let cycle = repo.get(id)?;
        let rows = repo.list_by_book(cycle.book_id)?;
        let Some(pos) = rows.iter().position(|r| r.id == id) else {
            return Err(StorageError::Invalid("周期账单不存在".into()));
        };
        let target = pos as i64 + delta;
        if target < 0 || target >= rows.len() as i64 {
            return Ok(());
        }
        let mut order: Vec<i64> = rows.iter().map(|r| r.id).collect();
        order.swap(pos, target as usize);
        for (index, row_id) in order.iter().enumerate() {
            let mut row = repo.get(*row_id)?;
            row.sort = index as i64 + 1;
            repo.update(&row)?;
        }
        Ok(())
    })
}

/// 清除周期任务的错误标记（执行失败后由用户手动重试）。
pub(crate) fn retry_cycle(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| retry_cycle_on(conn, id))
}

/// 连接级 [`retry_cycle`]。
pub(crate) fn retry_cycle_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    let mut c = CycleRepo::new(conn).get(id)?;
    with_writable_book_on(conn, c.book_id, |tx| {
        c.error = false;
        c.error_msg = None;
        CycleRepo::new(tx).update(&c)
    })
}

/// 提前执行一期（不等到 next_create_ms；下一期由宿主按本地日历给出）。
///
/// 返回新生成的明细 id。只支持支出/收入人民币周期，与自动补跑口径一致；
/// 结束条件、金额与账户余额在同一事务内校验/写入。
pub(crate) fn execute_cycle_early(
    id: i64,
    now_ms: i64,
    next_after_ms: i64,
) -> Result<i64, BridgeError> {
    with_conn(|conn| execute_cycle_early_on(conn, id, now_ms, next_after_ms))
}

/// 连接级 [`execute_cycle_early`]。
pub(crate) fn execute_cycle_early_on(
    conn: &Connection,
    id: i64,
    now_ms: i64,
    next_after_ms: i64,
) -> Result<i64, StorageError> {
    use rstar_core::{detail_type, source};
    use rstar_storage::repo::account::AccountRepo;
    use rstar_storage::repo::detail::{Detail, DetailRepo};

    if now_ms <= 0 || next_after_ms <= now_ms {
        return Err(StorageError::Invalid("提前执行时间非法".into()));
    }
    let c = CycleRepo::new(conn).get(id)?;
    let Some(tmpl) = c.data_json.as_deref().and_then(parse_template) else {
        return Err(StorageError::Invalid("导入历史行需重建，不可执行".into()));
    };
    if c.amount_cents <= 0 {
        return Err(StorageError::Invalid("周期金额必须大于 0".into()));
    }
    if c.detail_type != detail_type::EXPENSE && c.detail_type != detail_type::INCOME {
        return Err(StorageError::Invalid("周期只支持支出/收入".into()));
    }
    let Some(account_id) = c.account_id else {
        return Err(StorageError::Invalid("请选择账户".into()));
    };
    with_writable_book_on(conn, c.book_id, |tx| {
        if c.end_mode == END_COUNT && c.add_count >= c.execute_count {
            return Err(StorageError::Invalid("周期已达执行次数上限".into()));
        }
        if c.end_mode == END_DATE {
            if let Some(end) = c.end_ms {
                if now_ms > end {
                    return Err(StorageError::Invalid("已超过周期结束日期".into()));
                }
            }
        }
        let detail_id = DetailRepo::new(tx).insert(&Detail {
            book_id: c.book_id,
            detail_type: c.detail_type,
            from_src: source::CYCLE,
            time_ms: now_ms,
            amount_cents: c.amount_cents,
            currency_id: RMB_ID,
            currency_rate_x1000: 1000,
            group_id: tmpl.group_id,
            category_id: tmpl.category_id,
            account_id: Some(account_id),
            remark: tmpl.remark.clone(),
            last_update_ms: now_ms,
            cycle_id: Some(c.id),
            ..Default::default()
        })?;
        DetailRepo::new(tx).set_currency_snapshot(detail_id, 100_000_000, "", "identity", false)?;
        let mut upd = c.clone();
        upd.next_create_ms = Some(next_after_ms);
        upd.add_count += 1;
        upd.error = false;
        upd.error_msg = None;
        CycleRepo::new(tx).update(&upd)?;
        AccountRepo::new(tx).recalc_balance(account_id)?;
        Ok(detail_id)
    })
}

/// 触发周期补跑（storage 引擎，幂等：同一 `next_create_ms` 不重复生成）。
///
/// 口径同旧 `run_due_cycles`：调用方（保存周期后 / 进页时）传当前时间即可；
/// 引擎在事务内「插账单 + 推进 next + 计数」，中断整体回滚。
/// 连接级 `run_due_cycles`（已移除零调用 FRB 导出，保留内部实现）。
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn run_due_cycles_on(
    conn: &Connection,
    now_ms: i64,
) -> Result<CycleRunReportDto, StorageError> {
    // 已删或旧非 RMB 待审计账本由引擎按账本级 ensure_book_writable 语义跳过，
    // 不阻断其他可写账本的周期补跑。
    let r = run_due_cycles_engine(conn, now_ms)?;
    Ok(CycleRunReportDto {
        generated: r.generated,
        skipped_import: r.skipped_import,
        skipped_workday: r.skipped_workday,
    })
}

/// 按宿主提供的本地日历序列补跑周期（RP-05；替代 Flutter 侧 `run_due_cycles`）。
///
/// Rust 不猜时区：月/季/年/DST 的推进由 Dart `DateTime` 完成；这里只校验
/// 序列与持久化 `next_at` 一致、严格递增、不超过 120 期、符合结束条件，
/// 然后在单事务内写入并推进，失败整体回滚。
pub(crate) fn run_cycles_with_schedule(
    items: Vec<CycleScheduleDto>,
    now_ms: i64,
) -> Result<CycleRunReportDto, BridgeError> {
    let schedules: Vec<CycleSchedule> = items
        .into_iter()
        .map(|i| CycleSchedule {
            cycle_id: i.cycle_id,
            occurrences: i.occurrence_ms,
            next_after_ms: i.next_after_ms,
        })
        .collect();
    with_conn(|conn| {
        // 已删或旧非 RMB 待审计账本由引擎按账本级 ensure_book_writable 语义跳过
        // 并计入 skipped_import，与 run_due_cycles 报告口径一致。
        let r = run_schedule_engine(conn, &schedules, now_ms)?;
        Ok(CycleRunReportDto {
            generated: r.generated,
            skipped_import: r.skipped_import,
            skipped_workday: r.skipped_workday,
        })
    })
}
