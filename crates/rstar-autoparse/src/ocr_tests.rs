#![allow(clippy::unwrap_used, clippy::expect_used)]
use super::*;
use crate::overrides::Overrides;
use crate::SceneId;

const OFFSET_MS: i64 = 8 * 3_600_000;
const WECHAT: &str = "com.tencent.mm";
const ALIPAY: &str = "com.eg.android.AlipayGphone";
const VER: &str = "8.0.50";
const VAL_X: i32 = 480;

fn line(text: &str, left: i32, top: i32) -> OcrLine {
    line_conf(text, left, top, 980)
}

fn line_conf(text: &str, left: i32, top: i32, conf_permille: i32) -> OcrLine {
    let width = (text.chars().count() as i32 * 20).max(60);
    OcrLine {
        text: text.to_string(),
        left,
        top,
        right: left + width,
        bottom: top + 36,
        conf_permille,
    }
}

fn stack(items: &[&str]) -> Vec<OcrLine> {
    items
        .iter()
        .enumerate()
        .map(|(i, t)| line(t, 80, 100 + i as i32 * 60))
        .collect()
}

fn row_pair(pairs: &[(&str, &str)]) -> Vec<OcrLine> {
    let mut out = Vec::new();
    for (i, (label, value)) in pairs.iter().enumerate() {
        let top = 100 + i as i32 * 60;
        out.push(line(label, 80, top));
        if !value.is_empty() {
            out.push(line(value, VAL_X, top));
        }
    }
    out
}

fn shift_lines(lines: &mut [OcrLine], dy: i32) {
    for l in lines {
        l.top += dy;
        l.bottom += dy;
    }
}

fn input<'a>(package: &'a str, version: &'a str, lines: &'a [OcrLine]) -> OcrInput<'a> {
    OcrInput {
        package,
        version: crate::VersionInfo::normalized(Some(version), None),
        lines,
        now_ms: 1_760_000_000_000,
        utc_offset_ms: OFFSET_MS,
        hour: 12,
    }
}

fn expected_ms(year: i64, month: i64, day: i64, hour: i64, minute: i64, second: i64) -> i64 {
    let days = days_from_civil(year, month, day);
    days * 86_400_000 + (hour * 3600 + minute * 60 + second) * 1000 - OFFSET_MS
}

fn parsed_ok(package: &str, version: &str, lines: &[OcrLine]) -> OcrParsed {
    parse_ocr(&input(package, version, lines)).expect("expected parse success")
}

fn pay_lines(amount: &str) -> Vec<OcrLine> {
    row_pair(&[
        ("支付成功", ""),
        ("当前状态", "支付成功"),
        ("支付金额", amount),
        ("商户全称", "美团外卖"),
        ("支付方式", "零钱"),
        ("支付时间", "2026-12-16 12:34:56"),
        ("交易单号", "420000234520261216"),
    ])
}

/// 新微信支付成功页：有“支付成功”头部与独立金额行，但没有“支付金额”标签。
fn wechat_pay_success_standalone_lines(amount: &str) -> Vec<OcrLine> {
    let mut lines = vec![line("支付成功", 80, 100), line(amount, 80, 160)];
    let mut rows = row_pair(&[
        ("当前状态", "支付成功"),
        ("商户全称", "合成商户"),
        ("支付方式", "零钱"),
        ("支付时间", "2026-12-16 12:34:56"),
        ("交易单号", "420000234520261216"),
    ]);
    for l in &mut rows {
        l.top += 180;
        l.bottom += 180;
    }
    lines.extend(rows);
    lines
}

fn simple_pay_page(amount: &str) -> Vec<OcrLine> {
    row_pair(&[
        ("支付成功", ""),
        ("支付金额", amount),
        ("商户全称", "合成商户"),
        ("支付时间", "2026-12-16 12:34:56"),
        ("交易单号", "4200001234567890"),
    ])
}

fn english_lines_with_amount(status: &str, amount: &str) -> Vec<OcrLine> {
    let mut out = Vec::new();
    let mut top = 100;
    out.push(line(status, 80, top));
    top += 60;
    out.push(line("Amount", 80, top));
    out.push(line(amount, VAL_X, top));
    top += 60;
    out.push(line("Merchant", 80, top));
    out.push(line("Synthetic Cafe", VAL_X, top));
    top += 60;
    out.push(line("Payment Time", 80, top));
    out.push(line("2026-12-16 12:34:56", VAL_X, top));
    top += 60;
    out.push(line("Transaction No.", 80, top));
    out.push(line("4200000000000001", VAL_X, top));
    out
}

#[test]
fn wechat_pay_detail_same_line_layout() {
    let lines = pay_lines("-35.20");
    let parsed = parsed_ok(WECHAT, VER, &lines);
    assert_eq!(parsed.rule_id, Some("wechat.ocr.pay_detail"));
    assert_eq!(parsed.currency, "CNY");
    assert!(!parsed.notes.version_unknown);
    assert!(!parsed.notes.low_confidence);
    assert_eq!(parsed.outcome.page, PageKind::PaySuccess);
    let draft = parsed.outcome.draft.as_ref().unwrap();
    assert_eq!(draft.kind, BillKind::Expense);
    assert_eq!(draft.amount, 3520);
    assert_eq!(draft.note, "美团外卖");
    assert_eq!(draft.source, "auto:wechat:ocr_pay_detail");
    assert_eq!(draft.occurred_at, expected_ms(2026, 12, 16, 12, 34, 56));
    assert_eq!(parsed.outcome.merchant.as_deref(), Some("美团外卖"));
    assert_eq!(parsed.outcome.account_name.as_deref(), Some("零钱"));
    assert_eq!(ocr_order_id(&lines).as_deref(), Some("420000234520261216"));
}

#[test]
fn wechat_pay_detail_next_line_layout() {
    let lines = stack(&[
        "支付成功",
        "支付金额",
        "-35.20",
        "商户全称",
        "美团外卖",
        "支付方式",
        "零钱",
        "支付时间",
        "2026-12-16 12:34:56",
        "交易单号",
        "4200 0023 4520 2612 16",
    ]);
    let parsed = parsed_ok(WECHAT, VER, &lines);
    let draft = parsed.outcome.draft.as_ref().unwrap();
    assert_eq!(draft.kind, BillKind::Expense);
    assert_eq!(draft.amount, 3520);
    assert_eq!(draft.note, "美团外卖");
    assert_eq!(parsed.outcome.account_name.as_deref(), Some("零钱"));
    assert_eq!(ocr_order_id(&lines).as_deref(), Some("420000234520261216"));
}

#[test]
fn wechat_pay_detail_old_and_new_layouts_positive() {
    // 旧页面：支付成功 + 支付金额标签配对。
    let old = parsed_ok(WECHAT, VER, &pay_lines("-35.20"));
    assert_eq!(old.rule_id, Some("wechat.ocr.pay_detail"));
    assert_eq!(old.outcome.draft.as_ref().unwrap().amount, 3520);

    // 新页面：没有“支付金额”标签，由独立金额行 + 详情上下文兜底；带符号/无符号均可。
    for amount in ["¥35.20", "-35.20"] {
        let lines = wechat_pay_success_standalone_lines(amount);
        let parsed = parsed_ok(WECHAT, VER, &lines);
        assert_eq!(
            parsed.rule_id,
            Some("wechat.ocr.pay_detail"),
            "amount {amount}"
        );
        assert_eq!(parsed.outcome.page, PageKind::PaySuccess);
        let draft = parsed.outcome.draft.as_ref().unwrap();
        assert_eq!(draft.kind, BillKind::Expense);
        assert_eq!(draft.amount, 3520);
        assert_eq!(draft.note, "合成商户");
        assert_eq!(draft.occurred_at, expected_ms(2026, 12, 16, 12, 34, 56));
        assert_eq!(draft.source, "auto:wechat:ocr_pay_detail");
    }
}

#[test]
fn wechat_pay_detail_relaxed_fail_closed_cases() {
    // 无金额。
    let no_amount = row_pair(&[
        ("支付成功", ""),
        ("当前状态", "支付成功"),
        ("商户全称", "合成商户"),
        ("支付时间", "2026-12-16 12:34:56"),
    ]);
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &no_amount)).unwrap_err(),
        OcrParseError::NoAmount
    );

    // 有独立金额但无详情上下文：不猜。
    let no_context = stack(&["支付成功", "-0.01"]);
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &no_context)).unwrap_err(),
        OcrParseError::NoAmount
    );

    // 多个独立金额候选：歧义。
    let mut multiple = wechat_pay_success_standalone_lines("-35.20");
    multiple.push(line("-0.02", 80, 700));
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &multiple)).unwrap_err(),
        OcrParseError::MultipleAmounts
    );

    // 失败页仍拒绝。
    let mut failed = wechat_pay_success_standalone_lines("-35.20");
    failed.push(line("支付失败", 80, 700));
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &failed)).unwrap_err(),
        OcrParseError::FailedPage
    );

    // 列表页仍拒绝。
    let list = stack(&["支付成功", "-35.20", "全部账单", "-0.01"]);
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &list)).unwrap_err(),
        OcrParseError::ListPage
    );

    // 英文页面只走英文规则，不命中中文 pay_detail。
    let en = english_lines_with_amount("Payment Successful", "US$12.34");
    let parsed = parsed_ok(WECHAT, VER, &en);
    assert_eq!(parsed.rule_id, Some("wechat.ocr.pay_detail_en"));
    assert_eq!(parsed.outcome.draft.as_ref().unwrap().amount, 1234);
}

fn wechat_missing_title_standalone_lines(amount: &str, status: &str) -> Vec<OcrLine> {
    let mut lines = vec![line(amount, 80, 100)];
    let mut rows = row_pair(&[
        ("当前状态", status),
        ("商户全称", "合成商户"),
        ("支付方式", "零钱"),
        ("支付时间", "2026-12-16 12:34:56"),
        ("交易单号", "4200001234567890"),
    ]);
    for l in &mut rows {
        l.top += 60;
        l.bottom += 60;
    }
    lines.extend(rows);
    lines
}

#[test]
fn wechat_missing_title_detail_variants_positive() {
    // 缺“账单详情”标题但保留多项详情锚点：bill_detail 兜底解析支出。
    let labeled = row_pair(&[
        ("当前状态", "已支付"),
        ("付款金额", "12.30"),
        ("商户全称", "合成商户"),
        ("支付方式", "零钱"),
        ("支付时间", "2026-12-16 12:34:56"),
        ("交易单号", "4200001234567890"),
    ]);
    let parsed = parsed_ok(WECHAT, VER, &labeled);
    assert_eq!(parsed.rule_id, Some("wechat.ocr.bill_detail"));
    assert_eq!(parsed.outcome.page, PageKind::BillDetail);
    let draft = parsed.outcome.draft.as_ref().unwrap();
    assert_eq!(draft.kind, BillKind::Expense);
    assert_eq!(draft.amount, 1230);
    assert_eq!(draft.note, "合成商户");
    assert_eq!(draft.occurred_at, expected_ms(2026, 12, 16, 12, 34, 56));
    assert_eq!(draft.source, "auto:wechat:ocr_bill_detail");

    // 缺标题且无金额标签：独立金额行 + 详情上下文仍可解析。
    let standalone = wechat_missing_title_standalone_lines("-12.30", "已支付");
    let parsed = parsed_ok(WECHAT, VER, &standalone);
    assert_eq!(parsed.rule_id, Some("wechat.ocr.bill_detail"));
    assert_eq!(parsed.outcome.draft.as_ref().unwrap().amount, 1230);
    assert_eq!(
        parsed.outcome.draft.as_ref().unwrap().kind,
        BillKind::Expense
    );

    // 缺标题但状态为“支付成功”：pay_detail 仍先命中，页型保持 PaySuccess。
    let pay = wechat_missing_title_standalone_lines("-12.30", "支付成功");
    let parsed = parsed_ok(WECHAT, VER, &pay);
    assert_eq!(parsed.rule_id, Some("wechat.ocr.pay_detail"));
    assert_eq!(parsed.outcome.page, PageKind::PaySuccess);
    assert_eq!(parsed.outcome.draft.as_ref().unwrap().amount, 1230);
}

#[test]
fn wechat_missing_title_fallback_fail_closed_cases() {
    // 仅 2 个详情锚点（缺标题又缺其它锚点）：不放宽到无锚点。
    let mut only_two = row_pair(&[
        ("支付时间", "2026-12-16 12:34:56"),
        ("交易单号", "4200001234567890"),
    ]);
    only_two.push(line("-12.30", 80, 300));
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &only_two)).unwrap_err(),
        OcrParseError::NoRule
    );

    // 有 3 个锚点但没有时间/单号交易锚点：仍不命中。
    let mut no_transaction = row_pair(&[
        ("当前状态", "已支付"),
        ("商户全称", "合成商户"),
        ("支付方式", "零钱"),
    ]);
    no_transaction.push(line("-12.30", 80, 300));
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &no_transaction)).unwrap_err(),
        OcrParseError::NoRule
    );

    // 缺金额：NoAmount。
    let no_amount = row_pair(&[
        ("当前状态", "已支付"),
        ("商户全称", "合成商户"),
        ("支付方式", "零钱"),
        ("支付时间", "2026-12-16 12:34:56"),
        ("交易单号", "4200001234567890"),
    ]);
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &no_amount)).unwrap_err(),
        OcrParseError::NoAmount
    );

    // 多个独立金额候选：MultipleAmounts。
    let mut multiple = wechat_missing_title_standalone_lines("-12.30", "已支付");
    multiple.push(line("-0.02", 80, 700));
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &multiple)).unwrap_err(),
        OcrParseError::MultipleAmounts
    );

    // 失败页：仍按 FailedPage 拒绝。
    let mut failed = wechat_missing_title_standalone_lines("-12.30", "已支付");
    failed.push(line("支付失败", 80, 700));
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &failed)).unwrap_err(),
        OcrParseError::FailedPage
    );

    // 列表页（列表锚点 + 多笔金额）：仍按 ListPage 拒绝。
    let mut list = wechat_missing_title_standalone_lines("-12.30", "已支付");
    list.push(line("全部账单", 80, 700));
    list.push(line("-0.02", 80, 760));
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &list)).unwrap_err(),
        OcrParseError::ListPage
    );

    // 无方向锚点且金额无符号：不猜方向。
    let unsigned = wechat_missing_title_standalone_lines("12.30", "已完成");
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &unsigned)).unwrap_err(),
        OcrParseError::DirectionAmbiguous
    );

    // 版本前缀不匹配仍拒绝。
    let version_bad = wechat_missing_title_standalone_lines("-12.30", "已支付");
    let parsed = parse_ocr(&input(WECHAT, "7.9.0", &version_bad)).unwrap_err();
    assert_eq!(parsed, OcrParseError::VersionMismatch);
}

#[test]
fn wechat_pay_detail_expanded_merchant_remark_account_time_order() {
    // 主商户标签优先于商品说明；商户与备注合并进 note，箭头/空白被清理。
    let lines = row_pair(&[
        ("支付成功", ""),
        ("支付金额", "-35.20"),
        ("商品说明", "合成商品 >"),
        ("商户名称", "合成商户 > "),
        ("付款备注", "合成备注 >> "),
        ("付款方式", "零钱"),
        ("付款时间", "2026-12-16 12:34:56"),
        ("商户单号", "202612161234567890"),
    ]);
    let parsed = parsed_ok(WECHAT, VER, &lines);
    assert_eq!(parsed.rule_id, Some("wechat.ocr.pay_detail"));
    let draft = parsed.outcome.draft.as_ref().unwrap();
    assert_eq!(parsed.outcome.merchant.as_deref(), Some("合成商户"));
    assert_eq!(draft.note, "合成商户 · 合成备注");
    assert_eq!(parsed.outcome.account_name.as_deref(), Some("零钱"));
    assert_eq!(draft.occurred_at, expected_ms(2026, 12, 16, 12, 34, 56));
    assert_eq!(ocr_order_id(&lines).as_deref(), Some("202612161234567890"));

    // 只有商品说明/备注等次选标签：商品说明进 merchant，备注合并进 note。
    let secondary = row_pair(&[
        ("支付成功", ""),
        ("支付金额", "-35.20"),
        ("商品说明", "合成商品 >"),
        ("付款备注", "合成备注 →"),
        ("支付方式", "零钱"),
        ("支付时间", "2026-12-16 12:34:56"),
        ("订单编号", "202612161234567891"),
    ]);
    let parsed = parsed_ok(WECHAT, VER, &secondary);
    let draft = parsed.outcome.draft.as_ref().unwrap();
    assert_eq!(parsed.outcome.merchant.as_deref(), Some("合成商品"));
    assert_eq!(draft.note, "合成商品 · 合成备注");
    assert_eq!(
        ocr_order_id(&secondary).as_deref(),
        Some("202612161234567891")
    );

    // 只有备注：merchant/note 都取备注且 note 不重复。
    let remark_only = row_pair(&[
        ("支付成功", ""),
        ("支付金额", "-35.20"),
        ("备注", "合成备注"),
        ("支付时间", "2026-12-16 12:34:56"),
        ("交易单号", "4200001234567890"),
    ]);
    let parsed = parsed_ok(WECHAT, VER, &remark_only);
    let draft = parsed.outcome.draft.as_ref().unwrap();
    assert_eq!(parsed.outcome.merchant.as_deref(), Some("合成备注"));
    assert_eq!(draft.note, "合成备注");

    // 商户与备注相同：note 不重复同一值。
    let same = row_pair(&[
        ("支付成功", ""),
        ("支付金额", "-35.20"),
        ("商户全称", "同一名称"),
        ("备注", "同一名称"),
        ("支付时间", "2026-12-16 12:34:56"),
        ("交易单号", "4200001234567890"),
    ]);
    let parsed = parsed_ok(WECHAT, VER, &same);
    let draft = parsed.outcome.draft.as_ref().unwrap();
    assert_eq!(parsed.outcome.merchant.as_deref(), Some("同一名称"));
    assert_eq!(draft.note, "同一名称");
}

#[test]
fn wechat_pay_detail_next_line_and_inline_arrows_and_no_label() {
    // 标签与值分行（下一行）且带尾随箭头。
    let next_line = stack(&[
        "支付成功",
        "支付金额",
        "-35.20",
        "商户全称",
        "合成商户 >",
        "备注",
        "合成备注 →",
        "交易时间",
        "2026-12-16 12:34:56",
        "交易订单号",
        "4200001234567890",
    ]);
    let parsed = parsed_ok(WECHAT, VER, &next_line);
    let draft = parsed.outcome.draft.as_ref().unwrap();
    assert_eq!(parsed.outcome.merchant.as_deref(), Some("合成商户"));
    assert_eq!(draft.note, "合成商户 · 合成备注");
    assert_eq!(draft.occurred_at, expected_ms(2026, 12, 16, 12, 34, 56));

    // 标签与值同行内联（冒号分隔）且带箭头。
    let inline = stack(&[
        "支付成功",
        "支付金额：-35.20",
        "商户名称：合成商户 >",
        "备注：合成备注 →",
        "创建时间：2026-12-16 12:34:56",
        "交易单号：4200001234567890",
    ]);
    let parsed = parsed_ok(WECHAT, VER, &inline);
    let draft = parsed.outcome.draft.as_ref().unwrap();
    assert_eq!(parsed.outcome.merchant.as_deref(), Some("合成商户"));
    assert_eq!(draft.note, "合成商户 · 合成备注");

    // 无商户/备注标签时行为不变：非商户字段不会误入 merchant/note。
    let no_labels = row_pair(&[
        ("支付成功", ""),
        ("支付金额", "-35.20"),
        ("付款方式", "零钱"),
        ("支付时间", "2026-12-16 12:34:56"),
        ("交易单号", "4200001234567890"),
    ]);
    let parsed = parsed_ok(WECHAT, VER, &no_labels);
    let draft = parsed.outcome.draft.as_ref().unwrap();
    assert_eq!(parsed.outcome.merchant, None);
    assert_eq!(draft.note, "");
    assert_eq!(parsed.outcome.account_name.as_deref(), Some("零钱"));

    // 商户标签的下一行若是金额行，不当作商户名。
    let amount_as_value = stack(&[
        "支付成功",
        "支付金额",
        "-35.20",
        "商户名称",
        "-0.01",
        "支付时间",
        "2026-12-16 12:34:56",
        "交易单号",
        "4200001234567890",
    ]);
    let parsed = parsed_ok(WECHAT, VER, &amount_as_value);
    let draft = parsed.outcome.draft.as_ref().unwrap();
    assert_eq!(parsed.outcome.merchant, None);
    assert_eq!(draft.note, "");
    assert_eq!(draft.amount, 3520);
}

#[test]
fn wechat_merchant_transfer_positive_variants() {
    fn transfer_lines(amount: &str) -> Vec<OcrLine> {
        let mut lines = vec![
            line("商家转账-来自合成商户", 80, 100),
            line(amount, 80, 160),
        ];
        let mut rows = row_pair(&[
            ("付款商家", "合成公司 >"),
            ("收款方式", "零钱"),
            ("转账时间", "2026年11月22日 13:22:28"),
            ("付款备注", "合成转账备注 →"),
        ]);
        shift_lines(&mut rows, 180);
        lines.extend(rows);
        lines.push(line("付款单号", 80, 520));
        lines.push(line("2026112213222800", VAL_X, 520));
        lines.push(line("00123456", VAL_X, 580));
        lines.push(line("本服务由财付通提供", 80, 640));
        lines
    }

    for amount in ["+0.66", "0.66"] {
        let lines = transfer_lines(amount);
        let parsed = parsed_ok(WECHAT, VER, &lines);
        assert_eq!(
            parsed.rule_id,
            Some("wechat.ocr.merchant_transfer"),
            "amount {amount}"
        );
        assert_eq!(parsed.currency, "CNY");
        assert_eq!(parsed.outcome.page, PageKind::TransferSuccess);
        let draft = parsed.outcome.draft.as_ref().unwrap();
        assert_eq!(draft.kind, BillKind::Income);
        assert_eq!(draft.amount, 66);
        assert_eq!(draft.source, "auto:wechat:ocr_merchant_transfer");
        assert_eq!(draft.occurred_at, expected_ms(2026, 11, 22, 13, 22, 28));
        assert_eq!(parsed.outcome.merchant.as_deref(), Some("合成公司"));
        assert_eq!(draft.note, "合成公司 · 合成转账备注");
        assert_eq!(parsed.outcome.account_name.as_deref(), Some("零钱"));
        assert_eq!(
            ocr_order_id(&lines).as_deref(),
            Some("202611221322280000123456")
        );
        assert!(!parsed.notes.low_confidence);
    }
}

#[test]
fn wechat_merchant_transfer_fail_closed_cases() {
    fn transfer_rows() -> Vec<OcrLine> {
        row_pair(&[
            ("商家转账-来自合成商户", ""),
            ("+0.66", ""),
            ("付款商家", "合成公司"),
            ("收款方式", "零钱"),
            ("转账时间", "2026年11月22日 13:22:28"),
            ("付款单号", "20261122132228001234"),
            ("付款备注", "合成转账备注"),
        ])
    }

    // 只有标题没有详情锚点：NoRule，不按无锚点放宽。
    let title_only = stack(&["商家转账-来自合成商户", "+0.66"]);
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &title_only)).unwrap_err(),
        OcrParseError::NoRule
    );

    // 仅 1 个详情锚点（付款商家）：仍 NoRule。
    let one_detail = stack(&["商家转账-来自合成商户", "+0.66", "付款商家", "合成公司"]);
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &one_detail)).unwrap_err(),
        OcrParseError::NoRule
    );

    // 失败页。
    let mut failed = transfer_rows();
    let top = 100 + (failed.len() as i32 + 2) * 60;
    failed.push(line("转账失败", 80, top));
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &failed)).unwrap_err(),
        OcrParseError::FailedPage
    );

    // 列表页（列表锚点 + 多笔金额）。
    let mut list = transfer_rows();
    list.push(line("全部账单", 80, top));
    list.push(line("-0.02", 80, top + 60));
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &list)).unwrap_err(),
        OcrParseError::ListPage
    );

    // 缺转账时间：规则命中后仍按 NoTime 拒绝。
    let mut no_time = transfer_rows();
    no_time.retain(|l| l.text != "转账时间" && l.text != "2026年11月22日 13:22:28");
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &no_time)).unwrap_err(),
        OcrParseError::NoTime
    );

    // 负号与收入固定 emit 冲突。
    let mut minus = transfer_rows();
    minus[1].text = "-0.66".to_string();
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &minus)).unwrap_err(),
        OcrParseError::DirectionAmbiguous
    );

    // 多个独立金额候选。
    let mut multiple = transfer_rows();
    multiple.push(line("+0.02", 80, top));
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &multiple)).unwrap_err(),
        OcrParseError::MultipleAmounts
    );

    // 版本前缀不匹配仍拒绝。
    let bad_version = transfer_rows();
    assert_eq!(
        parse_ocr(&input(WECHAT, "7.9.0", &bad_version)).unwrap_err(),
        OcrParseError::VersionMismatch
    );
}

#[test]
fn wechat_missing_title_weak_fallback_positive_and_fail_closed() {
    // 弱兜底正例：成功方向锚点 + 商户标签 + 时间/单号锚点 + 独立金额。
    let weak = stack(&[
        "已支付",
        "商户名称",
        "合成商户",
        "支付时间",
        "2026-12-16 12:34:56",
        "-12.30",
    ]);
    let parsed = parsed_ok(WECHAT, VER, &weak);
    assert_eq!(parsed.rule_id, Some("wechat.ocr.bill_detail"));
    let draft = parsed.outcome.draft.as_ref().unwrap();
    assert_eq!(draft.kind, BillKind::Expense);
    assert_eq!(draft.amount, 1230);
    assert_eq!(parsed.outcome.merchant.as_deref(), Some("合成商户"));
    assert_eq!(draft.note, "合成商户");

    // 只有商户标签 + 独立金额且无成功/时间/单号锚点：不盲目放宽。
    let merchant_amount_only = stack(&["商户名称", "合成商户", "-12.30"]);
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &merchant_amount_only)).unwrap_err(),
        OcrParseError::NoRule
    );

    // 有成功与商户锚点但缺时间/单号：NoRule。
    let no_transaction = stack(&["已支付", "商户名称", "合成商户", "-12.30"]);
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &no_transaction)).unwrap_err(),
        OcrParseError::NoRule
    );

    // 有成功与时间锚点但缺商户/商品：NoRule。
    let no_party = stack(&["已支付", "支付时间", "2026-12-16 12:34:56", "-12.30"]);
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &no_party)).unwrap_err(),
        OcrParseError::NoRule
    );

    // 成功+商户+单号但无时间：规则不再报 NoRule，而是保留字段后报 NoTime。
    let order_no_time = stack(&[
        "已支付",
        "商户名称",
        "合成商户",
        "交易单号",
        "4200001234567890",
        "-12.30",
    ]);
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &order_no_time)).unwrap_err(),
        OcrParseError::NoTime
    );

    // 弱兜底仍受失败页词约束。
    let mut failed = stack(&[
        "已支付",
        "商户名称",
        "合成商户",
        "支付时间",
        "2026-12-16 12:34:56",
        "-12.30",
    ]);
    failed.push(line("支付失败", 80, 700));
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &failed)).unwrap_err(),
        OcrParseError::FailedPage
    );
}

#[test]
fn ocr_line_diag_reports_anchors_without_raw_text() {
    let lines = row_pair(&[
        ("支付成功", ""),
        ("支付金额", "-35.20"),
        ("商户全称", "合成商户"),
        ("支付时间", "2026-12-16 12:34:56"),
        ("交易单号", "4200001234567890"),
    ]);
    let diag = ocr_line_diag(&lines);
    assert!(diag.has_pay_success);
    assert!(diag.has_any_success);
    assert!(!diag.has_bill_detail);
    assert!(diag.has_amount_label);
    assert!(diag.has_order_label);
    assert!(diag.has_time);
    assert!(!diag.has_status);
    assert!(diag.has_merchant);
    assert!(diag.has_payee_label);
    assert!(!diag.has_remark_label);
    assert!(!diag.has_pay_method);
    assert!(!diag.has_transfer_title);
    assert!(diag.has_date_line);
    assert!(!diag.has_failure);
    assert!(!diag.has_list);
    assert_eq!(diag.amount_lines, 1);
    let summary = diag.summary();
    assert!(summary.contains("has_pay_success=1"));
    assert!(summary.contains("has_any_success=1"));
    assert!(summary.contains("has_bill_detail=0"));
    assert!(summary.contains("has_payee_label=1"));
    assert!(summary.contains("has_remark_label=0"));
    assert!(summary.contains("has_transfer_title=0"));
    assert!(summary.contains("has_date_line=1"));
    assert!(summary.contains("amount_lines=1"));
    assert!(!summary.contains("35.20"));
    assert!(!summary.contains("合成商户"));
    assert!(!summary.contains("4200001234567890"));
    assert!(!summary.contains("2026-12-16"));

    let bad = ocr_line_diag(&stack(&["支付失败", "全部账单", "账单详情"]));
    assert!(bad.has_failure);
    assert!(bad.has_list);
    assert!(bad.has_bill_detail);
    assert!(!bad.has_pay_success);
    assert!(!bad.has_any_success);
    assert!(!bad.has_date_line);
    assert_eq!(bad.amount_lines, 0);

    let transfer = ocr_line_diag(&stack(&[
        "商家转账-来自合成商户",
        "+0.66",
        "付款商家",
        "合成商户",
        "收款方式",
        "零钱",
        "转账时间",
        "2026年11月22日 13:22:28",
        "付款单号",
        "20261122132228001234",
        "付款备注",
        "合成备注",
    ]));
    assert!(transfer.has_transfer_title);
    assert!(transfer.has_payee_label);
    assert!(transfer.has_remark_label);
    assert!(transfer.has_date_line);
    assert!(transfer.has_time);
    assert!(transfer.has_order_label);
    assert!(transfer.has_pay_method);
    assert!(!transfer.has_pay_success);
    let transfer_summary = transfer.summary();
    assert!(transfer_summary.contains("has_transfer_title=1"));
    assert!(transfer_summary.contains("has_date_line=1"));
    assert!(!transfer_summary.contains("合成商户"));
    assert!(!transfer_summary.contains("20261122132228001234"));
    assert!(!transfer_summary.contains("0.66"));
    assert!(!transfer_summary.contains("合成备注"));

    for word in ["付款完成", "收款到账", "已到账", "交易成功", "已支付"] {
        assert!(
            ocr_line_diag(&stack(&[word])).has_any_success,
            "word {word}"
        );
    }
}

#[test]
fn geometry_sorts_shuffled_rows_reading_order() {
    let mut lines = pay_lines("-35.20");
    lines.reverse();
    let parsed = parsed_ok(WECHAT, VER, &lines);
    let draft = parsed.outcome.draft.as_ref().unwrap();
    assert_eq!(draft.amount, 3520);
    assert_eq!(draft.note, "美团外卖");
    assert!(!parsed.notes.low_confidence);
}

#[test]
fn wechat_pay_detail_plus_sign_rejected_against_expense_anchor() {
    let lines = pay_lines("+35.20");
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &lines)).unwrap_err(),
        OcrParseError::DirectionAmbiguous
    );
}

#[test]
fn wechat_bill_detail_unsigned_no_anchor_direction_ambiguous() {
    let lines = row_pair(&[
        ("账单详情", ""),
        ("付款金额", "12.30"),
        ("商户全称", "合成商户"),
        ("支付时间", "2026-12-16 12:34:56"),
    ]);
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &lines)).unwrap_err(),
        OcrParseError::DirectionAmbiguous
    );
}

#[test]
fn wechat_bill_detail_parses_bill_kind_by_anchor() {
    let lines = row_pair(&[
        ("账单详情", ""),
        ("当前状态", "已支付"),
        ("付款金额", "12.30"),
        ("商户全称", "合成商户"),
        ("支付时间", "2026-12-16 12:34:56"),
        ("交易单号", "4200001234567890"),
    ]);
    let parsed = parsed_ok(WECHAT, VER, &lines);
    assert_eq!(parsed.rule_id, Some("wechat.ocr.bill_detail"));
    assert_eq!(parsed.outcome.page, PageKind::BillDetail);
    let draft = parsed.outcome.draft.as_ref().unwrap();
    assert_eq!(draft.kind, BillKind::Expense);
    assert_eq!(draft.amount, 1230);
    assert_eq!(draft.source, "auto:wechat:ocr_bill_detail");
}

#[test]
fn alipay_bill_detail_parses() {
    let lines = row_pair(&[
        ("账单详情", ""),
        ("付款金额", "-12.30"),
        ("商户名称", "肯德基"),
        ("交易时间", "2026-12-16 09:05"),
        ("交易订单号", "202612161234567890"),
    ]);
    let parsed = parsed_ok(ALIPAY, "", &lines);
    assert_eq!(parsed.rule_id, Some("alipay.ocr.bill_detail"));
    assert_eq!(parsed.currency, "CNY");
    assert_eq!(parsed.outcome.page, PageKind::BillDetail);
    let draft = parsed.outcome.draft.as_ref().unwrap();
    assert_eq!(draft.kind, BillKind::Expense);
    assert_eq!(draft.amount, 1230);
    assert_eq!(draft.note, "肯德基");
    assert_eq!(draft.source, "auto:alipay:ocr_bill_detail");
    assert_eq!(ocr_order_id(&lines).as_deref(), Some("202612161234567890"));
}

/// 真实账单详情截图合成文本：金额是无标签独立行，状态为“交易成功”。
fn alipay_screenshot_bill_lines(amount: &str) -> Vec<OcrLine> {
    let items: Vec<(&str, i32)> = vec![
        ("账单详情", 360),
        ("亦**", 80),
        (amount, 360),
        ("交易成功", 360),
        ("支付时间 2026-12-15 10:01:07", 80),
        ("付款方式 账户余额 >", 80),
        ("商品说明 【芭芭农场】腾讯10Q币10QB自动充值 快速到账", 80),
        ("支付奖励 已领取2积分 >", 80),
        ("更多", 80),
        ("账单管理", 80),
        ("已解锁‘休闲娱乐’贴纸，去兑换好礼", 80),
        ("账单分类 文化休闲 >", 80),
        ("标签 请选择 >", 80),
        ("为您推荐 游戏充值 +", 80),
        ("计入收支", 80),
        ("备注 添加 >", 80),
    ];
    items
        .iter()
        .enumerate()
        .map(|(i, (text, left))| line(text, *left, 100 + i as i32 * 60))
        .collect()
}

#[test]
fn alipay_bill_detail_standalone_amount_from_screenshot_text() {
    let lines = alipay_screenshot_bill_lines("-0.01");
    let parsed = parsed_ok(ALIPAY, "", &lines);
    assert_eq!(parsed.rule_id, Some("alipay.ocr.bill_detail"));
    assert_eq!(parsed.currency, "CNY");
    assert_eq!(parsed.outcome.page, PageKind::BillDetail);
    let draft = parsed.outcome.draft.as_ref().unwrap();
    assert_eq!(draft.kind, BillKind::Expense);
    assert_eq!(draft.amount, 1);
    assert_eq!(draft.occurred_at, expected_ms(2026, 12, 15, 10, 1, 7));
    assert_eq!(parsed.outcome.account_name.as_deref(), Some("账户余额"));
    assert_eq!(
        parsed.outcome.merchant.as_deref(),
        Some("【芭芭农场】腾讯10Q币10QB自动充值 快速到账")
    );
    assert_eq!(draft.note, "【芭芭农场】腾讯10Q币10QB自动充值 快速到账");
    assert_eq!(draft.source, "auto:alipay:ocr_bill_detail");
    assert!(!parsed.notes.low_confidence);
}

#[test]
fn alipay_standalone_sign_and_status_direction() {
    let plus = parsed_ok(ALIPAY, "", &alipay_screenshot_bill_lines("+0.01"));
    let plus_draft = plus.outcome.draft.as_ref().unwrap();
    assert_eq!(plus_draft.kind, BillKind::Income);
    assert_eq!(plus_draft.amount, 1);

    let unsigned = parsed_ok(ALIPAY, "", &alipay_screenshot_bill_lines("0.01"));
    let unsigned_draft = unsigned.outcome.draft.as_ref().unwrap();
    assert_eq!(unsigned_draft.kind, BillKind::Expense);
    assert_eq!(unsigned_draft.amount, 1);

    let mut income_lines = alipay_screenshot_bill_lines("0.01");
    for item in &mut income_lines {
        if item.text == "交易成功" {
            item.text = "收款成功".to_string();
        }
    }
    let income = parsed_ok(ALIPAY, "", &income_lines);
    assert_eq!(
        income.outcome.draft.as_ref().unwrap().kind,
        BillKind::Income
    );
}

#[test]
fn wechat_trade_success_does_not_invert_income() {
    let plus = row_pair(&[
        ("账单详情", ""),
        ("当前状态", "交易成功"),
        ("付款金额", "+12.30"),
        ("商户全称", "合成商户"),
        ("支付时间", "2026-12-16 12:34:56"),
        ("交易单号", "4200001234567890"),
    ]);
    let parsed = parsed_ok(WECHAT, VER, &plus);
    assert_eq!(
        parsed.outcome.draft.as_ref().unwrap().kind,
        BillKind::Income
    );
    assert_eq!(parsed.outcome.draft.as_ref().unwrap().amount, 1230);

    let unsigned_income = row_pair(&[
        ("账单详情", ""),
        ("当前状态", "交易成功"),
        ("收款成功", ""),
        ("付款金额", "12.30"),
        ("商户全称", "合成商户"),
        ("支付时间", "2026-12-16 12:34:56"),
    ]);
    let parsed = parsed_ok(WECHAT, VER, &unsigned_income);
    assert_eq!(
        parsed.outcome.draft.as_ref().unwrap().kind,
        BillKind::Income
    );

    let unsigned_expense = row_pair(&[
        ("账单详情", ""),
        ("当前状态", "交易成功"),
        ("付款金额", "12.30"),
        ("商户全称", "合成商户"),
        ("支付时间", "2026-12-16 12:34:56"),
    ]);
    let parsed = parsed_ok(WECHAT, VER, &unsigned_expense);
    assert_eq!(
        parsed.outcome.draft.as_ref().unwrap().kind,
        BillKind::Expense
    );
}

#[test]
fn alipay_standalone_rejects_date_order_product_and_no_anchor() {
    let date_only = stack(&[
        "账单详情",
        "交易成功",
        "支付时间 2026-12-15 10:01:07",
        "2026-12-15 10:01:07",
    ]);
    assert_eq!(
        parse_ocr(&input(ALIPAY, "", &date_only)).unwrap_err(),
        OcrParseError::NoAmount
    );

    let order_only = stack(&[
        "账单详情",
        "交易成功",
        "支付时间 2026-12-15 10:01:07",
        "交易单号 202612151001070123456",
    ]);
    assert_eq!(
        parse_ocr(&input(ALIPAY, "", &order_only)).unwrap_err(),
        OcrParseError::NoAmount
    );

    let product_only = stack(&[
        "账单详情",
        "交易成功",
        "支付时间 2026-12-15 10:01:07",
        "商品说明 腾讯10Q币10QB充值 10.00元",
    ]);
    assert_eq!(
        parse_ocr(&input(ALIPAY, "", &product_only)).unwrap_err(),
        OcrParseError::NoAmount
    );

    let no_anchor = stack(&["支付成功", "-0.01"]);
    assert_eq!(
        parse_ocr(&input(ALIPAY, "", &no_anchor)).unwrap_err(),
        OcrParseError::NoAmount
    );
}

#[test]
fn alipay_standalone_multiple_candidates_multiple_amounts() {
    let mut lines = alipay_screenshot_bill_lines("-0.01");
    let top = 100 + (lines.len() as i32 + 1) * 60;
    lines.push(line("-0.02", 360, top));
    assert_eq!(
        parse_ocr(&input(ALIPAY, "", &lines)).unwrap_err(),
        OcrParseError::MultipleAmounts
    );
}

#[test]
fn standalone_amount_parser_requires_full_line_money_shape() {
    assert_eq!(
        extract_standalone_amount("-0.01"),
        Some((1, Some(AmountSign::Minus)))
    );
    assert_eq!(
        extract_standalone_amount("¥-0.01"),
        Some((1, Some(AmountSign::Minus)))
    );
    assert_eq!(
        extract_standalone_amount("-￥0.01"),
        Some((1, Some(AmountSign::Minus)))
    );
    assert_eq!(
        extract_standalone_amount("￥1,234.50"),
        Some((123450, None))
    );
    assert_eq!(
        extract_standalone_amount("+1,234.50"),
        Some((123450, Some(AmountSign::Plus)))
    );
    assert_eq!(
        extract_standalone_amount("＋１，２３４．５０"),
        Some((123450, Some(AmountSign::Plus)))
    );
    assert_eq!(extract_standalone_amount("0.01元"), Some((1, None)));
    for bad in [
        "2026-12-15 10:01:07",
        "20261215100107",
        "腾讯10Q币10QB充值",
        "10.00元红包",
        "12.3",
        "1,23.45",
        "1.234,56",
        "0.00",
        "¥",
    ] {
        assert_eq!(extract_standalone_amount(bad), None, "bad {bad}");
    }
}

#[test]
fn standalone_amount_line_participates_in_confidence() {
    let mut lines = alipay_screenshot_bill_lines("-0.01");
    for item in &mut lines {
        if item.text == "-0.01" {
            item.conf_permille = 599;
        }
    }
    let parsed = parsed_ok(ALIPAY, "", &lines);
    assert_eq!(parsed.min_conf_permille, 599);
    assert!(parsed.notes.low_confidence);
}

#[test]
fn english_pay_detail_expense_ok() {
    let lines = english_lines_with_amount("Payment Successful", "US$12.34");
    let parsed = parsed_ok(WECHAT, VER, &lines);
    assert_eq!(parsed.rule_id, Some("wechat.ocr.pay_detail_en"));
    assert_eq!(parsed.currency, "USD");
    let draft = parsed.outcome.draft.as_ref().unwrap();
    assert_eq!(draft.kind, BillKind::Expense);
    assert_eq!(draft.amount, 1234);
    assert_eq!(draft.note, "Synthetic Cafe");
    assert_eq!(draft.occurred_at, expected_ms(2026, 12, 16, 12, 34, 56));
    assert_eq!(parsed.outcome.account_name, None);
}

#[test]
fn english_receive_detail_income_ok() {
    let lines = english_lines_with_amount("Payment Received Successfully", "US$12.34");
    let parsed = parsed_ok(WECHAT, VER, &lines);
    assert_eq!(parsed.rule_id, Some("wechat.ocr.receive_detail_en"));
    assert_eq!(parsed.currency, "USD");
    let draft = parsed.outcome.draft.as_ref().unwrap();
    assert_eq!(draft.kind, BillKind::Income);
    assert_eq!(draft.amount, 1234);
    assert_eq!(parsed.outcome.page, PageKind::ReceiveSuccess);
}

#[test]
fn english_unsigned_expense_anchor_ok() {
    assert_eq!(
        resolve_direction(&EN_DIRECTION, None, &stack(&["Payment Successful"])),
        Ok(BillKind::Expense)
    );
    assert_eq!(
        resolve_direction(&EN_DIRECTION, None, &stack(&["Payment Completed"])),
        Ok(BillKind::Expense)
    );
}

#[test]
fn english_unsigned_income_anchor_ok() {
    assert_eq!(
        resolve_direction(&EN_DIRECTION, None, &stack(&["Payment Received"])),
        Ok(BillKind::Income)
    );
}

#[test]
fn english_bare_received_not_income_anchor() {
    assert_eq!(
        resolve_direction(&EN_DIRECTION, None, &stack(&["Received"])),
        Err(OcrParseError::DirectionAmbiguous)
    );
}

#[test]
fn english_bare_paid_not_expense_anchor() {
    assert_eq!(
        resolve_direction(&EN_DIRECTION, None, &stack(&["Paid"])),
        Err(OcrParseError::DirectionAmbiguous)
    );
}

#[test]
fn english_unpaid_not_expense_anchor() {
    assert_eq!(
        resolve_direction(&EN_DIRECTION, None, &stack(&["Payment Unpaid", "Unpaid"])),
        Err(OcrParseError::DirectionAmbiguous)
    );
}

#[test]
fn english_not_received_not_income_anchor() {
    assert_eq!(
        resolve_direction(
            &EN_DIRECTION,
            None,
            &stack(&["Not Received", "Payment Not Received"])
        ),
        Err(OcrParseError::DirectionAmbiguous)
    );
}

#[test]
fn english_no_status_anchor_rule_not_matched_code0() {
    let lines = stack(&[
        "Amount",
        "US$12.34",
        "Merchant",
        "Synthetic Cafe",
        "Payment Time",
        "2026-12-16 12:34:56",
    ]);
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &lines)).unwrap_err(),
        OcrParseError::NoRule
    );
}

#[test]
fn direction_rule_missing_anchor_ambiguous() {
    let lines = stack(&["收款方：合成汉堡王", "收款方式：零钱"]);
    assert_eq!(
        resolve_direction(&ZH_DIRECTION, None, &lines),
        Err(OcrParseError::DirectionAmbiguous)
    );
}

#[test]
fn english_direction_anchor_conflict_ambiguous() {
    let lines = stack(&["Payment Successful", "Payment Received"]);
    assert_eq!(
        resolve_direction(&EN_DIRECTION, None, &lines),
        Err(OcrParseError::DirectionAmbiguous)
    );
}

#[test]
fn english_plus_with_expense_anchor_ambiguous() {
    assert_eq!(
        resolve_direction(
            &EN_DIRECTION,
            Some(AmountSign::Plus),
            &stack(&["Payment Successful"])
        ),
        Err(OcrParseError::DirectionAmbiguous)
    );
}

#[test]
fn english_minus_with_income_anchor_ambiguous() {
    assert_eq!(
        resolve_direction(
            &EN_DIRECTION,
            Some(AmountSign::Minus),
            &stack(&["Payment Received"])
        ),
        Err(OcrParseError::DirectionAmbiguous)
    );
}

#[test]
fn version_mismatch_rejected() {
    let lines = simple_pay_page("-35.20");
    assert_eq!(
        parse_ocr(&input(WECHAT, "7.0.0", &lines)).unwrap_err(),
        OcrParseError::VersionMismatch
    );
}

#[test]
fn version_unknown_note_success() {
    let lines = simple_pay_page("-35.20");
    let parsed = parsed_ok(WECHAT, "", &lines);
    assert!(parsed.notes.version_unknown);
    assert!(!parsed.notes.low_confidence);
}

#[test]
fn ocr_low_confidence_boundary_forces_note() {
    let mut lines = simple_pay_page("-35.20");
    for l in lines.iter_mut() {
        if l.text == "支付成功" {
            l.conf_permille = 599;
        }
    }
    let parsed = parsed_ok(WECHAT, VER, &lines);
    assert_eq!(parsed.min_conf_permille, 599);
    assert!(parsed.notes.low_confidence);

    let mut lines2 = simple_pay_page("-35.20");
    for l in lines2.iter_mut() {
        if l.text == "支付成功" {
            l.conf_permille = 600;
        }
    }
    let parsed2 = parsed_ok(WECHAT, VER, &lines2);
    assert_eq!(parsed2.min_conf_permille, 600);
    assert!(!parsed2.notes.low_confidence);
}

#[test]
fn page_time_ms_unsupported_label_rejected_no_time() {
    let lines = stack(&[
        "支付成功",
        "支付金额",
        "-35.20",
        "成交时间",
        "2026-12-16 12:34:56",
    ]);
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &lines)).unwrap_err(),
        OcrParseError::NoTime
    );
}

#[test]
fn chinese_time_labels_new_variants_supported() {
    for label in ["付款时间", "下单时间", "创建时间"] {
        let lines = row_pair(&[
            ("支付成功", ""),
            ("支付金额", "-35.20"),
            ("商户全称", "合成商户"),
            (label, "2026-12-16 12:34:56"),
            ("交易单号", "4200001234567890"),
        ]);
        let parsed = parsed_ok(WECHAT, VER, &lines);
        let draft = parsed.outcome.draft.as_ref().unwrap();
        assert_eq!(
            draft.occurred_at,
            expected_ms(2026, 12, 16, 12, 34, 56),
            "label {label}"
        );
    }
}

#[test]
fn chinese_time_full_year_required() {
    let lines = stack(&[
        "支付成功",
        "支付金额",
        "-35.20",
        "支付时间",
        "26-12-16 12:34",
    ]);
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &lines)).unwrap_err(),
        OcrParseError::NoTime
    );
}

#[test]
fn english_time_label_ok() {
    let lines = row_pair(&[
        ("Payment Successful", ""),
        ("Amount", "US$12.34"),
        ("Merchant", "Synthetic Cafe"),
        ("Created Time", "2026-12-16 12:34:56"),
    ]);
    let parsed = parsed_ok(WECHAT, VER, &lines);
    assert_eq!(parsed.rule_id, Some("wechat.ocr.pay_detail_en"));
    let draft = parsed.outcome.draft.as_ref().unwrap();
    assert_eq!(draft.occurred_at, expected_ms(2026, 12, 16, 12, 34, 56));

    let lines2 = row_pair(&[
        ("Payment Successful", ""),
        ("Amount", "US$12.34"),
        ("Merchant", "Synthetic Cafe"),
        ("Transaction Time", "2026-12-16 12:34"),
    ]);
    let parsed2 = parsed_ok(WECHAT, VER, &lines2);
    let draft2 = parsed2.outcome.draft.as_ref().unwrap();
    assert_eq!(draft2.occurred_at, expected_ms(2026, 12, 16, 12, 34, 0));
}

#[test]
fn english_time_requires_hour_minute() {
    for value in ["2026-12-16", "2026/12/16", "2026-12-16 12"] {
        let lines = row_pair(&[
            ("Payment Successful", ""),
            ("Amount", "US$12.34"),
            ("Merchant", "Synthetic Cafe"),
            ("Payment Time", value),
        ]);
        assert_eq!(
            parse_ocr(&input(WECHAT, VER, &lines)).unwrap_err(),
            OcrParseError::NoTime,
            "value {value}"
        );
    }
    let lines = row_pair(&[
        ("Payment Received", ""),
        ("Amount", "US$12.34"),
        ("Merchant", "Synthetic Cafe"),
        ("Transaction Time", "2026-12-16 12:34"),
    ]);
    let parsed = parsed_ok(WECHAT, VER, &lines);
    let draft = parsed.outcome.draft.as_ref().unwrap();
    assert_eq!(draft.occurred_at, expected_ms(2026, 12, 16, 12, 34, 0));
}

#[test]
fn english_unknown_time_no_time() {
    let lines = row_pair(&[
        ("Payment Successful", ""),
        ("Amount", "US$12.34"),
        ("Merchant", "Synthetic Cafe"),
        ("Payment Time", "Today 12:34"),
    ]);
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &lines)).unwrap_err(),
        OcrParseError::NoTime
    );
}

#[test]
fn english_time_fullwidth_digits_parsed() {
    let lines = row_pair(&[
        ("Payment Successful", ""),
        ("Amount", "US$12.34"),
        ("Merchant", "Synthetic Cafe"),
        ("Payment Time", "２０２６-１２-１６ １２:３４:５６"),
    ]);
    let parsed = parsed_ok(WECHAT, VER, &lines);
    let draft = parsed.outcome.draft.as_ref().unwrap();
    assert_eq!(draft.occurred_at, expected_ms(2026, 12, 16, 12, 34, 56));
}

#[test]
fn page_with_discount_and_original_price_still_records() {
    let mut lines = pay_lines("-35.20");
    let top = 100 + 8 * 60;
    lines.push(line("优惠", 80, top));
    lines.push(line("-4.80", VAL_X, top));
    lines.push(line("原价", 80, top + 60));
    lines.push(line("¥40.00", VAL_X, top + 60));
    let parsed = parsed_ok(WECHAT, VER, &lines);
    let draft = parsed.outcome.draft.as_ref().unwrap();
    assert_eq!(draft.amount, 3520);
    assert_eq!(parsed.currency, "CNY");
}

#[test]
fn multiple_billable_amounts_rejected() {
    let lines = row_pair(&[
        ("账单详情", ""),
        ("付款金额", "-35.20"),
        ("订单金额", "-45.20"),
        ("商户全称", "合成商户"),
        ("支付时间", "2026-12-16 12:34:56"),
    ]);
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &lines)).unwrap_err(),
        OcrParseError::MultipleAmounts
    );
}

#[test]
fn list_page_anchor_rejected() {
    let lines = row_pair(&[
        ("支付成功", ""),
        ("支付金额", "-35.20"),
        ("账单列表", ""),
        ("筛选", ""),
        ("优惠", "-4.80"),
        ("支付时间", "2026-12-16 12:34:56"),
    ]);
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &lines)).unwrap_err(),
        OcrParseError::ListPage
    );
}

#[test]
fn each_failed_page_word_matches_none() {
    for rule in OCR_RULES {
        let package = rule.packages[0];
        let lines: Vec<OcrLine> = match rule.locale {
            RuleLocale::Zh => {
                if rule.id == "wechat.ocr.bill_detail" || rule.id == "alipay.ocr.bill_detail" {
                    row_pair(&[
                        ("账单详情", ""),
                        ("付款金额", "-35.20"),
                        ("支付时间", "2026-12-16 12:34:56"),
                    ])
                } else if rule.id == "wechat.ocr.merchant_transfer" {
                    row_pair(&[
                        ("商家转账-来自合成商户", ""),
                        ("付款商家", "合成商户"),
                        ("转账时间", "2026-12-16 12:34:56"),
                        ("付款备注", "合成备注"),
                    ])
                } else {
                    row_pair(&[
                        ("支付成功", ""),
                        ("支付金额", "-35.20"),
                        ("支付时间", "2026-12-16 12:34:56"),
                    ])
                }
            }
            RuleLocale::En => english_lines_with_amount(
                if rule.id.contains("receive") {
                    "Payment Received"
                } else {
                    "Payment Successful"
                },
                "US$12.34",
            ),
        };
        for phrase in rule.none_text {
            let mut with_word = lines.clone();
            let top = 100 + (with_word.len() as i32 + 1) * 60;
            with_word.push(line(phrase, 80, top));
            let result = parse_ocr(&input(package, VER, &with_word));
            assert_eq!(
                result.unwrap_err(),
                OcrParseError::FailedPage,
                "rule {} none word {}",
                rule.id,
                phrase
            );
        }
    }
}

#[test]
fn bare_number_rejected() {
    let lines = stack(&["35.20"]);
    assert_eq!(
        classify_currency(&lines, None).unwrap_err(),
        OcrParseError::CurrencyAmbiguous
    );
    // 无标签裸数字没有详情上下文时不猜；有支付时间等上下文时按新微信页兜底。
    let page = stack(&["支付成功", "35.20"]);
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &page)).unwrap_err(),
        OcrParseError::NoAmount
    );
    let page_with_ctx = stack(&["支付成功", "35.20", "支付时间", "2026-12-16 12:34:56"]);
    let parsed = parsed_ok(WECHAT, VER, &page_with_ctx);
    assert_eq!(parsed.rule_id, Some("wechat.ocr.pay_detail"));
    assert_eq!(parsed.outcome.draft.as_ref().unwrap().amount, 3520);
    let page2 = stack(&["支付成功", "支付金额", "支付时间", "2026-12-16 12:34:56"]);
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &page2)).unwrap_err(),
        OcrParseError::NoAmount
    );
}

#[test]
fn ocr_empty_lines_returns_no_text() {
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &[])).unwrap_err(),
        OcrParseError::NoText
    );
    let blank = stack(&["   ", ""]);
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &blank)).unwrap_err(),
        OcrParseError::NoText
    );
}

#[test]
fn unsupported_package_and_no_rule_errors() {
    let lines = stack(&["hello"]);
    assert_eq!(
        parse_ocr(&input("com.example.other", VER, &lines)).unwrap_err(),
        OcrParseError::UnsupportedPackage
    );
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &stack(&["hello", "world"]))).unwrap_err(),
        OcrParseError::NoRule
    );
}

#[test]
fn order_id_strong_label_normalization() {
    let inline = stack(&["交易单号：4200 0023 4520"]);
    assert_eq!(ocr_order_id(&inline).as_deref(), Some("420000234520"));
    let hyphens = stack(&["Transaction No. 4200-0023-4520"]);
    assert_eq!(ocr_order_id(&hyphens).as_deref(), Some("420000234520"));
    let fullwidth = stack(&["交易单号 ４２００００２３４５２０"]);
    assert_eq!(ocr_order_id(&fullwidth).as_deref(), Some("420000234520"));
    let short = stack(&["交易单号 1234567"]);
    assert_eq!(ocr_order_id(&short), None);
    let letters = stack(&["交易单号 ABC12345678"]);
    assert_eq!(ocr_order_id(&letters), None);
    let no_label = stack(&["1234567890123456"]);
    assert_eq!(ocr_order_id(&no_label), None);
    let wrapped = stack(&["交易单号", "4200", "0023", "4520"]);
    assert_eq!(ocr_order_id(&wrapped).as_deref(), Some("420000234520"));
}

#[test]
fn signature_keeps_long_merchant_time_order_lines() {
    let long_a = "合成超长商户名称用于验证去重签名不会截断超过二十个字符的行";
    let long_b = "合成超长商户名称另一个不同尾部用于验证签名差异";
    let a = vec![
        line("12:34", 80, 10),
        line(long_a, 80, 100),
        line("交易时间 2026-12-16 12:34:56", 80, 160),
        line("交易单号 4200001234567890", 80, 220),
    ];
    let mut b = a.clone();
    b[1] = line(long_b, 80, 100);
    assert_ne!(ocr_page_signature(&a), ocr_page_signature(&b));

    let mut c = a.clone();
    c[0] = line("12:35", 80, 10);
    assert_eq!(ocr_page_signature(&a), ocr_page_signature(&c));

    let mut d = a.clone();
    d[2] = line("交易时间 2026-12-16 12:35:56", 80, 160);
    assert_ne!(ocr_page_signature(&a), ocr_page_signature(&d));

    let mut e = a.clone();
    e[3] = line("交易单号 4200001234567891", 80, 220);
    assert_ne!(ocr_page_signature(&a), ocr_page_signature(&e));
}

#[test]
fn signature_ignores_input_order_and_clock_only_rows() {
    let a = stack(&["12:34", "支付金额", "-35.20", "商户全称", "合成商户"]);
    let mut b = a.clone();
    b.reverse();
    assert_eq!(ocr_page_signature(&a), ocr_page_signature(&b));
    let mut c = a.clone();
    c[0] = line("12:35", 80, 100);
    assert_eq!(ocr_page_signature(&a), ocr_page_signature(&c));
}

#[test]
fn currency_classifier_usd_hkd_jpy_eur_gbp_cny() {
    let cases = [
        ("US$12.34", "USD"),
        ("HK$12.34", "HKD"),
        ("NT$12.34", "TWD"),
        ("A$12.34", "AUD"),
        ("C$12.34", "CAD"),
        ("S$12.34", "SGD"),
        ("€12.34", "EUR"),
        ("£12.34", "GBP"),
        ("円12.34", "JPY"),
        ("₩12.34", "KRW"),
        ("₹12.34", "INR"),
        ("₽12.34", "RUB"),
        ("₺12.34", "TRY"),
        ("US Dollar 12.34", "USD"),
        ("Hong Kong Dollar 12.34", "HKD"),
        ("Japanese Yen 12.34", "JPY"),
        ("Euro 12.34", "EUR"),
        ("British Pound 12.34", "GBP"),
        ("Chinese Yuan 12.34", "CNY"),
        ("Renminbi 12.34", "CNY"),
        ("CNY 12.34", "CNY"),
        ("RMB 12.34", "CNY"),
    ];
    for (text, expected) in cases {
        let lines = stack(&["支付金额", text]);
        let got = classify_currency(&lines, Some("GBP")).unwrap();
        assert_eq!(got, expected, "text {text}");
    }
}

#[test]
fn currency_iso_adjacent_digits_detected() {
    for (text, expected) in [
        ("USD12.34", "USD"),
        ("12USD", "USD"),
        ("12.34USD", "USD"),
        ("RMB12.34", "CNY"),
        ("12RMB", "CNY"),
    ] {
        let lines = stack(&["支付金额", text]);
        let got = classify_currency(&lines, Some("GBP")).unwrap();
        assert_eq!(got, expected, "text {text}");
    }
    for text in ["AUSD12", "USDX12", "USDT", "usd12", "12USDX"] {
        let lines = stack(&["支付金额", text]);
        let got = classify_currency(&lines, Some("GBP")).unwrap();
        assert_eq!(got, "GBP", "text {text}");
    }
}

#[test]
fn bare_dollar_ambiguous() {
    for text in ["$12.34", "Total $12.34"] {
        let lines = stack(&["支付金额", text]);
        assert_eq!(
            classify_currency(&lines, Some("CNY")).unwrap_err(),
            OcrParseError::CurrencyAmbiguous,
            "text {text}"
        );
    }
    let lines = english_lines_with_amount("Payment Successful", "$12.34");
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &lines)).unwrap_err(),
        OcrParseError::CurrencyAmbiguous
    );
}

#[test]
fn chinese_foreign_words_classified() {
    let cases = [
        ("人民币", "CNY"),
        ("美元", "USD"),
        ("日元", "JPY"),
        ("日币", "JPY"),
        ("港元", "HKD"),
        ("港币", "HKD"),
        ("欧元", "EUR"),
        ("英镑", "GBP"),
        ("韩元", "KRW"),
        ("澳元", "AUD"),
        ("加元", "CAD"),
        ("瑞郎", "CHF"),
        ("瑞士法郎", "CHF"),
        ("卢布", "RUB"),
        ("新加坡元", "SGD"),
        ("新台币", "TWD"),
        ("台币", "TWD"),
        ("澳门元", "MOP"),
        ("泰铢", "THB"),
        ("印度卢比", "INR"),
        ("越南盾", "VND"),
        ("印尼盾", "IDR"),
        ("林吉特", "MYR"),
        ("迪拉姆", "AED"),
    ];
    for (word, expected) in cases {
        let lines = stack(&["支付金额", &format!("100{word}")]);
        let got = classify_currency(&lines, Some("CNY")).unwrap();
        assert_eq!(got, expected, "word {word}");
    }
}

#[test]
fn currency_markers_conflict_ambiguous() {
    let lines = stack(&["支付金额", "USD 12.34", "原价 EUR 13.00"]);
    assert_eq!(
        classify_currency(&lines, Some("CNY")).unwrap_err(),
        OcrParseError::CurrencyAmbiguous
    );
    let lines_mixed = stack(&["支付金额", "100人民币", "100美元"]);
    assert_eq!(
        classify_currency(&lines_mixed, Some("CNY")).unwrap_err(),
        OcrParseError::CurrencyAmbiguous
    );
    let foreign = stack(&["支付金额", "100外币"]);
    assert_eq!(
        classify_currency(&foreign, Some("CNY")).unwrap_err(),
        OcrParseError::CurrencyAmbiguous
    );
    for word in ["比索", "里亚尔"] {
        let lines = stack(&["支付金额", &format!("100{word}")]);
        assert_eq!(
            classify_currency(&lines, Some("CNY")).unwrap_err(),
            OcrParseError::CurrencyAmbiguous
        );
    }
}

#[test]
fn three_letter_non_currency_word_not_marker() {
    let lines = stack(&[
        "支付金额",
        "VAT 12.34",
        "TAX 1.00",
        "NET 12.34",
        "FEE 1.00",
        "TIP 2.00",
    ]);
    assert_eq!(classify_currency(&lines, Some("CNY")).unwrap(), "CNY");
}

#[test]
fn merchant_foreign_word_does_not_hijack_currency() {
    let lines = row_pair(&[
        ("支付成功", ""),
        ("支付金额", "¥88.50"),
        ("商户全称", "香港元朗茶餐厅"),
        ("支付时间", "2026-12-16 12:34:56"),
    ]);
    let parsed = parsed_ok(WECHAT, VER, &lines);
    assert_eq!(parsed.currency, "CNY");

    let lines2 = row_pair(&[
        ("支付成功", ""),
        ("支付金额", "US$12.00"),
        ("商户全称", "日元美元商店"),
        ("支付时间", "2026-12-16 12:34:56"),
    ]);
    let parsed2 = parsed_ok(WECHAT, VER, &lines2);
    assert_eq!(parsed2.currency, "USD");

    let lines3 = row_pair(&[
        ("支付成功", ""),
        ("支付金额", "¥88.50"),
        ("商户全称", "合成商户"),
        ("备注", "美元 日元"),
        ("支付时间", "2026-12-16 12:34:56"),
    ]);
    let parsed3 = parsed_ok(WECHAT, VER, &lines3);
    assert_eq!(parsed3.currency, "CNY");
}

#[test]
fn remark_yuan_not_currency_marker() {
    let lines = stack(&["支付金额", "US$12.34", "备注", "立省20元"]);
    assert_eq!(classify_currency(&lines, Some("CNY")).unwrap(), "USD");
    assert_eq!(classify_currency(&lines, None).unwrap(), "USD");
    let lines2 = stack(&["支付金额", "¥12.34", "备注", "立省20元"]);
    assert_eq!(classify_currency(&lines2, Some("CNY")).unwrap(), "CNY");
    assert_eq!(
        classify_currency(&lines2, None).unwrap_err(),
        OcrParseError::CurrencyAmbiguous
    );
}

#[test]
fn template_cny_yuan_symbol_ok() {
    for text in ["¥88.50", "￥88.50", "88.50元", "人民币 88.50"] {
        let lines = stack(&["支付金额", text]);
        assert_eq!(
            classify_currency(&lines, Some("CNY")).unwrap(),
            "CNY",
            "text {text}"
        );
    }
    let page = simple_pay_page("¥88.50");
    let parsed = parsed_ok(WECHAT, VER, &page);
    assert_eq!(parsed.currency, "CNY");
    let draft = parsed.outcome.draft.as_ref().unwrap();
    assert_eq!(draft.amount, 8850);
}

#[test]
fn template_backed_only_yuan_not_default() {
    for text in ["¥88.50", "￥88.50", "88.50元", "88.50"] {
        let lines = stack(&["支付金额", text]);
        assert_eq!(
            classify_currency(&lines, None).unwrap_err(),
            OcrParseError::CurrencyAmbiguous,
            "text {text}"
        );
    }
}

#[test]
fn bare_yen_without_jpy_marker_cny_template_residual() {
    let lines = stack(&["支付金额", "¥1500"]);
    assert_eq!(classify_currency(&lines, Some("CNY")).unwrap(), "CNY");
    let lines_jpy = stack(&["支付金额", "¥1500 JPY"]);
    assert_eq!(classify_currency(&lines_jpy, Some("CNY")).unwrap(), "JPY");
    let lines_zh = stack(&["支付金额", "¥1500 日元"]);
    assert_eq!(classify_currency(&lines_zh, Some("CNY")).unwrap(), "JPY");
}

#[test]
fn rm_substring_not_in_normal_word() {
    let form = stack(&["支付金额", "FORM 12.00"]);
    assert_eq!(
        classify_currency(&form, None).unwrap_err(),
        OcrParseError::CurrencyAmbiguous
    );
    let rm = stack(&["支付金额", "RM 12.00"]);
    assert_eq!(classify_currency(&rm, None).unwrap(), "MYR");
    let rm_inline = stack(&["支付金额", "RM12.34"]);
    assert_eq!(classify_currency(&rm_inline, None).unwrap(), "MYR");
    let perform = stack(&["支付金额", "PERFORM 12.00"]);
    assert_eq!(
        classify_currency(&perform, None).unwrap_err(),
        OcrParseError::CurrencyAmbiguous
    );
}

#[test]
fn thb_symbol_classified() {
    let symbol = stack(&["支付金额", "฿100"]);
    assert_eq!(classify_currency(&symbol, None).unwrap(), "THB");
    let iso = stack(&["支付金额", "THB 100"]);
    assert_eq!(classify_currency(&iso, None).unwrap(), "THB");
    let phrase = stack(&["支付金额", "100泰铢"]);
    assert_eq!(classify_currency(&phrase, None).unwrap(), "THB");
}

#[test]
fn iso_whitelist_pkr_once_and_no_hrk() {
    assert!(is_iso_currency_code("PKR"));
    assert!(!is_iso_currency_code("HRK"));
    assert_eq!(ISO_4217_ACTIVE.iter().filter(|c| **c == "PKR").count(), 1);
    assert!(is_iso_currency_code("KWD"));
    assert!(is_iso_currency_code("BHD"));
    assert!(is_iso_currency_code("USD"));
    assert!(is_iso_currency_code("CNY"));
    assert!(!is_iso_currency_code("usd"));
}

#[test]
fn ocr_rule_table_self_check() {
    assert_eq!(OCR_RULES.len(), 6);
    for rule in OCR_RULES {
        assert_eq!(rule.mode, "ocr");
        assert!(!rule.pairs.is_empty(), "rule {}", rule.id);
        assert!(
            rule.pairs.iter().any(|p| p.field == PairField::Amount),
            "rule {}",
            rule.id
        );
        assert!(
            !rule.direction.expense_anchors.is_empty() && !rule.direction.income_anchors.is_empty(),
            "rule {}",
            rule.id
        );
        let positive: Vec<OcrLine> = match rule.id {
            "wechat.ocr.pay_detail" => pay_lines("-35.20"),
            "wechat.ocr.bill_detail" => row_pair(&[
                ("账单详情", ""),
                ("付款金额", "-12.30"),
                ("商户全称", "合成商户"),
                ("支付时间", "2026-12-16 12:34:56"),
            ]),
            "wechat.ocr.merchant_transfer" => row_pair(&[
                ("商家转账-来自合成商户", ""),
                ("付款金额", "+0.66"),
                ("付款商家", "合成商户"),
                ("转账时间", "2026-12-16 12:34:56"),
                ("付款单号", "202612161234567890"),
            ]),
            "alipay.ocr.bill_detail" => row_pair(&[
                ("账单详情", ""),
                ("付款金额", "-12.30"),
                ("商户名称", "合成商户"),
                ("交易时间", "2026-12-16 12:34:56"),
            ]),
            "wechat.ocr.pay_detail_en" => {
                english_lines_with_amount("Payment Successful", "US$12.34")
            }
            "wechat.ocr.receive_detail_en" => {
                english_lines_with_amount("Payment Received", "US$12.34")
            }
            other => panic!("unexpected rule {other}"),
        };
        let package = rule.packages[0];
        let parsed = parsed_ok(package, VER, &positive);
        assert_eq!(parsed.rule_id, Some(rule.id), "rule {}", rule.id);
        let negative_phrase = rule.none_text[0];
        let mut negative = positive;
        let top = 100 + (negative.len() as i32 + 1) * 60;
        negative.push(line(negative_phrase, 80, top));
        assert_eq!(
            parse_ocr(&input(package, VER, &negative)).unwrap_err(),
            OcrParseError::FailedPage,
            "rule {}",
            rule.id
        );
    }
}

#[test]
fn diag_and_error_display_only_enum_names() {
    for diag in [
        OcrDiag::NoText,
        OcrDiag::NoRule,
        OcrDiag::SamePage,
        OcrDiag::CurrencyMismatch,
        OcrDiag::LowConfidence,
        OcrDiag::VersionUnknown,
    ] {
        let expected = diag.name();
        assert_eq!(format!("{diag}"), expected);
        assert_eq!(format!("{diag:?}"), expected);
    }
    assert_eq!(OcrDiag::VersionUnknown.terminal_parse_error(), None);
    assert_eq!(OcrDiag::LowConfidence.terminal_parse_error(), None);
    assert_eq!(
        OcrDiag::CurrencyAmbiguous.terminal_parse_error(),
        Some(OcrParseError::CurrencyAmbiguous)
    );
    for err in [
        OcrParseError::NoText,
        OcrParseError::UnsupportedPackage,
        OcrParseError::NoRule,
        OcrParseError::VersionMismatch,
        OcrParseError::ListPage,
        OcrParseError::MultipleAmounts,
        OcrParseError::FailedPage,
        OcrParseError::NoAmount,
        OcrParseError::NoTime,
        OcrParseError::CurrencyAmbiguous,
        OcrParseError::DirectionAmbiguous,
    ] {
        let expected = err.name();
        assert_eq!(format!("{err}"), expected);
        assert_eq!(format!("{err:?}"), expected);
    }
}

#[test]
fn parsed_debug_does_not_leak_ocr_text() {
    let lines = simple_pay_page("-35.20");
    let parsed = parsed_ok(WECHAT, VER, &lines);
    let dbg = format!("{parsed:?}");
    assert!(!dbg.contains("合成商户"));
    assert!(!dbg.contains("35.20"));
    assert!(dbg.contains("wechat.ocr.pay_detail"));
}

#[test]
fn signed_amount_parser_handles_signs_and_fullwidth() {
    assert_eq!(
        extract_signed_amount("-35.20"),
        Some((3520, Some(AmountSign::Minus)))
    );
    assert_eq!(
        extract_signed_amount("＋1,234.50"),
        Some((123450, Some(AmountSign::Plus)))
    );
    assert_eq!(extract_signed_amount("¥88.5"), Some((8850, None)));
    assert_eq!(extract_signed_amount("0.00"), None);
    assert_eq!(extract_signed_amount("12.34 56.78"), None);
    assert_eq!(extract_signed_amount("abc"), None);
}

#[test]
fn currency_rule_wrapper_matches_template_shape() {
    let lines = stack(&["支付金额", "US$12.34"]);
    let got = classify_currency_rule(
        &lines,
        CurrencyRule {
            template: Some("CNY"),
        },
    )
    .unwrap();
    assert_eq!(got, "USD");
}

#[test]
fn english_template_explicit_usd_ok_and_bare_dollar_rejected() {
    let ok = english_lines_with_amount("Payment Successful", "US$12.34");
    let parsed = parsed_ok(WECHAT, VER, &ok);
    assert_eq!(parsed.currency, "USD");
    let bad = english_lines_with_amount("Payment Successful", "$12.34");
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &bad)).unwrap_err(),
        OcrParseError::CurrencyAmbiguous
    );
}

#[test]
fn chinese_pay_detail_bare_dollar_ambiguous_code5() {
    let lines = simple_pay_page("$12.34");
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &lines)).unwrap_err(),
        OcrParseError::CurrencyAmbiguous
    );
}

#[test]
fn failed_page_with_each_word_via_generic_page() {
    for word in [
        "待支付",
        "支付失败",
        "已退款",
        "交易关闭",
        "账单列表",
        "全部账单",
        "筛选",
    ] {
        let mut lines = simple_pay_page("-35.20");
        let top = 100 + (lines.len() as i32 + 1) * 60;
        lines.push(line(word, 80, top));
        assert_eq!(
            parse_ocr(&input(WECHAT, VER, &lines)).unwrap_err(),
            OcrParseError::FailedPage,
            "word {word}"
        );
    }
}

#[test]
fn list_page_english_anchor_rejected() {
    let mut lines = english_lines_with_amount("Payment Successful", "US$12.34");
    let top = 100 + (lines.len() as i32 + 1) * 60;
    lines.push(line("Transactions", 80, top));
    lines.push(line("-4.00", 80, top + 60));
    assert_eq!(
        parse_ocr(&input(WECHAT, VER, &lines)).unwrap_err(),
        OcrParseError::ListPage
    );
}

#[test]
fn ocr_overrides_block_scene_and_mode_and_report_scene_id() {
    let lines = row_pair(&[
        ("账单详情", ""),
        ("付款金额", "-12.30"),
        ("商户名称", "合成商户"),
        ("交易时间", "2026-12-16 09:05"),
        ("交易订单号", "202612161234567890"),
    ]);
    let input = input(ALIPAY, "", &lines);
    let parsed = parse_ocr_candidates_with_overrides(
        &input,
        &OcrCandidates::builtin_only(),
        &Overrides::empty(),
    )
    .expect("builtin parse");
    assert_eq!(parsed.scene_id, SceneId::AlipayOcrDetail);
    assert_eq!(parsed.outcome.scene_id, SceneId::AlipayOcrDetail);

    let scene_off = Overrides {
        version_groups: Vec::new(),
        loaded: true,
        apps: vec![],
        scenes: vec![crate::overrides::SceneOverride {
            pkg_spec: ALIPAY.to_string(),
            scene_id: SceneId::AlipayOcrDetail.as_str().to_string(),
            enabled: Some(false),
            modes_off: vec![],
        }],
    };
    let err =
        parse_ocr_candidates_with_overrides(&input, &OcrCandidates::builtin_only(), &scene_off)
            .expect_err("blocked");
    assert_eq!(err.name(), "scene_disabled");

    let mode_off = Overrides {
        version_groups: Vec::new(),
        loaded: true,
        apps: vec![],
        scenes: vec![crate::overrides::SceneOverride {
            pkg_spec: ALIPAY.to_string(),
            scene_id: SceneId::AlipayOcrDetail.as_str().to_string(),
            enabled: Some(true),
            modes_off: vec![crate::catalog::RuleMode::Ocr],
        }],
    };
    let err =
        parse_ocr_candidates_with_overrides(&input, &OcrCandidates::builtin_only(), &mode_off)
            .expect_err("mode blocked");
    assert_eq!(err.name(), "mode_disabled");
}

#[test]
fn builtin_match_rule_trims_ascii_version_whitespace_and_ignores_code() {
    let lines = simple_pay_page("-35.20");
    let raw_input = |version| OcrInput {
        package: WECHAT,
        version,
        lines: &lines,
        now_ms: 1_760_000_000_000,
        utc_offset_ms: OFFSET_MS,
        hour: 12,
    };
    // name 两端 ASCII 空白 → trim 后按 8.0. 前缀命中；code 不参与内置前缀判断。
    let parsed = parse_ocr(&raw_input(crate::VersionInfo {
        name: Some(" \t8.0.50\r "),
        code: Some(-1),
    }))
    .expect("trimmed builtin version should match");
    assert!(!parsed.notes.version_unknown);
    // 全 ASCII 空白 name → 未知版本诊断，仍按带前缀规则产出。
    let unknown = parse_ocr(&raw_input(crate::VersionInfo {
        name: Some(" \t\r "),
        code: Some(100),
    }))
    .expect("whitespace version should be unknown, not mismatch");
    assert!(unknown.notes.version_unknown);
    // 非法版本仍拒绝；ignore_version 时跳过前缀匹配且不报 version_unknown。
    assert_eq!(
        parse_ocr(&raw_input(crate::VersionInfo {
            name: Some("7.0.0"),
            code: Some(100),
        }))
        .unwrap_err(),
        OcrParseError::VersionMismatch
    );
    let ignore = Overrides {
        loaded: true,
        apps: vec![crate::overrides::AppOverride {
            pkg_spec: WECHAT.to_string(),
            ignore_version: true,
        }],
        scenes: vec![],
        version_groups: vec![],
    };
    let parsed_ignore = parse_ocr_candidates_with_overrides(
        &raw_input(crate::VersionInfo {
            name: Some("7.0.0"),
            code: Some(100),
        }),
        &OcrCandidates::builtin_only(),
        &ignore,
    )
    .expect("ignore_version should bypass builtin prefix");
    assert!(!parsed_ignore.notes.version_unknown);
}
