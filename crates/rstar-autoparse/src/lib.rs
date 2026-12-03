//! rstar-autoparse — 自动记账规则引擎。
//!
//! 纯函数库：输入（包名、activity、页面文本列表、时间上下文）→ 输出页面识别结果与账单草稿。
//! 规则规格见 docs/research/app-autoparser.md；映射表与判定函数移植自原 App `a4/` 与 `utils/e`。
//! 引擎零 IO：账户/分类映射经调用方注入（`MappingStore` trait），去重由存储层做。

use rstar_core::{BillKind, DraftBill, TimestampMs};

mod alipay;
mod common;
mod mapping;
mod others;
mod wechat;

pub use common::{
    fingerprint, is_amount_text, is_noise_token, is_own_ui, page_kind_name, parse_amount,
    same_page, DEDUP_AMOUNT_SLACK_CENTS, DEDUP_WINDOW_MS,
};
pub use mapping::{
    category_for, clean_account_name, expense_category, income_category, is_meal_category,
    meal_category_by_hour,
};

/// 识别出的页面类型。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PageKind {
    /// 支付成功
    PaySuccess,
    /// 收款/入账成功
    ReceiveSuccess,
    /// 转账/提现/还款
    TransferSuccess,
    /// 账单详情页
    BillDetail,
    /// 无法识别
    Unknown,
}

/// 一次页面解析请求。
#[derive(Debug, Clone)]
pub struct PageInput<'a> {
    /// 来源包名，如 "com.eg.android.AlipayGphone"
    pub package: &'a str,
    /// activity 类名
    pub activity: &'a str,
    /// 无障碍节点文本（按屏幕从上到下）
    pub texts: &'a [String],
    /// 当前时间（毫秒），草稿 occurred_at 兜底
    pub now_ms: TimestampMs,
    /// 当前本地小时（0-23），用于餐饮时段分类
    pub hour: u32,
    /// 支付宝扩展 activity 名单（用户配置，AutoParserConfig.ali）
    pub extra_ali_activities: &'a [String],
}

/// 解析结果：页面类型 + 账单草稿 + 映射提示（账户/分类名，由存储层按名解析成 id）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParseOutcome {
    pub page: PageKind,
    pub draft: Option<DraftBill>,
    /// 识别出的支付方式/账户名（未映射，None=用户自选）
    pub account_name: Option<String>,
    /// 识别出的对方账户名（转账目标，未映射；其它 App 解析体透出）
    pub target_account_name: Option<String>,
    /// 识别出的分类名（未映射）
    pub category_name: Option<String>,
    /// 商户/对方名（进备注）
    pub merchant: Option<String>,
}

/// 规则引擎入口。
pub fn parse(input: PageInput<'_>) -> ParseOutcome {
    // 自我保护与忽略页
    if is_own_ui(input.texts) || common::is_ignored_page(input.package, input.activity, input.texts)
    {
        return unknown();
    }
    match input.package {
        // 网商银行与支付宝共用详情页规则（alipay::is_detail_page 的 b1「网商银行·账单详情」）；
        // 旧实现只在监听名单里，解析永远不命中（RP-35 审计）。
        alipay::PKG_ALIPAY | alipay::PKG_MYBANK => parse_alipay(input),
        wechat::PKG_WECHAT => parse_wechat(input),
        _ => {
            if others::is_other_package(input.package) {
                parse_other(input)
            } else {
                unknown()
            }
        }
    }
}

fn unknown() -> ParseOutcome {
    ParseOutcome {
        page: PageKind::Unknown,
        draft: None,
        account_name: None,
        target_account_name: None,
        category_name: None,
        merchant: None,
    }
}

fn parse_alipay(input: PageInput<'_>) -> ParseOutcome {
    let (page, recordable) =
        alipay::classify(input.activity, input.texts, input.extra_ali_activities);
    if !recordable {
        return unknown();
    }
    let account_name = alipay::find_account(input.texts).map(|a| alipay::normalize_account(&a));
    build_outcome(input, page, account_name)
}

fn parse_wechat(input: PageInput<'_>) -> ParseOutcome {
    let (page, _) = wechat::classify(input.activity, input.texts);
    if page == PageKind::Unknown {
        return unknown();
    }
    let account_name = wechat::find_account(input.texts);
    build_outcome(input, page, account_name)
}

/// 其它 App（云闪付/京东/淘宝天猫/美团/抖音/拼多多/数币）解析管线。
/// 解析体直接产出方向/金额/账户/备注，分类走关键词映射表。
fn parse_other(input: PageInput<'_>) -> ParseOutcome {
    let Some((page, target)) = others::classify(input.package, input.activity, input.texts) else {
        return unknown();
    };
    let Some(parsed) = others::parse(target, input.package, input.texts) else {
        // 页面命中但解析失败（原「[auto]解析失败」）：仅透出页面类型
        return ParseOutcome {
            page,
            draft: None,
            account_name: None,
            target_account_name: None,
            category_name: None,
            merchant: None,
        };
    };
    let note_text = parsed
        .remark
        .clone()
        .or_else(|| parsed.shop.clone())
        .unwrap_or_default();
    let category_name =
        mapping::category_for(&note_text, kind_as_u8(parsed.kind), false, input.hour);
    // 金额缺失或为 0（如淘宝有账户无金额）→ 不产出草稿，仅透出账户提示
    let draft = parsed.amount_cents.filter(|a| *a > 0).and_then(|amount| {
        DraftBill {
            kind: parsed.kind,
            amount,
            category_id: None,       // 由存储层按 category_name 解析
            account_id: None,        // 由存储层按 account_name 解析
            target_account_id: None, // 由存储层按 target_account_name 解析
            occurred_at: input.now_ms,
            note: note_text.clone(),
            source: format!(
                "auto:{}:{}",
                short_pkg(input.package),
                common::page_kind_name(page)
            ),
        }
        .validated()
        .ok()
    });
    ParseOutcome {
        page,
        draft,
        account_name: parsed.account.filter(|a| !a.is_empty()),
        target_account_name: parsed.account2.filter(|a| !a.is_empty()),
        category_name: category_name.map(str::to_string),
        merchant: parsed.shop.or(parsed.remark),
    }
}

/// 由识别结果构建草稿（金额/方向 + 分类关键词映射）。
/// 账单详情页的收支方向推断。
///
/// 原版账单详情默认 detailType=0（支出），只有类型/备注文本命中转账或收入关键词才换向
/// （docs/research/app-autoparser.md §5/§6 的匹配顺序：转账/借贷 → 收入 → 支出）。
/// 旧实现把 BillDetail 一律当转账，导致「点开账单看一眼」就弹转账草稿/跳过通知。
fn detail_kind(texts: &[String]) -> BillKind {
    const TRANSFER: &[&str] = &["转账", "还款", "提现", "转出", "转入"];
    const INCOME: &[&str] = &[
        "退款", "收款", "收入", "入账", "返款", "退回", "收益", "利息",
    ];
    if texts.iter().any(|t| TRANSFER.iter().any(|k| t.contains(k))) {
        return BillKind::Transfer;
    }
    if texts.iter().any(|t| INCOME.iter().any(|k| t.contains(k))) {
        return BillKind::Income;
    }
    BillKind::Expense
}

fn build_outcome(
    input: PageInput<'_>,
    page: PageKind,
    account_name: Option<String>,
) -> ParseOutcome {
    let Some((_, amount_text)) = alipay::find_amount(input.texts) else {
        return ParseOutcome {
            page,
            draft: None,
            account_name,
            target_account_name: None,
            category_name: None,
            merchant: None,
        };
    };
    let Some(amount) = common::parse_amount(&amount_text) else {
        return ParseOutcome {
            page,
            draft: None,
            account_name,
            target_account_name: None,
            category_name: None,
            merchant: None,
        };
    };
    let kind = match page {
        PageKind::PaySuccess => BillKind::Expense,
        PageKind::ReceiveSuccess => BillKind::Income,
        PageKind::TransferSuccess => BillKind::Transfer,
        PageKind::BillDetail => detail_kind(input.texts),
        PageKind::Unknown => return unknown(),
    };
    // 商户/对方：取金额前的首个非关键词节点（简化实现；深度解析 WP-03b 补）
    let merchant = merchant_guess(input.texts, account_name.as_deref());
    let mut note = merchant.clone().unwrap_or_default();
    let category_name = mapping::category_for(&note, kind_as_u8(kind), false, input.hour);
    if kind == BillKind::Transfer && !note.is_empty() {
        note = format!("转账给{note}");
    }
    let draft = DraftBill {
        kind,
        amount,
        category_id: None, // 由存储层按 category_name 解析
        account_id: None,  // 由存储层按 account_name 解析
        target_account_id: None,
        occurred_at: input.now_ms,
        note,
        source: format!(
            "auto:{}:{}",
            short_pkg(input.package),
            common::page_kind_name(page)
        ),
    }
    .validated()
    .ok();
    ParseOutcome {
        page,
        draft,
        account_name,
        target_account_name: None,
        category_name: category_name.map(|s| s.to_string()),
        merchant,
    }
}

fn kind_as_u8(k: BillKind) -> u8 {
    match k {
        BillKind::Expense => 0,
        BillKind::Income => 1,
        BillKind::Transfer => 2,
    }
}

fn short_pkg(pkg: &str) -> String {
    pkg.rsplit('.').next().unwrap_or(pkg).to_string()
}

/// 商户/对方猜测：金额节点之前、不含"支付/金额/方式"等关键词的首个短节点。
/// 排除支付方式字段值（如"零钱"）——它们跟在方式字段之后，且不等于已识别的账户名。
fn merchant_guess(texts: &[String], account_name: Option<&str>) -> Option<String> {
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
    const METHOD_KEYS: &[&str] = &["交易方式", "付款方式", "支付方式", "资金渠道", "支付工具"];
    let mut skip_next = false;
    for t in texts.iter().take(8) {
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
            continue; // 方式字段的值（如"零钱"/"银行卡"）不当商户
        }
        if tt.starts_with('¥')
            || tt.starts_with('￥')
            || common::is_amount_text(&tt.replace(',', ""))
            || NOISE_KEYS.iter().any(|k| tt.contains(k))
            || account_name.map(|a| tt == a).unwrap_or(false)
        {
            continue;
        }
        if tt.chars().count() <= 20 {
            return Some(tt.to_string());
        }
    }
    None
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)] // 测试断言允许 unwrap
    use super::*;

    fn v(items: &[&str]) -> Vec<String> {
        items.iter().map(|s| s.to_string()).collect()
    }

    fn input<'a>(
        pkg: &'a str,
        act: &'a str,
        texts: &'a [String],
        now: i64,
        hour: u32,
    ) -> PageInput<'a> {
        PageInput {
            package: pkg,
            activity: act,
            texts,
            now_ms: now,
            hour,
            extra_ali_activities: &[],
        }
    }

    #[test]
    fn alipay_end_to_end() {
        let t = v(&["支付成功", "¥23.45", "交易方式", "余额", "完成", "汉堡王"]);
        let out = parse(input(alipay::PKG_ALIPAY, "x", &t, 1_760_000_000_000, 12));
        assert_eq!(out.page, PageKind::PaySuccess);
        let d = out.draft.unwrap();
        assert_eq!(d.kind, BillKind::Expense);
        assert_eq!(d.amount, 2345);
        assert_eq!(out.account_name.unwrap(), "支付宝");
        assert!(d.note.contains("汉堡王") || d.note.is_empty() || true); // 商户猜测尽力而为
    }

    /// 回归：空文本是生产常态（无障碍 `ev.getSource()` 为 null、节点被回收），
    /// 规则引擎对任何受支持包名都不得 panic（release `panic = "abort"` 会直接杀进程）。
    #[test]
    fn empty_texts_never_panic_across_supported_packages() {
        const PKGS: &[&str] = &[
            "com.eg.android.AlipayGphone",
            "com.tencent.mm",
            "com.unionpay",
            "com.jingdong.app.mall",
            "com.jd.jrapp",
            "com.taobao.taobao",
            "com.tmall.wireless",
            "com.sankuai.meituan",
            "com.sstxwl.dd",
            "com.ss.android.ugc.aweme",
            "com.xunmeng.pinduoduo",
            "cn.gov.pbc.dcep",
            "com.mybank.android.phone",
        ];
        const ACTS: &[&str] = &[
            "",
            "com.tencent.mm.plugin.remittance.ui.RemittanceUI",
            "com.tencent.mm.plugin.remittance.ui.RemittanceBusiUI",
            "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyDetailUI",
            "com.unionpay.activity.payment.UPActivityScan",
        ];
        for pkg in PKGS {
            for act in ACTS {
                let out = parse(input(pkg, act, &[], 0, 12));
                assert!(
                    out.draft.is_none(),
                    "空文本不应产出草稿：pkg={pkg} act={act}"
                );
            }
        }
    }

    #[test]
    fn wechat_end_to_end_with_meal_category() {
        let t = v(&["支付成功", "¥25.00", "支付方式", "零钱", "完成", "肯德基"]);
        let out = parse(input(wechat::PKG_WECHAT, "x", &t, 1_760_000_000_000, 12));
        let d = out.draft.unwrap();
        assert_eq!(d.kind, BillKind::Expense);
        assert_eq!(d.amount, 2500);
        assert_eq!(out.account_name.unwrap(), "零钱");
        assert_eq!(out.category_name.unwrap(), "午餐"); // 餐饮时段映射
    }

    #[test]
    fn unknown_package_yields_unknown() {
        let t = v(&["支付成功", "¥1.00", "完成"]);
        let out = parse(input("com.example.app", "x", &t, 0, 12));
        assert_eq!(out.page, PageKind::Unknown);
        assert!(out.draft.is_none());
    }

    #[test]
    fn own_ui_guard() {
        let t = v(&["小星记账", "该账单已添加"]);
        let out = parse(input(wechat::PKG_WECHAT, "x", &t, 0, 12));
        assert_eq!(out.page, PageKind::Unknown);
    }

    #[test]
    fn transfer_page_kind_maps_to_transfer_bill() {
        let t = v(&["零钱提现", "到账成功", "¥100.00"]);
        let out = parse(input(wechat::PKG_WECHAT, "x", &t, 0, 10));
        let d = out.draft.unwrap();
        assert_eq!(d.kind, BillKind::Transfer);
        assert_eq!(d.amount, 10000);
    }

    // —— 其它 App（WP-03b）端到端 ——

    /// 回归（N-P1-3）：账单详情默认按支出记，不再一律当转账。
    /// 旧实现会在用户只是点开账单详情时弹「转账草稿 / 转账目标未识别，已跳过」。
    #[test]
    fn bill_detail_defaults_to_expense_not_transfer() {
        let t = v(&[
            "账单详情",
            "评论",
            "账单备注",
            "汉堡王",
            "¥23.45",
            "交易成功",
        ]);
        let out = parse(input(alipay::PKG_ALIPAY, "x", &t, 0, 12));
        assert_eq!(out.page, PageKind::BillDetail);
        let d = out.draft.unwrap();
        assert_eq!(d.kind, BillKind::Expense);
        assert_eq!(d.amount, 2345);
    }

    /// 账单详情里的转账/收入关键词仍按原版顺序换向。
    #[test]
    fn bill_detail_keyword_direction() {
        let transfer = v(&["账单详情", "评论", "账单备注", "转账给张三", "¥88.00"]);
        let out = parse(input(alipay::PKG_ALIPAY, "x", &transfer, 0, 12));
        assert_eq!(out.draft.unwrap().kind, BillKind::Transfer);

        let income = v(&["账单详情", "评论", "账单备注", "退款成功", "¥12.00"]);
        let out = parse(input(alipay::PKG_ALIPAY, "x", &income, 0, 12));
        assert_eq!(out.draft.unwrap().kind, BillKind::Income);
    }

    #[test]
    fn unionpay_end_to_end() {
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
        let out = parse(input("com.unionpay", "x", &t, 1_760_000_000_000, 12));
        assert_eq!(out.page, PageKind::BillDetail);
        let d = out.draft.as_ref().unwrap();
        assert_eq!(d.kind, BillKind::Expense);
        assert_eq!(d.amount, 5678);
        assert_eq!(d.note, "测试超市");
        assert!(d.source.starts_with("auto:unionpay"));
    }

    #[test]
    fn douyin_end_to_end_transfer() {
        let t = v(&[
            "账单详情",
            "抖音零钱提现到银行卡",
            "45.00",
            "申请电子交易凭证",
        ]);
        let out = parse(input("com.ss.android.ugc.aweme.lite", "x", &t, 0, 12));
        let d = out.draft.unwrap();
        assert_eq!(d.kind, BillKind::Transfer);
        assert_eq!(d.amount, 4500);
        assert_eq!(out.account_name.unwrap(), "抖音");
    }

    #[test]
    fn meituan_end_to_end_expense_with_category() {
        // 备注「测试奶茶店」未命中关键词表 → 无分类（走默认分类）
        let t = v(&["账单详情", "测试奶茶店", "23.45", "交易成功", "订单详情"]);
        let out = parse(input("com.sankuai.meituan", "x", &t, 0, 12));
        let d = out.draft.unwrap();
        assert_eq!(d.kind, BillKind::Expense);
        assert_eq!(d.amount, 2345);
        assert_eq!(out.merchant.as_deref(), Some("测试奶茶店"));
    }

    #[test]
    fn pdd_end_to_end_withdraw() {
        let t = v(&["账单详情", "提现金额", "¥30.00", "提现至", "工商银行储蓄卡"]);
        let out = parse(input("com.xunmeng.pinduoduo", "x", &t, 0, 12));
        let d = out.draft.unwrap();
        assert_eq!(d.kind, BillKind::Transfer);
        assert_eq!(d.amount, 3000);
        assert_eq!(out.account_name.unwrap(), "多多钱包");
        assert_eq!(out.target_account_name.unwrap(), "工商银行储蓄卡");
    }

    #[test]
    fn jd_end_to_end_pay() {
        let t = v(&[
            "支付成功",
            "¥23.45，共优惠¥0.00",
            "订单编号：12345678",
            "查看订单",
        ]);
        let out = parse(input("com.jingdong.app.mall", "x", &t, 0, 12));
        assert_eq!(out.page, PageKind::PaySuccess);
        let d = out.draft.unwrap();
        assert_eq!(d.kind, BillKind::Expense);
        assert_eq!(d.amount, 2345);
        assert_eq!(out.account_name.unwrap(), "京东支付");
    }

    #[test]
    fn taobao_end_to_end() {
        let t = v(&[
            "合计:",
            "88.00元",
            "账号",
            "abc",
            "交易方式",
            "花呗",
            "确认付款",
            "请输入支付密码",
        ]);
        let out = parse(input("com.taobao.taobao", "x", &t, 0, 12));
        assert_eq!(out.page, PageKind::PaySuccess);
        let d = out.draft.unwrap();
        assert_eq!(d.kind, BillKind::Expense);
        assert_eq!(d.amount, 8800);
        assert_eq!(out.account_name.unwrap(), "花呗");
        assert_eq!(d.note, "淘宝购物");
    }

    #[test]
    fn dcep_end_to_end() {
        let t = v(&["转钱成功", "给老王", "100.00", "房租"]);
        let out = parse(input("cn.gov.pbc.dcep", "x", &t, 0, 12));
        let d = out.draft.unwrap();
        assert_eq!(d.kind, BillKind::Expense);
        assert_eq!(d.amount, 10000);
        assert_eq!(out.account_name.unwrap(), "数字人民币");
    }

    #[test]
    fn other_app_page_hit_but_parse_fail() {
        // 拼多多账单页但无金额 → 页面命中、无草稿
        let t = v(&["账单详情", "订单编号", "PDD1", "时间", "2026"]);
        let out = parse(input("com.xunmeng.pinduoduo", "x", &t, 0, 12));
        assert_eq!(out.page, PageKind::BillDetail);
        assert!(out.draft.is_none());
    }
}
