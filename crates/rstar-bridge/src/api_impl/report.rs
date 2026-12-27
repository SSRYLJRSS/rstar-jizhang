//! `api_impl::report` — 由 `api.rs` 薄转发调用；公开 DTO/签名见 [`crate::api`]。

use crate::api::*;
use rstar_core::detail_type;
use rstar_storage::repo::Detail;
use rstar_storage::repo::DetailRepo;
use rstar_storage::timeutil::civil_from_days;
use rstar_storage::timeutil::days_from_civil;
use rstar_storage::timeutil::DAY_MS;
use rstar_storage::StorageError;
use rusqlite::Connection;

/// 图表页数据：区间总览 + 支出分类占比 + 支出趋势（聚合在 Rust 侧，Dart 只渲染）。
///
/// 窗口 `[start_ms, end_ms)` 由 Dart 按账单月/自然年划定（同明细页口径）；
/// `utc_offset_ms` 仅用于趋势桶的本地日对齐（尾部落入最后一桶，保证合计不丢）。
pub(crate) fn chart_summary(
    book_id: i64,
    start_ms: i64,
    end_ms: i64,
    utc_offset_ms: i64,
) -> Result<ChartDto, BridgeError> {
    with_conn(|conn| chart_summary_on(conn, book_id, start_ms, end_ms, utc_offset_ms))
}

/// 连接级 [`chart_summary`]。
pub(crate) fn chart_summary_on(
    conn: &Connection,
    book_id: i64,
    start_ms: i64,
    end_ms: i64,
    utc_offset_ms: i64,
) -> Result<ChartDto, StorageError> {
    // 与 Detail::counts_in_regular_stats / regular_stat_delta 同一口径，整段下推
    // SQL 聚合，避免大窗口把逐笔明细加载进内存。
    let (expense_cents, income_cents, transfer_cents): (i64, i64, i64) = conn.query_row(
        "SELECT
            COALESCE(SUM(CASE WHEN d.detail_type = 0
                THEN d.amount_cents - COALESCE(d.refund_amount_cents, 0) ELSE 0 END), 0),
            COALESCE(SUM(CASE WHEN d.detail_type = 1
                THEN d.amount_cents - COALESCE(d.refund_amount_cents, 0) ELSE 0 END), 0),
            COALESCE(SUM(CASE WHEN d.detail_type = 2
                THEN d.amount_cents ELSE 0 END), 0)
         FROM details d
         WHERE d.book_id = ?1 AND d.deleted = 0 AND d.time_ms >= ?2 AND d.time_ms < ?3
           AND d.not_include = 0 AND d.bx_state = 0
           AND NOT (d.is_pre = 1 AND COALESCE(d.paid, 1) = 0)",
        rusqlite::params![book_id, start_ms, end_ms],
        |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
    )?;

    // 分类占比：GROUP BY 一级分类（NULL = 未分类）；缺少映射/已删组仍按旧口径保留
    // group_id，名称查不到则空串。GROUP BY 前过滤净额为 0 的行，与 Rust 侧逐行跳过一致。
    let mut groups: Vec<(Option<i64>, i64, String)> = {
        let mut stmt = conn.prepare(
            "SELECT d.group_id, COALESCE(g.name, ''),
                    COALESCE(SUM(d.amount_cents - COALESCE(d.refund_amount_cents, 0)), 0)
             FROM details d
             LEFT JOIN type_groups g ON g.id = d.group_id
             WHERE d.book_id = ?1 AND d.detail_type = 0 AND d.deleted = 0
               AND d.time_ms >= ?2 AND d.time_ms < ?3
               AND d.not_include = 0 AND d.bx_state = 0
               AND NOT (d.is_pre = 1 AND COALESCE(d.paid, 1) = 0)
               AND (d.amount_cents - COALESCE(d.refund_amount_cents, 0)) <> 0
             GROUP BY d.group_id",
        )?;
        let rows = stmt.query_map(rusqlite::params![book_id, start_ms, end_ms], |row| {
            Ok((
                row.get::<_, Option<i64>>(0)?,
                row.get::<_, i64>(2)?,
                row.get::<_, String>(1)?,
            ))
        })?;
        rows.collect::<Result<Vec<_>, _>>()?
    };
    groups.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    let categories = groups
        .into_iter()
        .map(|(group_id, amount_cents, name)| ChartCategoryDto {
            name,
            amount_cents,
            group_id: group_id.unwrap_or(0),
            category_id: 0,
        })
        .collect();

    // 趋势桶：窗口 <= 62 天按日（月视图），否则按月（年视图）
    let n_days = (end_ms - start_ms).div_euclid(DAY_MS).max(0);
    let by_month = n_days > 62;
    let trend = if !by_month && n_days == 0 {
        Vec::new()
    } else {
        // SQLite 整数除法向零截断，显式换算成向下取整的本地日序号：
        // floor(x / DAY_MS) = (x - ((x % DAY_MS) + DAY_MS) % DAY_MS) / DAY_MS。
        // 同一查询按本地日 GROUP BY 后再在 Rust 折叠到日桶或 12 个月桶，
        // 保持 civil_from_days 对任意时间戳（含负值）的月映射完全一致。
        let mut stmt = conn.prepare(
            "SELECT ((d.time_ms + ?4) - ((((d.time_ms + ?4) % ?5) + ?5) % ?5)) / ?5 AS local_day,
                    COALESCE(SUM(d.amount_cents - COALESCE(d.refund_amount_cents, 0)), 0)
             FROM details d
             WHERE d.book_id = ?1 AND d.detail_type = 0 AND d.deleted = 0
               AND d.time_ms >= ?2 AND d.time_ms < ?3
               AND d.not_include = 0 AND d.bx_state = 0
               AND NOT (d.is_pre = 1 AND COALESCE(d.paid, 1) = 0)
               AND (d.amount_cents - COALESCE(d.refund_amount_cents, 0)) <> 0
             GROUP BY local_day",
        )?;
        let rows = stmt.query_map(
            rusqlite::params![book_id, start_ms, end_ms, utc_offset_ms, DAY_MS],
            |row| Ok((row.get::<_, i64>(0)?, row.get::<_, i64>(1)?)),
        )?;
        if by_month {
            let (sy, sm, _) = civil_from_days((start_ms + utc_offset_ms).div_euclid(DAY_MS));
            let start_month = i64::from(sy) * 12 + i64::from(sm) - 1;
            let mut v = vec![0i64; 12];
            for row in rows {
                let (local_day, sum) = row?;
                let (y, m, _) = civil_from_days(local_day);
                let month_idx = i64::from(y) * 12 + i64::from(m) - 1 - start_month;
                if (0..12).contains(&month_idx) {
                    v[month_idx as usize] += sum;
                }
            }
            v
        } else {
            let base = (start_ms + utc_offset_ms).div_euclid(DAY_MS);
            let n = n_days as usize;
            let mut v = vec![0i64; n];
            for row in rows {
                let (local_day, sum) = row?;
                let idx = local_day.saturating_sub(base).clamp(0, n as i64 - 1);
                v[idx as usize] += sum;
            }
            v
        }
    };
    Ok(ChartDto {
        expense_cents,
        income_cents,
        transfer_cents,
        categories,
        trend,
        trend_unit: i64::from(by_month),
    })
}

/// 按显式窗口数组聚合支出（RP-02/N09：12 个账单月趋势）。
///
/// `window_starts[i]..window_ends[i]` 由 Dart 用本地日历逐月生成；每个明细恰好
/// 落入一个窗口，不会因月起算日非 1 时「12 个账单月跨 13 个自然月」丢当前月。
pub(crate) fn expense_trend_windows(
    book_id: i64,
    window_starts: Vec<i64>,
    window_ends: Vec<i64>,
) -> Result<Vec<i64>, BridgeError> {
    if window_starts.len() != window_ends.len() {
        return Err(BridgeError {
            message: "窗口起止数量不一致".into(),
        });
    }
    with_conn(|conn| expense_trend_windows_on(conn, book_id, &window_starts, &window_ends))
}

/// 连接级 [`expense_trend_windows`]。
pub(crate) fn expense_trend_windows_on(
    conn: &Connection,
    book_id: i64,
    window_starts: &[i64],
    window_ends: &[i64],
) -> Result<Vec<i64>, StorageError> {
    if window_starts.len() != window_ends.len() {
        return Err(StorageError::Invalid("窗口起止数量不一致".into()));
    }
    let repo = DetailRepo::new(conn);
    let mut out = Vec::with_capacity(window_starts.len());
    for (&start, &end) in window_starts.iter().zip(window_ends.iter()) {
        if start >= end {
            return Err(StorageError::Invalid("时间窗口必须左闭右开且非空".into()));
        }
        out.push(repo.month_summary(book_id, start, end)?.expense_cents);
    }
    Ok(out)
}

/// 区间收支总览（口径同 `DetailRepo::month_summary` SQL：`not_include` 剔除，
/// 转账单独累计、不计收支；借贷/系统不进图表）。
pub(crate) fn aggregate_summary(details: &[Detail]) -> (i64, i64, i64) {
    let mut expense = 0;
    let mut income = 0;
    let mut transfer = 0;
    for d in details {
        if !d.counts_in_regular_stats() {
            continue;
        }
        match d.detail_type {
            detail_type::EXPENSE | detail_type::INCOME => {
                let (inc, exp) = d.regular_stat_delta();
                expense += exp;
                income += inc;
            }
            detail_type::TRANSFER => transfer += d.amount_cents,
            _ => {}
        }
    }
    (expense, income, transfer)
}

/// 支出一级分类聚合（金额降序，同额按 id 升序保证结果确定；`None` 归未分类桶）。
pub(crate) fn aggregate_expense_by_group(details: &[Detail]) -> Vec<(Option<i64>, i64)> {
    let mut map: std::collections::BTreeMap<Option<i64>, i64> = Default::default();
    for d in details {
        let (_, exp) = d.regular_stat_delta();
        if exp == 0 {
            continue;
        }
        *map.entry(d.group_id).or_insert(0) += exp;
    }
    let mut v: Vec<(Option<i64>, i64)> = map.into_iter().collect();
    v.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    v
}

/// 按本地日支出序列：`n` 个桶（桶 0 = 窗口起点所在的本地日），
/// 窗口尾部不足一日的明细并入最后一桶（合计不丢）。
pub(crate) fn aggregate_expense_by_day(
    details: &[Detail],
    start_ms: i64,
    n_days: i64,
    utc_offset_ms: i64,
) -> Vec<i64> {
    let n = n_days.max(0) as usize;
    if n == 0 {
        return Vec::new();
    }
    let base = (start_ms + utc_offset_ms).div_euclid(DAY_MS);
    let mut v = vec![0i64; n];
    for d in details {
        let (_, exp) = d.regular_stat_delta();
        if exp == 0 {
            continue;
        }
        let idx = (d.time_ms + utc_offset_ms)
            .div_euclid(DAY_MS)
            .saturating_sub(base)
            .clamp(0, n as i64 - 1);
        v[idx as usize] += exp;
    }
    v
}

/// 按月支出序列（12 桶，按窗口起点所在本地月份归桶：跨年时环形落到 0..11）。
pub(crate) fn aggregate_expense_by_month(
    details: &[Detail],
    start_ms: i64,
    utc_offset_ms: i64,
) -> Vec<i64> {
    let (sy, sm, _) = civil_from_days((start_ms + utc_offset_ms).div_euclid(DAY_MS));
    let start_month = i64::from(sy) * 12 + i64::from(sm) - 1;
    let mut v = vec![0i64; 12];
    for d in details {
        let (_, exp) = d.regular_stat_delta();
        if exp == 0 {
            continue;
        }
        let (y, m, _) = civil_from_days((d.time_ms + utc_offset_ms).div_euclid(DAY_MS));
        let month_idx = i64::from(y) * 12 + i64::from(m) - 1 - start_month;
        if (0..12).contains(&month_idx) {
            v[month_idx as usize] += exp;
        }
    }
    v
}

// ---------------------------------------------------------------------------
// WP-14：功能页组（回收站 / 预算 / 周期账单 / 报销 / 币种换算）
//
// 全部为 storage 现有能力的薄封装（禁新增 SQL）；聚合口径逐条对齐旧 egui 版：
// - 预算已花 = `BudgetRepo::stats`（包含 `not_include`，排除 `budget_exclude`、`is_reimburse`、报销中/已报销、未付预记，只计支出，按绑定档位过滤；A02）；
// - 回收站六类 = 旧 ui/recycle.rs（明细/账户/分类/账本/预算/周期，restore/purge 同语义）；
// - 周期 = 旧 ui/cycles.rs（模板 data_json v1、导入历史行判定、补跑走 storage 引擎）；
// - 报销 = 旧 ui/reimburse.rs（待报销 = 仅支出 + bx_state=1；状态机 0→1→2→0）。
// ---------------------------------------------------------------------------

/// 账单月文本 `YYYY-MM`（窗口起点所在年月；预算表 `month` 列口径，同旧 UI）。
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn month_text_of(start_ms: i64) -> String {
    let (y, m, _) = civil_from_days(start_ms.div_euclid(DAY_MS));
    format!("{y}-{m:02}")
}

/// 账单月窗口起点 → 下一个窗口起点（保持同一「日」，越界夹到目标月月末）。
///
/// 等价于 `next_billing_month_start_ms(start_ms, 该账单月的月起算日)`——但 Dart 只传
/// 窗口起点，不重复传月起算日，故此处按「起点日期 +1 月」直接推进（起点必为该月
/// 生效日起算日的 00:00，加一月后的夹紧规则与 `timeutil::effective_month_start` 一致）。
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn next_window_start(start_ms: i64) -> i64 {
    let days = start_ms.div_euclid(DAY_MS);
    let (y, m, d) = civil_from_days(days);
    let (ny, nm) = if m == 12 { (y + 1, 1) } else { (y, m + 1) };
    let nd = d.min(rstar_storage::timeutil::days_in_month(ny, nm));
    days_from_civil(ny, nm, nd) * DAY_MS
}
