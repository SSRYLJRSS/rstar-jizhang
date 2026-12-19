//! 公共解析设施（移植自原 App `a4/e.java`，见 docs/research/app-autoparser.md §1/§5）。

use crate::PageKind;

/// 拆出金额符号：ASCII `-`/`+`、Unicode `−`(U+2212)、全角 `－`/`＋`。
/// 返回 `(是否负号, 去掉符号后的主体)`。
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

/// 支付完成/成功的终态词（用于页面与通知的“可记账”闸门）。
const PAY_SUCCESS_WORDS: &[&str] = &[
    "支付成功",
    "付款成功",
    "交易成功",
    "交易完成",
    "扣款成功",
    "已支付",
    "购买成功",
    "下单成功",
    "拼单成功",
];

/// 支付失败/未完成/待处理的词：命中即不允许产出草稿（“宁可不记”）。
const PAY_FAILED_WORDS: &[&str] = &[
    "支付失败",
    "付款失败",
    "交易失败",
    "支付关闭",
    "交易关闭",
    "订单已关闭",
    "已取消",
    "待支付",
    "待付款",
    "未支付",
    "等待付款",
    "处理中",
    "计算中",
];

/// 退款强标记：退款默认忽略，不自动建收入，也不关联原单。
///
/// 除“退款成功”这类终态词外，还要收各 App 的退款行标签（退款单号/退款方式/
/// 退款至/退款时间）：这些页面本身可能不含“成功”字样，但内容是一条退款流水，
/// 漏掉就会被 `detail_kind` 判成收入或支出。刻意不收裸“退款”——支付详情页的
/// “申请退款”按钮同样含这两个字，会把正常消费整页丢弃。
const REFUND_WORDS: &[&str] = &[
    "退款成功",
    "已退款",
    "退款到账",
    "退款完成",
    "退款详情",
    "退款金额",
    "已全额退款",
    "退款单号",
    "退款方式",
    "退款至",
    "退款时间",
];

/// 是否包含支付成功终态词。
pub fn has_payment_success(texts: &[String]) -> bool {
    texts
        .iter()
        .any(|t| PAY_SUCCESS_WORDS.iter().any(|k| t.contains(k)))
}

/// 是否包含失败/待处理终态词。
pub fn has_payment_failed(texts: &[String]) -> bool {
    texts
        .iter()
        .any(|t| PAY_FAILED_WORDS.iter().any(|k| t.contains(k)))
}

/// 是否包含退款强标记（退款默认忽略）。
pub fn is_refund_marker(texts: &[String]) -> bool {
    texts
        .iter()
        .any(|t| REFUND_WORDS.iter().any(|k| t.contains(k)))
}

/// 账单字段名（不是方向证据）：含「收款/付款/交易/商品」等方向词，但只是字段标签。
const PARTY_LABELS: &[&str] = &[
    "收款方",
    "付款方",
    "收款人",
    "付款人",
    "商户全称",
    "商户名称",
    "对方账号",
    "对方",
    "转账方",
    "收款账户",
    "付款账户",
    "收款方式",
    "付款方式",
    "支付方式",
    "交易说明",
    "商品",
    "商品名称",
];

/// 对方名称/字段标签节点（`收款方` 含“收款”，不能拿来判收入方向）。
///
/// 兼容分离节点（`"收款方"`）与合并节点（`"收款方：汉堡王"` / `"收款方 汉堡王"`）。
pub fn is_party_label(text: &str) -> bool {
    let t = text.trim();
    PARTY_LABELS.iter().any(|l| {
        t == *l
            || t.strip_prefix(l)
                .is_some_and(|rest| rest.starts_with([':', '：', ' ', '\u{3000}', '\n']))
    })
}

/// 节点是否是纯标签（无值），用于跳过其后一个值节点。
pub fn is_party_label_exact(text: &str) -> bool {
    let t = text
        .trim()
        .trim_end_matches([':', '：', ' ', '\u{3000}', '\n', '\t'])
        .trim();
    PARTY_LABELS.contains(&t)
}

/// 金额文本有效性（原 e.t）：`^-?([1-9]\d*\.\d*|0\.\d*[1-9]\d*|0?\.0+|0)$` 或 `^(-?[1-9]\d*)|0$` + 上限。
pub fn is_amount_text(s: &str) -> bool {
    let (neg, body) = split_sign(s);
    let digits = |v: &str| !v.is_empty() && v.chars().all(|c| c.is_ascii_digit());
    // 整数分支 ^(-?[1-9]\d*)|0$
    let int_re = if neg {
        digits(body) && !body.starts_with('0')
    } else {
        body == "0" || (digits(body) && !body.starts_with('0'))
    };
    // 小数分支 ^-?( [1-9]\d*\.\d* | 0\.\d*[1-9]\d* | 0?\.0+ )$
    let dec = match body.split_once('.') {
        Some((i, f)) => {
            (digits(i) && !i.starts_with('0') && digits(f))
                || (i == "0"
                    && !f.is_empty()
                    && f.chars().all(|c| c.is_ascii_digit())
                    && f.chars().any(|c| c != '0'))
                || ((i.is_empty() || i == "0") && !f.is_empty() && f.chars().all(|c| c == '0'))
        }
        None => false,
    };
    let ok = if s.contains('.') { dec } else { int_re };
    ok && parse_amount(s)
        .map(|v| v.abs() <= 999_999_900)
        .unwrap_or(false)
}

/// 金额文本 → 分（i64）。四舍五入到分（原 q2.d.A 的行为按分值化实现）。
/// 符号只影响返回值正负；入库前由上层取绝对值（支出/收入方向由页面语义决定）。
pub fn parse_amount(s: &str) -> Option<i64> {
    let (neg, body) = split_sign(s);
    let (yuan, fen) = match body.split_once('.') {
        Some((y, f)) => {
            // 先验证小数段全是 ASCII 数字，避免对多字节 UTF-8 字符按字节下标 split_at(2) panic。
            if !f.bytes().all(|b| b.is_ascii_digit()) {
                return None;
            }
            let mut f2 = f.to_string();
            while f2.len() < 2 {
                f2.push('0');
            }
            // 第三位四舍五入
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

/// 噪声过滤（原 e.i）：空/¥/￥/含空格/纯 ASCII 符号数字串 → 视为"跳过"。
pub fn is_noise_token(s: &str) -> bool {
    if s.is_empty() || s == "¥" || s == "￥" {
        return true;
    }
    if s.contains(' ') {
        return false; // 原逻辑：含空格 → false（不当作金额跳过，但仍不参与抽取）
    }
    s.chars()
        .all(|c| c.is_ascii_alphanumeric() || "+/=-_.*~!@#$%^&()[]{}|;:,<>?\\\"'".contains(c))
}

/// 自我保护（原 e.g）：识别自家界面，避免自触发。
pub fn is_own_ui(texts: &[String]) -> bool {
    if texts.len() >= 4 {
        let a = &texts[1];
        let b = &texts[2];
        let last = &texts[texts.len() - 1];
        if a == "支出" && b == "收入" && last == "保存" {
            return true;
        }
    }
    // 自家通知（标题为应用名 + 「该账单已添加」）：新品牌 R星记账/Rstar，
    // 旧品牌 小星记账 仍识别，避免改名前的残留通知触发二次记账。
    if texts.len() >= 2
        && matches!(texts[0].as_str(), "R星记账" | "Rstar" | "小星记账")
        && texts[1] == "该账单已添加"
    {
        return true;
    }
    false
}

/// 忽略页清单（原 e.h）：这些 activity/页面特征直接跳过解析。
pub fn is_ignored_page(package: &str, activity: &str, texts: &[String]) -> bool {
    let act_matches = |a: &str| activity == a;
    match package {
        "com.unionpay" if act_matches("com.unionpay.activity.UPActivityMain") => return true,
        "com.tencent.mm" if act_matches("com.tencent.mm.ui.LauncherUI") => {
            // 微信主界面仍可能在聊天里打开账单页：仅在含浮窗/搜索特征时忽略
            if has_all(texts, &["浮窗"]) && has_all(texts, &["搜索"]) {
                return true;
            }
        }
        "com.eg.android.AlipayGphone" => {
            if act_matches("com.alipay.mobile.bill.list.ui.BillMainListActivity")
                || act_matches("com.eg.android.AlipayGphone.AlipayLogin")
                || act_matches("com.alipay.mobile.quinox.LauncherActivity")
            {
                return true;
            }
            if has_all(texts, &["扫一扫"]) && has_all(texts, &["收付款"]) {
                return true;
            }
            if has_all(texts, &["发红包"]) && has_all(texts, &["向TA转账"]) {
                return true;
            }
        }
        _ => {}
    }
    // 通用首页类 activity（无视包名）
    const IGNORED_ACTS: &[&str] = &[
        "com.jd.jrapp.bm.mainbox.main.MainActivity",
        "com.sankuai.waimai.business.page.homepage.MainActivity",
        "com.meituan.android.pt.homepage.activity.MainActivity",
        "com.xunmeng.pinduoduo.ui.activity.HomeActivity",
        "com.ss.android.ugc.aweme.wallet.ui.WalletActivity",
        "com.ss.android.ugc.aweme.main.MainActivity",
        "com.ss.android.ugc.live.main.MainActivity",
        "com.ss.android.ugc.live.wallet.ui.WalletAndDiamondActivity",
        "com.taobao.tao.TBMainActivity",
        "cn.gov.pbc.dcep.main.activity.MainActivity",
        "com.ss.android.ugc.aweme.splash.SplashActivity",
    ];
    if IGNORED_ACTS.iter().any(|a| act_matches(a)) {
        return true;
    }
    if act_matches("com.tmall.wireless.maintab.module.TMMainTabActivity")
        && texts.first().map(|t| t != "购物车").unwrap_or(false)
    {
        return true;
    }
    // 云闪付首页"账单/全部"
    if package == "com.unionpay" && texts.len() > 2 && texts[0] == "账单" && texts[1] == "全部"
    {
        return true;
    }
    false
}

/// 去重窗口参数（原 e.j）：同金额(from=auto, ±2 元内) 60 秒视为重复。
pub const DEDUP_WINDOW_MS: i64 = 60_000;
/// 金额去重下界偏移（d-2.0 元）
pub const DEDUP_AMOUNT_SLACK_CENTS: i64 = 200;

/// 页面指纹（原 AutoService.g）：≤20 字符节点以 '#' 连接（用于同页相似度）。
pub fn fingerprint(texts: &[String]) -> String {
    let mut it = texts.iter();
    let mut sb = match it.next() {
        Some(first) => first.clone(),
        None => return String::new(),
    };
    let mut size = texts.len();
    if size > 5 {
        size -= 2;
    }
    for t in texts.iter().take(size).skip(1) {
        if t.is_empty() || t.chars().count() <= 20 {
            sb.push('#');
            sb.push_str(t);
        }
    }
    sb
}

/// 交易单号/订单号：同节点内 ≥6 位数字，或关键词下一节点为纯数字 ≥6 位。
///
/// 排除日期/时间形态（含 `-` `/` `:`），避免把 `2026-12-07` 当单号。
pub fn find_order_id(texts: &[String]) -> Option<String> {
    const KEYS: &[&str] = &[
        "交易单号",
        "商户单号",
        "订单编号",
        "订单号",
        "流水号",
        "单号",
    ];
    find_order_id_with(texts, KEYS)
}

/// 强单号：只认明确指向订单的标签且 ≥8 位，用于跨来源唯一键。
///
/// 泛化标签（“流水号/单号”）和过短的号码可能是账户尾号、活动编号等，误当订单键
/// 会让真实交易被唯一索引静默吞掉；这里宁可少去重。
///
/// 先扫「交易单号/交易订单号/交易号」，再退到「商户单号/订单编号」：同一页
/// 同时出现两类标签时，CSV 导入写的是交易号，若按文本出现顺序先取到商户单号，
/// 两边唯一键对不上会重复入账。
pub fn find_strong_order_id(texts: &[String]) -> Option<String> {
    const TRANSACTION: &[&str] = &["交易单号", "交易订单号", "交易号"];
    const MERCHANT: &[&str] = &["商户单号", "订单编号"];
    find_order_id_with(texts, TRANSACTION)
        .or_else(|| find_order_id_with(texts, MERCHANT))
        .filter(|id| id.len() >= 8)
}

fn find_order_id_with(texts: &[String], keys: &[&str]) -> Option<String> {
    for (i, t) in texts.iter().enumerate() {
        for key in keys {
            let Some(pos) = t.find(key) else { continue };
            let rest = &t[pos + key.len()..];
            if let Some(id) = digits_id(rest) {
                return Some(id);
            }
            if let Some(next) = texts.get(i + 1) {
                if next.trim().chars().all(|c| c.is_ascii_digit()) {
                    if let Some(id) = digits_id(next) {
                        return Some(id);
                    }
                }
            }
        }
    }
    None
}

/// 取标签后**第一段连续数字**（≥6 位），而不是把整段里的数字全拼起来：
/// 「订单号 123456789 共 2 件」若拼接会得到 `1234567892`，跨通道对不上同一订单。
///
/// 标签后的 ASCII/全角冒号与空白是分隔符（`交易单号:4200001234567890`）；只有
/// 剩余串带日期/时间分隔符（`-`/`/`/`:`）时才按日期形态拒绝。
fn digits_id(s: &str) -> Option<String> {
    let rest = s.trim_start_matches([':', '：', ' ', '\u{3000}', '\t', '\n']);
    if rest.is_empty()
        || rest.contains('-')
        || rest.contains('/')
        || rest.contains(':')
        || rest.contains('：')
    {
        return None;
    }
    let mut run = String::new();
    for c in rest.chars() {
        if c.is_ascii_digit() {
            run.push(c);
            continue;
        }
        if !run.is_empty() {
            if run.len() >= 6 {
                return Some(run);
            }
            run.clear();
        }
    }
    (run.len() >= 6).then_some(run)
}

/// 去重身份最大节点数：采集上限/深度变化只影响尾部，不会让前缀身份漂移。
const DEDUP_MAX_NODES: usize = 40;
/// 去重身份单节点最大字符数：过滤滚动公告/长说明，它们每帧都变。
const DEDUP_MAX_NODE_CHARS: usize = 20;

/// 持久去重身份：前 [`DEDUP_MAX_NODES`] 个非空、≤[`DEDUP_MAX_NODE_CHARS`] 字符
/// 节点（保持采集顺序）+ 交易单号。
///
/// 与 [`fingerprint`] 不同：不丢末尾节点、不跳过超长节点（超长的直接排除在身份外），
/// 且单号单独入身份，因此「单号不同」的两笔真实交易不会算出同一个事件键。
pub fn dedup_identity(texts: &[String]) -> String {
    let mut sb = String::new();
    let mut n = 0usize;
    for t in texts {
        if t.is_empty() || t.chars().count() > DEDUP_MAX_NODE_CHARS {
            continue;
        }
        if n > 0 {
            sb.push('#');
        }
        sb.push_str(t);
        n += 1;
        if n >= DEDUP_MAX_NODES {
            break;
        }
    }
    if let Some(id) = find_order_id(texts) {
        sb.push_str("#id:");
        sb.push_str(&id);
    }
    sb
}

/// 前缀相似度（原 AutoService.f）：公共前缀比例 ≥0.5 视为同页。
pub fn same_page(a: &str, b: &str) -> bool {
    let ac: Vec<char> = a.chars().collect();
    let bc: Vec<char> = b.chars().collect();
    let min = ac.len().min(bc.len());
    if min == 0 {
        return false;
    }
    let mut same = 0usize;
    for i in 0..min {
        if ac[i] == bc[i] {
            same += 1;
        } else {
            break;
        }
    }
    // 前缀比例 ≥ 0.5（整数运算避免浮点）
    same * 2 >= min
}

/// 通用判定工具：texts 是否包含任一关键词（原 k0.a.w：完全相等的节点）。
pub fn has_any(texts: &[String], keys: &[&str]) -> bool {
    keys.iter().any(|k| texts.iter().any(|t| t == k))
}

/// texts 是否包含全部关键词。
pub fn has_all(texts: &[String], keys: &[&str]) -> bool {
    keys.iter().all(|k| texts.iter().any(|t| t == k))
}

/// texts 是否存在以 key 开头的节点（原 k0.a.t/s：starts_with 变体）。
pub fn has_prefix(texts: &[String], key: &str) -> bool {
    texts.iter().any(|t| t.starts_with(key))
}

/// texts 是否存在包含 key 的节点（原 k0.a.q）。
pub fn has_contains(texts: &[String], key: &str) -> bool {
    texts.iter().any(|t| t.contains(key))
}

/// 查找等于 key 的第一个下标（原 k0.a.x）。
pub fn index_of(texts: &[String], key: &str) -> Option<usize> {
    texts.iter().position(|t| t == key)
}

/// 金额候选上下文中的营销/参考价词：命中时不把该数字当实付金额。
pub const AMOUNT_SKIP_WORDS: &[&str] = &[
    "优惠", "立减", "满减", "抵扣", "券", "红包", "积分", "额度", "原价",
];

/// 按标签优先级取金额（实付/付款金额/支付金额/订单金额等）。
///
/// 兼容标签与金额同节点（`"实付 23.45元"` / `"实付¥23.45"` / `"实付款：23.45"`）
/// 与分离节点（`"实付"`, `"23.45元"`）。只接受合法金额文本，店铺名里的数字不会被取到。
pub fn labeled_amount(texts: &[String], labels: &[&str]) -> Option<(usize, String)> {
    for label in labels {
        for (i, raw) in texts.iter().enumerate() {
            let t = raw.trim();
            if let Some(pos) = t.find(label) {
                let rest = &t[pos + label.len()..];
                if let Some(n) = leading_amount_in(rest) {
                    return Some((i, n));
                }
            }
        }
    }
    for label in labels {
        for (i, raw) in texts.iter().enumerate() {
            let t = raw
                .trim()
                .trim_end_matches([':', '：', ' ', '\u{3000}'])
                .trim();
            if t == *label {
                if let Some(next) = texts.get(i + 1) {
                    if let Some(n) = leading_amount_in(next.trim()) {
                        return Some((i + 1, n));
                    }
                }
            }
        }
    }
    None
}

/// 从标签后的剩余文本里取紧邻的金额（忽略冒号/空白/货币符号）。
fn leading_amount_in(rest: &str) -> Option<String> {
    let s = rest.trim_start_matches([':', '：', ' ', '\u{3000}', '\t', '¥', '￥']);
    let body: String = s
        .chars()
        .take_while(|c| c.is_ascii_digit() || *c == ',' || *c == '.')
        .filter(|c| *c != ',')
        .collect();
    if body.is_empty() {
        return None;
    }
    is_amount_text(&body).then_some(body)
}

/// 详情页交易时间标签。
const DETAIL_TIME_LABELS: &[&str] = &[
    "支付时间",
    "交易时间",
    "付款时间",
    "创建时间",
    "下单时间",
    "转账时间",
];

/// 解析账单详情页的页面交易时间（UTC 毫秒）。
///
/// 支持标签与时间同节点（`"支付时间 2025-01-02 10:00:00"` / `"支付时间：..."`）
/// 或分离节点；时间格式兼容 `YYYY-MM-DD HH:MM[:SS]`、`YYYY/MM/DD` 与
/// `YYYY年M月D日 HH:MM[:SS]`。页面时间是本地墙钟，按 `utc_offset_ms` 换算成 UTC。
pub fn page_time_ms(texts: &[String], utc_offset_ms: i64) -> Option<i64> {
    for (i, raw) in texts.iter().enumerate() {
        let t = raw.trim();
        for label in DETAIL_TIME_LABELS {
            if let Some(after) = t.strip_prefix(label) {
                let starts_value = after.is_empty()
                    || after.starts_with([':', '：', ' ', '\u{3000}', '\t'])
                    || after.starts_with(|c: char| c.is_ascii_digit());
                if starts_value {
                    let rest = after.trim_start_matches([':', '：', ' ', '\u{3000}', '\t']);
                    if let Some(ms) = parse_local_datetime(rest, utc_offset_ms) {
                        return Some(ms);
                    }
                }
            }
        }
        let bare = t.trim_end_matches([':', '：', ' ', '\u{3000}', '\t']);
        if DETAIL_TIME_LABELS.contains(&bare) {
            for next in texts.iter().skip(i + 1) {
                let n = next.trim();
                if n.is_empty() {
                    continue;
                }
                if let Some(ms) = parse_local_datetime(n, utc_offset_ms) {
                    return Some(ms);
                }
                break;
            }
        }
    }
    None
}

fn parse_local_datetime(s: &str, utc_offset_ms: i64) -> Option<i64> {
    let chars: Vec<char> = s.trim().chars().collect();
    let mut i = 0usize;
    let year = i64::from(read_uint(&chars, &mut i, 4, 4)?);
    if !(1900..=2100).contains(&year) {
        return None;
    }
    let sep = *chars.get(i)?;
    i += 1;
    let (month, day) = if sep == '年' {
        let m = read_uint(&chars, &mut i, 1, 2)?;
        if chars.get(i) != Some(&'月') {
            return None;
        }
        i += 1;
        let d = read_uint(&chars, &mut i, 1, 2)?;
        if chars.get(i) != Some(&'日') {
            return None;
        }
        i += 1;
        (m, d)
    } else if sep == '-' || sep == '/' {
        let m = read_uint(&chars, &mut i, 1, 2)?;
        if chars.get(i) != Some(&sep) {
            return None;
        }
        i += 1;
        let d = read_uint(&chars, &mut i, 1, 2)?;
        (m, d)
    } else {
        return None;
    };
    if !(1..=12).contains(&month) || !(1..=31).contains(&day) {
        return None;
    }
    while matches!(
        chars.get(i),
        Some(' ') | Some('\u{3000}') | Some('\t') | Some('T')
    ) {
        i += 1;
    }
    let (mut hour, mut minute, mut second) = (0i64, 0i64, 0i64);
    if i < chars.len() {
        hour = i64::from(read_uint(&chars, &mut i, 1, 2)?);
        if chars.get(i) != Some(&':') {
            return None;
        }
        i += 1;
        minute = i64::from(read_uint(&chars, &mut i, 1, 2)?);
        if chars.get(i) == Some(&':') {
            i += 1;
            second = i64::from(read_uint(&chars, &mut i, 1, 2)?);
        }
    }
    if hour > 23 || minute > 59 || second > 59 {
        return None;
    }
    let days = days_from_civil(year, month, day);
    let local_ms = days * 86_400_000 + (hour * 3600 + minute * 60 + second) * 1000;
    Some(local_ms - utc_offset_ms)
}

fn read_uint(chars: &[char], i: &mut usize, min: usize, max: usize) -> Option<u32> {
    let start = *i;
    while *i < chars.len() && chars[*i].is_ascii_digit() && *i - start < max {
        *i += 1;
    }
    if *i - start < min {
        return None;
    }
    let mut v = 0u32;
    for c in &chars[start..*i] {
        v = v
            .checked_mul(10)?
            .checked_add((*c as u32).checked_sub(u32::from('0'))?)?;
    }
    Some(v)
}

/// 公历日期 → 1970-01-01 起的天数（Howard Hinnant civil-from-days 逆算法）。
fn days_from_civil(y: i64, m: u32, d: u32) -> i64 {
    let m_i = i64::from(m);
    let y = y - i64::from(m <= 2);
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let doy = (153 * (if m_i > 2 { m_i - 3 } else { m_i + 9 }) + 2) / 5 + i64::from(d) - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

/// 页面类型展示名（测试与日志用）。
pub fn page_kind_name(p: PageKind) -> &'static str {
    match p {
        PageKind::PaySuccess => "支付成功",
        PageKind::ReceiveSuccess => "收款成功",
        PageKind::TransferSuccess => "转账",
        PageKind::BillDetail => "账单详情",
        PageKind::Unknown => "未识别",
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)] // 测试断言允许 unwrap
    use super::*;

    #[test]
    fn amounts() {
        assert_eq!(parse_amount("1.元"), None);
        assert_eq!(parse_amount("12.3a"), None);
        assert!(is_amount_text("23.45"));
        assert!(is_amount_text("-1"));
        assert!(is_amount_text("0.05"));
        assert!(is_amount_text("−12.34"), "Unicode 负号 U+2212");
        assert!(is_amount_text("＋1.00"), "全角正号");
        assert!(!is_amount_text("12."));
        assert!(!is_amount_text("12,345"));
        assert!(!is_amount_text("hello"));
        assert!(!is_amount_text("99999999"));
        assert_eq!(parse_amount("23.45"), Some(2345));
        assert_eq!(parse_amount("23.4"), Some(2340));
        assert_eq!(parse_amount("23.456"), Some(2346)); // 四舍五入
        assert_eq!(parse_amount("-2"), Some(-200));
        assert_eq!(parse_amount("−12.34"), Some(-1234));
        assert_eq!(parse_amount("＋12.34"), Some(1234));
        assert_eq!(parse_amount("100"), Some(10000));
    }

    #[test]
    fn noise_and_own_ui() {
        assert!(is_noise_token("¥"));
        assert!(!is_noise_token("微信支付"));
        let own = vec!["小星记账".to_string(), "该账单已添加".to_string()];
        assert!(is_own_ui(&own), "旧品牌通知也应识别");
        let own_new = vec!["R星记账".to_string(), "该账单已添加".to_string()];
        assert!(is_own_ui(&own_new), "新品牌通知应识别");
        let own_en = vec!["Rstar".to_string(), "该账单已添加".to_string()];
        assert!(is_own_ui(&own_en), "英文品牌通知应识别");
        let own2 = vec!["x".into(), "支出".into(), "收入".into(), "保存".into()];
        assert!(is_own_ui(&own2));
    }

    #[test]
    fn fingerprints() {
        let t = vec![
            "支付成功".to_string(),
            "¥23.45".to_string(),
            "完成".to_string(),
        ];
        assert_eq!(fingerprint(&t), "支付成功#¥23.45#完成");
        assert!(same_page("支付成功#完成", "支付成功#返回"));
        assert!(!same_page("账单详情", "零钱提现"));
    }

    #[test]
    fn order_id_is_part_of_identity() {
        let a = vec![
            "支付成功".to_string(),
            "¥23.45".to_string(),
            "完成".to_string(),
            "交易单号".to_string(),
            "4200001234567890".to_string(),
        ];
        let b = vec![
            "支付成功".to_string(),
            "¥23.45".to_string(),
            "完成".to_string(),
            "交易单号".to_string(),
            "4200009999999999".to_string(),
        ];
        assert_eq!(find_order_id(&a).as_deref(), Some("4200001234567890"));
        assert_ne!(dedup_identity(&a), dedup_identity(&b), "单号不同必须区分");
    }

    #[test]
    fn order_id_ignores_date() {
        let t = vec![
            "交易时间".to_string(),
            "2026-12-07 12:30:00".to_string(),
            "订单金额".to_string(),
            "100".to_string(),
        ];
        assert_eq!(find_order_id(&t), None);
    }

    #[test]
    fn dedup_identity_stable_across_collection_tail() {
        let mut a: Vec<String> = (0..40).map(|i| format!("n{i}")).collect();
        let mut b = a.clone();
        b.push("尾部新增节点".to_string());
        b.push("另一个尾部节点".to_string());
        assert_eq!(dedup_identity(&a), dedup_identity(&b));
        a.push("超过上限也不影响".to_string());
        assert_eq!(dedup_identity(&a), dedup_identity(&b));
    }

    #[test]
    fn helpers() {
        let t = vec![
            "支付成功".to_string(),
            "交易方式".to_string(),
            "完成".to_string(),
        ];
        assert!(has_all(&t, &["支付成功", "完成"]));
        assert!(has_any(&t, &["交易方式", "付款方式"]));
        assert_eq!(index_of(&t, "交易方式"), Some(1));
        assert!(has_prefix(&t, "交易"));
    }

    #[test]
    fn strong_order_id_requires_explicit_label_and_length() {
        let t = |items: &[&str]| items.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        // 明确标签 + 足够长度
        assert_eq!(
            find_strong_order_id(&t(&["订单编号：12345678"])).as_deref(),
            Some("12345678")
        );
        assert_eq!(
            find_strong_order_id(&t(&["交易订单号 20261209123456789012"])).as_deref(),
            Some("20261209123456789012")
        );
        // 泛化标签/过短号码：整页去重仍用弱口径，但不得作为跨来源唯一键
        assert!(find_order_id(&t(&["单号 123456"])).is_some());
        assert_eq!(find_strong_order_id(&t(&["单号 123456"])), None);
        assert_eq!(find_strong_order_id(&t(&["订单编号 1234567"])), None);
        // 只取第一段连续数字，不把后面的“件数”拼进订单号
        assert_eq!(
            find_strong_order_id(&t(&["订单编号 123456789 共 2 件"])).as_deref(),
            Some("123456789")
        );
        // 日期形态不当单号
        assert_eq!(find_strong_order_id(&t(&["订单号 2026-12-09"])), None);
    }

    #[test]
    fn order_id_allows_label_colon_and_rejects_date() {
        let t = |items: &[&str]| items.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert_eq!(
            find_order_id(&t(&["交易单号:4200001234567890"])).as_deref(),
            Some("4200001234567890")
        );
        assert_eq!(
            find_order_id(&t(&["订单编号：12345678"])).as_deref(),
            Some("12345678")
        );
        assert_eq!(
            find_order_id(&t(&["交易单号：4200001234567890"])).as_deref(),
            Some("4200001234567890")
        );
        assert_eq!(find_order_id(&t(&["订单号 2026-12-09"])), None);
        assert_eq!(
            find_order_id(&t(&["交易时间", "2026-12-07 12:30:00"])),
            None
        );
    }

    #[test]
    fn party_labels_cover_non_direction_fields() {
        for label in [
            "收款方式",
            "付款方式",
            "支付方式",
            "交易说明",
            "商户名称",
            "商户全称",
        ] {
            assert!(is_party_label(label), "{label}");
            assert!(is_party_label(&format!("{label}：测试")), "{label}");
            assert!(is_party_label_exact(label), "{label}");
        }
        assert!(!is_party_label("汉堡王"));
    }

    #[test]
    fn page_time_parses_supported_formats() {
        // 2025-01-02 10:00:00 UTC+8 == 1_735_783_200_000 ms
        let expected = 1_735_783_200_000;
        let offset = 8 * 3_600_000;
        for texts in [
            vec!["支付时间", "2025-01-02 10:00:00"],
            vec!["支付时间：2025-01-02 10:00:00"],
            vec!["支付时间 2025-01-02 10:00:00"],
            vec!["交易时间", "2025/01/02 10:00"],
            vec!["创建时间", "2025年1月2日 10:00:00"],
            vec!["付款时间", "2025-01-02 10:00:00"],
            vec!["下单时间", "2025-01-02 10:00:00"],
            vec!["转账时间", "2025年1月2日 10:00:00"],
        ] {
            let texts: Vec<String> = texts.iter().map(|s| s.to_string()).collect();
            assert_eq!(page_time_ms(&texts, offset), Some(expected), "{texts:?}");
        }
        assert_eq!(
            page_time_ms(&["支付时间".into(), "无时间".into()], offset),
            None
        );
    }
}
