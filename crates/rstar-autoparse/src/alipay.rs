//! 支付宝规则（移植自原 App `a4/a.java`，见 docs/research/app-autoparser.md §2）。

use super::common::{has_all, has_any, has_contains, index_of};
use crate::PageKind;

pub const PKG_ALIPAY: &str = "com.eg.android.AlipayGphone";
/// 网商银行（与支付宝共用详情页规则；`parse` 分发到 `parse_alipay`）。
pub const PKG_MYBANK: &str = "com.mybank.android.phone";

/// 支付宝可记录页判定（原 A()）。activity 名单可由配置扩展（AutoParserConfig.ali）。
pub fn is_bill_page(activity: &str, texts: &[String], extra_ali_activities: &[String]) -> bool {
    // 失败/待支付/退款页不得产出草稿（退款按产品决定直接忽略）。
    if super::common::has_payment_failed(texts) || super::common::is_refund_marker(texts) {
        return false;
    }
    let success = super::common::has_payment_success(texts);
    if activity == "com.alipay.android.msp.ui.views.MspContainerActivity"
        && has_any(texts, &["计算中"])
    {
        return false; // 结算中，等待下一条事件
    }
    // 收银台容器本身也可能是「确认付款/支付失败」页；必须同时看到成功终态。
    // 旧实现只看 activity，优惠券详情/失败页都会被记成支付成功（2026-12-09 审查 S0）。
    if activity == "com.alipay.android.msp.ui.views.MspContainerActivity"
        || activity == "com.alipay.android.msp.ui.views.MspUniRenderActivity"
    {
        return success;
    }
    if extra_ali_activities.iter().any(|a| a == activity) {
        return success;
    }
    // a3 支付成功页
    if has_all(texts, &["支付成功"])
        && has_any(texts, &["交易方式", "付款方式", "碰一下立减"])
        && has_all(texts, &["完成"])
    {
        return true;
    }
    // a4 提现（账户间划转：记成支出会与消费重复，不产出草稿）
    // a5 商家码/付款码页（支付前页面：不产出草稿）
    // a6 信用卡还款（内部划转：不产出草稿）
    false
}

/// NFC 碰一碰（原 z()）。
pub fn is_nfc_page(activity: &str, texts: &[String]) -> bool {
    if super::common::has_payment_failed(texts) || super::common::is_refund_marker(texts) {
        return false;
    }
    let success = super::common::has_payment_success(texts);
    if activity == "com.alipay.android.phone.businesscommon.ucdp.nfc.activity.NResPageActivity"
        || activity == "com.alipay.android.phone.nfcpay.ui.NfcPayActivity"
    {
        return success;
    }
    // 「安全支付中」是过程态；旧实现把「支付成功+计算中」判成功，会提前记账。
    if has_all(texts, &["支付成功"]) && has_any(texts, &["计算中"]) {
        return false;
    }
    has_any(texts, &["碰一下"]) && has_contains(texts, "安全支付中") && success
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

/// 页面分类 + 显式场景（ADR-0082）。
pub fn classify_scene(
    package: &str,
    activity: &str,
    texts: &[String],
    extra_ali_activities: &[String],
) -> (PageKind, bool, crate::catalog::SceneId) {
    use crate::catalog::SceneId;
    let mybank = package == PKG_MYBANK;
    if is_nfc_page(activity, texts) {
        let scene = if mybank {
            SceneId::MybankPaySuccess
        } else {
            SceneId::AlipayPaySuccess
        };
        return (PageKind::PaySuccess, true, scene);
    }
    if is_bill_page(activity, texts, extra_ali_activities) {
        // 页面更细的类型按关键词推断
        if has_all(texts, &["还款信用卡", "还款金额"]) {
            let scene = if mybank {
                SceneId::MybankTransfer
            } else {
                SceneId::AlipayTransfer
            };
            return (PageKind::TransferSuccess, true, scene);
        }
        if has_any(texts, &["提现成功", "转出中，提现申请已提交"]) {
            let scene = if mybank {
                SceneId::MybankTransfer
            } else {
                SceneId::AlipayTransfer
            };
            return (PageKind::TransferSuccess, true, scene);
        }
        let scene = if mybank {
            SceneId::MybankPaySuccess
        } else {
            SceneId::AlipayPaySuccess
        };
        return (PageKind::PaySuccess, true, scene);
    }
    if is_detail_page(texts) {
        let scene = if mybank {
            SceneId::MybankBillDetail
        } else {
            SceneId::AlipayBillDetail
        };
        return (PageKind::BillDetail, true, scene);
    }
    (PageKind::Unknown, false, SceneId::Unknown)
}

/// 页面分类（入口判定汇总）。返回 (page, is_recordable)。
#[allow(dead_code)] // 旧测试/兼容调用保留；解析入口已改用 classify_scene
pub fn classify(
    activity: &str,
    texts: &[String],
    extra_ali_activities: &[String],
) -> (PageKind, bool) {
    let (page, recordable, _) = classify_scene(PKG_ALIPAY, activity, texts, extra_ali_activities);
    (page, recordable)
}

/// 饿了么特例（原 x()）：节点 i 的下一节点是"右箭头"。
#[allow(dead_code)] // WP-03b 深度解析使用
pub fn eleme_arrow(texts: &[String], i: usize) -> bool {
    i + 4 < texts.len() && texts[i + 1] == "右箭头"
}

/// 金额标签（裸整数只有紧跟这些标签才可信）。
const AMOUNT_LABELS: &[&str] = &[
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
/// 单号/时间类提示词：相邻节点出现时，整数不当金额。
const ORDER_HINTS: &[&str] = &["单号", "流水", "尾号", "时间", "日期"];
/// 支付结果页上下文：允许无标签的裸整数金额（仍排除年份）。
const PAY_CONTEXT: &[&str] = &["支付成功", "付款成功", "收款成功", "转账成功"];

fn is_year_like(s: &str) -> bool {
    s.len() == 4
        && s.parse::<i32>()
            .map(|v| (1900..=2100).contains(&v))
            .unwrap_or(false)
}

/// 查找金额文本（分层，避免「2026」「100」被当金额）：
/// 1) 带 ¥/￥ 的节点，跳过 0 元；
/// 2) 带小数点的节点（可带「元」后缀）；
/// 3) 裸整数仅在有金额标签、带「元」、或支付成功页上下文时接受；
///    排除年份、单号/时间相邻节点。
pub fn find_amount(texts: &[String]) -> Option<(usize, String)> {
    // 0) 实付/支付金额/付款金额/订单金额 标签优先：有标签时不被前面的优惠/划线价带偏。
    const PRIORITY_LABELS: &[&str] = &["实付", "付款金额", "支付金额", "订单金额", "实付金额"];
    if let Some(hit) = super::common::labeled_amount(texts, PRIORITY_LABELS) {
        return Some(hit);
    }

    // 1) 货币符号
    let mut zero: Option<(usize, String)> = None;
    for (i, t) in texts.iter().enumerate() {
        let Some(rest) = t.strip_prefix('¥').or_else(|| t.strip_prefix('￥')) else {
            continue;
        };
        let body = rest.trim().replace(',', "");
        let body = body.strip_suffix('元').unwrap_or(&body).to_string();
        if !super::common::is_amount_text(&body) {
            continue;
        }
        let v = super::common::parse_amount(&body).unwrap_or(0);
        if v > 0 {
            return Some((i, body));
        }
        if zero.is_none() {
            zero = Some((i, body));
        }
    }

    // 只有 0 元（如「¥0.00」价格划线/优惠行）时不立即返回：页面别处可能还有
    // 不带 ¥ 的真实金额，早退会让 2)/3) 永远走不到、整笔被上游当 0 丢弃。
    // 因此把 0 元留作最后兜底，先尝试 2) 小数与 3) 裸整数。

    // 2) 小数（可带「元」后缀）
    for (i, t) in texts.iter().enumerate() {
        let plain = t.trim().replace(',', "");
        let body = plain.strip_suffix('元').unwrap_or(&plain);
        if body.contains('.') && super::common::is_amount_text(body) {
            return Some((i, body.to_string()));
        }
    }

    // 3) 裸整数：必须有上下文
    let pay_context = texts
        .iter()
        .any(|t| PAY_CONTEXT.iter().any(|k| t.contains(k)));
    for (i, t) in texts.iter().enumerate() {
        let plain = t.trim().replace(',', "");
        let with_yuan = plain.ends_with('元');
        let body = plain.strip_suffix('元').unwrap_or(&plain);
        if body.contains('.') || !super::common::is_amount_text(body) {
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
            .any(|s| ORDER_HINTS.iter().any(|k| s.contains(k)));
        if near_order {
            continue;
        }
        let labeled = with_yuan || AMOUNT_LABELS.iter().any(|k| prev.contains(k));
        if labeled || pay_context {
            return Some((i, body.to_string()));
        }
    }
    // 兜底：2)/3) 都没找到才返回 0 元（上游会把 0 元草稿过滤掉）。
    zero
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
    fn msp_activity_requires_success() {
        // 只有 activity + 金额、没有成功终态：收银台/优惠券页不能记账。
        let t = v(&["¥5.00", "订单信息"]);
        let (page, ok) = classify(
            "com.alipay.android.msp.ui.views.MspContainerActivity",
            &t,
            &[],
        );
        assert_eq!(page, PageKind::Unknown);
        assert!(!ok);

        let ok_texts = v(&["支付成功", "¥5.00", "交易方式", "余额", "完成"]);
        let (page, ok) = classify(
            "com.alipay.android.msp.ui.views.MspContainerActivity",
            &ok_texts,
            &[],
        );
        assert_eq!(page, PageKind::PaySuccess);
        assert!(ok);
    }

    #[test]
    fn msp_failed_page_is_not_recorded() {
        let t = v(&["支付失败", "¥5.00", "订单信息"]);
        let (_, ok) = classify(
            "com.alipay.android.msp.ui.views.MspContainerActivity",
            &t,
            &[],
        );
        assert!(!ok);
    }

    #[test]
    fn amount_layers_reject_year_and_bare_integer() {
        assert_eq!(find_amount(&v(&["2026"])), None);
        assert_eq!(find_amount(&v(&["100"])), None);
        assert_eq!(find_amount(&v(&["订单号", "4200001234", "100"])), None);
        assert_eq!(
            find_amount(&v(&["2026", "23.45"])),
            Some((1, "23.45".to_string()))
        );
        assert_eq!(
            find_amount(&v(&["0", "23.45"])),
            Some((1, "23.45".to_string()))
        );
    }

    #[test]
    fn amount_layers_accept_context() {
        assert_eq!(find_amount(&v(&["¥100"])), Some((0, "100".to_string())));
        assert_eq!(
            find_amount(&v(&["100.00"])),
            Some((0, "100.00".to_string()))
        );
        assert_eq!(find_amount(&v(&["8.88元"])), Some((0, "8.88".to_string())));
        assert_eq!(
            find_amount(&v(&["金额", "100"])),
            Some((1, "100".to_string()))
        );
        assert_eq!(
            find_amount(&v(&["支付成功", "100", "完成"])),
            Some((1, "100".to_string()))
        );
        assert_eq!(
            find_amount(&v(&["¥0.00", "¥23.45"])),
            Some((1, "23.45".to_string()))
        );
        // B5 回归：页面同时有「¥0.00」与不带符号的小数时，0 元不得早退挡住
        // 2) 小数层，否则整笔会被上游当 0 丢弃。
        assert_eq!(
            find_amount(&v(&["¥0.00", "23.45"])),
            Some((1, "23.45".to_string()))
        );
        // 只有 0 元时仍回退到 0.00（上游会把 0 元草稿过滤掉）。
        assert_eq!(find_amount(&v(&["¥0.00"])), Some((0, "0.00".to_string())));
    }

    #[test]
    fn withdraw_page_is_ignored() {
        // 提现是账户间划转，不是消费；记成支出会与消费重复，由用户自行处理。
        let t = v(&["提现金额", "¥100.00", "提现成功", "完成"]);
        let (_, ok) = classify("com.some.Other", &t, &[]);
        assert!(!ok);
    }

    #[test]
    fn nfc_page() {
        let t = v(&["碰一下", "支付成功", "¥5.00", "完成"]);
        let (_, ok) = classify("com.alipay.android.phone.nfcpay.ui.NfcPayActivity", &t, &[]);
        assert!(ok);
        // 仍在支付中：不记
        let pending = v(&["碰一下", "安全支付中", "¥5.00"]);
        let (_, ok) = classify(
            "com.alipay.android.phone.nfcpay.ui.NfcPayActivity",
            &pending,
            &[],
        );
        assert!(!ok);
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

    #[test]
    fn amount_prefers_labeled_actual_paid() {
        let t = v(&[
            "账单详情",
            "评论",
            "账单备注",
            "原价 ¥30.00",
            "优惠 ¥7.00",
            "实付 23.00元",
        ]);
        assert_eq!(find_amount(&t), Some((5, "23.00".to_string())));

        let split = v(&["账单详情", "实付", "23.45元", "¥99.99"]);
        assert_eq!(find_amount(&split), Some((2, "23.45".to_string())));
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod v2_kernel_parity_tests {
    use super::*;
    use crate::v2::budget::Budget;
    use crate::v2::kernels::{self, BuiltinMoneyParams};

    fn vs(items: &[&str]) -> Vec<String> {
        items.iter().map(|s| (*s).to_string()).collect()
    }

    #[test]
    fn builtin_money_matches_find_amount_including_zero() {
        let params = BuiltinMoneyParams::default();
        let mut b = Budget::new_event();
        let cases: &[(&[&str], Option<i64>)] = &[
            // 层 0：优先标签（含 0 元）
            (&["原价 ¥30.00", "实付 23.00元"], Some(2300)),
            (&["实付", "23.45元", "¥99.99"], Some(2345)),
            (&["实付 0.00", "¥99.99"], Some(0)),
            (&["付款金额：", "0.00"], Some(0)),
            // 层 1：¥/￥；0 元延后兜底
            (&["支付成功", "¥1,234.56"], Some(123_456)),
            (&["￥0.00"], Some(0)),
            (&["¥0.00", "12.34"], Some(1234)),
            (&["¥-12.34", "19.90"], Some(1990)),
            (&["¥-12.34"], Some(1234)),
            (&["¥0.00", "支付成功", "15"], Some(1500)),
            // 层 2：无符号小数（含 0.00）
            (&["0.00"], Some(0)),
            (&["19.90元"], Some(1990)),
            (&["1,000.05"], Some(100_005)),
            (&["-12.34"], Some(1234)),
            // 层 3：上下文裸整数
            (&["支付成功", "0"], Some(0)),
            (&["支付成功", "2026"], None),
            (&["支付成功", "15"], Some(1500)),
            (&["金额", "88"], Some(8800)),
            (&["10元"], Some(1000)),
            (&["订单号", "123456", "支付成功"], None),
            (&["支付成功", "12345678"], None),
            // 层 4 / 无候选
            (&["无关文本"], None),
            (&[], None),
        ];
        for (items, expect) in cases {
            let t = vs(items);
            let builtin_cents =
                find_amount(&t).and_then(|(_, s)| crate::common::parse_amount(&s).map(i64::abs));
            let v2_cents = kernels::builtin_money(&t, &params, &mut b).unwrap();
            assert_eq!(builtin_cents, *expect, "builtin({items:?})");
            assert_eq!(v2_cents, builtin_cents, "parity({items:?})");
        }
    }
}
