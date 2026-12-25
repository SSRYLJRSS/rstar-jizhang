//! 其它 App 规则（移植自原 App `a4/f.java`，见 docs/research/app-autoparser.md §4）。
//!
//! 覆盖：拼多多 / 数字人民币 / 云闪付 / 美团系 / 京东系 / 抖音系 / 淘宝天猫。
//! 页面识别 = f.java 静态方法 A~L/H/J/K/x/y/z；解析体 = f.N/O/P/Q/M-case3/M-default/S。
//! 与 alipay/wechat 模块一致：各解析体不解析时间字段；详情页「支付时间/交易时间/创建时间」
//! 由 lib.rs 统一解析为草稿 occurred_at，无页面时间时退回调用方传入的当前时间。
//! 淘宝在原版是跨事件两阶段状态机（K 页预存文本/金额 → J 页解析预存文本），
//! 本引擎为无状态纯函数，改为「仅强终态（支付成功/付款成功）当屏即解析」（见 parse_taobao 注释）。
//! jadx 反编译不完整、经 smali（apk/patch-src/smali/a4/f.smali，只读）核对的段落：
//! f.i 抖音噪声覆写、f.P 美团尾部/方式分支、f.Q 数币详情分支序、f.O 京东支付金额门控、
//! f.M 云闪付详情分支序与混排节点拆分（详见各函数注释）。

use super::common::{has_all, has_any, has_contains, has_prefix, is_noise_token};
use crate::PageKind;
use rstar_core::BillKind;

pub const PKG_PDD: &str = "com.xunmeng.pinduoduo";
pub const PKG_DCEP: &str = "cn.gov.pbc.dcep";
pub const PKG_UNIONPAY: &str = "com.unionpay";
pub const PKG_JD: &str = "com.jingdong.app.mall";
pub const PKG_JD_WMAI: &str = "com.jd.waimai";
pub const PKG_JD_JR: &str = "com.jd.jrapp";
pub const PKG_TAOBAO: &str = "com.taobao.taobao";
pub const PKG_TMALL: &str = "com.tmall.wireless";
/// 抖音系包名前缀（f.G/f.x 用 startsWith，覆盖 aweme/aweme.lite/live/livelite/lifeservices）。
pub const DOUYIN_PKG_PREFIX: &str = "com.ss.android.ugc";

/// 美团系包名（f.D）。
pub const MEITUAN_PACKAGES: &[&str] = &[
    "com.sankuai.meituan.takeoutnew",
    "com.sankuai.meituan",
    "com.dianping.v1",
    "com.sankuai.youxuan",
];

/// 京东系包名（f.y；f.F 支付页不含京东金融 com.jd.jrapp）。
pub const JD_PACKAGES: &[&str] = &[PKG_JD, PKG_JD_WMAI, PKG_JD_JR];

/// 解析目标（原 `new a4.f(n)` 的实例分发 + M(texts, typ) 的 typ）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Target {
    /// 抖音支付页（f.N typ=1）
    DouyinPay,
    /// 抖音账单详情（f.N typ=0）
    DouyinDetail,
    /// 京东支付页（f.O typ=1）
    JdPay,
    /// 京东账单详情（f.O typ=0）
    JdDetail,
    /// 美团（f.P；支付成功页分支在解析体首段，其后走账单详情分支）
    Meituan,
    /// 拼多多（f.M case 3）
    Pdd,
    /// 数字人民币支付页（f.Q typ=1）
    DcepPay,
    /// 数字人民币账单详情（f.Q typ=0）
    DcepDetail,
    /// 淘宝/天猫（f.S + f.T 预存；需包名区分天猫）
    Taobao,
    /// 云闪付支付页（f.M default typ=1）
    UnionPayPay,
    /// 云闪付账单详情（f.M default typ=0）
    UnionPayDetail,
}

/// 解析体产出（原 ParserModel + DetailEntity 的引擎侧投影）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OtherParsed {
    /// 金额（分；已取绝对值并四舍五入到分；None=未取到 → 解析失败）
    pub amount_cents: Option<i64>,
    /// 账单方向（原 detailType：0 支出 / 1 收入 / 2 转账）
    pub kind: BillKind,
    /// 支付账户名
    pub account: Option<String>,
    /// 对方账户名（转账目标，原 account2）
    pub account2: Option<String>,
    /// 备注/对方名（原 DetailEntity.remark）
    pub remark: Option<String>,
    /// 商户名（原 ParserModel.shop）
    pub shop: Option<String>,
    /// 优惠金额（分，原 preferentialAmount；引擎草稿暂无对应字段，仅透出）
    pub preferential_cents: i64,
    /// 手续费（分，原 handlingFee；正=收费，负=优惠抵扣；仅透出）
    pub handling_fee_cents: i64,
}

impl OtherParsed {
    fn new(kind: BillKind) -> Self {
        Self {
            amount_cents: None,
            kind,
            account: None,
            account2: None,
            remark: None,
            shop: None,
            preferential_cents: 0,
            handling_fee_cents: 0,
        }
    }
}

/// 本模块负责的包名（lib.rs 分发用）。
pub fn is_other_package(pkg: &str) -> bool {
    pkg == PKG_PDD
        || pkg == PKG_DCEP
        || pkg == PKG_UNIONPAY
        || JD_PACKAGES.contains(&pkg)
        || pkg == PKG_TAOBAO
        || pkg == PKG_TMALL
        || MEITUAN_PACKAGES.contains(&pkg)
        || pkg.starts_with(DOUYIN_PKG_PREFIX)
}

/// 页面分类（b4/c.java 状态机的无状态投影，包内先后顺序与原判一致）。
pub fn classify(pkg: &str, activity: &str, texts: &[String]) -> Option<(PageKind, Target)> {
    // 失败/待支付/退款：一律不产出草稿（退款交给用户自行处理）。
    if super::common::has_payment_failed(texts) || super::common::is_refund_marker(texts) {
        return None;
    }
    if pkg == PKG_UNIONPAY {
        // 原 b4/c：云闪付支付界面(4) 先于 云闪付账单详情(5)
        if is_unionpay_pay(activity, texts) {
            return Some((PageKind::PaySuccess, Target::UnionPayPay));
        }
        if is_unionpay_detail(texts) {
            return Some((PageKind::BillDetail, Target::UnionPayDetail));
        }
        return None;
    }
    if MEITUAN_PACKAGES.contains(&pkg) && is_meituan_page(pkg, texts) {
        return Some((PageKind::BillDetail, Target::Meituan));
    }
    if JD_PACKAGES.contains(&pkg) {
        // 原 b4/c：京东账单详情(8) 先于 京东支付界面(9)
        if is_jd_detail(pkg, texts) {
            return Some((PageKind::BillDetail, Target::JdDetail));
        }
        if is_jd_pay(pkg, activity, texts) {
            return Some((PageKind::PaySuccess, Target::JdPay));
        }
        return None;
    }
    if pkg.starts_with(DOUYIN_PKG_PREFIX) {
        // 原 b4/c：抖音支付界面(15) 先于 抖音账单详情(14)
        if is_douyin_pay(texts) {
            return Some((PageKind::PaySuccess, Target::DouyinPay));
        }
        if is_douyin_detail(pkg, texts) {
            return Some((PageKind::BillDetail, Target::DouyinDetail));
        }
        return None;
    }
    if pkg == PKG_DCEP {
        // 原 b4/c：数币支付界面(17) 先于 数币账单详情(18)
        if is_dcep_pay(texts) {
            return Some((PageKind::PaySuccess, Target::DcepPay));
        }
        if is_dcep_detail(texts) {
            return Some((PageKind::BillDetail, Target::DcepDetail));
        }
        return None;
    }
    if pkg == PKG_PDD && is_pdd_page(texts) {
        return Some((PageKind::BillDetail, Target::Pdd));
    }
    if (pkg == PKG_TAOBAO || pkg == PKG_TMALL) && is_taobao_pay(texts) {
        return Some((PageKind::PaySuccess, Target::Taobao));
    }
    None
}

/// 解析体分发（原 f.M / f.S）。
pub fn parse(target: Target, pkg: &str, texts: &[String]) -> Option<OtherParsed> {
    match target {
        Target::DouyinPay => parse_douyin_pay(texts),
        Target::DouyinDetail => parse_douyin_detail(texts),
        Target::JdPay => parse_jd_pay(texts),
        Target::JdDetail => parse_jd_detail(texts),
        Target::Meituan => parse_meituan(texts),
        Target::Pdd => parse_pdd(texts),
        Target::DcepPay => parse_dcep(texts, 1),
        Target::DcepDetail => parse_dcep(texts, 0),
        Target::Taobao => parse_taobao_body(pkg, texts),
        Target::UnionPayPay => parse_unionpay_pay(texts),
        Target::UnionPayDetail => parse_unionpay_detail(texts),
    }
}

// ---------------------------------------------------------------------------
// 入口规则（f.java 静态方法）
// ---------------------------------------------------------------------------

/// f.A：拼多多账单详情/充值成功/提现发起成功。
pub fn is_pdd_page(texts: &[String]) -> bool {
    has_any(texts, &["账单详情", "充值成功", "提现发起成功"])
}

/// f.B：数字人民币「交易详情」。
pub fn is_dcep_detail(texts: &[String]) -> bool {
    has_all(texts, &["交易详情"])
}

/// f.I：数字人民币支付页（≥3 节点、无整节点「对此订单有疑问」、含成功标志）。
pub fn is_dcep_pay(texts: &[String]) -> bool {
    if texts.len() < 3 || has_all(texts, &["对此订单有疑问"]) {
        return false;
    }
    has_any(texts, &["转钱成功", "存银行成功", "充钱包成功"])
}

/// f.C：云闪付账单详情族。
pub fn is_unionpay_detail(texts: &[String]) -> bool {
    if has_any(
        texts,
        &[
            "订单详情",
            "交易详情",
            "账单详情",
            "云闪付交易详情",
            "银联交易详情",
        ],
    ) {
        return true;
    }
    if has_all(texts, &["当前状态"]) && has_contains(texts, "金额") && has_contains(texts, "时间")
    {
        return true;
    }
    if has_all(texts, &["卡号"])
        && has_contains(texts, "交易时间")
        && has_contains(texts, "交易类别")
    {
        return true;
    }
    if has_all(texts, &["商户名称", "卡号", "时间"]) {
        return true;
    }
    has_all(texts, &["转出成功", "创建时间"])
}

/// f.H：云闪付扫码/付款页。
pub fn is_unionpay_pay(activity: &str, texts: &[String]) -> bool {
    if activity == "com.unionpay.activity.payment.UPActivityScan"
        || activity == "com.unionpay.activity.payment.UPActivityPaymentQrCodeOut"
    {
        return true;
    }
    if has_all(texts, &["支付成功", "付款方式"]) {
        return true;
    }
    has_all(texts, &["订单信息", "付款方式"]) && has_contains(texts, "¥")
}

/// f.D + f.z：美团系页面（账单详情/交易详情/交易类型+单号+时间/支付成功…）。
pub fn is_meituan_page(pkg: &str, texts: &[String]) -> bool {
    if !MEITUAN_PACKAGES.contains(&pkg) || texts.len() < 3 {
        return false;
    }
    if texts[0] == "美团钱包" || has_contains(texts, "钱包小秘书") {
        return false;
    }
    if has_any(texts, &["账单详情", "交易详情"]) {
        return true;
    }
    if has_all(texts, &["交易类型"]) && has_contains(texts, "单号") && has_contains(texts, "时间")
    {
        return true;
    }
    if (has_contains(texts, "支付成功") || has_contains(texts, "交易成功"))
        && !has_any(texts, &["订单跟踪", "消费详情", "还款详情"])
    {
        return true;
    }
    (has_all(texts, &["支付方式", "交易成功"])
        && has_contains(texts, "单号")
        && has_contains(texts, "时间"))
        || has_all(texts, &["还款成功"])
}

/// f.y：京东账单详情（含京东金融 com.jd.jrapp）。
pub fn is_jd_detail(pkg: &str, texts: &[String]) -> bool {
    if !JD_PACKAGES.contains(&pkg) {
        return false;
    }
    if has_all(texts, &["账单详情"]) {
        return true;
    }
    // k0.a.D = 不存在整节点：这些词须以更长节点形式出现
    let no_exact = |k: &str| !has_all(texts, &[k]);
    ((has_all(texts, &["创建时间"]) && has_all(texts, &["订单编号"]))
        || has_contains(texts, "对此订单有疑问")
        || has_contains(texts, "对此账单有疑问"))
        && no_exact("订单详情")
        && no_exact("实付款：")
        && no_exact("实付款")
        && no_exact("应付款：")
        && no_exact("应付款")
}

/// f.F：京东支付收银台完成页（不含京东金融）。
pub fn is_jd_pay(pkg: &str, activity: &str, texts: &[String]) -> bool {
    if pkg != PKG_JD && pkg != PKG_JD_WMAI {
        return false;
    }
    if texts.len() < 3 || !has_all(texts, &["查看订单"]) || has_all(texts, &["订单编号"]) {
        return false;
    }
    activity == "com.jd.lib.cashier.complete.view.CashierCompleteActivity"
        || activity
            == "com.jingdong.app.mall.bundle.cashierfinish.view.CashierUserContentCompleteActivity"
        || has_contains(texts, "付款成功")
        || has_contains(texts, "支付成功")
        || has_contains(texts, "下单成功")
}

/// f.G：抖音支付成功页。
pub fn is_douyin_pay(texts: &[String]) -> bool {
    texts.len() >= 3
        && has_contains(texts, "¥")
        && (has_all(texts, &["支付成功"]) || has_all(texts, &["购买成功"]))
        && has_any(texts, &["完成", "返回商户", "返回"])
}

/// f.L：抖音月付/退款详情族。
pub fn is_douyin_yuefu(texts: &[String]) -> bool {
    has_all(texts, &["还款详情", "抖音月付"])
        || (has_all(texts, &["商品详情", "处理进度"]))
        || (has_all(texts, &["退款详情", "退款时间"]))
}

/// f.x：抖音账单详情族（消费/赔付/月付/充值详情…）。
pub fn is_douyin_detail(pkg: &str, texts: &[String]) -> bool {
    if !pkg.starts_with(DOUYIN_PKG_PREFIX) {
        return false;
    }
    if has_any(texts, &["消费详情", "赔付详情", "账单详情"])
        || is_douyin_yuefu(texts)
        || has_prefix(texts, "对账单有疑问")
        || has_all(texts, &["申请电子交易凭证"])
    {
        return true;
    }
    has_all(texts, &["充值详情"]) && !has_contains(texts, "收益兑换")
}

/// f.J 强终态：支付成功+查看订单/返回首页；或首节点为金额且含 付款成功/正在付款。
fn is_taobao_pay_strong(texts: &[String]) -> bool {
    if has_all(texts, &["支付成功"]) && has_any(texts, &["查看订单", "返回首页"]) {
        return true;
    }
    let amount_first = texts
        .first()
        .map(|t| t.contains('.') || t == "¥")
        .unwrap_or(false);
    amount_first
        && (has_all(texts, &["支付宝账号"]) || has_all(texts, &["云闪付"]))
        && has_any(texts, &["付款成功", "正在付款..."])
}

/// 淘宝/天猫页面命中：只认强终态（支付成功/付款成功），确认页/密码框/校验中
/// 等未完成页不产出草稿。
pub fn is_taobao_pay(texts: &[String]) -> bool {
    is_taobao_pay_strong(texts)
}

/// f.T：「合计:」/「需付款」节点的下一节点预存金额（无状态版：返回候选金额文本）。
pub fn taobao_prestore(texts: &[String]) -> Option<String> {
    for key in ["合计:", "需付款"] {
        if let Some(i) = texts.iter().position(|t| t.contains(key)) {
            if let Some(next) = texts.get(i + 1) {
                if let Some(n) = extract_number(next) {
                    if super::common::is_amount_text(&n) {
                        return Some(n);
                    }
                }
            }
        }
    }
    None
}

// ---------------------------------------------------------------------------
// 公共小工具（q2.d / a4.f.u / a4.f.v / a4.f.w / a4.f.i）
// ---------------------------------------------------------------------------

/// 金额文本 → 分（正数）。原 e.t 校验 + q2.d.A(|C(str)|) 舍入。
fn to_cents(s: &str) -> Option<i64> {
    if super::common::is_amount_text(s) {
        super::common::parse_amount(s).map(|v| v.abs())
    } else {
        None
    }
}

/// 原 q2.d.i：优先取首个「数字.数字」小数串，否则取首个整数串。
pub fn extract_number(s: &str) -> Option<String> {
    if s.is_empty() {
        return None;
    }
    let cleaned = s.replace(',', "");
    let chars: Vec<char> = cleaned.chars().collect();
    // 首选 \d+\.\d+（Java regex find 语义：首个匹配位置）
    let mut i = 0;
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
    // 兜底扫描：数字累积；'.' 只在已有数字且未出现过时保留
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
    if out.is_empty() {
        None
    } else {
        Some(out)
    }
}

/// 节点小数点尾部长度（".45" = 3，用于「x.yy 两位小数」节点判定）。
fn dot_tail_len(s: &str) -> usize {
    match s.find('.') {
        Some(ix) => s[ix..].chars().count(),
        None => 0,
    }
}

/// 原 f.u：取文本尾部数字（`\d+(\.\d{1,2})?$`，find 语义）。
pub fn trailing_number(s: &str) -> Option<String> {
    let ch: Vec<char> = s.trim().chars().collect();
    let n = ch.len();
    if n == 0 {
        return None;
    }
    // 尝试尾部 \.\d{1,2}
    let mut int_end = n;
    let mut frac = String::new();
    if n >= 3 && ch[n - 3] == '.' && ch[n - 2].is_ascii_digit() && ch[n - 1].is_ascii_digit() {
        frac = format!(".{}{}", ch[n - 2], ch[n - 1]);
        int_end = n - 3;
    } else if n >= 2 && ch[n - 2] == '.' && ch[n - 1].is_ascii_digit() {
        frac = format!(".{}", ch[n - 1]);
        int_end = n - 2;
    }
    let mut start = int_end;
    while start > 0 && ch[start - 1].is_ascii_digit() {
        start -= 1;
    }
    if start == int_end {
        return None; // 整数部分为空
    }
    let int_part: String = ch[start..int_end].iter().collect();
    Some(format!("{int_part}{frac}"))
}

/// 原 f.v：抖音账户名清洗（去「抖音支付 (…)」包装、￥后缀、「查看」前缀）。
pub fn douyin_clean_account(s: &str) -> Option<String> {
    if s.is_empty() || s.starts_with("查看") {
        return None;
    }
    let mut s = s.to_string();
    if let Some(ix) = s.find('￥') {
        s = s[..ix].trim().to_string();
    }
    let ch: Vec<char> = s.chars().collect();
    // 原 f.f(1,6,str)/f.f(1,5,str)：去掉「抖音支付 (」/「抖音支付(」前缀与最后一个「)」
    if s.starts_with("抖音支付 (") && s.ends_with(')') && ch.len() > 7 {
        return Some(ch[6..ch.len() - 1].iter().collect());
    }
    if s.starts_with("抖音支付(") && s.ends_with(')') && ch.len() > 6 {
        return Some(ch[5..ch.len() - 1].iter().collect());
    }
    if let Some(rest) = s.strip_prefix("抖音支付-") {
        return Some(rest.to_string());
    }
    Some(s.replace("抖音支付", ""))
}

/// 原 f.w：数币钱包名清洗（截「-」前段、去空格）。
pub fn dcep_clean_wallet(s: &str) -> String {
    match s.find('-') {
        Some(ix) => s[..ix].replace(' ', ""),
        None => s.replace(' ', ""),
    }
}

/// 原 a4.f.i 覆写（case 0，smali 核对）：抖音侧额外噪声词。
fn douyin_noise(s: &str) -> bool {
    is_noise_token(s)
        || s == "查看月付账单"
        || s == "联系商家"
        || s == "申请电子回单"
        || s == "申请电子交易凭证"
}

// ---------------------------------------------------------------------------
// 拼多多（f.M case 3）
// ---------------------------------------------------------------------------

/// 拼多多「支付方式/充值方式/退款至」下一节点：整段名称或「名称：¥金额」多账户格式。
/// 返回 (账户名, 是否多账户分摊)。一笔草稿只能挂一个账户，多账户时调用方应放弃账户。
fn pdd_split_pay(texts: &[String], i: usize) -> (Option<String>, bool) {
    let Some(s) = texts.get(i + 1) else {
        return (None, false);
    };
    if s.contains('：') {
        let rows: Vec<&str> = if s.contains('\n') {
            s.split('\n').collect()
        } else if texts.get(i + 2).map(|n| n.contains('：')).unwrap_or(false) {
            vec![s.as_str(), texts[i + 2].as_str()]
        } else {
            Vec::new()
        };
        let ok = rows.len() == 2
            && rows.iter().all(|r| match r.split('：').nth(1) {
                Some(v) => {
                    v.starts_with('¥')
                        && extract_number(v)
                            .map(|n| super::common::is_amount_text(&n))
                            .unwrap_or(false)
                }
                None => false,
            });
        if ok {
            return (None, true);
        }
    }
    (Some(s.clone()), false)
}

/// 拼多多解析体（f.M case 3；原版恒 typ=0，账单详情页）。
pub fn parse_pdd(texts: &[String]) -> Option<OtherParsed> {
    let gate = (has_contains(texts, "时间") && has_contains(texts, "单号"))
        || has_any(texts, &["提现金额", "充值金额"]);
    if !gate {
        return None;
    }
    let mut p = OtherParsed::new(BillKind::Expense);
    let mut found = false;
    for i in 0..texts.len() {
        let node = texts[i].clone();
        let has_next = i + 1 < texts.len();
        // 金额节点：小数部分恰两位（原 substring(indexOf('.')).length()==3）；
        // 原实现读 i-1 无越界保护，此处 i>0 才取（防御性收窄）
        if !found && node.contains('.') && dot_tail_len(&node) == 3 {
            let stripped: String = node.replace(['+', '-', ','], "");
            if let Some(c) = to_cents(&stripped) {
                p.amount_cents = Some(c);
                found = true;
                if node.contains('+') {
                    p.kind = BillKind::Income;
                    p.account = Some("多多钱包".into());
                }
                if i > 0 {
                    let prev = texts[i - 1].clone();
                    if prev == "余额提现" {
                        p.kind = BillKind::Transfer;
                        p.account = Some("多多钱包".into());
                        p.remark = Some("拼多多余额提现".into());
                    } else {
                        p.remark = Some(prev.clone());
                        if prev == "余额充值" {
                            p.kind = BillKind::Transfer;
                            p.account2 = Some("多多钱包".into());
                            p.remark = Some("拼多多余额充值".into());
                        }
                    }
                }
            }
        }
        if (node == "商品详情" || node == "关联商品" || node == "退款商品") && has_next
        {
            let next = texts[i + 1].clone();
            p.remark = Some(match p.remark.take() {
                Some(r) => format!("{r}-{next}"),
                None => next,
            });
        } else if node == "支付时间" {
            // 时间字段（原 e.f(next)）：解析体不解析
        } else if node == "支付方式" && has_next {
            let (acc, multi) = pdd_split_pay(texts, i);
            if !multi {
                p.account = acc;
            }
        } else if node == "提现至" && has_next {
            p.account2 = Some(texts[i + 1].clone());
        } else if node == "充值金额" && has_next {
            let s = texts[i + 1].replace('¥', "");
            if let Some(c) = to_cents(&s) {
                p.amount_cents = Some(c);
                found = true;
                p.kind = BillKind::Transfer;
                p.account2 = Some("多多钱包".into());
                p.remark = Some("拼多多余额充值".into());
            }
        } else if node == "提现金额" && has_next {
            let s = texts[i + 1].replace('¥', "");
            if let Some(c) = to_cents(&s) {
                p.amount_cents = Some(c);
                found = true;
                p.kind = BillKind::Transfer;
                p.account = Some("多多钱包".into());
                p.remark = Some("拼多多余额提现".into());
            }
        } else if node == "充值方式" && has_next {
            let (acc, multi) = pdd_split_pay(texts, i);
            if !multi {
                p.account = acc;
            }
        } else if node == "退款至" && has_next {
            let (acc, multi) = pdd_split_pay(texts, i);
            if !multi {
                p.account = acc;
            }
            p.remark = Some(match p.remark.take() {
                Some(r) => format!("退款-{r}"),
                None => "退款".into(),
            });
        } else if node == "原金额" && has_next && found && p.kind == BillKind::Expense {
            let s = texts[i + 1].replace('¥', "");
            if let Some(c) = to_cents(&s) {
                if let Some(a) = p.amount_cents {
                    p.preferential_cents = c - a; // 原 preferential = A(B(str) - h())，不取正
                }
            }
        }
    }
    if !found {
        return None; // 原 f37a：无金额即解析失败
    }
    if p.account.as_deref() == Some("多多钱包余额") {
        p.account = Some("多多钱包".into());
    }
    p.shop = p.remark.clone();
    Some(p)
}

// ---------------------------------------------------------------------------
// 数字人民币（f.Q）
// ---------------------------------------------------------------------------

/// 数币解析体（f.Q；typ=1 支付页 / typ=0 账单详情）。
pub fn parse_dcep(texts: &[String], typ: u8) -> Option<OtherParsed> {
    let mut p = OtherParsed::new(BillKind::Expense);
    let mut found = false;
    if typ == 1 {
        for (i, t) in texts.iter().enumerate() {
            let node = t.as_str();
            if node == "转钱成功" {
                if i + 2 < texts.len() {
                    if let Some(c) = to_cents(&texts[i + 2]) {
                        p.amount_cents = Some(c);
                        found = true;
                        if i + 3 < texts.len() {
                            p.remark = Some(texts[i + 3].clone());
                        }
                        p.account = Some("数字人民币".into());
                    }
                }
            } else if node == "存银行成功" {
                if i + 2 < texts.len() {
                    if let Some(c) = to_cents(&texts[i + 2]) {
                        p.amount_cents = Some(c);
                        found = true;
                        p.kind = BillKind::Transfer;
                        if i + 3 < texts.len() {
                            let s = texts[i + 3].clone();
                            p.remark = Some(s.clone());
                            p.account = Some("数字人民币".into());
                            p.account2 = Some(s.replace("存钱到 ", ""));
                        }
                        p.shop = Some("存银行".into());
                    }
                }
            } else if node == "充钱包成功" {
                if i + 2 < texts.len() {
                    if let Some(c) = to_cents(&texts[i + 2]) {
                        p.amount_cents = Some(c);
                        found = true;
                        p.kind = BillKind::Transfer;
                        if i + 3 < texts.len() {
                            p.account2 = Some("数字人民币".into());
                        }
                        p.shop = Some("充钱包".into());
                    }
                }
            } else if node == "充钱到" && i + 1 < texts.len() {
                let s = texts[i + 1].clone();
                p.account2 = Some(s.clone());
                p.remark = Some(format!("充钱到 {s}"));
            }
        }
        if !found {
            return None;
        }
        if p.shop.is_none() {
            p.shop = p.remark.clone();
        }
        return Some(p);
    }
    // typ == 0：账单详情（分支序经 smali 核对）
    for i in 0..texts.len() {
        let node = texts[i].clone();
        let has_next = i + 1 < texts.len();
        if (node.starts_with("支出") || node.starts_with("收入")) && node.ends_with("元") {
            let cleaned = node.replace('点', ".").replace(' ', "");
            if let Some(n) = extract_number(&cleaned) {
                if let Some(c) = to_cents(&n) {
                    p.amount_cents = Some(c);
                    found = true;
                    let mut shop = if i > 0 {
                        texts[i - 1].clone()
                    } else {
                        String::new()
                    };
                    if shop.starts_with("未实名") && i > 2 {
                        shop = texts[i - 2].clone();
                    }
                    p.shop = Some(shop.clone());
                    p.remark = Some(shop);
                    if node.starts_with("收入") {
                        p.kind = BillKind::Income;
                    }
                    if let Some(sh) = p.shop.clone() {
                        if sh.starts_with("充钱包") {
                            p.kind = BillKind::Transfer;
                            p.account = Some(dcep_clean_wallet(sh.replace("充钱包-", "").as_str()));
                            p.account2 = Some("数字人民币".into());
                            p.shop = Some("充钱包".into());
                        } else if sh.starts_with("存银行") {
                            p.kind = BillKind::Transfer;
                            p.account = Some("数字人民币".into());
                            p.account2 =
                                Some(dcep_clean_wallet(sh.replace("存银行-", "").as_str()));
                            p.shop = Some("存银行".into());
                        }
                    }
                }
            }
        } else if node.starts_with("交易时间") {
            // 时间字段：整节点「交易时间」时值在下一节点，否则内联（解析体均不解析）
        } else if node.starts_with("付款钱包") {
            if node == "付款钱包" && has_next {
                p.account = Some(dcep_clean_wallet(&texts[i + 1]));
            } else {
                p.account = Some(dcep_clean_wallet(node.replace("付款钱包 ", "").as_str()));
            }
        } else if node.starts_with("收款钱包") {
            if node == "收款钱包" && has_next {
                p.account2 = Some(dcep_clean_wallet(&texts[i + 1]));
            } else {
                p.account2 = Some(dcep_clean_wallet(node.replace("收款钱包 ", "").as_str()));
            }
        } else if p.account.is_none() && node.starts_with("付款方式") {
            if node == "付款方式" && has_next {
                p.account = Some(dcep_clean_wallet(&texts[i + 1]));
            } else {
                p.account = Some(dcep_clean_wallet(node.replace("付款方式 ", "").as_str()));
            }
        } else if p.account2.is_none() && node.starts_with("收款方式") {
            if node == "收款方式" && has_next {
                p.account2 = Some(dcep_clean_wallet(&texts[i + 1]));
            } else {
                p.account2 = Some(dcep_clean_wallet(node.replace("收款方式 ", "").as_str()));
            }
        } else if node.starts_with("退款去向") {
            if node == "退款去向" && has_next {
                p.account2 = Some(dcep_clean_wallet(&texts[i + 1]));
            } else {
                p.account2 = Some(node.replace("退款去向 ", ""));
            }
            if let Some(a) = p.account2.as_ref() {
                if a.ends_with("元") {
                    if let Some(sp) = a.find(' ') {
                        p.account2 = Some(a[..sp].to_string());
                    }
                }
            }
        } else if node.starts_with("转钱附言") {
            // 原实现：remark ??= 去前缀；否则 remark += "-" + replace("转钱附言 ","-")
            //（后者对「转钱附言 x」得到「-x」，拼出「remark--x」，原样保留该行为）
            let stripped = node.replace("转钱附言 ", "");
            if p.remark.is_none() {
                p.remark = Some(stripped);
            } else {
                let r = p.remark.clone().unwrap_or_default();
                p.remark = Some(format!("{r}-{}", stripped.replace("转钱附言 ", "-")));
            }
        } else if node.starts_with("优惠")
            && node.ends_with("元")
            && found
            && p.kind == BillKind::Expense
        {
            if let Some(n) = extract_number(&node) {
                if let Some(c) = to_cents(&n) {
                    p.preferential_cents = c;
                }
            }
        } else if node == "商品" && has_next {
            let next = texts[i + 1].clone();
            p.remark = Some(match p.remark.take() {
                Some(r) => format!("{r}-{next}"),
                None => next,
            });
        }
    }
    if !found {
        return None;
    }
    if p.shop.is_none() {
        p.shop = p.remark.clone();
    }
    Some(p)
}

// ---------------------------------------------------------------------------
// 云闪付（f.M default）
// ---------------------------------------------------------------------------

/// 云闪付支付页解析体（f.M default typ=1）。
pub fn parse_unionpay_pay(texts: &[String]) -> Option<OtherParsed> {
    let mut p = OtherParsed::new(BillKind::Expense);
    let mut found = false;
    let mut i = 0;
    while i < texts.len() {
        let node = texts[i].clone();
        let has_next = i + 1 < texts.len();
        if !found && node.contains('¥') {
            let s = node.replace('¥', "");
            if let Some(c) = to_cents(&s) {
                p.amount_cents = Some(c);
                found = true;
                // 原 i18 = i-1 > 0（严格大于）：remark 取金额上一节点
                if i >= 2 && texts[i - 1] != "支付成功" {
                    p.remark = Some(texts[i - 1].clone());
                }
            }
        } else if node == "订单信息" && has_next {
            p.remark = Some(texts[i + 1].clone());
            i += 1;
        } else if node == "付款方式" && has_next {
            let mut acc = texts[i + 1].clone();
            let mut appended = false;
            if let Some(t2) = texts.get(i + 2) {
                if t2.ends_with(']') {
                    acc.push_str(t2);
                    appended = true;
                } else if let Some(t3) = texts.get(i + 3) {
                    if t3.ends_with(']') {
                        // 原实现：account += list[i+2] + list[i+3]
                        acc.push_str(t2);
                        acc.push_str(t3);
                        appended = true;
                    }
                }
            }
            p.account = Some(acc);
            if !appended {
                i += 1; // 原 i17 = i19：未拼接时跳过方式值节点
            }
        } else if found
            && node.starts_with("-¥")
            && p.kind == BillKind::Expense
            && p.preferential_cents == 0
        {
            if let Some(c) = to_cents(node.replace("-¥", "").as_str()) {
                p.preferential_cents = c;
            }
        } else if found && node == "原价" && i + 1 < texts.len() && p.preferential_cents == 0 {
            let s = texts[i + 1].replace('¥', "");
            if let Some(c) = to_cents(&s) {
                if let Some(a) = p.amount_cents {
                    if c > a {
                        p.preferential_cents = c - a;
                    }
                }
            }
        }
        i += 1;
    }
    if !found {
        return None;
    }
    p.shop = p.remark.clone();
    Some(p)
}

/// 取「¥」后的文本（优惠金额候选）。
///
/// 注意 `¥` 是 U+00A5（UTF-8 两字节），不能用 `ix + 1` 按字节切片（会落在字符中间 panic）。
fn after_yuan(s: &str) -> String {
    s.split_once('¥')
        .map(|(_, after)| after.to_string())
        .unwrap_or_default()
}

/// 云闪付账单详情解析体（f.M default typ=0；分支序经 smali 核对）。
pub fn parse_unionpay_detail(texts: &[String]) -> Option<OtherParsed> {
    if !has_contains(texts, "时间") {
        return None; // 原 M default typ0 门控：q("时间")
    }
    // 从「云闪付交易详情/账单详情/交易详情」整节点起截取（须非首节点）
    let mut start = None;
    for key in ["云闪付交易详情", "账单详情", "交易详情"] {
        if let Some(ix) = texts.iter().position(|t| t == key) {
            if ix > 0 {
                start = Some(ix);
                break;
            }
        }
    }
    let sub: &[String] = match start {
        Some(ix) => &texts[ix..],
        None => texts,
    };
    let mut p = OtherParsed::new(BillKind::Expense);
    let mut found = false;
    let mut paid_peer: Option<String> = None; // 原 str26（收款方值，用于「付款方」同值判转）
    let mut i = 0;
    while i < sub.len() {
        let node = sub[i].clone();
        let has_next = i + 1 < sub.len();
        // 1) 标题节点：金额在 i+2
        if node == "账单详情" || node == "云闪付交易详情" {
            if i + 2 < sub.len() && sub[i + 2].contains('.') {
                // 原 replace("¥","")/replace("-","")/replace("+","")/replace(",","") 链
                let s = sub[i + 2].replace(['¥', '-', '+', ','], "");
                if let Some(c) = to_cents(&s) {
                    p.amount_cents = Some(c);
                    found = true;
                    let r = sub[i + 1].clone();
                    if r.starts_with("还款") || r.starts_with("转账") || r.starts_with("收到转账")
                    {
                        p.kind = BillKind::Transfer;
                        p.remark = Some(r);
                    } else {
                        if r == "转给本人" {
                            p.kind = BillKind::Transfer;
                            p.remark = Some("云闪付转账".into());
                        } else {
                            if sub[i + 2].starts_with('+') {
                                p.kind = BillKind::Income;
                            }
                            p.remark = Some(r);
                        }
                    }
                    i += 3;
                    continue;
                }
            }
        } else if node == "优惠信息" && i + 2 < sub.len() {
            // 优惠金额：优先 i+2，回退 i+1（jadx 乱序段，语义按 smali 常量序重建）
            let cand = if sub[i + 2].contains('¥') {
                Some(after_yuan(&sub[i + 2]))
            } else if sub[i + 1].contains('¥') {
                Some(after_yuan(&sub[i + 1]))
            } else {
                None
            };
            if let Some(s) = cand {
                if let Some(c) = to_cents(&s) {
                    p.preferential_cents = c;
                }
            }
        } else if (node == "支出金额" || node == "订单金额" || node == "实付金额（元）") && has_next
        {
            let s = sub[i + 1].replace("元", "");
            if let Some(c) = to_cents(&s) {
                p.amount_cents = Some(c);
                found = true;
            }
        } else if (node == "收入金额" || node == "实收金额（元）") && has_next {
            let s = sub[i + 1].replace("元", "");
            if let Some(c) = to_cents(&s) {
                p.amount_cents = Some(c);
                found = true;
                p.kind = BillKind::Income;
            }
        } else if node == "商户名称" && has_next {
            let next = sub[i + 1].clone();
            p.remark = Some(match p.remark.take() {
                Some(r) => format!("{r}-{next}"),
                None => next,
            });
        } else if node == "乘车线路" || node == "乘车信息" {
            if has_next {
                p.remark = Some(sub[i + 1].clone());
                let subway = has_contains(sub, "地铁") || has_contains(sub, "轨道");
                let bus = has_contains(sub, "公交");
                p.shop = Some(if subway && !bus { "地铁" } else { "公交" }.to_string());
                i += 1;
            }
        } else if node == "卡号" && has_next {
            let mut acc = sub[i + 1].replace("尾号", "");
            if i + 2 < sub.len() && sub[i + 2].contains("****") {
                acc.push_str(&sub[i + 2]);
                i += 1;
            }
            p.account = Some(acc);
        } else if node == "对方卡号" && has_next {
            p.kind = BillKind::Transfer;
            let mut acc = sub[i + 1].replace("尾号", "");
            if i + 2 < sub.len() && sub[i + 2].contains("****") {
                acc.push_str(&sub[i + 2]);
                i += 1;
            }
            p.account2 = Some(acc);
        } else if node == "收款方" && has_next {
            let next = sub[i + 1].clone();
            paid_peer = Some(next.clone());
            if p.kind == BillKind::Expense {
                p.remark = Some(match p.remark.take() {
                    Some(r) => format!("{r}-{next}"),
                    None => next,
                });
            }
        } else if node == "付款方" && has_next {
            let next = sub[i + 1].clone();
            if paid_peer.as_deref() == Some(next.as_str()) && p.kind != BillKind::Transfer {
                p.kind = BillKind::Transfer;
                p.remark = Some("云闪付转账".into());
                p.shop = Some("云闪付转账".into());
            }
        } else if (node.starts_with("付款卡")
            || node == "付款方式"
            || node == "退款方式"
            || node == "来自于")
            && has_next
        {
            p.account = Some(sub[i + 1].clone());
        } else if (node == "信用卡号" || node == "收款方式" || node == "收款卡") && has_next
        {
            p.account2 = Some(sub[i + 1].clone());
            if p.account.is_none() {
                p.account = Some(String::new());
            }
        } else if node == "创建时间" && has_next {
            i += 1; // 时间值节点跳过（解析体不解析时间）
        } else if node == "时间" || (node.chars().count() == 4 && node.ends_with("时间")) {
            // 时间节点：值在下一节点（原「|」截断后按「yyyy年MM月dd日 HH:mm:ss」解析）
            if has_next {
                i += 1;
            }
        } else if node == "分类" && has_next {
            let next = sub[i + 1].clone();
            p.remark = Some(match p.remark.take() {
                Some(r) => format!("{r}-{next}"),
                None => next,
            });
        } else if node == "附言" && has_next {
            let next = sub[i + 1].clone();
            if next != "无" {
                if p.remark.as_deref() == Some("微信零钱提现") {
                    p.account = Some("微信钱包".into());
                }
                p.remark = Some(match p.remark.take() {
                    Some(r) => format!("{r}-{next}"),
                    None => next,
                });
            }
        } else if node == "交易类型" && has_next {
            let next = sub[i + 1].clone();
            p.shop = Some(next.clone());
            if p.remark.is_none() {
                p.remark = Some(next.clone());
            }
            if next.contains("信用卡还款") {
                p.kind = BillKind::Transfer;
            }
        } else if node == "信用卡卡号" && has_next {
            let next = sub[i + 1].clone();
            if p.remark.is_none() {
                p.remark = Some(next);
            }
            if sub[i + 1] == "信用卡还款" {
                p.kind = BillKind::Transfer;
            }
        } else if node == "收款人" && has_next {
            p.account2 = Some(sub[i + 1].clone());
            if p.account.is_none() {
                p.account = Some(String::new());
            }
        } else if node == "转出成功" && i > 0 && sub[i - 1].contains('¥') {
            if let Some(n) = extract_number(&sub[i - 1]) {
                if let Some(c) = to_cents(&n) {
                    p.amount_cents = Some(c);
                    found = true;
                }
            }
            p.shop = Some("云闪付转账".into());
        } else if node == "收款卡号" && has_next {
            p.account2 = Some(sub[i + 1].clone());
            if p.account.is_none() {
                p.account = Some(String::new());
            }
        } else if node == "交易类别" && has_next && sub[i + 1] == "入账" {
            std::mem::swap(&mut p.account, &mut p.account2);
        } else if node.contains("交易") && node.contains("状态") && node.contains("时间") {
            unionpay_split_node(&node, &mut p, &mut found);
        } else if !found && node.contains('¥') {
            let s = node.replace(['¥', '-', '+', ','], "");
            if let Some(c) = to_cents(&s) {
                p.amount_cents = Some(c);
                found = true;
                if node.starts_with('+') {
                    p.kind = BillKind::Income;
                }
                if (node.starts_with('+') || node.starts_with('-')) && i >= 1 {
                    let prev = &sub[i - 1];
                    if prev != "账单详情" && prev != "交易详情" && prev != "云闪付交易详情"
                    {
                        p.remark = Some(prev.clone());
                    }
                }
            }
        }
        i += 1;
    }
    if !found {
        return None;
    }
    if p.shop.is_none() {
        p.shop = p.remark.clone();
    }
    if p.preferential_cents > 0 && p.kind == BillKind::Transfer {
        p.handling_fee_cents = -p.preferential_cents;
    }
    Some(p)
}

/// 混排节点（含「交易/状态/时间」的整段文本）拆分处理（原大 replace 链 + split）。
fn unionpay_split_node(node: &str, p: &mut OtherParsed, found: &mut bool) {
    const FIELDS: &[&str] = &[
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
    let mut s = node.to_string();
    for f in FIELDS {
        s = s.replace(f, &format!(" {f}"));
    }
    let parts: Vec<&str> = s.split(' ').collect();
    let mut skip_next = false;
    for (idx, part) in parts.iter().enumerate() {
        if skip_next {
            skip_next = false;
            continue;
        }
        if part.contains("商户名称") {
            p.remark = Some(part.replace("商户名称", ""));
        } else if part.contains("乘车线路") {
            p.remark = Some(part.replace("乘车线路", ""));
            p.shop = Some("公交".into());
        } else if (part.contains("订单时间")
            || part.contains("扣款时间")
            || part.contains("交易时间"))
            && idx + 1 < parts.len()
        {
            skip_next = true; // 时间值在下一片段，解析体不解析
        } else if part.contains("付款卡号") {
            p.account = Some(part.replace("付款卡号", ""));
        } else if part.contains("支付方式") {
            p.account = Some(part.replace("支付方式", ""));
        } else if part.contains("付款卡") {
            p.account = Some(part.replace("付款卡", ""));
        } else if part.contains("收款卡") && p.kind == BillKind::Income {
            p.account = Some(part.replace("收款卡", ""));
        } else if part.contains("交易类型") {
            let v = part.replace("交易类型", "");
            if p.remark.is_none() {
                p.remark = Some(v.clone());
            }
            if v == "信用卡还款" {
                p.kind = BillKind::Transfer;
            }
        } else if part.contains("信用卡卡号") {
            p.account2 = Some(part.replace("信用卡卡号", ""));
            if p.account.is_none() {
                p.account = Some(String::new());
            }
        } else if !*found && part.contains('¥') {
            let s2 = part.replace(['¥', '-', '+', ','], "");
            if let Some(c) = to_cents(&s2) {
                p.amount_cents = Some(c);
                *found = true;
                if part.starts_with('+') {
                    p.kind = BillKind::Income;
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------
// 美团系（f.P）
// ---------------------------------------------------------------------------

/// 美团详情分支尾部逻辑：上一节点是金额 → 取金额、备注取上上节点（f.P tail，smali 核对）。
fn meituan_tail(texts: &[String], i: usize, p: &mut OtherParsed, found: &mut bool) {
    if i == 0 {
        return;
    }
    let prev = texts[i - 1].clone();
    let s: String = prev.replace(['+', '-', ','], "");
    if let Some(c) = to_cents(&s) {
        p.amount_cents = Some(c);
        *found = true;
        if i >= 2 {
            let r = texts[i - 2].replace("订单详情", "");
            p.remark = Some(r.clone());
            p.shop = Some(r.clone());
            if r == "美团月付" {
                p.kind = BillKind::Transfer;
                p.account2 = p.remark.clone();
                let sh = format!("{r}还款");
                p.shop = Some(sh.clone());
                p.remark = Some(sh);
            } else if p.remark.as_deref() == Some("信用卡还款") {
                p.kind = BillKind::Transfer;
            }
        }
        if prev.contains('+') {
            p.kind = BillKind::Income;
        }
    }
}

/// 美团解析体（f.P；支付成功页分支在首段，其后恒走账单详情分支，smali 核对）。
pub fn parse_meituan(texts: &[String]) -> Option<OtherParsed> {
    // 退款/月付还款/先用后付自动扣款：不记（避免与原消费重复或把退款记成收入）。
    if super::common::is_refund_marker(texts)
        || has_any(texts, &["还款成功", "先用后付自动扣款成功"])
    {
        return None;
    }
    let mut p = OtherParsed::new(BillKind::Expense);
    let mut found = false;
    // —— 支付成功页分支（无整节点「账单详情/单号/交易详情」时）——
    let no_titles = !has_any(texts, &["账单详情", "单号", "交易详情"]);
    if no_titles
        && (has_contains(texts, "支付成功")
            || has_contains(texts, "交易成功")
            || has_all(texts, &["还款成功"]))
    {
        let mut i = 0;
        while i < texts.len() {
            let node = texts[i].trim().to_string();
            let has_next = i + 1 < texts.len();
            if (node == "支付成功" || node == "交易成功") && has_next {
                let next = texts[i + 1].clone();
                if next.contains('.') {
                    if let Some(n) = extract_number(&next) {
                        if let Some(c) = to_cents(&n) {
                            p.amount_cents = Some(c);
                            found = true;
                            let mut acc = texts.get(i + 2).cloned();
                            if let Some(a) = acc.clone() {
                                if a.contains("已优惠") {
                                    acc = texts.get(i + 3).cloned();
                                    if let Some(a2) = acc.clone() {
                                        if a2.chars().count() < 3 {
                                            acc = texts.get(i + 4).cloned();
                                        }
                                    }
                                }
                            }
                            if let Some(a) = acc {
                                if a.contains("美团月付") {
                                    p.account = Some("美团月付".into());
                                } else {
                                    p.account = Some(a);
                                }
                            }
                        }
                    }
                }
            } else if node == "还款成功" && has_next {
                if let Some(n) = extract_number(&texts[i + 1]) {
                    if let Some(c) = to_cents(&n) {
                        p.amount_cents = Some(c);
                        found = true;
                        p.kind = BillKind::Transfer;
                        p.account = None;
                        p.account2 = Some("美团月付".into());
                        p.remark = Some("美团月付还款".into());
                    }
                }
            } else if (node.starts_with("支付成功 ¥") || node.starts_with("交易成功 ¥")) && has_next
            {
                let s = node.replace("支付成功 ¥", "").replace("交易成功 ¥", "");
                if let Some(c) = to_cents(&s) {
                    p.amount_cents = Some(c);
                    found = true;
                    let n1 = texts[i + 1].clone();
                    if n1 != "支付方式" && n1 != "支付优惠" && n1 != "支付渠道" {
                        let mut acc = Some(n1);
                        if let Some(a) = acc.clone() {
                            if a.contains("已优惠") {
                                acc = texts.get(i + 2).cloned();
                                if let Some(a2) = acc.clone() {
                                    if a2.chars().count() < 2 {
                                        acc = texts.get(i + 3).cloned();
                                    }
                                }
                            }
                        }
                        if let Some(a) = acc {
                            if a.contains("美团月付") {
                                p.account = Some("美团月付".into());
                            } else {
                                p.account = Some(a);
                            }
                        }
                    }
                }
            } else if (node == "支付方式" || node == "支付渠道") && has_next {
                let mut s = texts[i + 1].clone();
                if is_noise_token(&s) && i + 2 < texts.len() {
                    s = texts[i + 2].clone();
                }
                p.account = Some(s);
            } else if node == "支付优惠" && has_next && p.kind == BillKind::Expense {
                let s = texts[i + 1].replace(['¥', '-'], "");
                if let Some(c) = to_cents(&s) {
                    p.preferential_cents = c;
                }
            }
            i += 1;
        }
        if found {
            if p.remark.is_none() {
                p.remark = Some("美团订单".into());
            }
            p.shop = p.remark.clone();
            return Some(p);
        }
    }
    // —— 账单详情分支（f.P 主体，原版恒 typ=0）——
    let mut i = 0;
    while i < texts.len() {
        let node = texts[i].trim().to_string();
        let has_next = i + 1 < texts.len();
        // 跳过列表节点：走「上一节点是金额」尾部逻辑（smali 核对：跳过表节点直达尾部）
        let is_skip = node == "支付成功"
            || node == "先用后付自动扣款成功"
            || node == "退款成功"
            || node == "全部退款"
            || node == "已全额退款"
            || node == "交易成功"
            || node == "亲友支付成功"
            || node == "退款"
            || node.starts_with("已退款");
        if is_skip {
            meituan_tail(texts, i, &mut p, &mut found);
            i += 1;
            continue;
        }
        if node == "支付方式" && has_next {
            // 相邻两节点都是「名称+尾数」合并节点 → 多账户分摊（引擎不支持，放弃账户）
            let v1 = texts[i + 1].clone();
            let multi = match (
                trailing_number(&v1),
                texts.get(i + 2).and_then(|t| trailing_number(t)),
            ) {
                (Some(a), Some(b)) => {
                    super::common::is_amount_text(&a) && super::common::is_amount_text(&b)
                }
                _ => false,
            };
            if multi {
                p.account = None;
                i += 2;
                continue;
            }
            p.account = Some(v1);
        } else if node == "还款详情" && has_next {
            p.kind = BillKind::Transfer;
            p.account2 = p.remark.clone();
            if let Some(r) = p.remark.clone() {
                p.shop = Some(format!("{r}还款"));
            }
            let next = texts[i + 1].clone();
            p.remark = Some(format!("{}{next}", p.remark.clone().unwrap_or_default()));
        } else if node == "备注" && has_next {
            let next = texts[i + 1].clone();
            p.remark = Some(next.clone());
            if next == "充值" {
                p.kind = BillKind::Transfer;
                p.account2 = Some("美团零钱".into());
                let r = p.remark.clone().unwrap_or_default();
                p.remark = Some(format!("美团零钱{r}"));
            } else if next == "提现" || next.starts_with("提现至") {
                p.kind = BillKind::Transfer;
                p.account = Some("美团零钱".into());
                if next.starts_with("提现至") {
                    p.account2 = Some(next.replace("提现至", ""));
                }
                let r = p.remark.clone().unwrap_or_default();
                p.remark = Some(format!("美团零钱{r}"));
            }
        } else if node == "入账金额" && has_next {
            let s = texts[i + 1].replace('+', "");
            if let Some(c) = to_cents(&s) {
                p.amount_cents = Some(c);
                found = true;
                p.kind = BillKind::Income;
            }
        } else if node == "出账金额" && has_next {
            let s = texts[i + 1].replace('-', "");
            if let Some(c) = to_cents(&s) {
                p.amount_cents = Some(c);
                found = true;
            }
        } else if node == "交易类型" && i >= 2 {
            let raw = texts[i - 1].clone();
            let s: String = raw.replace(['-', '+', ','], "");
            if let Some(c) = to_cents(&s) {
                p.amount_cents = Some(c);
                found = true;
                if raw.contains('+') {
                    p.kind = BillKind::Income;
                    if p.account2.is_none() {
                        p.account2 = Some("美团零钱".into());
                    }
                } else if p.account.is_none() {
                    p.account = Some("美团零钱".into());
                }
            }
        } else if node == "退款至" && has_next {
            p.account2 = Some(texts[i + 1].clone());
        } else if node == "支付优惠" && has_next && found && p.kind == BillKind::Expense {
            if let Some(n) = extract_number(&texts[i + 1]) {
                let s = n.replace('-', "");
                if let Some(c) = to_cents(&s) {
                    p.preferential_cents = c;
                }
            }
        } else if node == "订单详情" && i + 2 < texts.len() {
            let r = texts[i + 2].replace("订单详情", "");
            p.remark = Some(r.clone());
            if r.contains("美团月付") && r.contains("还款") {
                p.kind = BillKind::Transfer;
                p.account2 = Some("美团月付".into());
                p.shop = Some("还款".into());
            }
        } else {
            meituan_tail(texts, i, &mut p, &mut found);
        }
        i += 1;
    }
    if !found {
        return None;
    }
    if p.shop.is_none() {
        p.shop = p.remark.clone().or_else(|| Some("美团订单".into()));
    }
    Some(p)
}

// ---------------------------------------------------------------------------
// 京东系（f.O）
// ---------------------------------------------------------------------------

/// 京东支付收银台解析体（f.O typ=1）。
///
/// 金额优先取「，共优惠¥」前的实付；部分版本/活动页不渲染优惠后缀，因此也接受
/// 裸 `¥23.45` 或「实付 23.45 元」，但排除优惠/立减/抵扣节点，避免把优惠额当实付。
pub fn parse_jd_pay(texts: &[String]) -> Option<OtherParsed> {
    let mut p = OtherParsed::new(BillKind::Expense);
    let mut found = false;
    let view_order_ix = texts.iter().position(|t| t == "查看订单");
    // 标签金额优先：实付/支付金额/付款金额 不被前面的运费/优惠/商品金额带偏。
    let limit = view_order_ix.map(|ix| ix + 1).unwrap_or(texts.len());
    if let Some((_, n)) =
        super::common::labeled_amount(&texts[..limit], &["实付", "实付款", "支付金额", "付款金额"])
    {
        if let Some(c) = to_cents(&n) {
            if c > 0 {
                p.amount_cents = Some(c);
                found = true;
            }
        }
    }
    for (i, raw) in texts.iter().enumerate() {
        let has_amount_mark = raw.ends_with("元") || raw.contains('￥') || raw.contains('¥');
        if !found && has_amount_mark {
            // 金额分支：仅当节点位于「查看订单」之前（或其不存在/在首节点）时处理
            let before = match view_order_ix {
                Some(ix) => ix == 0 || i <= ix,
                None => true,
            };
            if before {
                if raw.contains("白条") {
                    p.account = Some("京东白条".into());
                } else if raw.contains("云闪付") {
                    p.account = Some("云闪付".into());
                }
                let noisy = ["红包", "运费", "券", "商品金额", "总计"]
                    .iter()
                    .any(|k| raw.contains(k));
                if !noisy && raw.contains("，共优惠¥") {
                    if let Some(ix) = raw.find("，共优惠¥") {
                        if let Some(n) = extract_number(&raw[ix..]) {
                            if let Some(c) = to_cents(&n) {
                                p.preferential_cents = c;
                            }
                        }
                    }
                    let mut s = raw.clone();
                    if s.contains("充值¥") {
                        let ix = s.find("充值¥").unwrap_or(0);
                        p.remark = Some(format!("{}充值", &s[..ix]));
                        p.shop = Some("话费".into());
                        s = s[ix..].to_string();
                    }
                    if s.contains("天后") && s.contains("扣款") {
                        if s.contains("天后从") {
                            let start = s.find("天后从").unwrap_or(0) + "天后从".len();
                            let end = s
                                .find("自动扣款")
                                .or_else(|| s.find("扣款"))
                                .unwrap_or(s.len());
                            if end > start {
                                p.account = Some(s[start..end].to_string());
                            }
                        }
                        if let Some(ix) = s.find("扣款") {
                            s = s[ix + "扣款".len()..].to_string();
                        }
                    }
                    if let Some(n) = extract_number(&s) {
                        if let Some(c) = to_cents(&n) {
                            p.amount_cents = Some(c);
                            found = true;
                        }
                    }
                } else if ![
                    "优惠",
                    "立减",
                    "减免",
                    "抵扣",
                    "红包",
                    "运费",
                    "券",
                    "商品金额",
                    "总计",
                ]
                .iter()
                .any(|k| raw.contains(k))
                {
                    // 成功页也可能只给「¥23.45」/「实付 23.45 元」，不再强依赖
                    // 「，共优惠¥」这一种排版（2026-12-09 真机缺口）。
                    if let Some(n) = extract_number(raw) {
                        if let Some(c) = to_cents(&n) {
                            if c > 0 {
                                p.amount_cents = Some(c);
                                found = true;
                            }
                        }
                    }
                }
            }
        } else if raw.contains("白条付款") || raw.contains("白条支付") {
            p.account = Some("京东白条".into());
        } else if raw.contains("云闪付") {
            p.account = Some("云闪付".into());
        } else if raw.contains("充值面值") {
            p.remark = Some(raw.clone());
        } else if raw.contains("京东小金库") {
            p.account = Some("京东小金库".into());
        } else if raw.contains("数字人民币") {
            p.account = Some("数字人民币".into());
        } else if raw.contains("微信支付") {
            p.account = Some("微信支付".into());
        }
    }
    if !found {
        return None;
    }
    if p.account.is_none() {
        p.account = Some("京东支付".into());
    }
    if p.remark.is_none() {
        p.remark = Some("京东订单".into());
    }
    if p.shop.is_none() {
        p.shop = p.remark.clone();
    }
    Some(p)
}

/// 京东账单详情解析体（f.O typ=0）。
pub fn parse_jd_detail(texts: &[String]) -> Option<OtherParsed> {
    // 门控：整节点「账单详情」∨ 含「时间」∨ 含「对此账单/订单有疑问」
    let gate = has_all(texts, &["账单详情"])
        || has_contains(texts, "时间")
        || has_contains(texts, "对此账单有疑问")
        || has_contains(texts, "对此订单有疑问");
    if !gate {
        return None;
    }
    // 物流/预授权/退款/还款/理财/充值都不是“本笔消费支付成功”：
    // 旧实现把它们全当成功，物流页、退款页都会多记一笔（2026-12-09 审查 S0）。
    const IGNORE_STATUS: &[&str] = &[
        "运输中",
        "派送中",
        "已签收",
        "待收货",
        "预授权支付成功",
        "预授权冻结成功",
        "预授权解冻成功",
        "退款成功",
        "已退款",
        "已全额退款",
        "还款成功",
        "买入成功",
        "赎回成功",
        "转出到账",
        "充值成功",
    ];
    if texts.iter().any(|s| IGNORE_STATUS.contains(&s.trim())) {
        return None;
    }
    // 「服务详情/退款说明」以合并节点出现时按空格拆分（原 fix jd data）
    let mut work: Vec<String> = texts.to_vec();
    let merged = (!has_all(texts, &["服务详情"]) && has_contains(texts, "服务详情"))
        || (!has_all(texts, &["退款说明"]) && has_contains(texts, "退款说明"));
    if merged {
        let mut out: Vec<String> = Vec::new();
        for s in &work {
            if s.contains(' ') {
                let flag =
                    s.contains("服务详情") && (s.ends_with("笔订单") || s.ends_with("dancing"));
                out.extend(s.split(' ').map(str::to_string));
                if flag {
                    out.push(" ".into());
                }
            } else {
                out.push(s.clone());
            }
        }
        work = out;
    }
    let t = &work;
    let mut p = OtherParsed::new(BillKind::Expense);
    let mut found = false;
    let is_success = |s: &str| matches!(s, "交易成功" | "支付成功" | "交易完成");
    for i in 0..t.len() {
        let node = t[i].trim().to_string();
        let has_next = i + 1 < t.len();
        if is_success(&node) && i > 0 {
            // 回溯找最近一个含「.」的非空节点（原 while 回溯）
            let mut j = i - 1;
            loop {
                let s = &t[j];
                if (!s.trim().is_empty() && s.contains('.')) || j == 0 {
                    break;
                }
                j -= 1;
            }
            let cand = t[j].clone();
            if let Some(n) = extract_number(&cand) {
                if let Some(c) = to_cents(&n) {
                    p.amount_cents = Some(c);
                    found = true;
                    if j >= 1 {
                        if p.remark.is_none() {
                            p.remark = Some(t[j - 1].replace("订单详情", ""));
                        }
                        if p.remark.as_deref() == Some("账单详情") {
                            return None; // 原判定：非京东账单
                        }
                        if p.shop.is_none() {
                            p.shop = p.remark.clone();
                        }
                    }
                    if cand.contains('+') {
                        p.kind = BillKind::Income;
                    }
                }
            }
        } else if node == "创建时间" || node == "交易时间：" {
            // 时间在下一/下下节点（解析体不解析）
        } else if (node == "支付方式"
            || node == "付款方式"
            || node == "退款至"
            || node == "收益转入"
            || node == "支付方式："
            || node == "冻结方式"
            || node == "解冻方式")
            && has_next
        {
            let mut acc = t[i + 1].replace("微信-", "");
            if acc == "京东理财黑卡" && i + 2 < t.len() {
                acc = t[i + 2].replace("微信-", "");
            }
            if node == "退款至" || node == "解冻方式" {
                p.shop = Some("退款".into());
                p.kind = BillKind::Income;
                if acc.contains("先享后付") {
                    if let Some(n) = extract_number(&acc) {
                        if let Some(c) = to_cents(&n) {
                            p.amount_cents = Some(c);
                            found = true;
                        }
                    }
                    acc = "先享后付".into();
                }
            }
            p.account = Some(acc);
        } else if (node.ends_with("说明") || node == "产品名称：") && has_next {
            let s = t[i + 1].clone();
            if !is_noise_token(&s) {
                p.remark = Some(s.clone());
                if s == "京东钱包余额充值" {
                    p.kind = BillKind::Transfer;
                    p.account2 = Some("京东钱包".into());
                } else if s == "京东钱包余额提现" {
                    p.kind = BillKind::Transfer;
                    p.account = Some("京东钱包".into());
                } else if s == "京东小金库-转入" {
                    p.kind = BillKind::Transfer;
                    p.account2 = Some("京东小金库".into());
                } else if s.contains("京东小金库") && s.contains("转出") {
                    p.kind = BillKind::Transfer;
                    p.account = Some("京东小金库".into());
                } else if s.starts_with("买入-") {
                    p.kind = BillKind::Transfer;
                    p.account2 = Some("京东金融".into());
                } else if s.starts_with("赎回-") {
                    p.kind = BillKind::Transfer;
                    p.account = Some("京东金融".into());
                }
            }
        } else if node == "还款详情" {
            p.kind = BillKind::Transfer;
            if p.remark
                .as_ref()
                .map(|r| r.contains("白条"))
                .unwrap_or(false)
            {
                p.account2 = Some("京东白条".into());
            }
        } else if node == "商品" && has_next {
            let s = t[i + 1].clone();
            if !is_noise_token(&s) {
                p.remark = Some(match p.remark.take() {
                    Some(r) => format!("{r}-{s}"),
                    None => s,
                });
            }
        } else if (node == "提现至" || node == "转出至" || node == "赎回账户：") && has_next
        {
            p.kind = BillKind::Transfer;
            p.account2 = Some(t[i + 1].clone());
        } else if node == "赎回至" && has_next {
            p.kind = BillKind::Transfer;
            p.account2 = Some(t[i + 1].clone());
            p.account = Some("京东金融".into());
        } else if (node == "买入类型" || node == "买入类型：") && has_next {
            if t[i + 1] == "红包" {
                p.kind = BillKind::Income;
                p.shop = Some("理财红包".into());
            } else {
                p.kind = BillKind::Transfer;
                p.account2 = Some("京东金融".into());
            }
        } else if node == "确认金额：" && has_next {
            let s = t[i + 1].replace("元", "");
            if let Some(c) = to_cents(&s) {
                p.amount_cents = Some(c);
                found = true;
            }
        } else if node == "服务详情" && i + 4 < t.len() {
            // 原分支 jadx 反编译不完整：按语义取 i+2..i+4 中首个非噪声/非「其他服务」节点，
            // 其后拼「共X件」前的片段（拼接受 6 节点上限保护，原 while 无界）
            let mut pick: Option<usize> = None;
            for k in [i + 2, i + 3, i + 4] {
                let s = &t[k];
                if !is_noise_token(s) && s != "其他服务" && s != " " {
                    pick = Some(k);
                    break;
                }
            }
            if let Some(k) = pick {
                let mut r = t[k].clone();
                let mut m = k + 1;
                while m < t.len() && m <= k + 6 && !(t[m].contains("共") && t[m].contains("件")) {
                    r = format!("{r} {}", t[m]);
                    m += 1;
                }
                p.remark = Some(r);
            }
        } else if node == "先享后付专享" && has_next {
            if let Some(n) = extract_number(&t[i + 1]) {
                if let Some(c) = to_cents(&n) {
                    p.amount_cents = Some(c);
                    found = true;
                }
            }
        } else if node == "支付立减" && has_next {
            let s = t[i + 1].replace('-', "");
            if let Some(c) = to_cents(&s) {
                p.preferential_cents = c;
            }
        }
    }
    if !found {
        return None;
    }
    if p.account
        .as_ref()
        .map(|a| a.contains("白条"))
        .unwrap_or(false)
    {
        p.account = Some("京东白条".into());
    }
    if p.account2
        .as_ref()
        .map(|a| a.contains("白条"))
        .unwrap_or(false)
    {
        p.account2 = Some("京东白条".into());
    }
    if p.shop.is_none() {
        p.shop = p.remark.clone();
    }
    Some(p)
}

// ---------------------------------------------------------------------------
// 抖音系（f.N）
// ---------------------------------------------------------------------------

/// 抖音支付成功页解析体（f.N typ=1；剔除零宽空格后扫描）。
pub fn parse_douyin_pay(texts: &[String]) -> Option<OtherParsed> {
    let cleaned: Vec<String> = texts.iter().map(|t| t.replace('\u{200b}', "")).collect();
    let t = &cleaned;
    let mut p = OtherParsed::new(BillKind::Expense);
    let mut found = false;
    for i in 0..t.len() {
        let node = t[i].clone();
        let has_next = i + 1 < t.len();
        if !found && node.starts_with('¥') && node.chars().count() > 2 {
            if let Some(n) = extract_number(&node) {
                if let Some(c) = to_cents(&n) {
                    p.amount_cents = Some(c);
                    found = true;
                }
            }
        } else if !found && node.starts_with("抖音月付，确认收货后付款¥") {
            if let Some(n) = extract_number(&node) {
                if let Some(c) = to_cents(&n) {
                    p.amount_cents = Some(c);
                    found = true;
                    p.account = Some("抖音月付".into());
                }
            }
        } else if node == "支付方式" && has_next && t[i + 1] != "支付方式" {
            p.account = Some(t[i + 1].clone());
        } else if node == "收款方" && has_next && t[i + 1] != "收款方" {
            p.remark = Some(t[i + 1].clone());
        } else if node == "支付时间" {
            // 时间字段（原 e.f(next, "yyyy-MM-dd hh:mm")）：解析体不解析
        }
    }
    if !found {
        return None;
    }
    if p.remark.is_none() {
        p.remark = Some("抖音订单".into());
    }
    if p.account.as_deref() == Some("零钱") {
        p.account = Some("抖音零钱".into());
    }
    if p.account2.as_deref() == Some("零钱") {
        p.account2 = Some("抖音零钱".into());
    }
    p.shop = p.remark.clone();
    Some(p)
}

/// 抖音「方式/账户」族整节点（f.N 方式链，smali 核对：不含「付款方式」）。
fn douyin_is_method_family(node: &str) -> bool {
    matches!(
        node,
        "支付方式"
            | "还款方式"
            | "退款方式"
            | "充值方式"
            | "到账方式"
            | "入账账户"
            | "到账账户"
            | "赔付方式"
            | "赔付途径"
    )
}

/// 抖音账单详情解析体（f.N typ=0；节点按空格拆分后扫描）。
pub fn parse_douyin_detail(texts: &[String]) -> Option<OtherParsed> {
    // 退款/月付还款：不记（退款由用户自行处理；还款是内部划转）。
    if super::common::is_refund_marker(texts) || has_any(texts, &["还款详情", "还款成功"]) {
        return None;
    }
    let mut split: Vec<String> = Vec::new();
    for t in texts {
        if t.contains(' ') {
            split.extend(t.split(' ').map(str::to_string));
        } else {
            split.push(t.clone());
        }
    }
    if is_douyin_yuefu(&split) {
        douyin_yuefu_body(&split)
    } else {
        douyin_general_body(&split)
    }
}

/// 抖音月付/退款详情体（f.N isYueFuBill 分支）。
fn douyin_yuefu_body(split: &[String]) -> Option<OtherParsed> {
    let mut p = OtherParsed::new(BillKind::Expense);
    let mut found = false;
    let is_huankuan = split.iter().any(|t| t == "还款详情");
    let mut i = 0;
    while i < split.len() {
        let node = split[i].clone();
        let has_next = i + 1 < split.len();
        if !found && node.contains('.') {
            let s: String = node.replace(['-', '+', ','], "");
            if let Some(c) = to_cents(&s) {
                p.amount_cents = Some(c);
                found = true;
                if is_huankuan {
                    p.account2 = Some("抖音月付".into());
                    p.shop = Some("信用还款".into());
                    p.kind = BillKind::Transfer;
                } else if i > 0 {
                    // 原实现直接取 i-1（越界即崩）；此处收窄
                    p.account = Some("抖音月付".into());
                    p.shop = Some(split[i - 1].clone());
                }
                i += 1;
                continue;
            }
        }
        if node == "商品订单" && i + 3 < split.len() {
            if !douyin_noise(&split[i + 3]) {
                p.remark = Some(split[i + 3].clone());
            }
        } else if is_huankuan && node == "付款方式" && has_next {
            p.account = Some(split[i + 1].clone());
            i += 1; // 跳过值节点
        } else if node == "退款成功" {
            p.kind = BillKind::Income;
        } else if node == "商品说明" && has_next {
            p.remark = Some(split[i + 1].clone());
        } else if node == "退款时间" && i + 2 < split.len() {
            p.shop = Some("退款".into());
            i += 1; // 时间值节点跳过（解析体不解析时间）
        }
        i += 1;
    }
    if !found {
        return None;
    }
    Some(p)
}

/// 抖音通用账单详情体（f.N typ=0 主分支）。
fn douyin_general_body(split: &[String]) -> Option<OtherParsed> {
    let mut p = OtherParsed::new(BillKind::Expense);
    let mut found = false;
    let mut to_account2 = false; // 提现页标志：后续「方式」值写入 account2（原 z8）
    let mut i = 0;
    while i < split.len() {
        let node = split[i].clone();
        let has_next = i + 1 < split.len();
        if !found && node.contains('.') {
            let s: String = node.replace(['-', '+', ','], "");
            if let Some(c) = to_cents(&s) {
                p.amount_cents = Some(c);
                found = true;
                if i > 0 {
                    let mut prev = split[i - 1].clone();
                    if douyin_noise(&prev) && i > 1 {
                        prev = split[i - 2].clone();
                    }
                    p.shop = Some(prev.clone());
                    p.remark = Some(prev);
                }
                if node.contains('+') {
                    p.kind = BillKind::Income;
                }
                if let Some(sh) = p.shop.clone() {
                    if sh.starts_with("抖音零钱充值") || sh == "充值-抖音零钱" {
                        p.kind = BillKind::Transfer;
                        p.account2 = Some("抖音".into());
                    } else if sh.starts_with("抖音零钱提现到") || sh.starts_with("活动红包提现到")
                    {
                        p.kind = BillKind::Transfer;
                        p.account = Some("抖音".into());
                        to_account2 = true;
                    } else if sh.starts_with("退款") {
                        p.shop = Some("抖音订单退款".into());
                    } else if sh == "抖音月付还款" {
                        p.kind = BillKind::Transfer;
                        p.account2 = Some("抖音月付".into());
                    } else if sh.starts_with("信用卡还款-") {
                        p.kind = BillKind::Transfer;
                    }
                }
                i += 1;
                continue;
            }
        }
        if douyin_is_method_family(&node) {
            if has_next {
                if split[i + 1] == "是什么" {
                    i += 2; // 原实现跳过「是什么」占位节点
                    continue;
                }
                let mut q = i + 1;
                let mut next_i = i + 2;
                if douyin_noise(&split[q]) {
                    if i + 2 >= split.len() {
                        i += 1;
                        continue;
                    }
                    q = i + 2;
                    next_i = i + 3;
                }
                let mut merged = split[q].clone();
                if merged.chars().count() == 1 {
                    // 值为单字时合并后续单字节点（原合并循环）
                    let mut k = q + 1;
                    while k < split.len() && split[k].chars().count() == 1 {
                        merged.push_str(&split[k]);
                        next_i = k + 1;
                        k += 1;
                    }
                }
                if let Some(v) = douyin_clean_account(&merged) {
                    if to_account2 {
                        p.account2 = Some(v);
                    } else {
                        p.account = Some(v);
                    }
                }
                if node == "还款方式" {
                    p.kind = BillKind::Transfer;
                    if p.shop.as_deref() == Some("抖音月付还款") {
                        p.account2 = Some("抖音月付".into());
                        p.remark = p.shop.clone();
                    }
                } else if node == "退款方式" {
                    p.kind = BillKind::Income;
                }
                i = next_i;
                continue;
            }
        } else if node == "商品订单" && i + 2 < split.len() {
            // 备注在「共X件」节点之后（原 i31 逻辑）
            let mut base = i + 1;
            if !(split[base].starts_with("共") && split[base].ends_with("件")) {
                base = i;
            }
            let q = base + 1;
            let mut r = if !douyin_noise(&split[q]) || base + 2 >= split.len() {
                split[q].clone()
            } else {
                split[base + 2].clone()
            };
            if douyin_noise(&r) {
                r = p.shop.clone().unwrap_or_default();
            }
            p.remark = Some(r);
            i = base + 1;
            continue;
        } else if node.chars().count() > 4 && node.starts_with("支付方式") {
            // 合并节点「支付方式xxx」
            if let Some(v) = douyin_clean_account(node.replace("支付方式", "").as_str()) {
                if to_account2 {
                    p.account2 = Some(v);
                } else {
                    p.account = Some(v);
                }
            }
        } else if (node == "提现申请" || node == "申请手机充值") && i + 2 < split.len() {
            i += 2; // 时间字段（解析体不解析）
            continue;
        } else if node.starts_with("充值方式") {
            // 合并节点「充值方式xxx」：有 ¥ 取「充值方式」与 ¥ 之间，否则去前缀
            let ch: Vec<char> = node.chars().collect();
            let v = match ch.iter().position(|&c| c == '¥') {
                Some(pos) if pos > 4 => ch[4..pos].iter().collect::<String>(),
                _ => node.replace("充值方式", ""),
            };
            p.account = Some(v);
        } else if node == "商品说明" && has_next {
            p.remark = Some(split[i + 1].clone());
        } else if node == "还款到" && has_next {
            p.kind = BillKind::Transfer;
            p.account2 = Some(split[i + 1].clone());
        } else if node == "优惠金额" && has_next {
            if let Some(n) = extract_number(&split[i + 1]) {
                if let Some(c) = to_cents(&n) {
                    if c > 0 {
                        p.handling_fee_cents -= c; // 原 handlingFee = -B(str)
                    }
                }
            }
        } else if node == "手续费" && has_next {
            if let Some(n) = extract_number(&split[i + 1]) {
                if let Some(c) = to_cents(&n) {
                    if c > 0 {
                        p.handling_fee_cents += c; // 原 handlingFee = B(str)
                    }
                }
            }
        }
        i += 1;
    }
    if !found {
        return None;
    }
    if p.shop.is_none() {
        p.shop = p.remark.clone();
    }
    if p.account.as_deref() == Some("零钱") {
        p.account = Some("抖音零钱".into());
    }
    if p.account2.as_deref() == Some("零钱") {
        p.account2 = Some("抖音零钱".into());
    }
    Some(p)
}

// ---------------------------------------------------------------------------
// 淘宝/天猫（f.S + f.T）
// ---------------------------------------------------------------------------

/// 淘宝解析体（f.S）。原版两阶段状态机：K 页（确认交易）预存文本与「合计:/需付款」
/// 金额（f.T 写静态字段 d），J 页（付款成功/密码框等）触发对预存文本的 S 解析。
/// 本引擎无状态：只在命中强终态（支付成功/付款成功）时解析当次文本，确认页与
/// 密码框/校验中等未完成页不产出草稿；预存金额内联读取。
fn parse_taobao_body(pkg: &str, texts: &[String]) -> Option<OtherParsed> {
    let mut p = OtherParsed::new(BillKind::Expense);
    let mut found = false;
    for i in 0..texts.len() {
        let node = texts[i].clone();
        let stripped = node
            .replace(['￥', '¥', ','], "")
            .trim_end_matches('元')
            .trim()
            .to_string();
        if !found && stripped.contains('.') && dot_tail_len(&stripped) == 3 {
            if let Some(c) = to_cents(&stripped) {
                p.amount_cents = Some(c);
                found = true;
                continue;
            }
        }
        if node == "支付宝账号" && i + 2 < texts.len() {
            p.account = Some(texts[i + 2].clone());
        } else if node == "云闪付" {
            p.account = Some("云闪付".into());
        } else if (node == "交易方式" || node == "付款方式") && i + 1 < texts.len() {
            p.account = Some(texts[i + 1].clone());
        }
    }
    if !found {
        // f.T 预存金额（「合计:」/「需付款」下一节点）
        if let Some(a) = taobao_prestore(texts) {
            if let Some(c) = to_cents(&a) {
                p.amount_cents = Some(c);
                found = true;
            }
        }
        if !found && p.account.is_some() {
            // 原 m(entity, "0.00")：有账户但金额缺失 → 0（引擎侧不入库，仅透出账户）
            p.amount_cents = Some(0);
            found = true;
        }
    }
    if !found {
        return None;
    }
    if let Some(a) = p.account.as_deref() {
        if a == "账户余额" || a == "余额" {
            p.account = Some("支付宝".into());
        } else if a.contains("花呗") {
            p.account = Some("花呗".into());
        }
    }
    let shop = if pkg == PKG_TMALL { "天猫" } else { "淘宝" };
    p.shop = Some(shop.to_string());
    p.remark = Some(format!("{shop}购物"));
    Some(p)
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)] // 测试断言允许 unwrap
    use super::*;

    fn v(items: &[&str]) -> Vec<String> {
        items.iter().map(|s| s.to_string()).collect()
    }

    // —— 工具函数 ——

    #[test]
    fn extract_number_basics() {
        assert_eq!(extract_number("¥23.45"), Some("23.45".into()));
        assert_eq!(extract_number("23.45元"), Some("23.45".into()));
        assert_eq!(extract_number("1,234.56"), Some("1234.56".into()));
        assert_eq!(extract_number("共优惠¥0.00"), Some("0.00".into()));
        assert_eq!(extract_number("88.00元"), Some("88.00".into()));
        assert_eq!(extract_number("12元"), Some("12".into()));
        assert_eq!(extract_number("无金额"), None);
        assert_eq!(extract_number(""), None);
    }

    #[test]
    fn trailing_number_basics() {
        assert_eq!(trailing_number("零钱12.5"), Some("12.5".into()));
        assert_eq!(trailing_number("余额3"), Some("3".into()));
        // 与 Java regex find 语义一致：末尾数字串即命中
        assert_eq!(trailing_number("12.345"), Some("345".into()));
        assert_eq!(trailing_number("零钱"), None);
        assert_eq!(trailing_number("12.5元"), None); // 尾部非数字
    }

    #[test]
    fn clean_account_helpers() {
        assert_eq!(
            douyin_clean_account("抖音支付 (招商银行储蓄卡)"),
            Some("招商银行储蓄卡".into())
        );
        assert_eq!(douyin_clean_account("抖音支付-零钱"), Some("零钱".into()));
        assert_eq!(douyin_clean_account("查看月付账单"), None);
        assert_eq!(douyin_clean_account("零钱"), Some("零钱".into()));
        assert_eq!(dcep_clean_wallet("钱包-123456"), "钱包");
        assert_eq!(dcep_clean_wallet("数字 人民币钱包"), "数字人民币钱包");
    }

    #[test]
    fn taobao_prestore_picks_next_node() {
        let t = v(&["合计:", "¥88.00", "账号"]);
        assert_eq!(taobao_prestore(&t), Some("88.00".into()));
        let t2 = v(&["需付款", "12.30元", "确认"]);
        assert_eq!(taobao_prestore(&t2), Some("12.30".into()));
        let t3 = v(&["无相关节点"]);
        assert_eq!(taobao_prestore(&t3), None);
        // 「合计:」优先于「需付款」
        let t4 = v(&["需付款", "9.99", "合计:", "5.50"]);
        assert_eq!(taobao_prestore(&t4), Some("5.50".into()));
    }

    #[test]
    fn douyin_noise_override() {
        assert!(douyin_noise("申请电子交易凭证"));
        assert!(douyin_noise(""));
        assert!(!douyin_noise("测试商户"));
    }

    // —— 拼多多 ——

    #[test]
    fn pdd_expense_detail() {
        let t = v(&[
            "账单详情",
            "多多水果店",
            "12.34",
            "支付时间",
            "2026-11-28 10:00:00",
            "支付方式",
            "多多钱包",
            "商户订单号",
            "PDD123",
        ]);
        assert!(is_pdd_page(&t));
        let p = parse_pdd(&t).unwrap();
        assert_eq!(p.amount_cents, Some(1234));
        assert_eq!(p.kind, BillKind::Expense);
        assert_eq!(p.account.unwrap(), "多多钱包");
        assert_eq!(p.remark.unwrap(), "多多水果店");
        assert_eq!(p.shop.unwrap(), "多多水果店");
    }

    #[test]
    fn pdd_withdraw_and_topup() {
        let w = v(&["账单详情", "提现金额", "¥30.00", "提现至", "工商银行储蓄卡"]);
        assert!(is_pdd_page(&w));
        let p = parse_pdd(&w).unwrap();
        assert_eq!(p.kind, BillKind::Transfer);
        assert_eq!(p.amount_cents, Some(3000));
        assert_eq!(p.account.unwrap(), "多多钱包");
        assert_eq!(p.account2.unwrap(), "工商银行储蓄卡");
        assert_eq!(p.remark.unwrap(), "拼多多余额提现");

        let c = v(&["充值成功", "充值金额", "¥50.00", "充值方式", "微信支付"]);
        assert!(is_pdd_page(&c));
        let p2 = parse_pdd(&c).unwrap();
        assert_eq!(p2.kind, BillKind::Transfer);
        assert_eq!(p2.amount_cents, Some(5000));
        assert_eq!(p2.account.unwrap(), "微信支付");
        assert_eq!(p2.account2.unwrap(), "多多钱包");
        assert_eq!(p2.remark.unwrap(), "拼多多余额充值");
    }

    #[test]
    fn pdd_income_and_negative() {
        // 收入（+ 前缀金额节点）
        let t = v(&[
            "账单详情",
            "退款到账",
            "+8.88",
            "支付时间",
            "2026-11-28",
            "商户订单号",
            "PDD9",
        ]);
        let p = parse_pdd(&t).unwrap();
        assert_eq!(p.kind, BillKind::Income);
        assert_eq!(p.amount_cents, Some(888));
        assert_eq!(p.account.unwrap(), "多多钱包");
        // 负例：非账单页
        assert!(!is_pdd_page(&v(&["首页", "推荐商品", "多多果园"])));
        // 负例：账单页但无金额 → 解析失败
        let t2 = v(&["账单详情", "商户订单号", "PDD1", "时间", "2026"]);
        assert!(is_pdd_page(&t2));
        assert!(parse_pdd(&t2).is_none());
        // 负例：门控不过（无 时间/单号/提现金额/充值金额）
        assert!(parse_pdd(&v(&["随便一个页面", "12.34"])).is_none());
    }

    // —— 数字人民币 ——

    #[test]
    fn dcep_pay_transfer_out() {
        let t = v(&["转钱成功", "给老王", "100.00", "房租"]);
        assert!(is_dcep_pay(&t));
        let p = parse_dcep(&t, 1).unwrap();
        assert_eq!(p.kind, BillKind::Expense);
        assert_eq!(p.amount_cents, Some(10000));
        assert_eq!(p.account.unwrap(), "数字人民币");
        assert_eq!(p.remark.unwrap(), "房租");
    }

    #[test]
    fn dcep_pay_bank_and_wallet() {
        let t = v(&["存银行成功", "卡1", "500.00", "存钱到 工商银行"]);
        assert!(is_dcep_pay(&t));
        let p = parse_dcep(&t, 1).unwrap();
        assert_eq!(p.kind, BillKind::Transfer);
        assert_eq!(p.amount_cents, Some(50000));
        assert_eq!(p.account.unwrap(), "数字人民币");
        assert_eq!(p.account2.unwrap(), "工商银行");
        assert_eq!(p.shop.unwrap(), "存银行");

        let c = v(&["充钱包成功", "来源：银行卡", "200.00", "零钱包"]);
        let p2 = parse_dcep(&c, 1).unwrap();
        assert_eq!(p2.kind, BillKind::Transfer);
        assert_eq!(p2.amount_cents, Some(20000));
        assert_eq!(p2.account2.unwrap(), "数字人民币");
        assert_eq!(p2.shop.unwrap(), "充钱包");
    }

    #[test]
    fn dcep_detail_expense() {
        let t = v(&[
            "交易详情",
            "测试商户",
            "支出12.34元",
            "交易时间",
            "2026年11月28日 10:00:00",
        ]);
        assert!(is_dcep_detail(&t));
        let p = parse_dcep(&t, 0).unwrap();
        assert_eq!(p.kind, BillKind::Expense);
        assert_eq!(p.amount_cents, Some(1234));
        assert_eq!(p.remark.unwrap(), "测试商户");
    }

    #[test]
    fn dcep_detail_wallet_fields() {
        // 「付款钱包/收款钱包」内联与整节点两种形态
        let t = v(&[
            "交易详情",
            "测试商户",
            "支出9.90元",
            "付款钱包 钱包-888",
            "收款钱包",
            "钱包-999",
        ]);
        let p = parse_dcep(&t, 0).unwrap();
        assert_eq!(p.account.unwrap(), "钱包");
        assert_eq!(p.account2.unwrap(), "钱包");
    }

    #[test]
    fn dcep_negative_cases() {
        assert!(!is_dcep_detail(&v(&["首页", "钱包", "转账"])));
        // 支付页无成功标志
        assert!(!is_dcep_pay(&v(&["交易详情", "当前状态", "处理中"])));
        // 含整节点「对此订单有疑问」→ 支付页排除
        assert!(!is_dcep_pay(&v(&["对此订单有疑问", "转钱成功", "9.90"])));
        // 详情页无金额 → 解析失败
        let t = v(&["交易详情", "当前状态", "处理中", "时间", "2026"]);
        assert!(is_dcep_detail(&t));
        assert!(parse_dcep(&t, 0).is_none());
    }

    // —— 云闪付 ——

    #[test]
    fn unionpay_pay_page() {
        let t = v(&["支付成功", "¥56.78", "付款方式", "招商银行储蓄卡(1234)"]);
        assert!(is_unionpay_pay("other", &t));
        let p = parse_unionpay_pay(&t).unwrap();
        assert_eq!(p.amount_cents, Some(5678));
        assert_eq!(p.kind, BillKind::Expense);
        assert_eq!(p.account.unwrap(), "招商银行储蓄卡(1234)");
    }

    #[test]
    fn unionpay_pay_with_remark() {
        let t = v(&[
            "云闪付",
            "测试便利店",
            "¥23.45",
            "支付成功",
            "付款方式",
            "零钱",
        ]);
        let p = parse_unionpay_pay(&t).unwrap();
        assert_eq!(p.amount_cents, Some(2345));
        assert_eq!(p.remark.unwrap(), "测试便利店");
        assert_eq!(p.account.unwrap(), "零钱");
    }

    #[test]
    fn unionpay_detail_expense() {
        let t = v(&[
            "交易详情",
            "当前状态",
            "交易成功",
            "支出金额",
            "56.78元",
            "商户名称",
            "测试超市",
            "时间",
            "2026年11月28日 10:00:00",
        ]);
        assert!(is_unionpay_detail(&t));
        let p = parse_unionpay_detail(&t).unwrap();
        assert_eq!(p.kind, BillKind::Expense);
        assert_eq!(p.amount_cents, Some(5678));
        assert_eq!(p.remark.unwrap(), "测试超市");
    }

    #[test]
    fn unionpay_detail_transfer() {
        let t = v(&[
            "账单详情",
            "转账给张三",
            "88.00",
            "付款方式",
            "工商银行(5678)",
            "创建时间",
            "2026-11-28 10:00:00",
        ]);
        assert!(is_unionpay_detail(&t));
        let p = parse_unionpay_detail(&t).unwrap();
        assert_eq!(p.kind, BillKind::Transfer);
        assert_eq!(p.amount_cents, Some(8800));
        assert_eq!(p.account.unwrap(), "工商银行(5678)");
    }

    #[test]
    fn unionpay_detail_income() {
        let t = v(&[
            "交易详情",
            "当前状态",
            "交易成功",
            "收入金额",
            "66.60元",
            "商户名称",
            "测试便利店",
            "时间",
            "2026年11月28日 10:00:00",
        ]);
        let p = parse_unionpay_detail(&t).unwrap();
        assert_eq!(p.kind, BillKind::Income);
        assert_eq!(p.amount_cents, Some(6660));
    }

    /// 回归：「优惠信息」后的 ¥ 金额（¥ = U+00A5，两字节）。
    /// 曾用 `s[ix + 1..]` 按字节切片，落在字符中间必然 panic。
    #[test]
    fn unionpay_detail_preferential_after_yuan() {
        let t = v(&[
            "云闪付",
            "云闪付交易详情",
            "测试商户",
            "¥56.78",
            "优惠信息",
            "已优惠",
            "¥2.00",
            "时间",
            "2026-11-28 10:00:00",
        ]);
        let p = parse_unionpay_detail(&t).unwrap();
        assert_eq!(p.amount_cents, Some(5678));
        assert_eq!(p.preferential_cents, 200);
    }

    #[test]
    fn unionpay_negative_cases() {
        // 无时间节点 → 门控失败
        let t = v(&["账单详情", "转账给张三", "88.00", "付款方式", "工商银行"]);
        assert!(is_unionpay_detail(&t));
        assert!(parse_unionpay_detail(&t).is_none());
        // 订单信息+付款方式 但无 ¥ → 支付页不命中
        assert!(!is_unionpay_pay("x", &v(&["订单信息", "付款方式", "零钱"])));
        // activity 命中扫码页（无需文本条件）
        assert!(is_unionpay_pay(
            "com.unionpay.activity.payment.UPActivityScan",
            &[]
        ));
    }

    // —— 美团 ——

    #[test]
    fn meituan_pay_page() {
        let t = v(&["支付成功", "¥23.45", "美团支付-零钱"]);
        assert!(is_meituan_page("com.sankuai.meituan", &t));
        let p = parse_meituan(&t).unwrap();
        assert_eq!(p.amount_cents, Some(2345));
        assert_eq!(p.kind, BillKind::Expense);
        assert_eq!(p.account.unwrap(), "美团支付-零钱");
        assert_eq!(p.remark.unwrap(), "美团订单");
    }

    #[test]
    fn meituan_inline_amount() {
        let t = v(&["交易成功 ¥45.00", "支付方式", "零钱包"]);
        let p = parse_meituan(&t).unwrap();
        assert_eq!(p.amount_cents, Some(4500));
        assert_eq!(p.account.unwrap(), "零钱包");
    }

    #[test]
    fn meituan_repay() {
        // 月付还款是账户间划转：记成支出会与消费重复。
        let t = v(&["还款成功", "¥120.00", "美团月付"]);
        assert!(parse_meituan(&t).is_none());
    }

    #[test]
    fn meituan_detail_expense() {
        let t = v(&["账单详情", "测试奶茶店", "23.45", "交易成功", "订单详情"]);
        assert!(is_meituan_page("com.sankuai.meituan.takeoutnew", &t));
        let p = parse_meituan(&t).unwrap();
        assert_eq!(p.kind, BillKind::Expense);
        assert_eq!(p.amount_cents, Some(2345));
        assert_eq!(p.remark.unwrap(), "测试奶茶店");
    }

    #[test]
    fn meituan_detail_income() {
        let t = v(&[
            "账单详情",
            "余额明细",
            "入账金额",
            "+12.00",
            "时间",
            "2026-11-28",
        ]);
        let p = parse_meituan(&t).unwrap();
        assert_eq!(p.kind, BillKind::Income);
        assert_eq!(p.amount_cents, Some(1200));
    }

    #[test]
    fn meituan_negative_cases() {
        // 美团钱包页排除
        assert!(!is_meituan_page(
            "com.sankuai.meituan",
            &v(&["美团钱包", "余额", "100.00"])
        ));
        // 订单跟踪页排除
        assert!(!is_meituan_page(
            "com.sankuai.meituan",
            &v(&["订单跟踪", "配送中", "等待商家接单"])
        ));
        // 非美团包
        assert!(!is_meituan_page("com.other", &v(&["账单详情", "12.34"])));
        // 支付分支无金额且详情分支也无金额 → None
        assert!(parse_meituan(&v(&["支付成功", "没有金额", "订单详情"])).is_none());
    }

    // —— 京东 ——

    #[test]
    fn jd_pay_cashier() {
        let t = v(&[
            "支付成功",
            "¥23.45，共优惠¥0.00",
            "订单编号：12345678",
            "查看订单",
        ]);
        assert!(is_jd_pay(
            "com.jingdong.app.mall",
            "com.jd.lib.cashier.complete.view.CashierCompleteActivity",
            &t
        ));
        let p = parse_jd_pay(&t).unwrap();
        assert_eq!(p.amount_cents, Some(2345));
        assert_eq!(p.account.unwrap(), "京东支付");
        assert_eq!(p.remark.unwrap(), "京东订单");
    }

    #[test]
    fn jd_pay_baitiao() {
        let t = v(&[
            "下单成功",
            "¥100.00，共优惠¥5.00",
            "白条付款",
            "订单编号：JD1",
            "查看订单",
        ]);
        assert!(is_jd_pay("com.jd.waimai", "other", &t));
        let p = parse_jd_pay(&t).unwrap();
        assert_eq!(p.amount_cents, Some(10000));
        assert_eq!(p.account.unwrap(), "京东白条");
        assert_eq!(p.preferential_cents, 500);
    }

    #[test]
    fn jd_detail_expense() {
        let t = v(&["账单详情", "测试商店", "88.00", "交易成功", "订单编号：JD2"]);
        assert!(is_jd_detail("com.jingdong.app.mall", &t));
        let p = parse_jd_detail(&t).unwrap();
        assert_eq!(p.kind, BillKind::Expense);
        assert_eq!(p.amount_cents, Some(8800));
        assert_eq!(p.remark.unwrap(), "测试商店");
    }

    #[test]
    fn jd_detail_transfer_baitiao() {
        let t = v(&[
            "账单详情",
            "京东白条还款单",
            "100.00",
            "还款成功",
            "还款详情",
            "订单编号：JD3",
        ]);
        assert!(is_jd_detail("com.jingdong.app.mall", &t));
        // 白条还款是内部划转：记成支出会与消费重复。
        assert!(parse_jd_detail(&t).is_none());
    }

    #[test]
    fn jd_pay_prefers_actual_paid_and_skips_discount_shipping() {
        // 有实付标签时优先实付，不被运费/红包抵扣/商品金额带偏。
        let t = v(&[
            "支付成功",
            "运费¥8.00",
            "红包抵扣¥5.00",
            "商品金额 30.00元",
            "实付 23.45元",
            "查看订单",
        ]);
        assert!(is_jd_pay("com.jingdong.app.mall", "other", &t));
        assert_eq!(parse_jd_pay(&t).unwrap().amount_cents, Some(2345));

        // 无标签时跳过含红包/运费/券/总计的候选节点。
        let t2 = v(&[
            "支付成功",
            "运费¥8.00",
            "红包抵扣¥5.00",
            "券¥3.00",
            "总计 30.00元",
            "¥23.45",
            "查看订单",
        ]);
        assert_eq!(parse_jd_pay(&t2).unwrap().amount_cents, Some(2345));
    }

    #[test]
    fn jd_negative_cases() {
        // 京东金融包不支持支付页规则
        assert!(!is_jd_pay(
            "com.jd.jrapp",
            "com.jd.lib.cashier.complete.view.CashierCompleteActivity",
            &v(&["支付成功", "查看订单", "订单编号：X"])
        ));
        // 非账单页
        assert!(!is_jd_detail(
            "com.jingdong.app.mall",
            &v(&["首页", "京东", "搜索"])
        ));
        // 支付页金额不再强依赖「，共优惠¥」；只有 ¥23.45 也能解析。
        let t = v(&["支付成功", "¥23.45", "订单编号：X", "查看订单"]);
        assert!(is_jd_pay("com.jingdong.app.mall", "other", &t));
        assert_eq!(parse_jd_pay(&t).unwrap().amount_cents, Some(2345));
    }

    // —— 抖音 ——

    #[test]
    fn douyin_pay_page() {
        let t = v(&["支付成功", "¥23.45", "支付方式", "零钱", "完成"]);
        assert!(is_douyin_pay(&t));
        let p = parse_douyin_pay(&t).unwrap();
        assert_eq!(p.amount_cents, Some(2345));
        assert_eq!(p.kind, BillKind::Expense);
        assert_eq!(p.account.unwrap(), "抖音零钱"); // 零钱 → 抖音零钱
        assert_eq!(p.remark.unwrap(), "抖音订单");
    }

    #[test]
    fn douyin_pay_yuefu() {
        let t = v(&[
            "支付成功",
            "抖音月付，确认收货后付款¥66.00",
            "支付方式",
            "抖音月付",
            "完成",
        ]);
        assert!(is_douyin_pay(&t));
        let p = parse_douyin_pay(&t).unwrap();
        assert_eq!(p.amount_cents, Some(6600));
        assert_eq!(p.account.unwrap(), "抖音月付");
    }

    #[test]
    fn douyin_detail_expense() {
        let t = v(&[
            "账单详情",
            "测试零食店",
            "12.34",
            "订单编号",
            "DY123",
            "申请电子交易凭证",
        ]);
        assert!(is_douyin_detail("com.ss.android.ugc.aweme", &t));
        // 抖音子包前缀同样命中
        assert!(is_douyin_detail("com.ss.android.ugc.aweme.lite", &t));
        let p = parse_douyin_detail(&t).unwrap();
        assert_eq!(p.kind, BillKind::Expense);
        assert_eq!(p.amount_cents, Some(1234));
        assert_eq!(p.remark.unwrap(), "测试零食店");
    }

    #[test]
    fn douyin_detail_withdraw() {
        let t = v(&[
            "账单详情",
            "抖音零钱提现到银行卡",
            "45.00",
            "申请电子交易凭证",
        ]);
        assert!(is_douyin_detail("com.ss.android.ugc.livelite", &t));
        let p = parse_douyin_detail(&t).unwrap();
        assert_eq!(p.kind, BillKind::Transfer);
        assert_eq!(p.amount_cents, Some(4500));
        assert_eq!(p.account.unwrap(), "抖音");
    }

    #[test]
    fn douyin_yuefu_repay() {
        // 月付还款是内部划转：不再产出草稿。
        let t = v(&["还款详情", "抖音月付", "108.00", "付款方式", "支付宝"]);
        assert!(is_douyin_yuefu(&t));
        assert!(is_douyin_detail("com.ss.android.ugc.aweme", &t));
        assert!(parse_douyin_detail(&t).is_none());
    }

    #[test]
    fn douyin_negative_cases() {
        // 非账单页
        assert!(!is_douyin_detail(
            "com.ss.android.ugc.aweme",
            &v(&["首页", "视频", "我"])
        ));
        // 无支付成功标志
        assert!(!is_douyin_pay(&v(&["¥23.45", "支付方式", "零钱", "完成"])));
        // 详情页无金额 → 解析失败
        let t = v(&["账单详情", "当前状态", "处理中"]);
        assert!(is_douyin_detail("com.ss.android.ugc.aweme", &t));
        assert!(parse_douyin_detail(&t).is_none());
    }

    // —— 淘宝/天猫 ——

    /// 确认页 + 密码框/校验中/人脸/加载中都是未完成页：不记账，避免取消支付也落草稿。
    #[test]
    fn taobao_confirm_with_password_dialog_is_not_recorded() {
        for extra in [
            "请输入支付密码",
            "正在校验",
            "人脸检测中",
            "正在加载中，请稍后...",
        ] {
            let t = v(&[
                "23.45",
                "账号",
                "test@example.com",
                "交易方式",
                "账户余额",
                "确认交易",
                extra,
            ]);
            assert!(!is_taobao_pay(&t), "{extra} 不应命中");
        }
        // 确认页（付款前）本身也不记。
        let confirm = v(&[
            "合计:",
            "88.00元",
            "账号",
            "abc",
            "交易方式",
            "花呗",
            "确认付款",
            "请输入支付密码",
        ]);
        assert!(!is_taobao_pay(&confirm));
    }

    #[test]
    fn taobao_success_page_records_once() {
        let t = v(&["支付成功", "88.00元", "查看订单", "返回首页"]);
        assert!(is_taobao_pay(&t));
        let p = parse_taobao_body("com.taobao.taobao", &t).unwrap();
        assert_eq!(p.amount_cents, Some(8800));
        let out = crate::parse(crate::PageInput {
            version: crate::VersionInfo::default(),
            package: "com.taobao.taobao",
            activity: "x",
            texts: &t,
            now_ms: 1_760_000_000_000,
            utc_offset_ms: 0,
            hour: 12,
            extra_ali_activities: &[],
        });
        assert_eq!(out.page, PageKind::PaySuccess);
        assert_eq!(out.draft.unwrap().amount, 8800);
    }

    #[test]
    fn taobao_prestore_amount() {
        let t = v(&[
            "合计:",
            "88.00元",
            "账号",
            "abc",
            "交易方式",
            "花呗",
            "支付成功",
            "查看订单",
        ]);
        assert!(is_taobao_pay(&t));
        let p = parse_taobao_body("com.taobao.taobao", &t).unwrap();
        assert_eq!(p.amount_cents, Some(8800));
        assert_eq!(p.account.unwrap(), "花呗");
    }

    #[test]
    fn tmall_strong_end() {
        let t = v(&["12.30", "支付宝账号", "user@x.com", "账户余额", "付款成功"]);
        assert!(is_taobao_pay(&t));
        let p = parse_taobao_body("com.tmall.wireless", &t).unwrap();
        assert_eq!(p.amount_cents, Some(1230));
        assert_eq!(p.account.unwrap(), "支付宝");
        assert_eq!(p.remark.unwrap(), "天猫购物");
    }

    #[test]
    fn taobao_negative_cases() {
        // 仅弱终态（密码框）无确认页标志 → 不触发
        assert!(!is_taobao_pay(&v(&["正在加载中", "请稍后...", "加载中"])));
        // 确认页但无终态标志（纯确认页等用户操作）→ 不触发
        assert!(!is_taobao_pay(&v(&[
            "88.00",
            "账号",
            "abc",
            "交易方式",
            "花呗",
            "确认付款"
        ])));
        // 无关页面
        assert!(!is_taobao_pay(&v(&["首页", "搜索", "购物车"])));
        // 有账户但无任何金额 → 0 金额透出（原 m("0.00") 行为；账户取「支付宝账号」+2 节点）
        let t = v(&["支付宝账号", "test", "user@x.com", "支付成功", "查看订单"]);
        let p = parse_taobao_body("com.taobao.taobao", &t).unwrap();
        assert_eq!(p.amount_cents, Some(0));
        assert_eq!(p.account.unwrap(), "user@x.com");
    }

    // —— classify 分发 ——

    #[test]
    fn classify_dispatch() {
        let up = v(&["支付成功", "¥5.00", "付款方式", "零钱"]);
        assert_eq!(
            classify("com.unionpay", "x", &up),
            Some((PageKind::PaySuccess, Target::UnionPayPay))
        );
        let dy = v(&["账单详情", "店", "9.90", "申请电子交易凭证"]);
        assert_eq!(
            classify("com.ss.android.ugc.aweme.lite", "x", &dy),
            Some((PageKind::BillDetail, Target::DouyinDetail))
        );
        let mt = v(&["账单详情", "店", "9.90", "交易成功"]);
        assert_eq!(
            classify("com.dianping.v1", "x", &mt),
            Some((PageKind::BillDetail, Target::Meituan))
        );
        let jd = v(&["支付成功", "¥9.90，共优惠¥0.00", "订单编号：1", "查看订单"]);
        assert_eq!(
            classify("com.jingdong.app.mall", "x", &jd),
            Some((PageKind::PaySuccess, Target::JdPay))
        );
        let tb = v(&["12.30", "支付宝账号", "u", "账户余额", "付款成功"]);
        assert_eq!(
            classify("com.tmall.wireless", "x", &tb),
            Some((PageKind::PaySuccess, Target::Taobao))
        );
        let pdd = v(&["账单详情", "店", "9.90", "支付时间", "2026"]);
        assert_eq!(
            classify("com.xunmeng.pinduoduo", "x", &pdd),
            Some((PageKind::BillDetail, Target::Pdd))
        );
        let dcep = v(&["转钱成功", "老王", "9.90", "备注"]);
        assert_eq!(
            classify("cn.gov.pbc.dcep", "x", &dcep),
            Some((PageKind::PaySuccess, Target::DcepPay))
        );
        // 无关包名
        assert!(classify("com.example", "x", &up).is_none());
    }

    #[test]
    fn parse_dispatch_by_target() {
        let pdd = v(&[
            "账单详情",
            "店",
            "9.90",
            "支付时间",
            "2026-01-01",
            "商户订单号",
            "P1",
        ]);
        let p = parse(Target::Pdd, "com.xunmeng.pinduoduo", &pdd).unwrap();
        assert_eq!(p.amount_cents, Some(990));
        let tb = v(&["12.30", "支付宝账号", "u", "账户余额", "付款成功"]);
        let p2 = parse(Target::Taobao, "com.tmall.wireless", &tb).unwrap();
        assert_eq!(p2.remark.unwrap(), "天猫购物");
    }

    #[test]
    fn other_package_gate() {
        assert!(is_other_package("com.unionpay"));
        assert!(is_other_package("com.ss.android.ugc.aweme.lite"));
        assert!(is_other_package("com.sankuai.meituan.takeoutnew"));
        assert!(is_other_package("cn.gov.pbc.dcep"));
        assert!(is_other_package("com.jd.jrapp"));
        assert!(!is_other_package("com.tencent.mm"));
        assert!(!is_other_package("com.eg.android.AlipayGphone"));
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod v2_kernel_parity_tests {
    use super::*;
    use crate::v2::budget::Budget;
    use crate::v2::kernels::{self, UnionpayState};

    fn vs(items: &[&str]) -> Vec<String> {
        items.iter().map(|s| (*s).to_string()).collect()
    }

    #[test]
    fn to_cents_and_extract_number_match_builtin() {
        let mut b = Budget::new_event();
        for s in [
            "0.00",
            "0",
            "-0.00",
            "12.34",
            "-12.34",
            "+5.60",
            "12.345",
            "9999999.00",
            "10000000.00",
            "1,234.56",
            "abc",
            "",
        ] {
            assert_eq!(
                kernels::to_cents(s, &mut b).unwrap(),
                to_cents(s),
                "to_cents({s:?})"
            );
        }
        for s in [
            "",
            "0.00",
            "¥1,234.56元",
            "共 12 件 3.45 元",
            "12..3",
            "123.",
            ".5",
            "a12b34.56c",
            "无数字",
            "99999999999.99",
        ] {
            assert_eq!(
                kernels::extract_number(s, &mut b).unwrap(),
                extract_number(s),
                "extract_number({s:?})"
            );
        }
    }

    #[test]
    fn pdd_split_pay_matches_builtin() {
        let mut b = Budget::new_event();
        let cases: &[(Vec<&str>, usize)] = &[
            (vec!["支付方式", "多多钱包：¥10.00\n微信支付：¥5.00"], 0),
            (vec!["支付方式", "多多钱包：¥10.00", "微信支付：¥5.00"], 0),
            (vec!["支付方式", "多多钱包：¥10.00"], 0),
            (vec!["支付方式", "多多钱包：10.00\n微信支付：¥5.00"], 0),
            (vec!["支付方式", "招商银行储蓄卡"], 0),
            (vec!["支付方式"], 0),
            (vec!["支付方式", "支付宝"], 5),
        ];
        for (items, idx) in cases {
            let t = vs(items);
            let (acct, multi) = pdd_split_pay(&t, *idx);
            let st = kernels::pdd_split_pay(&t, Some(*idx as i64), &mut b).unwrap();
            assert_eq!(st.account, acct, "pdd_split_pay account ({items:?}, {idx})");
            assert_eq!(st.multi, multi, "pdd_split_pay multi ({items:?}, {idx})");
        }
        // 负索引 / None 边界
        let t = vs(&["支付方式", "支付宝"]);
        let st_neg = kernels::pdd_split_pay(&t, Some(-1), &mut b).unwrap();
        assert!(!st_neg.multi && st_neg.account.is_none());
        let st_none = kernels::pdd_split_pay(&t, None, &mut b).unwrap();
        assert!(!st_none.multi && st_none.account.is_none());
    }

    #[test]
    fn unionpay_split_node_matches_builtin_including_25_field_order() {
        let mut b = Budget::new_event();
        let sequences: &[&[&str]] = &[
            &[
                "交易状态成功 交易类型消费 商户名称星巴克 订单时间 2026-01-01 付款卡号6222****1234 -¥32.50",
            ],
            &[
                "交易状态成功 交易类型信用卡还款 信用卡卡号4321 扣款时间 12:00 交易金额 ¥100.00",
            ],
            &[
                "交易状态成功 乘车线路地铁1号线 支付方式云闪付 交易时间 08:30 ¥4.00",
            ],
            // 跨段状态延续 + 收入触发收款卡
            &[
                "交易状态成功 +¥200.00",
                "收款卡招商银行",
            ],
            // 付款卡号 与 付款卡 顺序副作用（25 字段链）
            &[
                "交易状态成功 付款卡号1111",
                "付款卡2222 订单编号999 订单金额¥5.00",
            ],
            &[
                "交易状态成功 交易类型转账 商户名称店名 优惠抵扣¥1.00 银行名称工行 交易流水号123 付款凭证号456 手机号码138 面值10 用户号789 转入卡号000 转出金额10 收款方附言hi",
            ],
        ];
        for seq in sequences {
            let mut p = OtherParsed::new(BillKind::Expense);
            let mut found = false;
            let mut st: Option<UnionpayState> = None;
            for node in *seq {
                unionpay_split_node(node, &mut p, &mut found);
                st = Some(kernels::unionpay_split_node(node, st, &mut b).unwrap());
                assert_eq!(
                    kernels::unionpay_mixed_node(node),
                    node.contains("交易") && node.contains("状态") && node.contains("时间")
                );
            }
            let st = st.unwrap();
            let expected_kind = match p.kind {
                BillKind::Expense => "expense",
                BillKind::Income => "income",
                BillKind::Transfer => "transfer",
            };
            assert_eq!(st.kind, expected_kind, "kind seq={seq:?}");
            assert_eq!(st.account, p.account, "account seq={seq:?}");
            assert_eq!(st.account2, p.account2, "account2 seq={seq:?}");
            assert_eq!(st.remark, p.remark, "remark seq={seq:?}");
            assert_eq!(st.shop, p.shop, "shop seq={seq:?}");
            assert_eq!(st.amount, p.amount_cents, "amount seq={seq:?}");
            assert_eq!(st.found, found, "found seq={seq:?}");
        }
    }
}
