//! 微信规则（移植自原 App `a4/i.java`，见 docs/research/app-autoparser.md §3）。

use super::common::{has_all, has_any, has_contains, has_prefix};
use crate::PageKind;

pub const PKG_WECHAT: &str = "com.tencent.mm";

/// 微信记账页 activity 名单（原 z() 第一条）。
pub const WECHAT_ACTIVITIES: &[&str] = &[
    "com.tencent.mm.plugin.remittance.ui.RemittanceBusiUI",
    "com.tencent.mm.plugin.remittance.ui.RemittanceUI",
    "com.tencent.mm.plugin.remittance.ui.RemittanceDetailUI",
    "com.tencent.mm.plugin.offline.ui.WalletOfflineCoinPurseUI",
    "com.tencent.mm.plugin.wallet_index.ui.WalletBrandUI",
    "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyDetailUI",
    "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyNewReceiveUI",
    "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyNotHookReceiveUI",
    "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyBeforeDetailUI",
    "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyBusiReceiveUI",
    "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyBusiDetailUI",
    "com.tencent.mm.plugin.wallet_index.ui.OrderHandlerUI",
    "com.tencent.mm.plugin.aa.ui.PaylistAAUI",
    "com.tencent.mm.plugin.wallet.balance.ui.WalletBalanceResultUI",
];

/// 零钱通 activity。
pub fn is_lqt_save_finish(activity: &str) -> bool {
    activity == "com.tencent.mm.plugin.wallet.balance.ui.lqt.WalletLqtSaveFetchFinishUI"
}

#[allow(dead_code)] // WP-03b 使用
pub fn is_lqt_save_progress(activity: &str) -> bool {
    activity == "com.tencent.mm.plugin.wallet.balance.ui.lqt.WalletLqtSaveFetchFinishProgressNewUI"
}

pub fn is_lqt_save_input(activity: &str, texts: &[String]) -> bool {
    activity == "com.tencent.mm.plugin.wallet.balance.ui.lqt.WalletLqtSaveFetchUI"
        && has_all(texts, &["转入方式"])
}

/// 收款页（原 B()）：收款详情 且非群收款。
pub fn is_receive_page(texts: &[String]) -> bool {
    has_all(texts, &["收款详情"]) && !has_prefix(texts, "群收款")
}

/// 零钱提现（原 v()）。
pub fn is_cash_out_page(texts: &[String]) -> bool {
    has_all(texts, &["零钱提现", "到账成功"])
}

/// 微信账单/零钱/零钱通/二维码收款/还款（原 w()）。
pub fn is_bill_detail(texts: &[String]) -> bool {
    if texts.len() < 4 || has_all(texts, &["支付金额"]) || has_all(texts, &["退款金额"]) {
        return false;
    }
    if (has_all(texts, &["账单"]) && has_all(texts, &["常见问题"]))
        || has_all(texts, &["零钱通明细"])
    {
        return false;
    }
    let has_dan_hao = has_contains(texts, "单号");
    if has_dan_hao
        && (has_contains(texts, "状态") || has_all(texts, &["本服务由财付通提供"]))
        && (has_all(texts, &["本服务由财付通提供"])
            || has_all(texts, &["提现单号"])
            || has_all(texts, &["账单服务"])
            || has_all(texts, &["商户单号"]))
    {
        return true; // 微信账单
    }
    if has_dan_hao && has_all(texts, &["交易单号", "零钱通余额"]) {
        return true; // 零钱通明细
    }
    if has_dan_hao
        && has_contains(texts, "时间")
        && (has_all(texts, &["余额"])
            || has_all(texts, &["零钱余额"])
            || has_all(texts, &["退款单号"]))
    {
        return true; // 零钱明细
    }
    if has_dan_hao
        && has_all(texts, &["当前状态"])
        && (has_all(texts, &["已收钱"]) || has_all(texts, &["已存入经营账户"]))
    {
        return true; // 二维码收款
    }
    has_dan_hao && has_contains(texts, "还款成功") && has_contains(texts, "还款金额")
}

/// 微信记账页总判定（原 z()）。
pub fn is_bill_page(activity: &str, texts: &[String]) -> bool {
    if WECHAT_ACTIVITIES.contains(&activity) {
        return true;
    }
    // w2 支付方式选择页
    if (has_any(texts, &["支付方式", "付款方式", "支付工具", "资金渠道"])
        || texts.iter().any(|t| {
            [
                "付款方式，",
                "支付方式，",
                "支付工具，",
                "资金渠道，",
                "支付方式,",
                "付款方式,",
            ]
            .iter()
            .any(|k| t.starts_with(k))
        }))
        && has_any(texts, &["使用密码", "使用指纹", "更改", "请输入支付密码"])
    {
        return true;
    }
    // w3 红包
    if has_all(texts, &["返回"]) && texts.iter().any(|t| t.contains("的红包")) {
        if has_all(texts, &["未领取的红包，将于24小时后发起退款"]) {
            return true;
        }
        if (texts.iter().any(|t| t.contains("个红包共")) && texts.iter().any(|t| t.ends_with("元")))
            || texts.iter().any(|t| t.starts_with("已存入零钱"))
        {
            return true;
        }
    }
    // w4 收付款/付款码
    if has_any(texts, &["收付款", "付款码"]) && has_any(texts, &["向商家付款", "二维码收款"])
    {
        return true;
    }
    // w5 支付成功
    if has_all(texts, &["支付成功"])
        && has_any(texts, &["完成", "返回商家"])
        && !has_contains(texts, "状态")
        && !has_contains(texts, "单号")
        && !texts.iter().any(|t| t == "浮窗")
        && !texts.iter().any(|t| t == "查看账单详情")
        && !texts.iter().any(|t| t == "订单支付成功通知")
    {
        return true;
    }
    // w6 群收款
    if texts.len() > 3
        && texts[0].ends_with("发起的群收款")
        && texts.iter().any(|t| t.contains("¥"))
    {
        return true;
    }
    false
}

/// 页面分类汇总。
pub fn classify(activity: &str, texts: &[String]) -> (PageKind, bool) {
    // 无任何文本节点（无障碍 getSource() 为 null / 节点被回收）时无法判定页面：
    // 白名单 activity 也不能无条件命中，否则下游按下标取文本会越界。
    if texts.is_empty() {
        return (PageKind::Unknown, false);
    }
    if is_lqt_save_input(activity, texts) || is_lqt_save_finish(activity) {
        return (PageKind::TransferSuccess, true);
    }
    if is_cash_out_page(texts) {
        return (PageKind::TransferSuccess, true);
    }
    if is_receive_page(texts) {
        return (PageKind::ReceiveSuccess, true);
    }
    if is_bill_page(activity, texts) {
        if texts.iter().any(|t| t.contains("的红包")) {
            return (PageKind::ReceiveSuccess, true);
        }
        if texts.first().is_some_and(|t| t.ends_with("发起的群收款")) {
            return (PageKind::ReceiveSuccess, true);
        }
        return (PageKind::PaySuccess, true);
    }
    if is_bill_detail(texts) {
        return (PageKind::BillDetail, true);
    }
    (PageKind::Unknown, false)
}

/// 支付方式抽取（原 E(texts)，优先级顺序完整移植）。
pub fn find_account(texts: &[String]) -> Option<String> {
    let candidate: Option<String> = (|| {
        // 1) "支付方式，xxx" 连写（按原文 split('，')[1]，去"已选择"）
        for t in texts {
            for key in ["支付方式，", "付款方式，", "支付工具，", "资金渠道，"]
            {
                if t.starts_with(key) {
                    if let Some(v) = t.split('，').nth(1) {
                        let v = v.replace("已选择", "");
                        if !v.trim().is_empty() {
                            return Some(v.trim().to_string());
                        }
                    }
                }
            }
        }
        // 2) index("支付方式")+1
        if let Some(i) = texts.iter().position(|t| t == "支付方式") {
            return texts.get(i + 1).map(|n| n.replace(' ', ""));
        }
        // 3) "优先使用此支付方式付款"-1
        if let Some(i) = texts.iter().position(|t| t == "优先使用此支付方式付款") {
            if i > 0 {
                return Some(texts[i - 1].replace(' ', ""));
            }
        }
        // 4) "优先使用此付款方式"-1
        if let Some(i) = texts.iter().position(|t| t == "优先使用此付款方式") {
            if i > 0 {
                return Some(texts[i - 1].replace(' ', ""));
            }
        }
        // 5/6) "支付方式,"/"付款方式," 前缀剥离
        for t in texts {
            for key in ["支付方式,", "付款方式,"] {
                if let Some(rest) = t.strip_prefix(key) {
                    let v = rest.replace(",按钮", "").replace(' ', "");
                    if !v.is_empty() {
                        return Some(v);
                    }
                }
            }
        }
        // 7) "付款方式"+1 → 8) "资金渠道"+1 → 9) "支付工具"+1
        for key in ["付款方式", "资金渠道", "支付工具"] {
            if let Some(i) = texts.iter().position(|t| t == key) {
                if let Some(n) = texts.get(i + 1) {
                    return Some(n.replace(' ', ""));
                }
            }
        }
        None
    })();
    // 结果为"更改"时取其后一个节点
    match candidate {
        Some(v) if v == "更改" => {
            let i = texts.iter().position(|t| t == "更改")? + 1;
            texts.get(i).map(|n| n.replace(' ', ""))
        }
        other => other,
    }
}

/// 零钱通转入方式（原 u()）。
#[allow(dead_code)] // WP-03b 使用
pub fn find_transfer_in_method(texts: &[String]) -> Option<String> {
    let i = texts.iter().position(|t| t == "转入方式")? + 1;
    texts.get(i).cloned()
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)] // 测试断言允许 unwrap
    use super::*;
    use crate::alipay::find_amount;

    fn v(items: &[&str]) -> Vec<String> {
        items.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn wechat_pay_success() {
        let t = v(&["支付成功", "¥23.45", "支付方式", "零钱", "完成"]);
        let (page, ok) = classify("com.other.X", &t);
        assert_eq!(page, PageKind::PaySuccess);
        assert!(ok);
        assert_eq!(find_account(&t).unwrap(), "零钱");
    }

    #[test]
    fn wechat_red_packet() {
        let t = v(&["返回", "某某的红包", "¥8.88", "已存入零钱"]);
        let (page, ok) = classify("com.other.X", &t);
        assert_eq!(page, PageKind::ReceiveSuccess);
        assert!(ok);
    }

    #[test]
    fn wechat_bill_detail() {
        let t = v(&[
            "微信支付账单",
            "当前状态",
            "支付成功",
            "支付方式",
            "零钱",
            "交易单号",
            "4200xxx",
            "商户单号",
            "4200yyy",
            "本服务由财付通提供",
        ]);
        let (page, ok) = classify("x", &t);
        assert_eq!(page, PageKind::BillDetail);
        assert!(ok);
    }

    /// 回归：无障碍 `getSource()` 为 null 时文本为空数组，白名单 activity
    /// 不能因此越界（曾在 `texts[0]` 处 index out of bounds，release panic=abort）。
    #[test]
    fn empty_texts_on_watched_activity_does_not_panic() {
        for act in WECHAT_ACTIVITIES {
            let (page, ok) = classify(act, &[]);
            assert_eq!(page, PageKind::Unknown, "activity={act}");
            assert!(!ok, "activity={act}");
        }
    }

    #[test]
    fn group_collect() {
        let t = v(&["张三发起的群收款", "¥10.00", "1/3人", "已收"]);
        let (page, ok) = classify("x", &t);
        assert_eq!(page, PageKind::ReceiveSuccess);
        assert!(ok);
    }

    #[test]
    fn cash_out() {
        let t = v(&["零钱提现", "到账成功", "¥100.00"]);
        let (page, _) = classify("x", &t);
        assert_eq!(page, PageKind::TransferSuccess);
    }

    #[test]
    fn pay_method_extraction() {
        assert_eq!(find_account(&v(&["付款方式，零钱已选择"])).unwrap(), "零钱");
        assert_eq!(find_account(&v(&["支付方式", "银行卡"])).unwrap(), "银行卡");
        // 原实现取关键词上方节点（indexOf-1），关键词须不在首节点
        assert_eq!(
            find_account(&v(&["零钱+", "优先使用此支付方式付款"])).unwrap(),
            "零钱+"
        );
        assert_eq!(
            find_account(&v(&["付款方式", "更改", "零钱"])).unwrap(),
            "零钱"
        );
    }

    #[test]
    fn amount_from_alipay_module() {
        assert_eq!(find_amount(&v(&["¥88.10"])).unwrap().1, "88.10");
    }
}
