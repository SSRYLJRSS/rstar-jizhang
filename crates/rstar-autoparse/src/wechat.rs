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
    "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyNewDetailUI",
    "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyNewReceiveUI",
    "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyNotHookReceiveUI",
    "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyBeforeDetailUI",
    "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyBusiReceiveUI",
    "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyBusiDetailUI",
    "com.tencent.mm.plugin.wallet_index.ui.OrderHandlerUI",
    "com.tencent.mm.plugin.aa.ui.PaylistAAUI",
    "com.tencent.mm.plugin.wallet.balance.ui.WalletBalanceResultUI",
];

/// 是否微信红包相关 activity（详情页与打开/领取过渡页）。
///
/// 实测详情页是 `LuckyMoneyNewDetailUI`（收/发共用），`LuckyMoneyDetailUI` /
/// `LuckyMoneyBusiDetailUI` 按等价文本页兼容；这些名字都落在同一前缀下。
/// 活动缓存可能滞后一步：详情页的内容事件带着上一个红包 activity（如
/// `LuckyMoneyNewReceiveUI`）派发。若只认详情 activity，这类事件会落到通用
/// 收入分支，把封面图的 `图片` 当备注再记一笔。
pub fn is_lucky_money_activity(activity: &str) -> bool {
    activity.starts_with("com.tencent.mm.plugin.luckymoney.")
}

/// 微信红包详情页识别结果。
///
/// 方向只能由页面强标记决定：收发详情页共用 activity、标题都是「X的红包」，
/// 收发气泡的文本与 id 也相同（2026-12-12 真机证据）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RedPacket {
    /// 领取后的收款详情：`已存入零钱(通)` + 独立小数金额。
    Receive {
        /// 金额（分）。
        amount_cents: i64,
        /// `微信零钱通` 或 `微信零钱`。
        account: String,
        /// 标题里的发送者（`X的红包` 的 X）；缺失时用固定文案。
        sender: Option<String>,
    },
    /// 自己发出的红包详情：合并句 `N个红包共X元`（群红包即总额）。
    Send {
        /// 金额（分）。
        amount_cents: i64,
    },
    /// 红包详情页但证据不足/冲突/已过期：明确不记，也不回落到旧规则。
    NotRecordable,
}

/// 识别微信红包页（任意 `luckymoney` activity，见 [`is_lucky_money_activity`]）。
///
/// 返回 `None` 表示不是红包页，调用方继续走原有页面规则；
/// 返回 `Some(NotRecordable)` 表示「确实是红包页，但这一页不该记账」。
/// 方向只由页面强标记决定，activity 只负责把红包页与通用规则隔离开。
pub fn classify_red_packet(activity: &str, texts: &[String]) -> Option<RedPacket> {
    if !is_lucky_money_activity(activity) {
        return None;
    }
    // 过期/退回页：不记收入、也不重复记支出（本轮不做自动冲正）。
    if has_any(texts, &["已过期", "已退还", "已失效"])
        || has_contains(texts, "未领取的红包，将于24小时后发起退款")
    {
        return Some(RedPacket::NotRecordable);
    }
    let save_marker = has_contains(texts, "已存入零钱通") || has_contains(texts, "已存入零钱");
    let totals = send_totals(texts);
    // 收发强标记同时出现是异常页：宁可漏记也不猜方向。
    if save_marker && !totals.is_empty() {
        return Some(RedPacket::NotRecordable);
    }
    if save_marker {
        // 长串优先：`已存入零钱通` 含 `已存入零钱` 前缀，顺序不能反。
        let account = if has_contains(texts, "已存入零钱通") {
            "微信零钱通"
        } else {
            "微信零钱"
        };
        // 收群红包未验：出现多个独立金额时无法判定头部，按不记处理。
        let amounts: Vec<i64> = texts.iter().filter_map(|t| bare_cents(t)).collect();
        return Some(match amounts.as_slice() {
            [amount_cents] => RedPacket::Receive {
                amount_cents: *amount_cents,
                account: account.to_string(),
                sender: packet_sender(texts),
            },
            _ => RedPacket::NotRecordable,
        });
    }
    if !totals.is_empty() {
        // 多个合并句且总额不一致同样视为异常页。
        if totals.iter().any(|t| *t != totals[0]) {
            return Some(RedPacket::NotRecordable);
        }
        return Some(RedPacket::Send {
            amount_cents: totals[0],
        });
    }
    Some(RedPacket::NotRecordable)
}

/// 微信红包草稿的来源标记前缀（收/发各一个完整值）。
///
/// bridge 的 `store_once` 据此走 5 分钟红包去重键，绕过通用 7 天事件键。
pub const RP_SOURCE_PREFIX: &str = "auto:wechat:redpacket";
/// 收款红包草稿来源。
pub const RP_SOURCE_IN: &str = "auto:wechat:redpacket_in";
/// 发出红包草稿来源。
pub const RP_SOURCE_OUT: &str = "auto:wechat:redpacket_out";

/// 草稿来源是否红包事件。
pub fn is_red_packet_source(source: &str) -> bool {
    source.starts_with(RP_SOURCE_PREFIX)
}

/// 独立小数金额节点（`^\d+\.\d{2}$`）：收款详情页的金额是单独 TextView。
fn bare_cents(text: &str) -> Option<i64> {
    let s = text.trim();
    let (int_part, frac) = s.split_once('.')?;
    if int_part.is_empty()
        || !int_part.chars().all(|c| c.is_ascii_digit())
        || frac.len() != 2
        || !frac.chars().all(|c| c.is_ascii_digit())
    {
        return None;
    }
    // 0 元不是有效账单：按缺金额处理，避免占位页产草稿。
    super::common::parse_amount(s).filter(|v| *v > 0)
}

/// 合并句 `N个红包共X元` 的总额（分），无则 None。
///
/// 金额只从合并句取：领取列表里也有 `0.01元`，群红包取列表会取错人。
/// 不要求整段以「元」结尾：真机上同一 TextView 可能带状态尾巴
/// （`…元，已领取`）或空格（`… 元`），从 `个红包共` 之后取连续数字/千分位/
/// 小数点即可，后面跟什么不影响。
fn group_total(text: &str) -> Option<i64> {
    let (count, rest) = text.trim().split_once("个红包共")?;
    let count = count.trim();
    if count.is_empty() || !count.chars().all(|c| c.is_ascii_digit()) {
        return None;
    }
    match count.parse::<u32>() {
        Ok(n) if n > 0 => {}
        _ => return None,
    }
    let body: String = rest
        .trim_start()
        .chars()
        .take_while(|c| c.is_ascii_digit() || *c == ',' || *c == '.')
        .filter(|c| *c != ',')
        .collect();
    if body.is_empty() {
        return None;
    }
    super::common::parse_amount(&body).filter(|v| *v > 0)
}

/// 所有合并句的总额（保持节点顺序）。
fn send_totals(texts: &[String]) -> Vec<i64> {
    texts.iter().filter_map(|t| group_total(t)).collect()
}

/// 收款详情标题 `X的红包` → `X`。
fn packet_sender(texts: &[String]) -> Option<String> {
    texts.iter().find_map(|t| {
        let name = t.trim().strip_suffix("的红包")?;
        (!name.is_empty()).then(|| name.to_string())
    })
}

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
        && has_transfer_terminal(texts)
}

/// 转账/零钱通完成终态：过渡页（输入/确认页）没有这些词时不得记账。
fn has_transfer_terminal(texts: &[String]) -> bool {
    super::common::has_payment_success(texts)
        || has_any(
            texts,
            &[
                "转账成功",
                "已存入",
                "已到账",
                "转入成功",
                "转出成功",
                "提现成功",
            ],
        )
}

/// 收款页（原 B()）：收款详情 且非群收款。
pub fn is_receive_page(texts: &[String]) -> bool {
    if super::common::has_payment_failed(texts) || super::common::is_refund_marker(texts) {
        return false;
    }
    has_all(texts, &["收款详情"])
        && !has_prefix(texts, "群收款")
        && (has_any(texts, &["已收钱", "已存入经营账户", "收款成功"])
            || has_contains(texts, "到账"))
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
///
/// 注意：activity 的语义（转账/红包/零钱通）由 [`activity_kind`] 先判定，
/// 这里不再「activity 命中即 true」——否则零钱页余额、转账详情都会被记成支出。
pub fn is_bill_page(_activity: &str, texts: &[String]) -> bool {
    // 失败/待支付/退款页一律不记（退款由用户自行处理）。
    if super::common::has_payment_failed(texts) || super::common::is_refund_marker(texts) {
        return false;
    }
    // 红包已由 classify 的详情页分支处理（收/发/过期）；旧 w3「含的红包即收入」
    // 会把发送方详情页和带「返回」的填金额页记成收入，故不再保留兜底。
    // w5 支付成功：必须有钱包结果页 activity 或订单号证据。
    // 旧实现只看文本，聊天里出现「支付成功/完成」也会被当成付款（2026-12-09 审查 S0）。
    if has_all(texts, &["支付成功"])
        && has_any(texts, &["完成", "返回商家"])
        && !has_contains(texts, "状态")
        && !has_contains(texts, "单号")
        && !texts.iter().any(|t| t == "浮窗")
        && !texts.iter().any(|t| t == "查看账单详情")
        && !texts.iter().any(|t| t == "订单支付成功通知")
    {
        return has_any(texts, &["交易单号", "商户单号"]) || !looks_like_chat_activity(_activity);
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

/// 聊天/会话与内嵌网页（`LauncherUI` / `ChattingUI` / `MMWebViewUI`）：
/// 这些页面里的「支付成功 + 完成」可能只是聊天或文章内容，必须拿到订单号才算支付结果。
fn looks_like_chat_activity(activity: &str) -> bool {
    activity.contains("ChattingUI")
        || activity.contains("LauncherUI")
        || activity.contains("WebView")
}

/// activity → 页面语义。返回 None 表示「需要文本证据」（零钱页/品牌收银台/订单页）。
///
/// 原版把 `WECHAT_ACTIVITIES` 一律当支付成功，导致零钱页余额被记支出、
/// 转账被记支出、收红包被记支出；这里按 activity 家族拆开。
fn activity_kind(activity: &str, texts: &[String]) -> Option<PageKind> {
    if !WECHAT_ACTIVITIES.contains(&activity) {
        return None;
    }
    if activity.contains("Remittance") {
        // 转账详情页保持原判定；RemittanceUI/RemittanceBusiUI 是输入/确认页，
        // 必须有完成终态文本才算转账成功。
        if activity.contains("RemittanceDetailUI") {
            return Some(PageKind::TransferSuccess);
        }
        return has_transfer_terminal(texts).then_some(PageKind::TransferSuccess);
    }
    // 红包页不在这里判定：`classify` 已先交给 `classify_red_packet`，任何
    // luckymoney activity 都只能走红包分支，绝不回落到通用收入。
    if activity.contains("PaylistAAUI") {
        return Some(PageKind::ReceiveSuccess);
    }
    if activity.contains("WalletBalanceResultUI") {
        // 零钱结果页也可能是余额展示；必须有转账/提现终态证据才记账。
        if has_any(
            texts,
            &["转账成功", "已到账", "已转入", "已转出", "提现成功"],
        ) {
            return Some(PageKind::TransferSuccess);
        }
        return None;
    }
    if activity.contains("WalletLqtSaveFetchFinishUI") {
        return Some(PageKind::TransferSuccess);
    }
    // 零钱页/品牌收银台/订单页：必须靠 w2–w6 文本证据
    None
}

/// 页面场景映射（ADR-0082）：与 `classify` 的分支一一对应，返回稳定 scene_id。
pub fn scene_for(activity: &str, texts: &[String], page: PageKind) -> crate::catalog::SceneId {
    use crate::catalog::SceneId;
    if is_lqt_save_input(activity, texts) || is_lqt_save_finish(activity) || is_cash_out_page(texts)
    {
        return SceneId::WechatTransfer;
    }
    if is_receive_page(texts) {
        return SceneId::WechatReceive;
    }
    if let Some(kind) = activity_kind(activity, texts) {
        return match kind {
            PageKind::ReceiveSuccess => SceneId::WechatReceive,
            PageKind::TransferSuccess => SceneId::WechatTransfer,
            _ => SceneId::WechatPaySuccess,
        };
    }
    if is_bill_page(activity, texts) {
        if texts.first().is_some_and(|t| t.ends_with("发起的群收款")) {
            return SceneId::WechatReceive;
        }
        return SceneId::WechatPaySuccess;
    }
    if is_bill_detail(texts) {
        return SceneId::WechatBillDetail;
    }
    match page {
        PageKind::ReceiveSuccess => SceneId::WechatReceive,
        PageKind::TransferSuccess => SceneId::WechatTransfer,
        PageKind::BillDetail => SceneId::WechatBillDetail,
        PageKind::PaySuccess => SceneId::WechatPaySuccess,
        PageKind::Unknown => SceneId::Unknown,
    }
}

/// 页面分类汇总。
pub fn classify(activity: &str, texts: &[String]) -> (PageKind, bool) {
    // 无任何文本节点（无障碍 getSource() 为 null / 节点被回收）时无法判定页面：
    // 白名单 activity 也不能无条件命中，否则下游按下标取文本会越界。
    if texts.is_empty() {
        return (PageKind::Unknown, false);
    }
    // 失败/待支付 → 不记；退款（且不是成功页）→ 不记。
    if super::common::has_payment_failed(texts)
        || (super::common::is_refund_marker(texts) && !super::common::has_payment_success(texts))
    {
        return (PageKind::Unknown, false);
    }
    // 红包详情页必须在 activity_kind/is_bill_page 之前判定：收发共用 activity，
    // 旧规则会把发送方详情页（标题同样是「X的红包」）记成收入。
    if let Some(rp) = classify_red_packet(activity, texts) {
        return match rp {
            RedPacket::Receive { .. } => (PageKind::ReceiveSuccess, true),
            RedPacket::Send { .. } => (PageKind::PaySuccess, true),
            RedPacket::NotRecordable => (PageKind::Unknown, false),
        };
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
    if let Some(kind) = activity_kind(activity, texts) {
        return (kind, true);
    }
    if is_bill_page(activity, texts) {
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
        // 2b) WebView 合并节点："支付方式 零钱" / "支付方式：零钱" / "支付方式，零钱"
        for t in texts {
            for key in ["支付方式", "付款方式", "支付工具", "资金渠道"] {
                if let Some(rest) = t.strip_prefix(key) {
                    let v = rest
                        .trim_start_matches([':', '：', ' ', '，'])
                        .replace(' ', "");
                    if !v.is_empty() && v != "更改" {
                        return Some(v);
                    }
                }
            }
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

    /// 收款详情：`已存入零钱` + 独立小数金额 → 收入。
    #[test]
    fn red_packet_receive_is_income() {
        let t = v(&[
            "返回",
            "<发送者>的红包",
            "恭喜发财，大吉大利",
            "0.01",
            "元",
            "已存入零钱，可直接提现",
        ]);
        let (page, ok) = classify(
            "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyNewDetailUI",
            &t,
        );
        assert_eq!(page, PageKind::ReceiveSuccess);
        assert!(ok);
    }

    /// 发送方详情：合并句 `N个红包共X元` → 支出（旧 w3 会把它记成收入）。
    #[test]
    fn red_packet_send_detail_is_expense() {
        let t = v(&[
            "返回",
            "<自己的>红包",
            "1个红包共0.01元",
            "<接收者>",
            "0.01元",
            "18:01",
        ]);
        let (page, ok) = classify(
            "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyNewDetailUI",
            &t,
        );
        assert_eq!(page, PageKind::PaySuccess);
        assert!(ok);
    }

    /// 合并句容忍状态尾巴/空格：真机同一节点可能带「，已领取」等后缀。
    #[test]
    fn group_total_tolerates_trailing_text_and_spaces() {
        for (text, cents) in [
            ("1个红包共0.01元，恭喜发财", 1),
            ("1个红包共0.01元 ", 1),
            ("1个红包共0.01 元", 1),
            ("1个红包共1,234.56元，已领取", 123_456),
            ("2个红包共0.02元", 2),
        ] {
            assert_eq!(group_total(text), Some(cents), "{text}");
        }
        // 只有前缀/金额不完整时不猜。
        assert_eq!(group_total("1个红包共"), None);
        assert_eq!(group_total("个红包共0.01元"), None);
        assert_eq!(group_total("0个红包共0.01元"), None);
        assert_eq!(group_total("1个红包共0元"), None);
    }

    /// 过期/退回页：两个方向都不命中，也不回落到旧「的红包即收入」。
    #[test]
    fn red_packet_expired_is_unknown() {
        for extra in ["已过期", "已退还", "已失效"] {
            let t = v(&["返回", "<对方>的红包", "1个红包共0.01元", extra]);
            let (page, ok) = classify(
                "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyNewDetailUI",
                &t,
            );
            assert_eq!(page, PageKind::Unknown, "{extra}");
            assert!(!ok, "{extra}");
        }
    }

    /// 详情页缺少强标记（如未领取/填金额页文案）时不记，不能再靠「的红包」兜底。
    #[test]
    fn red_packet_detail_without_marker_is_unknown() {
        let t = v(&[
            "返回",
            "<发送者>的红包",
            "恭喜发财，大吉大利",
            "未领取的红包，将于24小时后发起退款",
        ]);
        let (page, ok) = classify(
            "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyNewDetailUI",
            &t,
        );
        assert_eq!(page, PageKind::Unknown);
        assert!(!ok);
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
    fn wallet_page_is_not_expense() {
        let t = v(&["零钱", "¥1,234.56", "充值", "提现", "账单", "常见问题"]);
        let (page, ok) = classify(
            "com.tencent.mm.plugin.offline.ui.WalletOfflineCoinPurseUI",
            &t,
        );
        assert_eq!(page, PageKind::Unknown);
        assert!(!ok);
    }

    #[test]
    fn remittance_is_transfer() {
        let t = v(&[
            "转账详情",
            "¥100.00",
            "当前状态",
            "交易成功",
            "交易单号",
            "4200001234567890",
        ]);
        let (page, ok) = classify("com.tencent.mm.plugin.remittance.ui.RemittanceDetailUI", &t);
        assert_eq!(page, PageKind::TransferSuccess);
        assert!(ok);
        assert_eq!(find_amount(&t), Some((1, "100.00".to_string())));
    }

    /// 红包页只认红包强标记：通用分支不再把「已存入零钱 + 带符号金额」记成收入。
    #[test]
    fn lucky_money_page_without_red_packet_evidence_is_not_recorded() {
        let t = v(&["¥8.88", "已存入零钱"]);
        let (page, ok) = classify(
            "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyNewReceiveUI",
            &t,
        );
        assert_eq!(page, PageKind::Unknown);
        assert!(!ok);
    }

    /// 红包页的活动缓存可能停在上一个 luckymoney activity：详情树仍必须走红包分支。
    #[test]
    fn stale_lucky_money_activity_still_classifies_as_red_packet() {
        let t = v(&[
            "图片",
            "返回",
            "更多",
            "<发送者>的红包",
            "恭喜发财，大吉大利",
            "0.01",
            "元",
            "已存入零钱，可直接提现",
        ]);
        for act in [
            "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyNewDetailUI",
            "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyNewReceiveUI",
            "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyBeforeDetailUI",
            "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyBusiReceiveUI",
        ] {
            let rp = classify_red_packet(act, &t);
            assert!(
                matches!(
                    rp,
                    Some(RedPacket::Receive {
                        amount_cents: 1,
                        ..
                    })
                ),
                "act={act} rp={rp:?}"
            );
            let (page, ok) = classify(act, &t);
            assert_eq!(page, PageKind::ReceiveSuccess, "act={act}");
            assert!(ok, "act={act}");
        }
    }

    /// 已知的红包详情页必须都被「红包 activity」前缀覆盖。
    #[test]
    fn detail_activities_are_covered_by_prefix() {
        for act in [
            "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyNewDetailUI",
            "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyDetailUI",
            "com.tencent.mm.plugin.luckymoney.ui.LuckyMoneyBusiDetailUI",
        ] {
            assert!(is_lucky_money_activity(act), "act={act}");
        }
        assert!(!is_lucky_money_activity(
            "com.tencent.mm.plugin.wallet_index.ui.WalletBrandUI"
        ));
    }

    #[test]
    fn webview_bill_list_is_not_pay_success() {
        let t = v(&[
            "账单",
            "全部账单",
            "交易单号",
            "4200001234567890",
            "支付方式",
            "零钱",
            "商户",
            "某某商店",
            "-23.45",
        ]);
        let (page, ok) = classify("com.tencent.mm.ui.MMWebViewUI", &t);
        assert_ne!(page, PageKind::PaySuccess);
        assert!(!ok, "账单列表不能在未识别交易前被当成支付成功");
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
        assert_eq!(find_account(&v(&["支付方式 零钱"])).unwrap(), "零钱");
        assert_eq!(find_account(&v(&["支付方式：零钱"])).unwrap(), "零钱");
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

    #[test]
    fn transition_pages_require_success_terminal() {
        let lqt_form = v(&["转入方式", "零钱", "¥1234.56"]);
        assert!(!is_lqt_save_input(
            "com.tencent.mm.plugin.wallet.balance.ui.lqt.WalletLqtSaveFetchUI",
            &lqt_form
        ));
        let lqt_done = v(&["转入方式", "零钱", "转入成功"]);
        assert!(is_lqt_save_input(
            "com.tencent.mm.plugin.wallet.balance.ui.lqt.WalletLqtSaveFetchUI",
            &lqt_done
        ));

        for act in [
            "com.tencent.mm.plugin.remittance.ui.RemittanceUI",
            "com.tencent.mm.plugin.remittance.ui.RemittanceBusiUI",
        ] {
            let pending = v(&["转账", "¥100.00", "确认"]);
            let (page, ok) = classify(act, &pending);
            assert_eq!(page, PageKind::Unknown, "act={act}");
            assert!(!ok, "act={act}");

            let done = v(&["转账成功", "¥100.00"]);
            assert_eq!(
                classify(act, &done).0,
                PageKind::TransferSuccess,
                "act={act}"
            );
        }
        // 详情页规则保持。
        let detail = v(&["转账详情", "¥100.00", "交易成功"]);
        assert_eq!(
            classify(
                "com.tencent.mm.plugin.remittance.ui.RemittanceDetailUI",
                &detail
            )
            .0,
            PageKind::TransferSuccess
        );
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod v2_kernel_parity_tests {
    use super::*;
    use crate::v2::budget::Budget;
    use crate::v2::kernels;

    fn vs(items: &[&str]) -> Vec<String> {
        items.iter().map(|s| (*s).to_string()).collect()
    }

    #[test]
    fn bare_cents_matches_builtin() {
        let mut b = Budget::new_event();
        for s in [
            "0.00",
            "-0.00",
            "-1.00",
            "+1.00",
            "0.01",
            "12.34",
            " 9.99 ",
            "12.3",
            "12.345",
            "1,234.56",
            "¥12.34",
            "9999999.00",
            "10000000.00",
            ".50",
            "abc",
            "",
        ] {
            assert_eq!(
                kernels::bare_cents(s, &mut b).unwrap(),
                bare_cents(s),
                "bare_cents({s:?})"
            );
        }
    }

    #[test]
    fn group_total_matches_builtin() {
        let mut b = Budget::new_event();
        for s in [
            "1个红包共0.00元",
            "0个红包共1.00元",
            "1个红包共0.01元",
            "3个红包共12.34元",
            "2个红包共 1,234.56元，已领取",
            "5个红包共 88 元",
            "2个红包共元",
            "2.5个红包共1.00元",
            "abc个红包共1.00元",
            "共10.00元",
            " 4 个红包共0.50元",
            "",
        ] {
            let expected = group_total(s).map(|amount| {
                let c = s
                    .trim()
                    .split_once("个红包共")
                    .unwrap()
                    .0
                    .trim()
                    .parse::<i64>()
                    .unwrap();
                (c, amount)
            });
            assert_eq!(
                kernels::group_total(s, "个红包共", &mut b).unwrap(),
                expected,
                "group_total({s:?})"
            );
        }
    }

    #[test]
    fn packet_sender_matches_builtin() {
        let mut b = Budget::new_event();
        let cases: &[&[&str]] = &[
            &["张三的红包"],
            &["的红包", "李四的红包"],
            &["  王五的红包  "],
            &["无关文本", "已存入零钱"],
            &[],
            &["A的红包", "B的红包"],
        ];
        for items in cases {
            let t = vs(items);
            assert_eq!(
                kernels::packet_sender(&t, &mut b).unwrap(),
                packet_sender(&t),
                "packet_sender({items:?})"
            );
        }
    }
}
