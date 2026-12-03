//! 支付宝规则（移植自原 App `a4/a.java`，见 docs/research/app-autoparser.md §2）。

use super::common::{has_all, has_any, has_contains, index_of};
use crate::PageKind;

pub const PKG_ALIPAY: &str = "com.eg.android.AlipayGphone";
/// 网商银行（与支付宝共用详情页规则；`parse` 分发到 `parse_alipay`）。
pub const PKG_MYBANK: &str = "com.mybank.android.phone";

/// 支付宝可记录页判定（原 A()）。activity 名单可由配置扩展（AutoParserConfig.ali）。
pub fn is_bill_page(activity: &str, texts: &[String], extra_ali_activities: &[String]) -> bool {
    if activity == "com.alipay.android.msp.ui.views.MspContainerActivity"
        && has_any(texts, &["计算中"])
    {
        return false; // 结算中，等待下一条事件
    }
    if activity == "com.alipay.android.msp.ui.views.MspContainerActivity"
        || activity == "com.alipay.android.msp.ui.views.MspUniRenderActivity"
        || activity == "com.alipay.android.phone.discovery.envelope.get.SnsCouponDetailActivity"
    {
        return true;
    }
    if extra_ali_activities.iter().any(|a| a == activity) {
        return true;
    }
    // a3 支付成功页
    if has_all(texts, &["支付成功"])
        && has_any(texts, &["交易方式", "付款方式", "碰一下立减"])
        && has_all(texts, &["完成"])
    {
        return true;
    }
    // a4 提现
    if has_all(texts, &["完成"])
        && has_any(texts, &["提现成功", "转出中，提现申请已提交"])
        && has_contains(texts, "提现金额")
    {
        return true;
    }
    // a5 商家码/付款码页
    if has_any(texts, &["向商家付钱", "向商家付款"])
        && has_any(texts, &["点击可查看付款码数字", "二维码收款"])
    {
        return true;
    }
    // a6 信用卡还款
    if has_all(texts, &["还款信用卡", "还款金额"]) && has_contains(texts, "银行处理中")
    {
        return true;
    }
    false
}

/// NFC 碰一碰（原 z()）。
pub fn is_nfc_page(activity: &str, texts: &[String]) -> bool {
    if activity == "com.alipay.android.phone.businesscommon.ucdp.nfc.activity.NResPageActivity"
        || activity == "com.alipay.android.phone.nfcpay.ui.NfcPayActivity"
    {
        return true;
    }
    if has_any(texts, &["碰一下"]) && has_contains(texts, "安全支付中") {
        return true;
    }
    if has_all(texts, &["支付成功"]) && has_any(texts, &["计算中"]) {
        return true;
    }
    false
}

/// 账单详情页族（原 B/C/D/w）。仅 mybank/alipay 包调用。
pub fn is_detail_page(texts: &[String]) -> bool {
    // b1 网商银行
    if has_any(texts, &["网商银行·账单详情"]) {
        return true;
    }
    // b2 支付宝账单详情
    if has_all(texts, &["账单详情", "评论", "账单备注"]) {
        return true;
    }
    // b3 余利宝
    if has_all(texts, &["转入详情", "转入到：余利宝"])
        || has_all(texts, &["转出详情", "从哪转出：余利宝"])
        || (has_all(texts, &["收益详情"])
            && has_any(texts, &["收益发放： 余利宝", "收益发放：余利宝"]))
    {
        return true;
    }
    // b4 详情页族
    if has_any(texts, &["账单详情", "余额明细详情"]) {
        return true;
    }
    if has_all(texts, &["收款详情", "当前状态"]) {
        return true;
    }
    if has_all(texts, &["账单管理", "对此订单有疑问"]) {
        return true;
    }
    if has_any(texts, &["收支详情"]) && texts.iter().any(|t| t.contains("流水号")) {
        return true;
    }
    false
}

/// 账户名规范化（原 u()）。
pub fn normalize_account(name: &str) -> String {
    if name.is_empty() {
        return name.to_string();
    }
    if name == "账户余额" || name == "余额" {
        "支付宝".to_string()
    } else if name.contains("邮储银行信用购") {
        "花呗".to_string()
    } else {
        name.to_string()
    }
}

/// 商户修正（原 v()）：滴滴出行 + 单车/自行车/电动车 → 自行车。
#[allow(dead_code)] // WP-03b 深度解析使用
pub fn fix_merchant(merchant: &str, remark: &str) -> String {
    if merchant == "滴滴出行"
        && (remark.contains("单车") || remark.contains("自行车") || remark.contains("电动车"))
    {
        "自行车".to_string()
    } else {
        merchant.to_string()
    }
}

/// 页面分类（入口判定汇总）。返回 (page, is_recordable)。
pub fn classify(
    activity: &str,
    texts: &[String],
    extra_ali_activities: &[String],
) -> (PageKind, bool) {
    if is_nfc_page(activity, texts) {
        return (PageKind::PaySuccess, true);
    }
    if is_bill_page(activity, texts, extra_ali_activities) {
        // 页面更细的类型按关键词推断
        if has_all(texts, &["还款信用卡", "还款金额"]) {
            return (PageKind::TransferSuccess, true);
        }
        if has_any(texts, &["提现成功", "转出中，提现申请已提交"]) {
            return (PageKind::TransferSuccess, true);
        }
        return (PageKind::PaySuccess, true);
    }
    if is_detail_page(texts) {
        return (PageKind::BillDetail, true);
    }
    (PageKind::Unknown, false)
}

/// 饿了么特例（原 x()）：节点 i 的下一节点是"右箭头"。
#[allow(dead_code)] // WP-03b 深度解析使用
pub fn eleme_arrow(texts: &[String], i: usize) -> bool {
    i + 4 < texts.len() && texts[i + 1] == "右箭头"
}

/// 查找金额文本：优先 ¥/￥ 前缀节点，其次含小数点的节点（通用兜底，深度解析 WP-03b 补）。
pub fn find_amount(texts: &[String]) -> Option<(usize, String)> {
    for (i, t) in texts.iter().enumerate() {
        let mut chars = t.chars();
        if matches!(chars.next(), Some('¥') | Some('￥')) {
            let body: String = chars.collect();
            let body = body.trim().replace(',', "");
            if super::common::is_amount_text(&body) {
                return Some((i, body));
            }
        }
    }
    for (i, t) in texts.iter().enumerate() {
        let plain = t.replace(',', "");
        if super::common::is_amount_text(&plain)
            && (plain.contains('.') || (plain.parse::<i64>().is_ok() && plain.len() <= 9))
        {
            return Some((i, plain));
        }
    }
    None
}

/// 支付宝支付方式抽取：优先「交易方式/付款方式」的下一节点。
pub fn find_account(texts: &[String]) -> Option<String> {
    for key in ["交易方式", "付款方式", "支付方式"] {
        if let Some(i) = index_of(texts, key) {
            if let Some(next) = texts.get(i + 1) {
                let n = next.trim();
                if !n.is_empty() && n != "更改" {
                    return Some(n.to_string());
                }
            }
        }
    }
    // "支付方式，xxx" 连写变体
    for t in texts {
        for key in ["支付方式，", "付款方式，", "资金渠道，"] {
            if let Some(rest) = t.strip_prefix(key) {
                let v = rest.replace("已选择", "").trim().to_string();
                if !v.is_empty() {
                    return Some(v);
                }
            }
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

    #[test]
    fn pay_success_page() {
        let t = v(&["支付成功", "¥23.45", "交易方式", "余额", "完成"]);
        let (page, ok) = classify("com.other.Activity", &t, &[]);
        assert_eq!(page, PageKind::PaySuccess);
        assert!(ok);
    }

    #[test]
    fn msp_activity_but_calculating() {
        let t = v(&["计算中", "¥5.00"]);
        let (_, ok) = classify(
            "com.alipay.android.msp.ui.views.MspContainerActivity",
            &t,
            &[],
        );
        assert!(!ok);
    }

    #[test]
    fn msp_activity_recordable() {
        let t = v(&["¥5.00", "订单信息"]);
        let (page, ok) = classify(
            "com.alipay.android.msp.ui.views.MspContainerActivity",
            &t,
            &[],
        );
        assert_eq!(page, PageKind::PaySuccess);
        assert!(ok);
    }

    #[test]
    fn withdraw_page() {
        let t = v(&["提现金额", "¥100.00", "提现成功", "完成"]);
        let (_, ok) = classify("com.some.Other", &t, &[]);
        assert!(ok);
    }

    #[test]
    fn nfc_page() {
        let (_, ok) = classify(
            "com.alipay.android.phone.nfcpay.ui.NfcPayActivity",
            &[],
            &[],
        );
        assert!(ok);
    }

    #[test]
    fn bill_detail() {
        let t = v(&["账单详情", "评论", "账单备注", "流水号 123"]);
        let (page, ok) = classify("x", &t, &[]);
        assert_eq!(page, PageKind::BillDetail);
        assert!(ok);
    }

    #[test]
    fn normalize_and_fix() {
        assert_eq!(normalize_account("余额"), "支付宝");
        assert_eq!(normalize_account("邮储银行信用购"), "花呗");
        assert_eq!(fix_merchant("滴滴出行", "骑行-单车"), "自行车");
        assert_eq!(fix_merchant("滴滴出行", "快车"), "滴滴出行");
    }

    #[test]
    fn extraction() {
        let t = v(&["支付成功", "¥1,234.56", "交易方式", "余额", "完成"]);
        assert_eq!(find_amount(&t).unwrap().1, "1234.56");
        assert_eq!(find_account(&t).unwrap(), "余额");
    }
}
