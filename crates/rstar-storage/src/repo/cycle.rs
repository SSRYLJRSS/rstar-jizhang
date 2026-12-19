//! 周期账单仓储（原 CycleEntity）。

use rusqlite::Connection;

use crate::repo::{map_no_row, not_found};
use crate::StorageError;

/// 周期账单。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Cycle {
    /// 主键；插入时忽略
    pub id: i64,
    /// 所属账本
    pub book_id: i64,
    /// 关联账户
    pub account_id: Option<i64>,
    /// 每期金额（分）
    pub amount_cents: i64,
    /// 变额清单 JSON（原 data）
    pub data_json: Option<String>,
    /// 周期类型
    pub cycle_type: i32,
    /// 最近类型
    pub recent_type: i32,
    /// 起始时间（毫秒）
    pub start_ms: Option<i64>,
    /// 结束时间（毫秒）
    pub end_ms: Option<i64>,
    /// 下次生成时间（毫秒）
    pub next_create_ms: Option<i64>,
    /// 期数
    pub num: i32,
    /// 账单类型（支出/收入/转账）
    pub detail_type: i32,
    /// 结束模式
    pub end_mode: i32,
    /// 已执行期数
    pub execute_count: i32,
    /// 已生成账单数
    pub add_count: i32,
    /// 是否暂停
    pub is_pause: bool,
    /// 是否停用
    pub disabled: bool,
    /// 出错标记
    pub error: bool,
    /// 出错信息
    pub error_msg: Option<String>,
    /// 不计收支累计（分）
    pub not_include_sum_cents: i64,
    /// 手续费（分）
    pub handle_fee_cents: i64,
    /// 手续费类型
    pub handle_fee_type: i32,
    /// 排序
    pub sort: i64,
    /// 软删标记
    pub deleted: bool,
}

/// 周期账单仓储。
pub struct CycleRepo<'a> {
    conn: &'a Connection,
}

impl<'a> CycleRepo<'a> {
    /// 基于连接构造。
    pub fn new(conn: &'a Connection) -> Self {
        Self { conn }
    }

    fn map(row: &rusqlite::Row) -> rusqlite::Result<Cycle> {
        Ok(Cycle {
            id: row.get("id")?,
            book_id: row.get("book_id")?,
            account_id: row.get("account_id")?,
            amount_cents: row.get("amount_cents")?,
            data_json: row.get("data_json")?,
            cycle_type: row.get("cycle_type")?,
            recent_type: row.get("recent_type")?,
            start_ms: row.get("start_ms")?,
            end_ms: row.get("end_ms")?,
            next_create_ms: row.get("next_create_ms")?,
            num: row.get("num")?,
            detail_type: row.get("detail_type")?,
            end_mode: row.get("end_mode")?,
            execute_count: row.get("execute_count")?,
            add_count: row.get("add_count")?,
            is_pause: row.get("is_pause")?,
            disabled: row.get("disabled")?,
            error: row.get("error")?,
            error_msg: row.get("error_msg")?,
            not_include_sum_cents: row.get("not_include_sum_cents")?,
            handle_fee_cents: row.get("handle_fee_cents")?,
            handle_fee_type: row.get("handle_fee_type")?,
            sort: row.get("sort")?,
            deleted: row.get("deleted")?,
        })
    }

    /// 插入，返回新 id。
    pub fn insert(&self, c: &Cycle) -> Result<i64, StorageError> {
        self.conn.execute(
            "INSERT INTO cycles(book_id, account_id, amount_cents, data_json, cycle_type,
                 recent_type, start_ms, end_ms, next_create_ms, num, detail_type, end_mode,
                 execute_count, add_count, is_pause, disabled, error, error_msg,
                 not_include_sum_cents, handle_fee_cents, handle_fee_type, sort, deleted)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17,
                     ?18, ?19, ?20, ?21, ?22, ?23)",
            rusqlite::params![
                c.book_id,
                c.account_id,
                c.amount_cents,
                c.data_json,
                c.cycle_type,
                c.recent_type,
                c.start_ms,
                c.end_ms,
                c.next_create_ms,
                c.num,
                c.detail_type,
                c.end_mode,
                c.execute_count,
                c.add_count,
                c.is_pause,
                c.disabled,
                c.error,
                c.error_msg,
                c.not_include_sum_cents,
                c.handle_fee_cents,
                c.handle_fee_type,
                c.sort,
                c.deleted
            ],
        )?;
        Ok(self.conn.last_insert_rowid())
    }

    /// 按主键全量更新。
    pub fn update(&self, c: &Cycle) -> Result<(), StorageError> {
        let n = self.conn.execute(
            "UPDATE cycles SET book_id = ?1, account_id = ?2, amount_cents = ?3, data_json = ?4,
             cycle_type = ?5, recent_type = ?6, start_ms = ?7, end_ms = ?8, next_create_ms = ?9,
             num = ?10, detail_type = ?11, end_mode = ?12, execute_count = ?13, add_count = ?14,
             is_pause = ?15, disabled = ?16, error = ?17, error_msg = ?18,
             not_include_sum_cents = ?19, handle_fee_cents = ?20, handle_fee_type = ?21,
             sort = ?22, deleted = ?23 WHERE id = ?24",
            rusqlite::params![
                c.book_id,
                c.account_id,
                c.amount_cents,
                c.data_json,
                c.cycle_type,
                c.recent_type,
                c.start_ms,
                c.end_ms,
                c.next_create_ms,
                c.num,
                c.detail_type,
                c.end_mode,
                c.execute_count,
                c.add_count,
                c.is_pause,
                c.disabled,
                c.error,
                c.error_msg,
                c.not_include_sum_cents,
                c.handle_fee_cents,
                c.handle_fee_type,
                c.sort,
                c.deleted,
                c.id
            ],
        )?;
        if n == 0 {
            return Err(not_found(c.id, "cycles"));
        }
        Ok(())
    }

    /// 软删。
    pub fn soft_delete(&self, id: i64) -> Result<(), StorageError> {
        let n = self
            .conn
            .execute("UPDATE cycles SET deleted = 1 WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "cycles"));
        }
        Ok(())
    }

    /// 按主键取。
    pub fn get(&self, id: i64) -> Result<Cycle, StorageError> {
        self.conn
            .query_row("SELECT * FROM cycles WHERE id = ?1", [id], Self::map)
            .map_err(|e| map_no_row(e, id, "cycles"))
    }

    /// 某账本下未删周期账单（按 sort、id）。
    pub fn list_by_book(&self, book_id: i64) -> Result<Vec<Cycle>, StorageError> {
        let mut stmt = self
            .conn
            .prepare("SELECT * FROM cycles WHERE book_id = ?1 AND deleted = 0 ORDER BY sort, id")?;
        let rows = stmt.query_map([book_id], Self::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 全部账本的未删周期账单（WP-10b 启动补跑用，跨账本；按 id）。
    pub fn list_all_active(&self) -> Result<Vec<Cycle>, StorageError> {
        let mut stmt = self
            .conn
            .prepare("SELECT * FROM cycles WHERE deleted = 0 ORDER BY id")?;
        let rows = stmt.query_map([], Self::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 某账本下全部软删周期账单（回收站；按 sort、id）。
    pub fn list_deleted(&self, book_id: i64) -> Result<Vec<Cycle>, StorageError> {
        let mut stmt = self
            .conn
            .prepare("SELECT * FROM cycles WHERE book_id = ?1 AND deleted = 1 ORDER BY sort, id")?;
        let rows = stmt.query_map([book_id], Self::map)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    /// 恢复软删周期账单（deleted 置 0；WP-10b 回收站）。
    pub fn restore(&self, id: i64) -> Result<(), StorageError> {
        let n = self
            .conn
            .execute("UPDATE cycles SET deleted = 0 WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "cycles"));
        }
        Ok(())
    }

    /// 彻底删除周期账单（物理 DELETE；WP-10b 仅回收站内允许）。
    ///
    /// 先把周期生成的历史明细（`from_src = 3`）对本周期的来源引用置 NULL，
    /// 避免误伤复用 `cycle_id` 的退款子单与差额行（`from_src = 5`）。
    pub fn purge(&self, id: i64) -> Result<(), StorageError> {
        let tx = if self.conn.is_autocommit() {
            Some(self.conn.unchecked_transaction()?)
        } else {
            None
        };
        let c: &Connection = match &tx {
            Some(t) => t,
            None => self.conn,
        };
        c.execute(
            "UPDATE details SET cycle_id = NULL WHERE cycle_id = ?1 AND from_src = 3",
            [id],
        )?;
        let n = c.execute("DELETE FROM cycles WHERE id = ?1", [id])?;
        if n == 0 {
            return Err(not_found(id, "cycles"));
        }
        if let Some(t) = tx {
            t.commit()?;
        }
        Ok(())
    }
}

// ---------------------------------------------------------------------------
// WP-10b 周期引擎：模板 JSON、到期判定与推进（纯函数）+ 启动补跑（事务）。
//
// 语义对齐原 App `CycleEntity`（reference/jadx 只读核对）：
// - 周期单位（原 `type` 字段）：0=每天 1=每周 2=每月 3=每季 4=每年 5=自定义 num 天；
//   该字段在原库存于 data JSON 内、无独立列，重写版沿用——本包模板存 data_json。
// - `cycleType`（本表 cycle_type 列）：0=普通 1=分期 2=还款 3=家人卡；本包只产 0。
// - 结束模式 end_mode：0=永不 1=到结束时间 2=按期数（execute_count）。
// - 到期 g()：now ≥ start 且未结束且无错误且 now ≥ next ≥ start。
// - 推进 l()：按单位 +1 天/周/月/季/年，月/年推进日越界时夹到当月最后一天（原 a()）。
// 与原 App 的差异：原版靠 DateChangedBroadcastReceiver + AlarmManager 定时触发
// （WP-10b 不做，见 WP 文件），重写版改为启动/进首页时一次性补跑——幂等保证：
// 每生成一笔即推进 next_create_ms 并在同一事务内提交，同一 next_time 不会重复生成。
// ---------------------------------------------------------------------------

/// 周期单位：每天（对齐原 EVERY_DAY）。
pub const PERIOD_DAY: i32 = 0;
/// 周期单位：每周（对齐原 EVERY_WEEK）。
pub const PERIOD_WEEK: i32 = 1;
/// 周期单位：每月（对齐原 EVERY_MONTH）。
pub const PERIOD_MONTH: i32 = 2;
/// 周期单位：每季（对齐原 EVERY_MONTH_3）。
pub const PERIOD_QUARTER: i32 = 3;
/// 周期单位：每年（对齐原 EVERY_YEAR）。
pub const PERIOD_YEAR: i32 = 4;
/// 周期单位：自定义 N 天（对齐原 CUSTOM；N 取 `num` 列）。
pub const PERIOD_CUSTOM: i32 = 5;
/// cycle_type：普通周期账单（对齐原 TYPE_NORMAL）。
pub const CYCLE_TYPE_NORMAL: i32 = 0;
/// 结束模式：永不结束（对齐原 END_NEVER）。
pub const END_NEVER: i32 = 0;
/// 结束模式：到结束时间 end_ms（对齐原 END_DATE）。
pub const END_DATE: i32 = 1;
/// 结束模式：按期数 execute_count（对齐原 END_COUNT）。
pub const END_COUNT: i32 = 2;

/// 周期账单模板（重写版自有 data_json 格式，版本 `v` 固定 1）。
///
/// 原 App 的 data 是混淆 JSON（CycleDetailModel 序列化），WP-02 导入时原文保留
/// 且 amount_cents 置 0——这些行解析失败即视为「导入历史」，跳过生成并在 UI 标注。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CycleTemplate {
    /// 格式版本（恒 1；其它值按不可解析处理）
    pub v: i32,
    /// 显示名（UI 列表用；原 CycleEntity 无名称列，重写版存模板内）
    pub name: String,
    /// 周期单位（[`PERIOD_DAY`]..[`PERIOD_YEAR`]）
    pub period: i32,
    /// 工作日规则（v7）：0 无 / 1 普通工作日 / 2 法定工作日；只对“每天”有效
    pub workday: i32,
    /// 分期计划 id（v7；0/None = 非分期）
    pub plan_id: Option<i64>,
    /// 分期期号（v7；从 1 开始）
    pub plan_seq: i32,
    /// 分期类型（v7）：0 消费分期 / 1 账单分期
    pub plan_kind: i32,
    /// 亲情卡目标余额（分；v7，0 = 非亲情卡）
    pub family_target_cents: i64,
    /// 亲情卡补差来源账户（v7；None = 非亲情卡）
    pub family_from_account_id: Option<i64>,
    /// 生成账单的一级分类（可空 = 未分类）
    pub group_id: Option<i64>,
    /// 生成账单的二级分类（可空）
    pub category_id: Option<i64>,
    /// 生成账单的备注（可空）
    pub remark: Option<String>,
}

/// 把模板编码成 data_json（最小 JSON 转义，语义同 importer 的 json_escape）。
pub fn encode_template(t: &CycleTemplate) -> String {
    let esc = |s: &str| -> String {
        let mut out = String::with_capacity(s.len() + 2);
        for c in s.chars() {
            match c {
                '"' => out.push_str("\\\""),
                '\\' => out.push_str("\\\\"),
                '\n' => out.push_str("\\n"),
                '\r' => out.push_str("\\r"),
                '\t' => out.push_str("\\t"),
                c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
                c => out.push(c),
            }
        }
        out
    };
    let opt_i64 = |v: Option<i64>| match v {
        Some(v) => v.to_string(),
        None => "null".to_string(),
    };
    let remark = match &t.remark {
        Some(r) => format!("\"{}\"", esc(r)),
        None => "null".to_string(),
    };
    format!(
        "{{\"v\":{},\"name\":\"{}\",\"period\":{},\"workday\":{},\"plan_id\":{},\"plan_seq\":{},\"plan_kind\":{},\"family_target\":{},\"family_from\":{},\"group_id\":{},\"category_id\":{},\"remark\":{}}}",
        t.v,
        esc(&t.name),
        t.period,
        t.workday,
        opt_i64(t.plan_id),
        t.plan_seq,
        t.plan_kind,
        t.family_target_cents,
        opt_i64(t.family_from_account_id),
        opt_i64(t.group_id),
        opt_i64(t.category_id),
        remark
    )
}

/// 最小 JSON 字符串字面量解码（data_json 模板专用；假设引号内无未转义引号）。
fn json_unescape(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut chars = s.chars();
    while let Some(c) = chars.next() {
        if c == '\\' {
            match chars.next() {
                Some('n') => out.push('\n'),
                Some('r') => out.push('\r'),
                Some('t') => out.push('\t'),
                Some('u') => {
                    let hex: String = chars.by_ref().take(4).collect();
                    if let Ok(cp) = u32::from_str_radix(&hex, 16) {
                        if let Some(ch) = char::from_u32(cp) {
                            out.push(ch);
                        }
                    }
                }
                Some(other) => out.push(other),
                None => {}
            }
        } else {
            out.push(c);
        }
    }
    out
}

/// 在对象文本内提取 `"key":` 后的值文本（对象/字符串/数字/null），供模板解析。
fn json_field<'a>(obj: &'a str, key: &str) -> Option<&'a str> {
    let pat = format!("\"{key}\":");
    let start = obj.find(&pat)? + pat.len();
    let rest = obj[start..].trim_start();
    if rest.starts_with('"') {
        // 字符串：找未转义的闭引号
        let bytes = rest.as_bytes();
        let mut i = 1;
        while i < bytes.len() {
            match bytes[i] {
                b'\\' => i += 2,
                b'"' => return Some(&rest[1..i]),
                _ => i += 1,
            }
        }
        None
    } else {
        // 数字 / null / true / false：取到逗号或收尾大括号
        let end = rest.find([',', '}']).unwrap_or(rest.len());
        Some(rest[..end].trim())
    }
}

/// 解析模板 JSON；任何结构性偏差（缺键/版本不符/period 越界）返回 None。
///
/// 语义约定：返回 None 的行 = 导入历史或损坏数据，补跑跳过、UI 标注「需重建」。
pub fn parse_template(data_json: &str) -> Option<CycleTemplate> {
    let t = data_json.trim();
    // 必须是对象形态（导入历史行是原 App 混淆 JSON，不匹配本格式即 None）
    if !t.starts_with('{') || !t.ends_with('}') {
        return None;
    }
    let v = json_field(t, "v")?.parse::<i32>().ok()?;
    if v != 1 {
        return None;
    }
    let period = json_field(t, "period")?.parse::<i32>().ok()?;
    if !(PERIOD_DAY..=PERIOD_CUSTOM).contains(&period) {
        return None;
    }
    let name = json_field(t, "name")?;
    let group_id = match json_field(t, "group_id")? {
        "null" => None,
        s => Some(s.parse::<i64>().ok()?),
    };
    let category_id = match json_field(t, "category_id")? {
        "null" => None,
        s => Some(s.parse::<i64>().ok()?),
    };
    let remark = match json_field(t, "remark")? {
        "null" => None,
        s => Some(json_unescape(s)),
    };
    // v7 可选字段：旧 v1 模板没有这些键，必须回落到无工作日/非分期。
    let workday = json_field(t, "workday")
        .and_then(|s| s.parse::<i32>().ok())
        .unwrap_or(0);
    if !(0..=2).contains(&workday) {
        return None;
    }
    let plan_id = match json_field(t, "plan_id") {
        Some("null") | None => None,
        Some(s) => Some(s.parse::<i64>().ok()?),
    };
    let plan_seq = json_field(t, "plan_seq")
        .and_then(|s| s.parse::<i32>().ok())
        .unwrap_or(0);
    let plan_kind = json_field(t, "plan_kind")
        .and_then(|s| s.parse::<i32>().ok())
        .unwrap_or(0);
    let family_target_cents = json_field(t, "family_target")
        .and_then(|s| s.parse::<i64>().ok())
        .unwrap_or(0);
    let family_from_account_id = match json_field(t, "family_from") {
        Some("null") | None => None,
        Some(s) => Some(s.parse::<i64>().ok()?),
    };
    Some(CycleTemplate {
        v,
        name: json_unescape(name),
        period,
        workday,
        plan_id,
        plan_seq,
        plan_kind,
        family_target_cents,
        family_from_account_id,
        group_id,
        category_id,
        remark,
    })
}

/// 到期判定（纯函数，`due(now, cycle) -> bool`，对齐原 `CycleEntity.g()` + `i()`）。
///
/// 结束模式语义：[`END_NEVER`] 永不到期；[`END_COUNT`] 已生成 `add_count` 期达
/// `execute_count` 上限即不再到期；其余（含 [`END_DATE`]）按 `next_create_ms` 是否
/// 越过 `end_ms` 判定。调用方负责传入未软删的行；软删过滤在 SQL 侧完成。
pub fn due(now_ms: i64, c: &Cycle) -> bool {
    if c.is_pause || c.disabled || c.error {
        return false;
    }
    let Some(start) = c.start_ms else {
        return false;
    };
    let Some(next) = c.next_create_ms else {
        return false;
    };
    // 原 g()：now ≥ start 且 now ≥ next 且 next ≥ start
    if now_ms < start || now_ms < next || next < start {
        return false;
    }
    // 原 i()：已结束则不再到期
    match c.end_mode {
        END_NEVER => true,
        END_COUNT => c.add_count < c.execute_count,
        _ => match c.end_ms {
            Some(end) => next <= end,
            None => true,
        },
    }
}

/// 从上次执行时间推进到下一次（纯函数，对齐原 `CycleEntity.l()`）。
///
/// 月/季/年推进保持「日」不变，日越界时夹到目标月最后一天（原 `a()` 的语义）；
/// 周 = +7 天；天 = +1 天；自定义 = +num 天（num < 1 按 1 处理，保证恒可推进）。
pub fn advance_next(next_create_ms: i64, period: i32, num: i32) -> i64 {
    use crate::timeutil::{civil_from_days, days_from_civil, days_in_month, DAY_MS};
    let days = next_create_ms.div_euclid(DAY_MS);
    let rem = next_create_ms.rem_euclid(DAY_MS);
    let (y, m, d) = civil_from_days(days);
    let (ny, nm, nd) = match period {
        // 天/周直接加时间差（日进位由 civil 换算承担，不走月末夹紧）
        PERIOD_DAY => return next_create_ms + DAY_MS,
        PERIOD_WEEK => {
            return next_create_ms + 7 * DAY_MS;
        }
        PERIOD_MONTH => {
            let (ny, nm) = if m == 12 { (y + 1, 1) } else { (y, m + 1) };
            (ny, nm, d)
        }
        PERIOD_QUARTER => {
            let total = (y * 12 + m as i32 - 1) + 3;
            (total / 12, ((total % 12) + 1) as u32, d)
        }
        PERIOD_YEAR => (y + 1, m, d),
        // 自定义 N 天（含 PERIOD_CUSTOM 与未知值兜底；num 至少 1，保证恒可推进）
        _ => {
            let step = num.max(1) as i64;
            return next_create_ms + step * DAY_MS;
        }
    };
    let last = days_in_month(ny, nm);
    let nd = nd.min(last);
    days_from_civil(ny, nm, nd) * DAY_MS + rem
}

/// 一次补跑的统计（UI/日志用）。
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct CycleRunReport {
    /// 本次新生成的账单数
    pub generated: i64,
    /// 因「导入历史（data_json 不可解析）或金额缺失」被跳过的周期数
    pub skipped_import: i64,
    /// 带工作日规则、旧引擎无法按本地日历展开而跳过的周期数
    /// （必须由宿主 `run_cycles_with_schedule` 传入日历后再执行）
    pub skipped_workday: i64,
}

/// 单个周期最多补跑的期数上限（防历史大跨度无界循环；超过即停并保持幂等）。
pub const MAX_CATCHUP_PER_CYCLE: i32 = 120;

/// 宿主展开的一周期待写序列（RP-05）：Flutter 用本地日历算好 occurrence，
/// Rust 只校验与落库，不猜时区。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CycleSchedule {
    /// 周期账单 id
    pub cycle_id: i64,
    /// 本次要生成的计划发生时间（毫秒 UTC，严格递增、首个必须等于持久化 next_at）
    pub occurrences: Vec<i64>,
    /// 本批最后一条之后的下一次计划时间（由宿主按同一日历规则推进）
    pub next_after_ms: i64,
}

/// 校验宿主提交的 occurrence 序列（不写库）。
fn validate_schedule(c: &Cycle, schedule: &CycleSchedule, now_ms: i64) -> Result<(), StorageError> {
    if c.is_pause || c.disabled || c.error {
        return Err(StorageError::Invalid(format!(
            "周期 {} 已暂停/停用/出错，不能执行",
            c.id
        )));
    }
    let Some(start) = c.start_ms else {
        return Err(StorageError::Invalid(format!("周期 {} 缺少开始时间", c.id)));
    };
    let Some(next) = c.next_create_ms else {
        return Err(StorageError::Invalid(format!("周期 {} 缺少 next_at", c.id)));
    };
    if schedule.occurrences.is_empty() {
        return Err(StorageError::Invalid("occurrence 序列不能为空".into()));
    }
    if schedule.occurrences.len() > MAX_CATCHUP_PER_CYCLE as usize {
        return Err(StorageError::Invalid(format!(
            "单次补跑最多 {} 期（收到 {}）",
            MAX_CATCHUP_PER_CYCLE,
            schedule.occurrences.len()
        )));
    }
    if schedule.occurrences[0] != next {
        return Err(StorageError::Invalid(format!(
            "周期 {} 首个 occurrence 与持久化 next_at 不一致（{} != {next}）",
            c.id, schedule.occurrences[0]
        )));
    }
    let mut prev = i64::MIN;
    for (i, &t) in schedule.occurrences.iter().enumerate() {
        if t <= prev {
            return Err(StorageError::Invalid(format!(
                "周期 {} 的 occurrence 必须严格递增（{t} 在 {prev} 之后）",
                c.id
            )));
        }
        if t < start {
            return Err(StorageError::Invalid(format!(
                "周期 {} 的 occurrence {t} 早于开始时间 {start}",
                c.id
            )));
        }
        if t > now_ms {
            return Err(StorageError::Invalid(format!(
                "周期 {} 的 occurrence {t} 晚于当前时间 {now_ms}",
                c.id
            )));
        }
        if c.end_mode == END_DATE {
            if let Some(end) = c.end_ms {
                if t > end {
                    return Err(StorageError::Invalid(format!(
                        "周期 {} 的 occurrence {t} 超过结束时间 {end}",
                        c.id
                    )));
                }
            }
        }
        if c.end_mode == END_COUNT && c.add_count + i as i32 >= c.execute_count {
            return Err(StorageError::Invalid(format!(
                "周期 {} 的 occurrence 超过期数上限 {}",
                c.id, c.execute_count
            )));
        }
        prev = t;
    }
    if schedule.next_after_ms <= prev {
        return Err(StorageError::Invalid(format!(
            "周期 {} 的 next_after_ms 必须晚于最后一条 occurrence",
            c.id
        )));
    }
    Ok(())
}

/// 按宿主提供的本地日历序列补跑（RP-05）。
///
/// 与 [`run_due_cycles`] 的区别：月/季/年推进与 DST 由 Flutter 负责；本函数只做
/// 一致性校验（首个 = 旧 next_at、严格递增、≤ now、结束条件、≤120 期）并在
/// **一个事务**内写入明细、推进 next_at、重算余额。任一校验/写入失败整体回滚。
pub fn run_cycles_with_schedule(
    conn: &Connection,
    schedules: &[CycleSchedule],
    now_ms: i64,
) -> Result<CycleRunReport, StorageError> {
    use std::collections::HashSet;

    use crate::repo::account::AccountRepo;
    use crate::repo::book::BookRepo;
    use crate::repo::detail::{Detail, DetailRepo};
    use rstar_core::detail_type;
    use rstar_core::source;

    let mut report = CycleRunReport::default();
    if schedules.is_empty() {
        return Ok(report);
    }
    let tx = if conn.is_autocommit() {
        Some(conn.unchecked_transaction()?)
    } else {
        None
    };
    let c_conn: &Connection = match &tx {
        Some(t) => t,
        None => conn,
    };
    let repo = CycleRepo::new(c_conn);
    let b_repo = BookRepo::new(c_conn);
    let d_repo = DetailRepo::new(c_conn);
    let mut seen = HashSet::new();
    let mut touched_accounts: Vec<i64> = Vec::new();

    // 先校验全部计划，再写：避免前几个周期已插入、后面才发现伪造序列。
    let mut prepared: Vec<Option<(Cycle, CycleTemplate, i64)>> = Vec::new();
    for schedule in schedules {
        if !seen.insert(schedule.cycle_id) {
            return Err(StorageError::Invalid(format!(
                "周期 {} 在计划中重复出现",
                schedule.cycle_id
            )));
        }
        let c = repo.get(schedule.cycle_id)?;
        if c.deleted {
            return Err(StorageError::Invalid(format!(
                "周期 {} 已删除",
                schedule.cycle_id
            )));
        }
        let Some(tmpl) = c.data_json.as_deref().and_then(parse_template) else {
            report.skipped_import += 1;
            prepared.push(None);
            continue;
        };
        if c.amount_cents <= 0 {
            report.skipped_import += 1;
            prepared.push(None);
            continue;
        }
        if c.detail_type != detail_type::EXPENSE && c.detail_type != detail_type::INCOME {
            report.skipped_import += 1;
            prepared.push(None);
            continue;
        }
        let Some(account_id) = c.account_id else {
            report.skipped_import += 1;
            prepared.push(None);
            continue;
        };
        let book = b_repo.get(c.book_id)?;
        let audit: i64 = c_conn.query_row(
            "SELECT currency_audit FROM books WHERE id = ?1",
            [c.book_id],
            |r| r.get(0),
        )?;
        // 已删账本或旧非 RMB 待审计账本只读：周期不自动补写；新非 RMB 与已审计账本可写。
        if book.deleted || (book.currency_id != crate::seed::RMB_ID && audit == 1) {
            report.skipped_import += 1;
            prepared.push(None);
            continue;
        }
        validate_schedule(&c, schedule, now_ms)?;
        prepared.push(Some((c, tmpl, account_id)));
    }

    for (schedule, item) in schedules.iter().zip(prepared) {
        let Some((c, tmpl, account_id)) = item else {
            continue;
        };
        for &occurrence in &schedule.occurrences {
            let id = d_repo.insert(&Detail {
                book_id: c.book_id,
                detail_type: c.detail_type,
                from_src: source::CYCLE,
                time_ms: occurrence,
                amount_cents: c.amount_cents,
                currency_id: 0,
                currency_rate_x1000: 1000,
                group_id: tmpl.group_id,
                category_id: tmpl.category_id,
                account_id: Some(account_id),
                remark: tmpl.remark.clone(),
                last_update_ms: now_ms,
                cycle_id: Some(c.id),
                ..Default::default()
            })?;
            d_repo.set_currency_snapshot(id, 100_000_000, "", "identity", false)?;
            report.generated += 1;
        }
        if !touched_accounts.contains(&account_id) {
            touched_accounts.push(account_id);
        }
        let mut upd = c.clone();
        upd.next_create_ms = Some(schedule.next_after_ms);
        upd.add_count += i32::try_from(schedule.occurrences.len()).unwrap_or(i32::MAX);
        repo.update(&upd)?;
    }
    // 余额重算失败 → 整体回滚（不留「已插明细但余额未更新」的半状态）。
    let a_repo = AccountRepo::new(c_conn);
    for id in touched_accounts {
        a_repo.recalc_balance(id)?;
    }
    if let Some(t) = tx {
        t.commit()?;
    }
    Ok(report)
}

/// 启动/进首页补跑：扫描全部未删周期账单，到期的按模板生成明细（from=CYCLE=3），
/// 推进 next_create_ms；同一事务提交，同一 next_time 幂等（不重复生成）。
///
/// 跳过条件（计入 skipped_import）：data_json 解析失败（导入历史）、金额 ≤ 0、
/// detail_type 非支出/收入（转账需对方账户，本包不支持）。
pub fn run_due_cycles(conn: &Connection, now_ms: i64) -> Result<CycleRunReport, StorageError> {
    use crate::repo::account::AccountRepo;
    use crate::repo::book::BookRepo;
    use crate::repo::detail::{Detail, DetailRepo};
    use rstar_core::detail_type;
    use rstar_core::source;

    let mut report = CycleRunReport::default();
    // 事务保证「插账单 + 推进 next + 计数」原子提交：中断则整体回滚，不产生半截状态
    let tx = if conn.is_autocommit() {
        Some(conn.unchecked_transaction()?)
    } else {
        None
    };
    let c_conn: &Connection = match &tx {
        Some(t) => t,
        None => conn,
    };
    let pending = CycleRepo::new(c_conn).list_all_active()?;
    let b_repo = BookRepo::new(c_conn);
    let d_repo = DetailRepo::new(c_conn);
    let mut touched_accounts: Vec<i64> = Vec::new();
    for c in pending {
        // 模板不可解析 = 导入历史行（data_json 原文保留、amount_cents=0）→ 跳过
        let Some(tmpl) = c.data_json.as_deref().and_then(parse_template) else {
            report.skipped_import += 1;
            continue;
        };
        if c.amount_cents <= 0 {
            report.skipped_import += 1;
            continue;
        }
        if c.detail_type != detail_type::EXPENSE && c.detail_type != detail_type::INCOME {
            report.skipped_import += 1;
            continue;
        }
        // 工作日规则必须按宿主本地日历/法定节假日展开；旧 UTC 引擎只会 +1 天，
        // 会把周末/调休算错，宁可不跑也不写错账。
        if tmpl.workday != 0 {
            report.skipped_workday += 1;
            continue;
        }
        let Some(account_id) = c.account_id else {
            report.skipped_import += 1;
            continue;
        };
        let (deleted, currency_id, audit) = match b_repo.get(c.book_id) {
            Ok(b) => {
                let audit: i64 = c_conn.query_row(
                    "SELECT currency_audit FROM books WHERE id = ?1",
                    [c.book_id],
                    |r| r.get(0),
                )?;
                (b.deleted, b.currency_id, audit)
            }
            Err(e) => {
                // 账本不存在（导入外键修复失败的孤儿行）：跳过并记日志
                log::error!("周期账单 {} 所属账本 {} 读取失败: {e}", c.id, c.book_id);
                report.skipped_import += 1;
                continue;
            }
        };
        // 已删账本或旧非 RMB 待审计账本只读：不自动补写；新非 RMB 与已审计账本可写。
        if deleted || (currency_id != crate::seed::RMB_ID && audit == 1) {
            report.skipped_import += 1;
            continue;
        }
        // 逐期补跑：due → 生成 → 推进，直到不再到期或达单周期补跑上限
        let mut cur = c.clone();
        let mut batch = 0i32;
        while due(now_ms, &cur) && batch < MAX_CATCHUP_PER_CYCLE {
            let next_time = cur.next_create_ms.unwrap_or(now_ms);
            let id = d_repo.insert(&Detail {
                book_id: cur.book_id,
                detail_type: cur.detail_type,
                from_src: source::CYCLE,
                time_ms: next_time,
                amount_cents: cur.amount_cents,
                currency_id: 0,
                currency_rate_x1000: 1000,
                group_id: tmpl.group_id,
                category_id: tmpl.category_id,
                account_id: Some(account_id),
                remark: tmpl.remark.clone(),
                last_update_ms: now_ms,
                cycle_id: Some(cur.id),
                ..Default::default()
            })?;
            d_repo.set_currency_snapshot(id, 100_000_000, "", "identity", false)?;
            if !touched_accounts.contains(&account_id) {
                touched_accounts.push(account_id);
            }
            cur.add_count += 1;
            cur.next_create_ms = Some(advance_next(next_time, tmpl.period, cur.num));
            batch += 1;
            report.generated += 1;
        }
        if batch > 0 {
            // 仅在有生成时写回：推进量与期数变化随事务一并提交（幂等关键）
            let mut upd = c.clone();
            upd.next_create_ms = cur.next_create_ms;
            upd.add_count = cur.add_count;
            CycleRepo::new(c_conn).update(&upd)?;
        }
    }
    // 涉及账户余额重算：失败必须 `?` 冒泡以回滚事务，避免已生成明细但余额未同步。
    let a_repo = AccountRepo::new(c_conn);
    for id in touched_accounts {
        a_repo.recalc_balance(id)?;
    }
    if let Some(t) = tx {
        t.commit()?;
    }
    Ok(report)
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;
    use crate::repo::account::AccountRepo;
    use crate::repo::detail::DetailRepo;
    use crate::seed::{DEFAULT_ACCOUNT_ID, DEFAULT_BOOK_ID};
    use crate::testutil::seeded_conn;
    use crate::timeutil::{days_from_civil, DAY_MS};
    use rstar_core::detail_type;

    const BOOK: i64 = DEFAULT_BOOK_ID;

    /// 2026-11-15 08:00 UTC 毫秒。
    fn t0() -> i64 {
        days_from_civil(2026, 11, 15) * DAY_MS + 8 * 3_600_000
    }

    /// 测试用普通月周期账单（支出、金额 500 分、现金账户）。
    fn monthly_cycle(conn: &Connection, start_next_ms: i64) -> i64 {
        CycleRepo::new(conn)
            .insert(&Cycle {
                book_id: BOOK,
                account_id: Some(DEFAULT_ACCOUNT_ID),
                amount_cents: 500,
                data_json: Some(encode_template(&CycleTemplate {
                    v: 1,
                    name: "房租".into(),
                    period: PERIOD_MONTH,
                    group_id: Some(1),
                    category_id: None,
                    remark: Some("月租".into()),
                    ..Default::default()
                })),
                cycle_type: CYCLE_TYPE_NORMAL,
                start_ms: Some(start_next_ms),
                next_create_ms: Some(start_next_ms),
                detail_type: detail_type::EXPENSE,
                end_mode: END_NEVER,
                ..Default::default()
            })
            .unwrap()
    }

    #[test]
    fn template_roundtrip_and_reject() {
        // 往返：含转义字符的名称/备注
        let t = CycleTemplate {
            v: 1,
            name: "水电\"费\"".into(),
            period: PERIOD_WEEK,
            group_id: Some(3),
            category_id: Some(9),
            remark: Some("备注\n第二行".into()),
            ..Default::default()
        };
        let json = encode_template(&t);
        assert_eq!(parse_template(&json).as_ref(), Some(&t));
        // 导入历史行（原 App 混淆 JSON）→ None
        assert_eq!(parse_template(r#"{"a":1,"data":[1,2]}"#), None);
        assert_eq!(parse_template("not json at all"), None);
        // 版本/周期越界 → None
        assert_eq!(
            parse_template(
                r#"{"v":2,"name":"x","period":2,"group_id":null,"category_id":null,"remark":null}"#
            ),
            None
        );
        assert_eq!(
            parse_template(
                r#"{"v":1,"name":"x","period":9,"group_id":null,"category_id":null,"remark":null}"#
            ),
            None
        );
    }

    /// 测试用周期行快捷构造（默认到期态：start = next = now - 1 天）。
    fn due_case(now: i64, mutate: impl FnOnce(&mut Cycle)) -> Cycle {
        let mut c = Cycle {
            book_id: BOOK,
            amount_cents: 100,
            start_ms: Some(now - DAY_MS),
            next_create_ms: Some(now),
            detail_type: detail_type::EXPENSE,
            end_mode: END_NEVER,
            execute_count: 1,
            ..Default::default()
        };
        mutate(&mut c);
        c
    }

    #[test]
    fn due_matches_original_g_and_i_semantics() {
        let now = t0();
        // 未开始（start 在未来）→ 不到期
        assert!(!due(
            now,
            &due_case(now, |c| {
                c.start_ms = Some(now + DAY_MS);
                c.next_create_ms = Some(now + DAY_MS);
            })
        ));
        // now ≥ next ≥ start → 到期
        assert!(due(now, &due_case(now, |_| {})));
        // next 在未来 → 不到期
        assert!(!due(
            now,
            &due_case(now, |c| c.next_create_ms = Some(now + DAY_MS))
        ));
        // next 早于 start（脏数据）→ 不到期
        assert!(!due(
            now,
            &due_case(now, |c| c.next_create_ms = Some(now - 2 * DAY_MS))
        ));
        // 暂停 / 停用 / 出错 → 不到期
        for field in ["is_pause", "disabled", "error"] {
            let c = due_case(now, |c| match field {
                "is_pause" => c.is_pause = true,
                "disabled" => c.disabled = true,
                _ => c.error = true,
            });
            assert!(!due(now, &c), "{field} 置位后不得到期");
        }
        // 结束模式=按期数：add_count 达上限 → 不到期；未达 → 到期
        assert!(!due(
            now,
            &due_case(now, |c| {
                c.end_mode = END_COUNT;
                c.execute_count = 3;
                c.add_count = 3;
            })
        ));
        assert!(due(
            now,
            &due_case(now, |c| {
                c.end_mode = END_COUNT;
                c.execute_count = 3;
                c.add_count = 2;
            })
        ));
        // 结束模式=到结束时间：next ≤ end → 到期；next > end → 不到期
        assert!(due(
            now,
            &due_case(now, |c| {
                c.end_mode = END_DATE;
                c.end_ms = Some(now + DAY_MS);
            })
        ));
        assert!(!due(
            now,
            &due_case(now, |c| {
                c.end_mode = END_DATE;
                c.end_ms = Some(now + DAY_MS);
                c.next_create_ms = Some(now + 2 * DAY_MS);
            })
        ));
    }

    #[test]
    fn advance_next_units_and_month_clamp() {
        let base = days_from_civil(2026, 1, 31) * DAY_MS + 3_600_000; // 1-31 01:00
                                                                      // 每天 +1，保留时刻
        assert_eq!(
            advance_next(base, PERIOD_DAY, 1),
            days_from_civil(2026, 2, 1) * DAY_MS + 3_600_000
        );
        // 每周 +7 天
        assert_eq!(advance_next(base, PERIOD_WEEK, 1), base + 7 * DAY_MS);
        // 每月：1-31 → 2-28（夹到月末），时刻保留
        assert_eq!(
            advance_next(base, PERIOD_MONTH, 1),
            days_from_civil(2026, 2, 28) * DAY_MS + 3_600_000
        );
        // 每季：1-31 → 4-30（4 月只有 30 天）
        assert_eq!(
            advance_next(base, PERIOD_QUARTER, 1),
            days_from_civil(2026, 4, 30) * DAY_MS + 3_600_000
        );
        // 每年：2024-02-29（闰）→ 2025-02-28
        let leap = days_from_civil(2024, 2, 29) * DAY_MS;
        assert_eq!(
            advance_next(leap, PERIOD_YEAR, 1),
            days_from_civil(2025, 2, 28) * DAY_MS
        );
        // 自定义 num=5 天；num<1 按 1 兜底（保证恒可推进，防死循环）
        assert_eq!(advance_next(base, PERIOD_CUSTOM, 5), base + 5 * DAY_MS);
        assert_eq!(advance_next(base, PERIOD_CUSTOM, 0), base + DAY_MS);
    }

    #[test]
    fn run_generates_once_and_is_idempotent_for_same_next_time() {
        let conn = seeded_conn();
        let start = t0();
        let id = monthly_cycle(&conn, start);
        // 第一次补跑：到期 → 生成 1 笔（from=CYCLE=3、cycle_id 关联、备注来自模板）
        let r1 = run_due_cycles(&conn, start + 3_600_000).unwrap();
        assert_eq!(r1.generated, 1, "首次补跑应生成 1 笔");
        assert_eq!(r1.skipped_import, 0);
        // 幂等不变量：同一 now 立即重跑 → 0 笔
        let r2 = run_due_cycles(&conn, start + 3_600_000).unwrap();
        assert_eq!(r2.generated, 0, "同一 next_time 不得重复生成");
        // 明细恰 1 条且字段正确
        let repo = DetailRepo::new(&conn);
        let details = repo
            .list_by_range(BOOK, start - DAY_MS, start + 30 * DAY_MS)
            .unwrap();
        assert_eq!(details.len(), 1);
        let d = &details[0];
        assert_eq!(d.from_src, rstar_core::source::CYCLE);
        assert_eq!(d.cycle_id, Some(id));
        assert_eq!(d.amount_cents, 500);
        assert_eq!(d.time_ms, start);
        assert_eq!(d.remark.as_deref(), Some("月租"));
        assert_eq!(d.account_id, Some(DEFAULT_ACCOUNT_ID));
        // 推进到下个月同一日（11-15 → 12-15）
        let c = CycleRepo::new(&conn).get(id).unwrap();
        assert_eq!(
            c.next_create_ms,
            Some(days_from_civil(2026, 12, 15) * DAY_MS + 8 * 3_600_000)
        );
        assert_eq!(c.add_count, 1);
        // 余额已重算：账户余额反映新支出（种子账户初始 0）
        let bal = AccountRepo::new(&conn)
            .get(DEFAULT_ACCOUNT_ID)
            .unwrap()
            .balance_cents;
        assert_eq!(bal, -500);
    }

    #[test]
    fn run_catches_up_multiple_periods_until_now() {
        let conn = seeded_conn();
        let start = t0();
        monthly_cycle(&conn, start);
        // 跨 2 个整月补跑：11-15、12-15 两笔（1-15 未到）
        let r = run_due_cycles(&conn, days_from_civil(2027, 1, 10) * DAY_MS).unwrap();
        assert_eq!(r.generated, 2);
        let c = CycleRepo::new(&conn).get(1).unwrap();
        assert_eq!(
            c.next_create_ms,
            Some(days_from_civil(2027, 1, 15) * DAY_MS + 8 * 3_600_000)
        );
    }

    #[test]
    fn run_skips_imported_and_paused_and_respects_end_count() {
        let conn = seeded_conn();
        let now = t0() + 3_600_000;
        let repo = CycleRepo::new(&conn);
        // ① 导入历史行：data_json 原文保留 + amount=0 → 跳过且不推进
        repo.insert(&Cycle {
            book_id: BOOK,
            amount_cents: 0,
            data_json: Some("{\"混淆\":\"原App数据\"}".into()),
            start_ms: Some(now - DAY_MS),
            next_create_ms: Some(now - DAY_MS),
            ..Default::default()
        })
        .unwrap();
        // ② 暂停行 → 不生成
        monthly_cycle(&conn, now - DAY_MS);
        let mut paused_row = repo.get(2).unwrap();
        paused_row.is_pause = true;
        repo.update(&paused_row).unwrap();
        // ③ 按期数结束（execute_count=2）→ 恰生成 2 笔后停
        repo.insert(&Cycle {
            book_id: BOOK,
            account_id: Some(DEFAULT_ACCOUNT_ID),
            amount_cents: 100,
            data_json: Some(encode_template(&CycleTemplate {
                v: 1,
                name: "补".into(),
                period: PERIOD_DAY,
                ..Default::default()
            })),
            start_ms: Some(now - 5 * DAY_MS),
            next_create_ms: Some(now - 5 * DAY_MS),
            detail_type: detail_type::EXPENSE,
            end_mode: END_COUNT,
            execute_count: 2,
            ..Default::default()
        })
        .unwrap();
        let r = run_due_cycles(&conn, now).unwrap();
        assert_eq!(r.skipped_import, 1, "导入历史行应计入跳过");
        // 暂停行不生成：next 未推进、add_count 不变
        let paused = repo.get(2).unwrap();
        assert_eq!(paused.next_create_ms, Some(now - DAY_MS));
        assert_eq!(paused.add_count, 0);
        let done = repo.get(3).unwrap();
        assert_eq!(done.add_count, 2, "按期数结束应恰生成 2 笔");
        // 幂等：重跑无新增
        let r2 = run_due_cycles(&conn, now).unwrap();
        assert_eq!(r2.generated, 0);
    }

    #[test]
    fn schedule_catchup_writes_occurrences_and_persists_next() {
        let conn = seeded_conn();
        let start = t0();
        let id = monthly_cycle(&conn, start);
        let second = days_from_civil(2026, 12, 15) * DAY_MS + 8 * 3_600_000;
        let next_after = days_from_civil(2027, 1, 15) * DAY_MS + 8 * 3_600_000;
        let r = run_cycles_with_schedule(
            &conn,
            &[CycleSchedule {
                cycle_id: id,
                occurrences: vec![start, second],
                next_after_ms: next_after,
            }],
            days_from_civil(2027, 1, 20) * DAY_MS,
        )
        .unwrap();
        assert_eq!(r.generated, 2);
        let c = CycleRepo::new(&conn).get(id).unwrap();
        assert_eq!(c.next_create_ms, Some(next_after));
        assert_eq!(c.add_count, 2);
        let details = DetailRepo::new(&conn)
            .list_by_range(BOOK, start, next_after)
            .unwrap();
        assert_eq!(details.len(), 2);
        assert_eq!(details[0].time_ms, second);
        assert_eq!(details[1].time_ms, start);
        assert_eq!(details[0].amount_cents, 500);
        assert_eq!(
            AccountRepo::new(&conn)
                .get(DEFAULT_ACCOUNT_ID)
                .unwrap()
                .balance_cents,
            -1000
        );
    }

    #[test]
    fn schedule_rejects_first_mismatch_and_writes_nothing() {
        let conn = seeded_conn();
        let start = t0();
        let id = monthly_cycle(&conn, start);
        let err = run_cycles_with_schedule(
            &conn,
            &[CycleSchedule {
                cycle_id: id,
                occurrences: vec![start + 1],
                next_after_ms: start + DAY_MS,
            }],
            start + DAY_MS,
        )
        .unwrap_err()
        .to_string();
        assert!(err.contains("next_at"), "{err}");
        let c = CycleRepo::new(&conn).get(id).unwrap();
        assert_eq!(c.next_create_ms, Some(start));
        assert_eq!(c.add_count, 0);
        assert!(DetailRepo::new(&conn)
            .list_by_range(BOOK, start - DAY_MS, start + DAY_MS)
            .unwrap()
            .is_empty());
    }

    #[test]
    fn schedule_rejects_non_increasing_and_too_many() {
        let conn = seeded_conn();
        let start = t0();
        let id = monthly_cycle(&conn, start);
        // 非严格递增
        assert!(run_cycles_with_schedule(
            &conn,
            &[CycleSchedule {
                cycle_id: id,
                occurrences: vec![start, start],
                next_after_ms: start + DAY_MS,
            }],
            start + DAY_MS,
        )
        .is_err());
        // 超过 120 期
        let many: Vec<i64> = (0..=MAX_CATCHUP_PER_CYCLE as i64)
            .map(|i| start + i * DAY_MS)
            .collect();
        let err = run_cycles_with_schedule(
            &conn,
            &[CycleSchedule {
                cycle_id: id,
                occurrences: many,
                next_after_ms: start + 200 * DAY_MS,
            }],
            start + 200 * DAY_MS,
        )
        .unwrap_err()
        .to_string();
        assert!(err.contains("最多"), "{err}");
    }

    #[test]
    fn schedule_respects_end_count_and_end_date() {
        let conn = seeded_conn();
        let start = t0();
        let repo = CycleRepo::new(&conn);
        let id = repo
            .insert(&Cycle {
                book_id: BOOK,
                account_id: Some(DEFAULT_ACCOUNT_ID),
                amount_cents: 500,
                data_json: Some(encode_template(&CycleTemplate {
                    v: 1,
                    name: "x".into(),
                    period: PERIOD_DAY,
                    ..Default::default()
                })),
                start_ms: Some(start),
                next_create_ms: Some(start),
                detail_type: detail_type::EXPENSE,
                end_mode: END_COUNT,
                execute_count: 2,
                add_count: 1,
                ..Default::default()
            })
            .unwrap();
        // add_count=1、上限 2 → 只能再生成 1 期；传 2 期应拒绝且不写
        assert!(run_cycles_with_schedule(
            &conn,
            &[CycleSchedule {
                cycle_id: id,
                occurrences: vec![start, start + DAY_MS],
                next_after_ms: start + 2 * DAY_MS,
            }],
            start + 2 * DAY_MS,
        )
        .is_err());
        assert!(DetailRepo::new(&conn)
            .list_by_range(BOOK, start - DAY_MS, start + 3 * DAY_MS)
            .unwrap()
            .is_empty());

        // 到期日模式：超过 end_ms 的 occurrence 拒绝
        let id2 = repo
            .insert(&Cycle {
                book_id: BOOK,
                account_id: Some(DEFAULT_ACCOUNT_ID),
                amount_cents: 500,
                data_json: Some(encode_template(&CycleTemplate {
                    v: 1,
                    name: "y".into(),
                    period: PERIOD_DAY,
                    ..Default::default()
                })),
                start_ms: Some(start),
                next_create_ms: Some(start),
                detail_type: detail_type::EXPENSE,
                end_mode: END_DATE,
                end_ms: Some(start),
                ..Default::default()
            })
            .unwrap();
        assert!(run_cycles_with_schedule(
            &conn,
            &[CycleSchedule {
                cycle_id: id2,
                occurrences: vec![start, start + DAY_MS],
                next_after_ms: start + 2 * DAY_MS,
            }],
            start + 2 * DAY_MS,
        )
        .is_err());
    }

    #[test]
    fn schedule_write_failure_rolls_back_details_and_next() {
        let conn = seeded_conn();
        let start = t0();
        let id = monthly_cycle(&conn, start);
        // 第二笔 CYCLE 明细插入时失败：第一笔也必须随事务回滚
        conn.execute_batch(
            "CREATE TRIGGER rp05_boom BEFORE INSERT ON details
             WHEN NEW.from_src = 3 AND (SELECT COUNT(*) FROM details WHERE from_src = 3) >= 1
             BEGIN SELECT RAISE(ABORT, 'boom'); END;",
        )
        .unwrap();
        let second = days_from_civil(2026, 12, 15) * DAY_MS + 8 * 3_600_000;
        assert!(run_cycles_with_schedule(
            &conn,
            &[CycleSchedule {
                cycle_id: id,
                occurrences: vec![start, second],
                next_after_ms: days_from_civil(2027, 1, 15) * DAY_MS + 8 * 3_600_000,
            }],
            days_from_civil(2027, 1, 20) * DAY_MS,
        )
        .is_err());
        let c = CycleRepo::new(&conn).get(id).unwrap();
        assert_eq!(c.next_create_ms, Some(start), "失败不得推进 next_at");
        assert_eq!(c.add_count, 0);
        let n: i64 = conn
            .query_row("SELECT COUNT(*) FROM details", [], |r| r.get(0))
            .unwrap();
        assert_eq!(n, 0, "失败必须回滚已插入明细");
        assert_eq!(
            AccountRepo::new(&conn)
                .get(DEFAULT_ACCOUNT_ID)
                .unwrap()
                .balance_cents,
            0
        );
    }

    #[test]
    fn schedule_rejects_paused_cycle() {
        let conn = seeded_conn();
        let start = t0();
        let id = monthly_cycle(&conn, start);
        let mut c = CycleRepo::new(&conn).get(id).unwrap();
        c.is_pause = true;
        CycleRepo::new(&conn).update(&c).unwrap();
        assert!(run_cycles_with_schedule(
            &conn,
            &[CycleSchedule {
                cycle_id: id,
                occurrences: vec![start],
                next_after_ms: start + DAY_MS,
            }],
            start + DAY_MS,
        )
        .is_err());
    }

    #[test]
    fn deleted_restore_purge_roundtrip() {
        let conn = seeded_conn();
        let repo = CycleRepo::new(&conn);
        let id = monthly_cycle(&conn, t0());
        repo.soft_delete(id).unwrap();
        assert!(repo.list_by_book(BOOK).unwrap().is_empty());
        let deleted = repo.list_deleted(BOOK).unwrap();
        assert_eq!(deleted.len(), 1);
        assert!(deleted[0].deleted);
        repo.restore(id).unwrap();
        assert_eq!(repo.list_by_book(BOOK).unwrap().len(), 1);
        // purge：先生成的明细 cycle_id 置 NULL，再物理删除
        let did = DetailRepo::new(&conn)
            .insert(&crate::repo::detail::Detail {
                book_id: BOOK,
                detail_type: detail_type::EXPENSE,
                from_src: rstar_core::source::CYCLE,
                amount_cents: 100,
                cycle_id: Some(id),
                ..Default::default()
            })
            .unwrap();
        repo.purge(id).unwrap();
        assert!(matches!(
            repo.get(id),
            Err(StorageError::NotFound(_, "cycles"))
        ));
        let d = DetailRepo::new(&conn).get(did).unwrap();
        assert_eq!(d.cycle_id, None, "purge 周期后明细来源引用应置 NULL");
        assert_eq!(d.from_src, rstar_core::source::CYCLE, "历史账单本身保留");
    }

    #[test]
    fn engines_and_purge_nest_and_recalc_error_rolls_back() {
        let conn = seeded_conn();
        let id = monthly_cycle(&conn, t0());
        // 外层事务内嵌套调用 run_due_cycles / run_cycles_with_schedule / purge 不得报嵌套事务错
        {
            let tx = conn.unchecked_transaction().unwrap();
            let r1 = run_due_cycles(&tx, t0()).unwrap();
            assert_eq!(r1.generated, 1);
            let next = CycleRepo::new(&tx).get(id).unwrap().next_create_ms.unwrap();
            let r2 = run_cycles_with_schedule(
                &tx,
                &[CycleSchedule {
                    cycle_id: id,
                    occurrences: vec![next],
                    next_after_ms: next + 30 * DAY_MS,
                }],
                next,
            )
            .unwrap();
            assert_eq!(r2.generated, 1);
            CycleRepo::new(&tx).purge(id).unwrap();
            tx.rollback().unwrap();
        }
        assert!(CycleRepo::new(&conn).get(id).is_ok());

        // recalc_balance 失败时 run_due_cycles 必须报错回滚（用临时触发器模拟余额重算写失败）
        conn.execute_batch(
            "CREATE TRIGGER fail_acc_recalc BEFORE UPDATE OF balance_cents ON accounts
             BEGIN SELECT RAISE(ABORT, 'simulated recalc failure'); END;",
        )
        .unwrap();
        let err = run_due_cycles(&conn, t0()).unwrap_err();
        assert!(
            err.to_string().contains("simulated recalc failure"),
            "{err}"
        );
        let generated_count: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM details WHERE cycle_id = ?1 AND from_src = 3",
                [id],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(generated_count, 0, "余额重算失败必须回滚已生成的周期明细");
    }
}
