//! rule-pack-v2 14 个自包含冻结内核与通知闸门词表（规范 §7.1–§7.15）。
//!
//! 全部实现均为纯确定性整数/字面逻辑（无 regex、无浮点、无 IO、无 `unwrap`/`expect`），
//! 与内置 `wechat.rs` / `alipay.rs` / `others.rs` / `common.rs` / `mapping.rs` /
//! `ocr.rs` / `lib.rs` 解耦，以便 V2-7 移除内置规则后仍保持冻结语义。
//!
//! 零值冻结约定：
//! - `bare_cents` / `notification_amount` / `ocr_signed_amount` / `group_total`：0 元返回 `Ok(None)`。
//! - `dot_two` / `builtin_money` / `to_cents`：命中返回层的 0 元返回 `Ok(Some(0))`（由 `emit` 拒 0）。
//! - `ocr_signed_amount` 溢出（`parse` / `checked_mul` / `checked_add`）返回 `Ok(None)`，不报 `number_overflow`。

#![allow(dead_code)]

use crate::v2::budget::{Budget, BudgetScope};
use crate::v2::defs::{eval_table, TableMatch};
use crate::v2::ir::V2CompiledDefs;

/// 默认最大绝对金额（分）：9,999,999.00 元。
pub(crate) const DEFAULT_MAX_ABS_CENTS: i64 = 999_999_900;

/// §7.3 `builtinMoney` 默认优先标签。
pub(crate) const PRIORITY_LABELS: &[&str] =
    &["实付", "付款金额", "支付金额", "订单金额", "实付金额"];
/// §7.3 `builtinMoney` 默认金额标签。
pub(crate) const AMOUNT_LABELS: &[&str] = &[
    "金额",
    "实付",
    "应付",
    "合计",
    "需付款",
    "付款金额",
    "订单金额",
    "支付金额",
    "收款金额",
];
/// §7.3 `builtinMoney` 默认单号/时间提示词。
pub(crate) const ORDER_HINTS: &[&str] = &["单号", "流水", "尾号", "时间", "日期"];
/// §7.3 `builtinMoney` 默认支付结果页上下文词。
pub(crate) const PAY_CONTEXT: &[&str] = &["支付成功", "付款成功", "收款成功", "转账成功"];

/// §7.4 `notificationAmount` 默认标签。
pub(crate) const NOTIF_AMOUNT_LABELS: &[&str] =
    &["实付", "付款金额", "支付金额", "订单金额", "实付金额"];
/// §7.4 `notificationAmount` 营销/非实付跳过词。
pub(crate) const AMOUNT_SKIP_WORDS: &[&str] = &[
    "优惠", "立减", "满减", "抵扣", "券", "红包", "积分", "额度", "原价",
];

/// §7.15 通知闸门冻结词表：支出方向。
pub(crate) const NOTIF_EXPENSE: &[&str] = &[
    "支付成功",
    "付款成功",
    "成功付款",
    "已成功付款",
    "扣款成功",
    "交易成功",
    "已支付",
    "购买成功",
    "支出",
];
/// §7.15 通知闸门冻结词表：收入方向。
pub(crate) const NOTIF_INCOME: &[&str] = &["收款到账", "收款成功", "入账", "的收入"];
/// §7.15 通知闸门冻结词表：状态类否定。
pub(crate) const NOTIF_DENY_STATUS: &[&str] = &[
    "退款",
    "退回",
    "待支付",
    "待付款",
    "未支付",
    "支付失败",
    "付款失败",
    "交易失败",
    "交易关闭",
    "订单已关闭",
    "已取消",
    "验证码",
    "物流",
    "派送",
    "签收",
    "发货",
    "账单提醒",
    "还款",
    "提现",
    "转出",
    "取出",
    "充值",
    "转入",
    "提额",
    "额度",
    "报告",
    "收益",
    "先用后付",
];
/// §7.15 通知闸门冻结词表：营销类词。
pub(crate) const NOTIF_DENY_MARKETING: &[&str] =
    &["优惠券", "消费券", "红包", "立减", "满减", "抽奖", "积分"];

/// §7.10 `merchantGuess` 支付方式键。
const METHOD_KEYS: &[&str] = &["交易方式", "付款方式", "支付方式", "资金渠道", "支付工具"];
/// §7.10 `merchantGuess` 噪声词。
const NOISE_KEYS: &[&str] = &[
    "支付成功",
    "付款成功",
    "交易方式",
    "付款方式",
    "支付方式",
    "资金渠道",
    "支付工具",
    "完成",
    "返回",
    "查看订单",
    "当前状态",
    "商户单号",
    "交易单号",
    "向商家付款",
    "二维码收款",
    "更改",
    "已选择",
];

/// §7.12 `unionpaySplitNode` 顺序敏感 25 字段。
const UNIONPAY_FIELDS: &[&str] = &[
    "交易类型",
    "商户名称",
    "乘车线路",
    "订单时间",
    "扣款时间",
    "交易时间",
    "付款卡号",
    "支付方式",
    "付款卡",
    "收款卡",
    "信用卡卡号",
    "订单金额",
    "订单编号",
    "订单状态",
    "商户订单号",
    "优惠抵扣",
    "银行名称",
    "交易流水号",
    "付款凭证号",
    "手机号码",
    "面值",
    "用户号",
    "转入卡号",
    "转出金额",
    "收款方附言",
];

/// §7.14 `categoryFor` 25 个公交/通卡词。
const TRANSIT_KEYWORDS: &[&str] = &[
    "乘车",
    "公共交通",
    "公交",
    "通卡",
    "交通卡",
    "交通联合",
    "城市通",
    "交通汽运",
    "琴岛通",
    "燕赵通",
    "武汉通",
    "明珠卡",
    "盛京通",
    "长安通",
    "吉林通",
    "潇湘卡",
    "深圳通",
    "赣州通",
    "岭南通",
    "泉城通",
    "绍兴通",
    "绿城通",
    "天府通",
    "甬城通",
    "东莞通",
];

/// §7.14 `categoryFor` 7 个购物兜底词。
const SHOPPING_KEYWORDS: &[&str] = &["便利", "超市", "京东", "拼多多", "天猫", "淘宝", "闲鱼"];

/// §7.14 `categoryExpense` 默认 147 条顺序敏感冻结表（附录 `category-expense-default.md`）。
pub(crate) const CATEGORY_EXPENSE_DEFAULT: &[(&str, &str)] = &[
    ("抽纸", "生活用品"),
    ("服务费", "手续费"),
    ("玩具", "文具玩具"),
    ("大桥", "过路过桥"),
    ("高速公路", "过路过桥"),
    ("ETC", "过路过桥"),
    ("药房", "医疗药品"),
    ("药店", "医疗药品"),
    ("药行", "医疗药品"),
    ("门诊", "挂号门诊"),
    ("医院", "挂号门诊"),
    ("骑行", "自行车"),
    ("青奇", "自行车"),
    ("单车", "自行车"),
    ("青桔", "自行车"),
    ("打车", "打车"),
    ("出行", "打车"),
    ("快车", "打车"),
    ("高德", "打车"),
    ("花小猪", "打车"),
    ("出租车", "打车"),
    ("铁路", "火车"),
    ("中铁", "火车"),
    ("供电", "水电燃气"),
    ("燃气", "水电燃气"),
    ("电费", "水电燃气"),
    ("水费", "水电燃气"),
    ("自来水", "水电燃气"),
    ("电力", "水电燃气"),
    ("生活缴费", "水电燃气"),
    ("红包", "礼金红包"),
    ("汽车站", "长途汽车"),
    ("客运", "长途汽车"),
    ("汽车票", "长途汽车"),
    ("汽车运输", "长途汽车"),
    ("途游", "长途汽车"),
    ("茶", "饮料"),
    ("饮料", "饮料"),
    ("星巴克", "饮料"),
    ("咖啡", "饮料"),
    ("气泡水", "饮料"),
    ("可乐", "饮料"),
    ("雪碧", "饮料"),
    ("七喜", "饮料"),
    ("益禾堂", "饮料"),
    ("蜜雪冰城", "饮料"),
    ("coffee", "饮料"),
    ("烧仙草", "饮料"),
    ("友宝", "饮料"),
    ("水果", "水果"),
    ("鲜果", "水果"),
    ("停车", "停车费"),
    ("车位", "停车费"),
    ("爱奇艺", "影视会员"),
    ("音乐", "影视会员"),
    ("视频", "影视会员"),
    ("绿钻", "影视会员"),
    ("书", "报刊书籍"),
    ("教材", "报刊书籍"),
    ("考试", "培训考试"),
    ("淘票票", "电影"),
    ("猫眼", "电影"),
    ("手机充值", "话费"),
    ("充值面值", "话费"),
    ("话费", "话费"),
    ("游戏", "网游电玩"),
    ("点数", "网游电玩"),
    ("点卡", "网游电玩"),
    ("点券", "网游电玩"),
    ("电竞", "网游电玩"),
    ("网易BUFF", "网游电玩"),
    ("miHoYo", "网游电玩"),
    ("地铁", "地铁"),
    ("轨道", "地铁"),
    ("丰巢", "快递邮政"),
    ("快递", "快递邮政"),
    ("取件", "快递邮政"),
    ("速运", "快递邮政"),
    ("顺丰", "快递邮政"),
    ("菜鸟", "快递邮政"),
    ("京邦达", "快递邮政"),
    ("石化", "加油"),
    ("充电桩", "加油"),
    ("石油", "加油"),
    ("美发", "美发美容"),
    ("造型", "美发美容"),
    ("快剪", "美发美容"),
    ("剪吹", "美发美容"),
    ("理发", "美发美容"),
    ("发廊", "美发美容"),
    ("航空", "飞机"),
    ("航班", "飞机"),
    ("小星记账", "软件会员"),
    ("激活", "软件会员"),
    ("充值", "虚拟充值"),
    ("服饰", "服饰鞋包"),
    ("鞋", "服饰鞋包"),
    ("帽", "服饰鞋包"),
    ("衣", "服饰鞋包"),
    ("裤", "服饰鞋包"),
    ("袜", "服饰鞋包"),
    ("男装", "服饰鞋包"),
    ("女装", "服饰鞋包"),
    ("童装", "服饰鞋包"),
    ("HM", "服饰鞋包"),
    ("UNIQLO", "服饰鞋包"),
    ("餐", "$meal"),
    ("早点", "$meal"),
    ("辣", "$meal"),
    ("饭", "$meal"),
    ("饺", "$meal"),
    ("煎", "$meal"),
    ("面", "$meal"),
    ("鸡", "$meal"),
    ("鸭", "$meal"),
    ("肉", "$meal"),
    ("烧", "$meal"),
    ("粥", "$meal"),
    ("包子", "$meal"),
    ("堡", "$meal"),
    ("汤", "$meal"),
    ("味", "$meal"),
    ("炒", "$meal"),
    ("烤", "$meal"),
    ("排档", "$meal"),
    ("粉", "$meal"),
    ("小吃", "$meal"),
    ("馒", "$meal"),
    ("馍", "$meal"),
    ("饼", "$meal"),
    ("菜", "$meal"),
    ("海底捞", "$meal"),
    ("馄饨", "$meal"),
    ("火锅", "$meal"),
    ("周麻婆", "$meal"),
    ("醉得意", "$meal"),
    ("肯德基", "$meal"),
    ("外卖", "$meal"),
    ("华莱士", "$meal"),
    ("麦当劳", "$meal"),
    ("德克士", "$meal"),
    ("美团", "$meal"),
    ("拉扎斯", "$meal"),
    ("食", "$meal"),
    ("饿了么", "$meal"),
    ("小厨", "$meal"),
    ("点心", "$meal"),
];

/// §7.3 `builtinMoney` 参数集合。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct BuiltinMoneyParams<'a> {
    pub(crate) priority_labels: &'a [&'a str],
    pub(crate) amount_labels: &'a [&'a str],
    pub(crate) order_hints: &'a [&'a str],
    pub(crate) pay_context: &'a [&'a str],
    pub(crate) max_abs_cents: i64,
}

impl Default for BuiltinMoneyParams<'static> {
    fn default() -> Self {
        Self {
            priority_labels: PRIORITY_LABELS,
            amount_labels: AMOUNT_LABELS,
            order_hints: ORDER_HINTS,
            pay_context: PAY_CONTEXT,
            max_abs_cents: DEFAULT_MAX_ABS_CENTS,
        }
    }
}

/// §7.7 `ocrSignedAmount` 显式符号。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum SignKind {
    None,
    Plus,
    Minus,
}

impl SignKind {
    pub(crate) const fn as_str(self) -> &'static str {
        match self {
            SignKind::None => "none",
            SignKind::Plus => "plus",
            SignKind::Minus => "minus",
        }
    }
}

/// §7.12 `unionpaySplitNode` 状态记录。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct UnionpayState {
    pub(crate) kind: String,
    pub(crate) account: Option<String>,
    pub(crate) account2: Option<String>,
    pub(crate) remark: Option<String>,
    pub(crate) shop: Option<String>,
    pub(crate) amount: Option<i64>,
    pub(crate) found: bool,
}

impl Default for UnionpayState {
    fn default() -> Self {
        Self {
            kind: "expense".to_string(),
            account: None,
            account2: None,
            remark: None,
            shop: None,
            amount: None,
            found: false,
        }
    }
}

/// §7.13 `pddSplitPay` 返回记录。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct PddSplitPayState {
    pub(crate) multi: bool,
    pub(crate) account: Option<String>,
}

// ---------------------------------------------------------------------------
// 内部自包含金额/字符辅助（不依赖 common/ocr/alipay/others/wechat/mapping）
// ---------------------------------------------------------------------------

fn split_sign(s: &str) -> (bool, &str) {
    let t = s.trim();
    for neg in ['-', '−', '－'] {
        if let Some(rest) = t.strip_prefix(neg) {
            return (true, rest);
        }
    }
    for plus in ['+', '＋'] {
        if let Some(rest) = t.strip_prefix(plus) {
            return (false, rest);
        }
    }
    (false, t)
}

fn all_ascii_digits(v: &str) -> bool {
    !v.is_empty() && v.bytes().all(|b| b.is_ascii_digit())
}

fn parse_amount_raw(s: &str) -> Option<i64> {
    let (neg, body) = split_sign(s);
    let (yuan, fen) = match body.split_once('.') {
        Some((y, f)) => {
            if !f.bytes().all(|b| b.is_ascii_digit()) {
                return None;
            }
            let mut f2 = f.to_string();
            while f2.len() < 2 {
                f2.push('0');
            }
            let (keep, rest) = f2.split_at(2);
            let mut cents: i64 = keep.parse().ok()?;
            if let Some(r) = rest.chars().next() {
                if r.is_ascii_digit() && r >= '5' {
                    cents += 1;
                }
            }
            (y.parse::<i64>().ok()?, cents)
        }
        None => (body.parse::<i64>().ok()?, 0),
    };
    let v = yuan.checked_mul(100)?.checked_add(fen)?;
    Some(if neg { -v } else { v })
}

fn is_amount_text_max(s: &str, max_abs_cents: i64) -> bool {
    let (neg, body) = split_sign(s);
    let int_ok = if neg {
        all_ascii_digits(body) && !body.starts_with('0')
    } else {
        body == "0" || (all_ascii_digits(body) && !body.starts_with('0'))
    };
    let dec_ok = match body.split_once('.') {
        Some((i, f)) => {
            (all_ascii_digits(i) && !i.starts_with('0') && all_ascii_digits(f))
                || (i == "0"
                    && !f.is_empty()
                    && f.bytes().all(|b| b.is_ascii_digit())
                    && f.bytes().any(|b| b != b'0'))
                || ((i.is_empty() || i == "0") && !f.is_empty() && f.bytes().all(|b| b == b'0'))
        }
        None => false,
    };
    let ok = if s.contains('.') { dec_ok } else { int_ok };
    ok && parse_amount_raw(s)
        .and_then(i64::checked_abs)
        .map(|v| v <= max_abs_cents)
        .unwrap_or(false)
}

fn leading_amount_in(rest: &str, max_abs_cents: i64) -> Option<String> {
    let s = rest.trim_start_matches([':', '：', ' ', '\u{3000}', '\t', '¥', '￥']);
    let body: String = s
        .chars()
        .take_while(|c| c.is_ascii_digit() || *c == ',' || *c == '.')
        .filter(|c| *c != ',')
        .collect();
    if body.is_empty() {
        return None;
    }
    is_amount_text_max(&body, max_abs_cents).then_some(body)
}

fn labeled_amount_budget(
    texts: &[String],
    labels: &[&str],
    max_abs_cents: i64,
    budget: &mut Budget,
) -> Result<Option<(usize, String)>, BudgetScope> {
    for label in labels {
        for (i, raw) in texts.iter().enumerate() {
            budget.charge(1)?;
            let t = raw.trim();
            if let Some(pos) = t.find(label) {
                if let Some(n) = leading_amount_in(&t[pos + label.len()..], max_abs_cents) {
                    return Ok(Some((i, n)));
                }
            }
        }
    }
    for label in labels {
        for (i, raw) in texts.iter().enumerate() {
            budget.charge(1)?;
            let t = raw
                .trim()
                .trim_end_matches([':', '：', ' ', '\u{3000}'])
                .trim();
            if t == *label {
                if let Some(next) = texts.get(i + 1) {
                    if let Some(n) = leading_amount_in(next.trim(), max_abs_cents) {
                        return Ok(Some((i + 1, n)));
                    }
                }
            }
        }
    }
    Ok(None)
}

fn is_year_like(s: &str) -> bool {
    s.len() == 4
        && s.parse::<i32>()
            .map(|v| (1900..=2100).contains(&v))
            .unwrap_or(false)
}

fn normalize_fullwidth_ascii(input: &str) -> String {
    input
        .chars()
        .map(|c| match c {
            '\u{FF10}'..='\u{FF19}' => {
                char::from_u32(c as u32 - 0xFF10 + u32::from(b'0')).unwrap_or(c)
            }
            '\u{FF0E}' => '.',
            '\u{FF0C}' => ',',
            '\u{FF0B}' => '+',
            '\u{FF0D}' | '−' | '—' | '–' => '-',
            '\u{FF1A}' => ':',
            '\u{FF05}' => '%',
            _ => c,
        })
        .collect()
}

fn has_amount_skip(seg: &str) -> bool {
    AMOUNT_SKIP_WORDS.iter().any(|w| seg.contains(w))
}

fn segment_before(s: &str, idx: usize) -> &str {
    let before = &s[..idx];
    let cut = before
        .char_indices()
        .rev()
        .find(|(_, c)| matches!(c, '，' | ',' | '。' | ';' | '；' | '\n' | '|' | '、'))
        .map(|(p, c)| p + c.len_utf8())
        .unwrap_or(0);
    &before[cut..]
}

fn segment_after(s: &str, idx: usize) -> &str {
    let after = &s[idx..];
    let end = after
        .find(['，', ',', '。', ';', '；', '\n', '|', '、'])
        .unwrap_or(after.len());
    &after[..end]
}

fn numeric_candidates(s: &str) -> Vec<(String, usize, usize)> {
    let chars: Vec<(usize, char)> = s.char_indices().collect();
    let mut out = Vec::new();
    let mut i = 0usize;
    while i < chars.len() {
        let (off, c) = chars[i];
        if !c.is_ascii_digit() {
            i += 1;
            continue;
        }
        let start_off = off;
        let mut buf = String::new();
        let mut j = i;
        while j < chars.len()
            && (chars[j].1.is_ascii_digit() || chars[j].1 == '.' || chars[j].1 == ',')
        {
            if chars[j].1 != ',' {
                buf.push(chars[j].1);
            }
            j += 1;
        }
        let end_off = chars.get(j).map(|(o, _)| *o).unwrap_or(s.len());
        out.push((buf, start_off, end_off));
        i = j.max(i + 1);
    }
    out
}

fn number_at(s: &str, pos: usize) -> Option<(String, usize, usize)> {
    let rest = &s[pos..];
    let trimmed = rest.trim_start_matches([' ', '\u{3000}', '\t', ':', '：', '¥', '￥']);
    let lead = rest.len() - trimmed.len();
    let start = pos + lead;
    let (buf, rel_start, rel_end) = numeric_candidates(&s[start..]).into_iter().next()?;
    if rel_start != 0 || !is_amount_text_max(&buf, DEFAULT_MAX_ABS_CENTS) {
        return None;
    }
    Some((buf, start + rel_start, start + rel_end))
}

fn currency_amount(s: &str) -> Option<i64> {
    let mut search = 0usize;
    while search < s.len() {
        let rel = s[search..].find(['¥', '￥'])?;
        let idx = search + rel;
        let ch_len = s[idx..].chars().next().map(char::len_utf8).unwrap_or(0);
        let after = idx + ch_len;
        if !has_amount_skip(segment_before(s, idx)) {
            if let Some((buf, _start, end)) = number_at(s, after) {
                if !has_amount_skip(segment_after(s, end)) {
                    if let Some(v) = parse_amount_raw(&buf).and_then(i64::checked_abs) {
                        if v > 0 {
                            return Some(v);
                        }
                    }
                }
            }
        }
        search = after;
    }
    None
}

// ---------------------------------------------------------------------------
// §7.1–§7.14 共 14 个冻结内核
// ---------------------------------------------------------------------------

/// #1 `bareCents`（§7.1，对应 `wechat.rs::bare_cents`）：
/// 整节点 `trim` 后恰匹配 `^\d+\.\d{2}$` 且严格 `> 0`；`0.00` / `-1.00` 返回 `Ok(None)`。
pub(crate) fn bare_cents(text: &str, budget: &mut Budget) -> Result<Option<i64>, BudgetScope> {
    budget.charge(1)?;
    let s = text.trim();
    let Some((int_part, frac)) = s.split_once('.') else {
        return Ok(None);
    };
    if !all_ascii_digits(int_part) || frac.len() != 2 || !frac.bytes().all(|b| b.is_ascii_digit()) {
        return Ok(None);
    }
    Ok(parse_amount_raw(s).filter(|v| *v > 0))
}

/// #2 `dotTwo`（§7.2）：
/// `signed == true` 时剥离至多 1 个前导符号；主体恰 1 个 `.` 且小数恰 2 位 ASCII 数字；
/// 受 `DEFAULT_MAX_ABS_CENTS` 上限约束；`"0.00"` 返回 `Ok(Some(0))`。
pub(crate) fn dot_two(
    text: &str,
    signed: bool,
    budget: &mut Budget,
) -> Result<Option<i64>, BudgetScope> {
    budget.charge(1)?;
    let trimmed = text.trim();
    let (neg, unsigned) = if signed {
        if let Some(rest) = trimmed.strip_prefix(['-', '−', '－']) {
            (true, rest)
        } else if let Some(rest) = trimmed.strip_prefix(['+', '＋']) {
            (false, rest)
        } else {
            (false, trimmed)
        }
    } else {
        if trimmed.starts_with(['-', '−', '－', '+', '＋']) {
            return Ok(None);
        }
        (false, trimmed)
    };
    let Some((int_part, frac)) = unsigned.split_once('.') else {
        return Ok(None);
    };
    if !all_ascii_digits(int_part) || frac.len() != 2 || !frac.bytes().all(|b| b.is_ascii_digit()) {
        return Ok(None);
    }
    let Some(cents) = to_cents_raw(unsigned) else {
        return Ok(None);
    };
    Ok(Some(if neg && cents > 0 { -cents } else { cents }))
}

/// #3 `builtinMoney`（§7.3，对应 `alipay.rs::find_amount`）：
/// 5 步（层 0–4）。凡命中返回层的 0 元均返回 `Ok(Some(0))`（由 `emit` 拒 0），
/// 仅完全无候选返回 `Ok(None)`。
pub(crate) fn builtin_money(
    texts: &[String],
    params: &BuiltinMoneyParams<'_>,
    budget: &mut Budget,
) -> Result<Option<i64>, BudgetScope> {
    let max_abs = params.max_abs_cents;
    // 层 0：优先标签
    if let Some((_, body)) = labeled_amount_budget(texts, params.priority_labels, max_abs, budget)?
    {
        return Ok(parse_amount_raw(&body).and_then(i64::checked_abs));
    }

    // 层 1：带 ¥/￥ 前缀；0 元留作层 4 兜底
    let mut zero: Option<i64> = None;
    for t in texts {
        budget.charge(1)?;
        let Some(rest) = t.strip_prefix('¥').or_else(|| t.strip_prefix('￥')) else {
            continue;
        };
        let body = rest.trim().replace(',', "");
        let body = body.strip_suffix('元').unwrap_or(&body);
        if !is_amount_text_max(body, max_abs) {
            continue;
        }
        let v = parse_amount_raw(body).unwrap_or(0);
        if v > 0 {
            return Ok(Some(v));
        }
        if zero.is_none() {
            zero = parse_amount_raw(body).and_then(i64::checked_abs);
        }
    }

    // 层 2：含小数点（可带「元」后缀）
    for t in texts {
        budget.charge(1)?;
        let plain = t.trim().replace(',', "");
        let body = plain.strip_suffix('元').unwrap_or(&plain);
        if body.contains('.') && is_amount_text_max(body, max_abs) {
            return Ok(parse_amount_raw(body).and_then(i64::checked_abs));
        }
    }

    // 层 3：裸整数（须有上下文）
    let pay_context = texts
        .iter()
        .any(|t| params.pay_context.iter().any(|k| t.contains(k)));
    for (i, t) in texts.iter().enumerate() {
        budget.charge(1)?;
        let plain = t.trim().replace(',', "");
        let with_yuan = plain.ends_with('元');
        let body = plain.strip_suffix('元').unwrap_or(&plain);
        if body.contains('.') || !is_amount_text_max(body, max_abs) {
            continue;
        }
        if is_year_like(body) || body.len() > 7 {
            continue;
        }
        let prev = i
            .checked_sub(1)
            .and_then(|j| texts.get(j))
            .map(String::as_str)
            .unwrap_or("");
        let next = texts.get(i + 1).map(String::as_str).unwrap_or("");
        let near_order = [prev, t.as_str(), next]
            .iter()
            .any(|s| params.order_hints.iter().any(|k| s.contains(k)));
        if near_order {
            continue;
        }
        let labeled = with_yuan || params.amount_labels.iter().any(|k| prev.contains(k));
        if labeled || pay_context {
            return Ok(parse_amount_raw(body).and_then(i64::checked_abs));
        }
    }

    // 层 4：¥0.00 兜底
    Ok(zero)
}

/// #4 `notificationAmount`（§7.4，对应 `lib.rs::notification_amount`）：
/// 3 层（标签 → ¥/￥ → 带小数数字），不含 `$`，各层要求 `|parse_amount| > 0`。
pub(crate) fn notification_amount(
    texts: &[String],
    budget: &mut Budget,
) -> Result<Option<i64>, BudgetScope> {
    if let Some((_, n)) =
        labeled_amount_budget(texts, NOTIF_AMOUNT_LABELS, DEFAULT_MAX_ABS_CENTS, budget)?
    {
        if let Some(v) = parse_amount_raw(&n).and_then(i64::checked_abs) {
            if v > 0 {
                return Ok(Some(v));
            }
        }
    }
    for t in texts {
        budget.charge(1)?;
        if let Some(v) = currency_amount(t) {
            return Ok(Some(v));
        }
    }
    for s in texts {
        budget.charge(1)?;
        for (cand, start, end) in numeric_candidates(s) {
            if !cand.contains('.') || !is_amount_text_max(&cand, DEFAULT_MAX_ABS_CENTS) {
                continue;
            }
            if has_amount_skip(segment_before(s, start)) || has_amount_skip(segment_after(s, end)) {
                continue;
            }
            let before = &s[..start];
            if before
                .chars()
                .next_back()
                .is_some_and(|c| c.is_ascii_alphabetic())
            {
                continue;
            }
            let after = &s[end..];
            if after.starts_with(['年', '月', '日', '版', '%']) {
                continue;
            }
            let before_seg = segment_before(s, start);
            if ["日期", "时间", "版本"]
                .iter()
                .any(|w| before_seg.contains(w))
            {
                continue;
            }
            return Ok(parse_amount_raw(&cand)
                .and_then(i64::checked_abs)
                .filter(|v| *v > 0));
        }
    }
    Ok(None)
}

fn extract_number_raw(text: &str) -> Option<String> {
    if text.is_empty() {
        return None;
    }
    let cleaned = text.replace(',', "");
    let chars: Vec<char> = cleaned.chars().collect();
    let mut i = 0usize;
    while i < chars.len() {
        if chars[i].is_ascii_digit() {
            let mut j = i;
            while j < chars.len() && chars[j].is_ascii_digit() {
                j += 1;
            }
            if j + 1 < chars.len() && chars[j] == '.' && chars[j + 1].is_ascii_digit() {
                let mut k = j + 1;
                while k < chars.len() && chars[k].is_ascii_digit() {
                    k += 1;
                }
                return Some(chars[i..k].iter().collect());
            }
            i = j;
        } else {
            i += 1;
        }
    }
    let mut out = String::new();
    let mut seen_dot = false;
    for c in cleaned.chars() {
        if c.is_ascii_digit() {
            out.push(c);
        } else if c == '.' {
            if !out.is_empty() {
                if seen_dot {
                    break;
                }
                out.push('.');
                seen_dot = true;
            }
        } else if !out.is_empty() {
            break;
        }
    }
    let out = out.trim_end_matches('.').to_string();
    (!out.is_empty()).then_some(out)
}

/// #5 `extractNumber`（§7.5，对应 `others.rs::extract_number`）：
/// 去 `,` 后首个 `\d+\.\d+`，否则首个 `\d+`；无符号、无上限。
/// 单次调用固定记账 1 单位。
pub(crate) fn extract_number(
    text: &str,
    budget: &mut Budget,
) -> Result<Option<String>, BudgetScope> {
    budget.charge(1)?;
    Ok(extract_number_raw(text))
}

fn to_cents_raw(text: &str) -> Option<i64> {
    if is_amount_text_max(text, DEFAULT_MAX_ABS_CENTS) {
        parse_amount_raw(text).and_then(i64::checked_abs)
    } else {
        None
    }
}

/// #6 `toCents`（§7.6，对应 `others.rs::to_cents`）：
/// `is_amount_text`（含 `DEFAULT_MAX_ABS_CENTS`）+ `.abs()`；`"0.00"` / `"0"` 返回 `Ok(Some(0))`。
/// 单次调用固定记账 1 单位。
pub(crate) fn to_cents(text: &str, budget: &mut Budget) -> Result<Option<i64>, BudgetScope> {
    budget.charge(1)?;
    Ok(to_cents_raw(text))
}

/// #7 `ocrSignedAmount`（§7.7，对应 `ocr.rs::extract_signed_amount`）：
/// 全角归一、无上限；`total <= 0` 或任意整数溢出均返回 `Ok(None)`（`missing`，不触发 `number_overflow`）。
pub(crate) fn ocr_signed_amount(
    text: &str,
    budget: &mut Budget,
) -> Result<Option<(i64, SignKind)>, BudgetScope> {
    budget.charge(1)?;
    let normalized = normalize_fullwidth_ascii(text);
    let mut saw_plus = false;
    let mut saw_minus = false;
    let mut runs: Vec<String> = Vec::new();
    let mut cur = String::new();
    let mut started = false;
    for ch in normalized.chars() {
        if ch.is_ascii_digit() || ch == '.' || ch == ',' {
            started = true;
            cur.push(ch);
        } else {
            if ch == '+' {
                saw_plus = true;
            } else if ch == '-' {
                saw_minus = true;
            }
            if started && !cur.is_empty() {
                runs.push(std::mem::take(&mut cur));
                started = false;
            }
        }
    }
    if !cur.is_empty() {
        runs.push(cur);
    }
    if saw_plus && saw_minus {
        return Ok(None);
    }
    let sign = if saw_plus {
        SignKind::Plus
    } else if saw_minus {
        SignKind::Minus
    } else {
        SignKind::None
    };
    if runs.len() != 1 {
        return Ok(None);
    }
    let Some(raw) = runs.into_iter().next() else {
        return Ok(None);
    };
    let cleaned: String = raw.chars().filter(|c| *c != ',').collect();
    if cleaned.is_empty() || cleaned == "." {
        return Ok(None);
    }
    let (int_part, frac_part) = match cleaned.split_once('.') {
        Some((i, f)) => {
            if f.contains('.') {
                return Ok(None);
            }
            (i, f)
        }
        None => (cleaned.as_str(), ""),
    };
    if (int_part.is_empty() || !int_part.bytes().all(|b| b.is_ascii_digit()))
        && !(int_part.is_empty() && !frac_part.is_empty())
    {
        return Ok(None);
    }
    if int_part.is_empty() && frac_part.is_empty() {
        return Ok(None);
    }
    if !frac_part.bytes().all(|b| b.is_ascii_digit()) {
        return Ok(None);
    }
    let yuan: i64 = if int_part.is_empty() {
        0
    } else {
        let Ok(y) = int_part.parse::<i64>() else {
            return Ok(None);
        };
        y
    };
    let mut chars = frac_part.chars();
    let d1 = i64::from(chars.next().and_then(|c| c.to_digit(10)).unwrap_or(0));
    let d2 = i64::from(chars.next().and_then(|c| c.to_digit(10)).unwrap_or(0));
    let d3 = i64::from(chars.next().and_then(|c| c.to_digit(10)).unwrap_or(0));
    let mut cents = d1 * 10 + d2;
    if d3 >= 5 {
        cents += 1;
    }
    let Some(total) = yuan.checked_mul(100).and_then(|v| v.checked_add(cents)) else {
        return Ok(None);
    };
    if total <= 0 {
        return Ok(None);
    }
    Ok(Some((total, sign)))
}

/// #8 `groupTotal`（§7.8，对应 `wechat.rs::group_total`）：
/// `count > 0`、`amount_cents > 0`；`"1个红包共0.00元"` 返回 `Ok(None)`。
pub(crate) fn group_total(
    text: &str,
    marker: &str,
    budget: &mut Budget,
) -> Result<Option<(i64, i64)>, BudgetScope> {
    budget.charge(1)?;
    if marker.is_empty() {
        return Ok(None);
    }
    let Some((count_raw, rest)) = text.trim().split_once(marker) else {
        return Ok(None);
    };
    let count_s = count_raw.trim();
    if !all_ascii_digits(count_s) {
        return Ok(None);
    }
    let count = match count_s.parse::<u32>() {
        Ok(n) if n > 0 => i64::from(n),
        _ => return Ok(None),
    };
    let body: String = rest
        .trim_start()
        .chars()
        .take_while(|c| c.is_ascii_digit() || *c == ',' || *c == '.')
        .filter(|c| *c != ',')
        .collect();
    if body.is_empty() {
        return Ok(None);
    }
    Ok(parse_amount_raw(&body)
        .filter(|v| *v > 0)
        .map(|amount| (count, amount)))
}

/// #9 `ocrOrderId`（§7.9，对应 `ocr.rs::normalize_order_value`）：
/// 全角归一、忽略空白与 `-`、纯 ASCII 数字且长度 `>= 8`。
pub(crate) fn ocr_order_id_str(
    raw: &str,
    budget: &mut Budget,
) -> Result<Option<String>, BudgetScope> {
    budget.charge(1)?;
    let normalized = normalize_fullwidth_ascii(raw);
    let mut digits = String::new();
    for ch in normalized.chars() {
        if ch.is_whitespace() || ch == '-' {
            continue;
        }
        if ch.is_ascii_digit() {
            digits.push(ch);
        } else {
            return Ok(None);
        }
    }
    Ok((digits.len() >= 8).then_some(digits))
}

/// #10 `merchantGuess`（§7.10，对应 `lib.rs::merchant_guess`）：
/// 前 8 节点、跳过 `METHOD_KEYS` 下一非空节点/金额/`NOISE_KEYS`/等于 `account_name`、≤ 20 标量。
pub(crate) fn merchant_guess(
    texts: &[String],
    account_name: Option<&str>,
    budget: &mut Budget,
) -> Result<Option<String>, BudgetScope> {
    let mut skip_next = false;
    for t in texts.iter().take(8) {
        budget.charge(1)?;
        let tt = t.trim();
        if tt.is_empty() {
            continue;
        }
        if METHOD_KEYS.contains(&tt) {
            skip_next = true;
            continue;
        }
        if skip_next {
            skip_next = false;
            continue;
        }
        if tt.starts_with('¥')
            || tt.starts_with('￥')
            || is_amount_text_max(&tt.replace(',', ""), DEFAULT_MAX_ABS_CENTS)
            || NOISE_KEYS.iter().any(|k| tt.contains(k))
            || account_name.is_some_and(|a| tt == a)
        {
            continue;
        }
        if tt.chars().count() <= 20 {
            return Ok(Some(tt.to_string()));
        }
    }
    Ok(None)
}

/// #11 `packetSender`（§7.11，对应 `wechat.rs::packet_sender`）：
/// 首个 `trim()` 后以 `"的红包"` 结尾且前缀非空的节点。
pub(crate) fn packet_sender(
    texts: &[String],
    budget: &mut Budget,
) -> Result<Option<String>, BudgetScope> {
    for t in texts {
        budget.charge(1)?;
        if let Some(name) = t.trim().strip_suffix("的红包") {
            if !name.is_empty() {
                return Ok(Some(name.to_string()));
            }
        }
    }
    Ok(None)
}

/// #12 辅助谓词 `unionpayMixedNode`（§7.12）。
pub(crate) fn unionpay_mixed_node(node: &str) -> bool {
    node.contains("交易") && node.contains("状态") && node.contains("时间")
}

/// #12 `unionpaySplitNode`（§7.12，对应 `others.rs::unionpay_split_node`）：
/// 顺序敏感 25 字段 `replace(f, " " + f)` + `split(' ')` + `skipNext`。
pub(crate) fn unionpay_split_node(
    node: &str,
    state: Option<UnionpayState>,
    budget: &mut Budget,
) -> Result<UnionpayState, BudgetScope> {
    let mut st = state.unwrap_or_default();
    let mut s = node.to_string();
    for f in UNIONPAY_FIELDS {
        s = s.replace(f, &format!(" {f}"));
    }
    let parts: Vec<&str> = s.split(' ').collect();
    let units =
        u32::try_from(UNIONPAY_FIELDS.len().saturating_add(parts.len())).unwrap_or(u32::MAX);
    budget.charge(units)?;
    let mut skip_next = false;
    for (idx, part) in parts.iter().enumerate() {
        if skip_next {
            skip_next = false;
            continue;
        }
        if part.contains("商户名称") {
            st.remark = Some(part.replace("商户名称", ""));
        } else if part.contains("乘车线路") {
            st.remark = Some(part.replace("乘车线路", ""));
            st.shop = Some("公交".to_string());
        } else if (part.contains("订单时间")
            || part.contains("扣款时间")
            || part.contains("交易时间"))
            && idx + 1 < parts.len()
        {
            skip_next = true;
        } else if part.contains("付款卡号") {
            st.account = Some(part.replace("付款卡号", ""));
        } else if part.contains("支付方式") {
            st.account = Some(part.replace("支付方式", ""));
        } else if part.contains("付款卡") {
            st.account = Some(part.replace("付款卡", ""));
        } else if part.contains("收款卡") && st.kind == "income" {
            st.account = Some(part.replace("收款卡", ""));
        } else if part.contains("交易类型") {
            let v = part.replace("交易类型", "");
            if st.remark.is_none() {
                st.remark = Some(v.clone());
            }
            if v == "信用卡还款" {
                st.kind = "transfer".to_string();
            }
        } else if part.contains("信用卡卡号") {
            st.account2 = Some(part.replace("信用卡卡号", ""));
            if st.account.is_none() {
                st.account = Some(String::new());
            }
        } else if !st.found && part.contains('¥') {
            let s2 = part.replace(['¥', '-', '+', ','], "");
            if let Some(c) = to_cents_raw(&s2) {
                st.amount = Some(c);
                st.found = true;
                if part.starts_with('+') {
                    st.kind = "income".to_string();
                }
            }
        }
    }
    Ok(st)
}

/// #13 `pddSplitPay`（§7.13，对应 `others.rs::pdd_split_pay`）：
/// 2 行 `名称：¥金额` → `{ multi: true, account: None }`；单行原样保留。
pub(crate) fn pdd_split_pay(
    texts: &[String],
    label_index: Option<i64>,
    budget: &mut Budget,
) -> Result<PddSplitPayState, BudgetScope> {
    budget.charge(1)?;
    let Some(raw_idx) = label_index else {
        return Ok(PddSplitPayState {
            multi: false,
            account: None,
        });
    };
    let Ok(i) = usize::try_from(raw_idx) else {
        return Ok(PddSplitPayState {
            multi: false,
            account: None,
        });
    };
    let Some(s) = i.checked_add(1).and_then(|j| texts.get(j)) else {
        return Ok(PddSplitPayState {
            multi: false,
            account: None,
        });
    };
    if s.contains('：') {
        let rows: Vec<&str> = if s.contains('\n') {
            s.split('\n').collect()
        } else if i
            .checked_add(2)
            .and_then(|j| texts.get(j))
            .is_some_and(|n| n.contains('：'))
        {
            vec![s.as_str(), texts[i + 2].as_str()]
        } else {
            Vec::new()
        };
        let mut all_ok = rows.len() == 2;
        if all_ok {
            for r in &rows {
                match r.split('：').nth(1) {
                    Some(v) if v.starts_with('¥') => {
                        let ok = extract_number_raw(v)
                            .is_some_and(|n| is_amount_text_max(&n, DEFAULT_MAX_ABS_CENTS));
                        if !ok {
                            all_ok = false;
                            break;
                        }
                    }
                    _ => {
                        all_ok = false;
                        break;
                    }
                }
            }
        }
        if all_ok {
            return Ok(PddSplitPayState {
                multi: true,
                account: None,
            });
        }
    }
    Ok(PddSplitPayState {
        multi: false,
        account: Some(s.clone()),
    })
}

/// 餐饮时段分类（`hour == None` 落 `"夜宵"`，对齐 `mapping.rs::_ => "夜宵"`）。
pub(crate) fn meal_category_by_hour_v2(hour: Option<i64>) -> &'static str {
    match hour {
        Some(4..=9) => "早餐",
        Some(10..=14) => "午餐",
        Some(15..=20) => "晚餐",
        _ => "夜宵",
    }
}

/// #14 `categoryFor`（§7.14，对应 `mapping.rs::category_for`）：
/// 优先消费 `defs.tables.{categoryTransfer,categoryBorrow,categoryIncome,categoryExpense}`，
/// 未声明时使用内置冻结表；`"$meal"` 在 `hour == None` 时落 `"夜宵"`。
///
/// 自定义表未命中且 `fallback == "empty"`（`TableMatch::Empty`）时的口径：
/// - `categoryTransfer`：返回 `Ok(None)`（由自定义表自身的 `fallback` 决定兜底文案，不隐式回退 `"账户互转"`）。
/// - `categoryBorrow`：返回 `Ok(Some(if incoming { "借入" } else { "借出" }))`。
/// - `categoryIncome`：返回 `Ok(None)`。
/// - `categoryExpense`：继续走 25 个公交/通卡词与 7 个购物兜底词，均未命中返回 `Ok(None)`。
pub(crate) fn category_for_v2(
    text: &str,
    kind: &str,
    hour: Option<i64>,
    incoming: bool,
    defs: &V2CompiledDefs,
    budget: &mut Budget,
) -> Result<Option<String>, BudgetScope> {
    match kind {
        "transfer" => {
            if let Some(table) = defs.tables.get("categoryTransfer") {
                return Ok(match eval_table(table, text, budget)? {
                    TableMatch::Value(v) => Some(v),
                    TableMatch::Keep => Some(text.to_string()),
                    TableMatch::Empty => None,
                });
            }
            budget.charge(1)?;
            if text.contains("还")
                || text.contains("白条")
                || text.contains("花呗")
                || text.contains("月付")
            {
                Ok(Some("信用还款".to_string()))
            } else {
                Ok(Some("账户互转".to_string()))
            }
        }
        "borrow" => {
            if let Some(table) = defs.tables.get("categoryBorrow") {
                return Ok(match eval_table(table, text, budget)? {
                    TableMatch::Value(v) => Some(v),
                    TableMatch::Keep => Some(text.to_string()),
                    TableMatch::Empty => Some(if incoming { "借入" } else { "借出" }.to_string()),
                });
            }
            budget.charge(1)?;
            let cat = if text.contains("备用金取出") {
                "借入"
            } else if text.contains("备用金归还") {
                "还款"
            } else if incoming {
                "借入"
            } else {
                "借出"
            };
            Ok(Some(cat.to_string()))
        }
        "income" => {
            if let Some(table) = defs.tables.get("categoryIncome") {
                return Ok(match eval_table(table, text, budget)? {
                    TableMatch::Value(v) => Some(v),
                    TableMatch::Keep => Some(text.to_string()),
                    TableMatch::Empty => None,
                });
            }
            budget.charge(1)?;
            let cat = if text.contains("退") || text.contains("返") {
                Some("退款返款")
            } else if text.contains("工资") || text.contains("薪") {
                Some("工资薪水")
            } else if text.contains("收款") && !text.contains("群收款") {
                Some("营业收入")
            } else if text.contains("补偿") {
                Some("福利补贴")
            } else if text.contains("收益") {
                Some("利息")
            } else {
                None
            };
            Ok(cat.map(str::to_string))
        }
        "expense" => {
            if let Some(table) = defs.tables.get("categoryExpense") {
                match eval_table(table, text, budget)? {
                    TableMatch::Value(v) if v == "$meal" => {
                        return Ok(Some(meal_category_by_hour_v2(hour).to_string()));
                    }
                    TableMatch::Value(v) => return Ok(Some(v)),
                    TableMatch::Keep => return Ok(Some(text.to_string())),
                    TableMatch::Empty => {}
                }
            } else {
                for &(kw, cat) in CATEGORY_EXPENSE_DEFAULT {
                    budget.charge(1)?;
                    if text.contains(kw) {
                        let resolved = if cat == "$meal" {
                            meal_category_by_hour_v2(hour)
                        } else {
                            cat
                        };
                        return Ok(Some(resolved.to_string()));
                    }
                }
            }
            budget.charge(1)?;
            if TRANSIT_KEYWORDS.iter().any(|k| text.contains(k)) {
                let cat = if text.contains("充") {
                    "公交卡充值"
                } else if (text.contains("地铁") || text.contains("轨道")) && !text.contains("公交")
                {
                    "地铁"
                } else {
                    "公交"
                };
                return Ok(Some(cat.to_string()));
            }
            if SHOPPING_KEYWORDS.iter().any(|k| text.contains(k)) {
                return Ok(Some("购物其它".to_string()));
            }
            Ok(None)
        }
        _ => Ok(None),
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;
    use crate::v2::ir::{V2TableDef, V2TableFallback, V2TableMatch};

    #[test]
    fn zero_value_table_and_ocr_overflow() {
        let mut b = Budget::new_event();
        // 0 元返回 Ok(None) 的 4 个内核
        assert_eq!(bare_cents("0.00", &mut b).unwrap(), None);
        assert_eq!(bare_cents("-1.00", &mut b).unwrap(), None);
        assert_eq!(
            group_total("1个红包共0.00元", "个红包共", &mut b).unwrap(),
            None
        );
        assert_eq!(
            notification_amount(&["实付 0.00".into(), "¥0.00".into(), "0.00".into()], &mut b)
                .unwrap(),
            None
        );
        // 第 3 层首候选短路：0.00 后跟正数仍返回 None（对齐 lib.rs::amount_substring）
        assert_eq!(
            notification_amount(&["支付成功".into(), "0.00".into(), "23.45".into()], &mut b)
                .unwrap(),
            None
        );
        assert_eq!(
            notification_amount(&["0.00".into(), "12.34".into()], &mut b).unwrap(),
            None
        );
        assert_eq!(ocr_signed_amount("0.00", &mut b).unwrap(), None);

        // 0 元返回 Ok(Some(0)) 的 3 个内核
        assert_eq!(dot_two("0.00", true, &mut b).unwrap(), Some(0));
        assert_eq!(dot_two("-0.00", true, &mut b).unwrap(), Some(0));
        assert_eq!(dot_two("-1.23", false, &mut b).unwrap(), None);
        assert_eq!(dot_two("-1.23", true, &mut b).unwrap(), Some(-123));
        assert_eq!(to_cents("0.00", &mut b).unwrap(), Some(0));
        assert_eq!(to_cents("0", &mut b).unwrap(), Some(0));
        let bm = BuiltinMoneyParams::default();
        assert_eq!(
            builtin_money(&["实付 0.00".into()], &bm, &mut b).unwrap(),
            Some(0)
        );
        assert_eq!(
            builtin_money(&["¥0.00".into()], &bm, &mut b).unwrap(),
            Some(0)
        );
        assert_eq!(
            builtin_money(&["0.00".into()], &bm, &mut b).unwrap(),
            Some(0)
        );
        assert_eq!(
            builtin_money(&["支付成功".into(), "0".into()], &bm, &mut b).unwrap(),
            Some(0)
        );
        assert_eq!(
            builtin_money(&["无关文本".into()], &bm, &mut b).unwrap(),
            None
        );

        // ocrSignedAmount 极端字符串溢出 -> Ok(None)（不产生 number_overflow）
        assert_eq!(
            ocr_signed_amount("9999999999999999999.00", &mut b).unwrap(),
            None
        );
        assert_eq!(
            ocr_signed_amount(&format!("{}.00", i64::MAX), &mut b).unwrap(),
            None
        );
        assert_eq!(
            ocr_signed_amount("92233720368547758.07", &mut b).unwrap(),
            Some((i64::MAX, SignKind::None))
        );
        assert_eq!(
            ocr_signed_amount("92233720368547758.08", &mut b).unwrap(),
            None
        );
        assert_eq!(
            ocr_signed_amount("－１２．３４", &mut b).unwrap(),
            Some((1234, SignKind::Minus))
        );
        assert_eq!(
            ocr_signed_amount("＋5.005", &mut b).unwrap(),
            Some((501, SignKind::Plus))
        );
        assert_eq!(ocr_signed_amount("+-1.00", &mut b).unwrap(), None);
        assert_eq!(ocr_signed_amount("1.00 2.00", &mut b).unwrap(), None);
    }

    #[test]
    fn ocr_order_id_and_extract_number_and_category_parity() {
        let mut b = Budget::new_event();
        assert_eq!(
            ocr_order_id_str("４２００－００１２ 3456", &mut b).unwrap(),
            Some("420000123456".to_string())
        );
        assert_eq!(ocr_order_id_str("1234567", &mut b).unwrap(), None);
        assert_eq!(ocr_order_id_str("12345678A", &mut b).unwrap(), None);
        assert_eq!(
            extract_number("共1,234.56元", &mut b).unwrap(),
            Some("1234.56".to_string())
        );
        assert_eq!(
            extract_number("0.00", &mut b).unwrap(),
            Some("0.00".to_string())
        );

        // category_for_v2 与 mapping.rs 冻结语义及 $meal hour=None -> 夜宵
        assert_eq!(CATEGORY_EXPENSE_DEFAULT.len(), 147);
        let defs = V2CompiledDefs::default();
        assert_eq!(
            category_for_v2("肯德基外卖", "expense", None, false, &defs, &mut b).unwrap(),
            Some("夜宵".to_string())
        );
        for h in 0..24_u32 {
            for sample in [
                "星巴克咖啡",
                "顺丰速运",
                "肯德基外卖",
                "深夜食堂",
                "深圳通充值",
                "深圳通",
                "深圳通地铁",
                "京东超市",
                "门诊缴费",
                "未知商户xyz",
            ] {
                let mut iter_budget = Budget::new_event();
                assert_eq!(
                    category_for_v2(
                        sample,
                        "expense",
                        Some(i64::from(h)),
                        false,
                        &defs,
                        &mut iter_budget
                    )
                    .unwrap()
                    .as_deref(),
                    crate::mapping::category_for(sample, 0, false, h),
                    "sample={sample}, h={h}"
                );
            }
        }
        for sample in [
            "退款",
            "返现",
            "工资",
            "收款",
            "群收款",
            "补偿",
            "收益",
            "其他",
        ] {
            assert_eq!(
                category_for_v2(sample, "income", Some(12), false, &defs, &mut b)
                    .unwrap()
                    .as_deref(),
                crate::mapping::category_for(sample, 1, false, 12)
            );
        }
        for sample in ["花呗还款", "白条", "普通转账"] {
            assert_eq!(
                category_for_v2(sample, "transfer", Some(12), false, &defs, &mut b)
                    .unwrap()
                    .as_deref(),
                crate::mapping::category_for(sample, 2, false, 12)
            );
        }
        for incoming in [false, true] {
            for sample in ["备用金取出", "备用金归还", "其他借贷"] {
                assert_eq!(
                    category_for_v2(sample, "borrow", Some(12), incoming, &defs, &mut b)
                        .unwrap()
                        .as_deref(),
                    crate::mapping::category_for(sample, 3, incoming, 12)
                );
            }
        }
        // defs.tables 自定义覆盖优先
        let mut custom = V2CompiledDefs::default();
        custom.tables.insert(
            "categoryExpense".to_string(),
            V2TableDef {
                match_kind: V2TableMatch::Contains,
                ascii_case_insensitive: false,
                entries: vec![("测试店".to_string(), "$meal".to_string())],
                fallback: V2TableFallback::Empty,
            },
        );
        assert_eq!(
            category_for_v2("测试店", "expense", None, false, &custom, &mut b).unwrap(),
            Some("夜宵".to_string())
        );
        assert_eq!(
            category_for_v2("测试店", "expense", Some(8), false, &custom, &mut b).unwrap(),
            Some("早餐".to_string())
        );
        assert_eq!(
            category_for_v2("京东", "expense", Some(8), false, &custom, &mut b).unwrap(),
            Some("购物其它".to_string())
        );

        // 其余 3 个保留键自定义表：categoryTransfer / categoryBorrow / categoryIncome
        custom.tables.insert(
            "categoryTransfer".to_string(),
            V2TableDef {
                match_kind: V2TableMatch::Contains,
                ascii_case_insensitive: false,
                entries: vec![("专项转".to_string(), "自定义转账".to_string())],
                fallback: V2TableFallback::Empty,
            },
        );
        custom.tables.insert(
            "categoryBorrow".to_string(),
            V2TableDef {
                match_kind: V2TableMatch::Contains,
                ascii_case_insensitive: false,
                entries: vec![("亲友".to_string(), "自定义借贷".to_string())],
                fallback: V2TableFallback::Empty,
            },
        );
        custom.tables.insert(
            "categoryIncome".to_string(),
            V2TableDef {
                match_kind: V2TableMatch::Contains,
                ascii_case_insensitive: false,
                entries: vec![("稿费".to_string(), "副业收入".to_string())],
                fallback: V2TableFallback::Empty,
            },
        );
        assert_eq!(
            category_for_v2("专项转账", "transfer", Some(12), false, &custom, &mut b).unwrap(),
            Some("自定义转账".to_string())
        );
        assert_eq!(
            category_for_v2("未命中", "transfer", Some(12), false, &custom, &mut b).unwrap(),
            None
        );
        assert_eq!(
            category_for_v2("亲友周转", "borrow", Some(12), false, &custom, &mut b).unwrap(),
            Some("自定义借贷".to_string())
        );
        assert_eq!(
            category_for_v2("未命中", "borrow", Some(12), false, &custom, &mut b).unwrap(),
            Some("借出".to_string())
        );
        assert_eq!(
            category_for_v2("未命中", "borrow", Some(12), true, &custom, &mut b).unwrap(),
            Some("借入".to_string())
        );
        assert_eq!(
            category_for_v2("稿费到账", "income", Some(12), false, &custom, &mut b).unwrap(),
            Some("副业收入".to_string())
        );
        assert_eq!(
            category_for_v2("未命中", "income", Some(12), false, &custom, &mut b).unwrap(),
            None
        );

        // dot_two 与 ocr_signed_amount 对拍 common/ocr 内置
        for s in [
            "0.00",
            "12.34",
            "-12.34",
            "+1,234.56",
            "9999999.00",
            "10000000.00",
            "12.3",
            "12.345",
            "−5.20",
            "abc",
        ] {
            let expected_to_cents = if crate::common::is_amount_text(s) {
                crate::common::parse_amount(s).map(i64::abs)
            } else {
                None
            };
            assert_eq!(
                to_cents(s, &mut b).unwrap(),
                expected_to_cents,
                "to_cents({s})"
            );
        }
        for s in [
            "0.00",
            "¥12.34",
            "-12.34",
            "+1,234.56",
            "－１２．３４",
            "＋9.995",
            "9999999999999999999.00",
            "92233720368547758.07",
            "92233720368547758.08",
            "+-1.00",
            "1.00 2.00",
            ".50",
            "12.",
            "abc",
        ] {
            let expected = crate::ocr::extract_signed_amount(s).map(|(c, sg)| {
                let sk = match sg {
                    Some(crate::ocr::AmountSign::Plus) => SignKind::Plus,
                    Some(crate::ocr::AmountSign::Minus) => SignKind::Minus,
                    None => SignKind::None,
                };
                (c, sk)
            });
            assert_eq!(
                ocr_signed_amount(s, &mut b).unwrap(),
                expected,
                "ocr_signed_amount({s})"
            );
        }
    }

    #[test]
    fn kernel_budget_exact_accounting() {
        // dot_two 单次调用固定 1 单位（不因内部调用 to_cents 重复记账）
        let mut b = Budget::new_event();
        assert_eq!(dot_two("-12.34", true, &mut b).unwrap(), Some(-1234));
        assert_eq!(b.rule_used, 1);

        // to_cents / extract_number 各固定 1 单位
        let mut b = Budget::new_event();
        assert_eq!(to_cents("12.34", &mut b).unwrap(), Some(1234));
        assert_eq!(b.rule_used, 1);

        let mut b = Budget::new_event();
        assert_eq!(
            extract_number("共12.34元", &mut b).unwrap(),
            Some("12.34".to_string())
        );
        assert_eq!(b.rule_used, 1);

        // unionpay_split_node 含 ¥ 金额段时严格 = 25 + parts.len()（不因内部调 to_cents 多记 1）
        let node = "交易状态成功 商户名称星巴克 -¥32.50";
        let mut s = node.to_string();
        for f in UNIONPAY_FIELDS {
            s = s.replace(f, &format!(" {f}"));
        }
        let expected_units = u32::try_from(UNIONPAY_FIELDS.len() + s.split(' ').count()).unwrap();
        let mut b = Budget::new_event();
        let st = unionpay_split_node(node, None, &mut b).unwrap();
        assert_eq!(st.amount, Some(3250));
        assert_eq!(b.rule_used, expected_units);

        // unionpay_split_node 无 ¥ 段同样严格 = 25 + parts.len()
        let node_no_amt = "交易状态成功 商户名称测试";
        let mut s2 = node_no_amt.to_string();
        for f in UNIONPAY_FIELDS {
            s2 = s2.replace(f, &format!(" {f}"));
        }
        let expected_no_amt = u32::try_from(UNIONPAY_FIELDS.len() + s2.split(' ').count()).unwrap();
        let mut b = Budget::new_event();
        let st2 = unionpay_split_node(node_no_amt, None, &mut b).unwrap();
        assert_eq!(st2.amount, None);
        assert_eq!(b.rule_used, expected_no_amt);

        // pdd_split_pay 单次调用固定 1 单位（不因内部调用 extract_number 重复记账）
        let mut b = Budget::new_event();
        let multi = pdd_split_pay(
            &[
                "支付方式".to_string(),
                "多多钱包：¥10.00\n微信支付：¥5.00".to_string(),
            ],
            Some(0),
            &mut b,
        )
        .unwrap();
        assert!(multi.multi && multi.account.is_none());
        assert_eq!(b.rule_used, 1);

        let mut b = Budget::new_event();
        let single = pdd_split_pay(
            &["支付方式".to_string(), "多多钱包：¥10.00".to_string()],
            Some(0),
            &mut b,
        )
        .unwrap();
        assert!(!single.multi && single.account.as_deref() == Some("多多钱包：¥10.00"));
        assert_eq!(b.rule_used, 1);
    }
}
