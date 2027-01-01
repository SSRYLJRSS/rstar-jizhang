#![allow(clippy::unwrap_used, clippy::expect_used)]
use super::*;
use crate::overrides::Overrides;
use crate::v2compile::V2CompiledPack;
use crate::SceneId;
use std::sync::OnceLock;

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

/// 随包官方 v2 源是 OCR 回归唯一规则来源（ADR-0101 起不再保留内置规则表）。
fn official_v2_packs() -> &'static [V2CompiledPack] {
    static PACKS: OnceLock<Vec<V2CompiledPack>> = OnceLock::new();
    PACKS.get_or_init(|| {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../rules-source/official-v2.json");
        let raw = std::fs::read_to_string(&path).expect("read official-v2.json");
        let doc = crate::v1json::parse(&raw).expect("parse official-v2.json");
        let pack = crate::v2compile::compile_v2_pack(&doc).expect("compile official-v2.json");
        assert_eq!(pack.schema, 2, "official-v2.json must compile as schema 2");
        vec![pack]
    })
}

fn official_candidates() -> OcrCandidates<'static> {
    OcrCandidates {
        subscriptions: official_v2_packs(),
        preferred_pack_id: None,
    }
}

fn official_parsed_with_diag(
    raw: &OcrInput<'_>,
    overrides: &Overrides,
) -> Result<OcrParsedWithDiag, OcrParseError> {
    parse_ocr_candidates_with_diag(raw, &official_candidates(), overrides)
}

fn parsed_ok(package: &str, version: &str, lines: &[OcrLine]) -> OcrParsed {
    official_parsed_with_diag(&input(package, version, lines), &Overrides::empty())
        .expect("expected parse success")
        .parsed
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

fn simple_pay_page(amount: &str) -> Vec<OcrLine> {
    row_pair(&[
        ("支付成功", ""),
        ("当前状态", "支付成功"),
        ("支付金额", amount),
        ("商户全称", "合成商户"),
        ("支付时间", "2026-12-16 12:34:56"),
        ("交易单号", "4200001234567890"),
    ])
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
    assert_eq!(classify_currency(&lines, Some("CNY")).unwrap(), "CNY");

    let lines2 = row_pair(&[
        ("支付成功", ""),
        ("支付金额", "US$12.00"),
        ("商户全称", "日元美元商店"),
        ("支付时间", "2026-12-16 12:34:56"),
    ]);
    assert_eq!(classify_currency(&lines2, Some("CNY")).unwrap(), "USD");

    let lines3 = row_pair(&[
        ("支付成功", ""),
        ("支付金额", "¥88.50"),
        ("商户全称", "合成商户"),
        ("备注", "美元 日元"),
        ("支付时间", "2026-12-16 12:34:56"),
    ]);
    assert_eq!(classify_currency(&lines3, Some("CNY")).unwrap(), "CNY");

    let page = row_pair(&[
        ("支付成功", ""),
        ("当前状态", "支付成功"),
        ("支付金额", "￥88.50"),
        ("商户全称", "香港元朗茶餐厅"),
        ("支付时间", "2026-12-16 12:34:56"),
        ("交易单号", "420000234520261216"),
    ]);
    let parsed = parsed_ok(WECHAT, VER, &page);
    assert_eq!(parsed.currency, "CNY");
    let draft = parsed.outcome.draft.as_ref().unwrap();
    assert_eq!(draft.amount, 8850);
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
fn ocr_overrides_block_scene_and_mode_and_report_scene_id() {
    let lines = row_pair(&[
        ("账单详情", ""),
        ("交易成功", ""),
        ("付款金额", "-12.30"),
        ("商户名称", "合成商户"),
        ("支付时间", "2026-12-16 09:05"),
        ("订单号", "202612161234567890"),
    ]);
    let raw = input(ALIPAY, "", &lines);
    let parsed = official_parsed_with_diag(&raw, &Overrides::empty()).expect("official v2 parse");
    assert_eq!(parsed.parsed.scene_id, SceneId::AlipayBillDetail);
    assert_eq!(parsed.parsed.outcome.scene_id, SceneId::AlipayBillDetail);

    let scene_off = Overrides {
        version_groups: Vec::new(),
        loaded: true,
        apps: vec![],
        scenes: vec![crate::overrides::SceneOverride {
            pkg_spec: ALIPAY.to_string(),
            scene_id: SceneId::AlipayBillDetail.as_str().to_string(),
            enabled: Some(false),
            modes_off: vec![],
        }],
    };
    let err = official_parsed_with_diag(&raw, &scene_off).expect_err("blocked");
    assert_eq!(err.name(), "scene_disabled");

    let mode_off = Overrides {
        version_groups: Vec::new(),
        loaded: true,
        apps: vec![],
        scenes: vec![crate::overrides::SceneOverride {
            pkg_spec: ALIPAY.to_string(),
            scene_id: SceneId::AlipayBillDetail.as_str().to_string(),
            enabled: Some(true),
            modes_off: vec![crate::catalog::RuleMode::Ocr],
        }],
    };
    let err = official_parsed_with_diag(&raw, &mode_off).expect_err("mode blocked");
    assert_eq!(err.name(), "mode_disabled");
}

#[test]
fn parsed_debug_does_not_leak_ocr_text() {
    let lines = simple_pay_page("-35.20");
    let parsed = parsed_ok(WECHAT, VER, &lines);
    let dbg = format!("{parsed:?}");
    assert!(!dbg.contains("合成商户"));
    assert!(!dbg.contains("35.20"));
    assert!(dbg.contains("rule_id: None"));
}

#[test]
fn zero_subscription_ocr_gates_keep_frozen_precedence() {
    let no_subs: &[V2CompiledPack] = &[];
    let cands = OcrCandidates {
        subscriptions: no_subs,
        preferred_pack_id: None,
    };
    let run = |package: &str, lines: &[OcrLine]| {
        let raw = input(package, VER, lines);
        crate::ocr::eval_ocr_candidates_internal(&raw, &cands, &Overrides::empty())
    };

    // NoText 先于 UnsupportedPackage。
    let (res, meta) = run("com.example.unknown", &[]);
    assert!(matches!(res, Err(OcrParseError::NoText)));
    assert_eq!(meta.reason_code, Some(crate::v2::ReasonCode::NoText));

    let (res, meta) = run("com.example.unknown", &stack(&["hello"]));
    assert!(matches!(res, Err(OcrParseError::UnsupportedPackage)));
    assert_eq!(
        meta.reason_code,
        Some(crate::v2::ReasonCode::UnsupportedPackage)
    );

    let (res, meta) = run(WECHAT, &stack(&["   ", ""]));
    assert!(matches!(res, Err(OcrParseError::NoText)));
    assert_eq!(meta.reason_code, Some(crate::v2::ReasonCode::NoText));

    // ListPage 先于 NoRule：列表锚点 + 两行金额。
    let list_lines = stack(&["全部账单", "¥12.30", "¥23.45", "筛选"]);
    let (res, meta) = run(WECHAT, &list_lines);
    assert!(matches!(res, Err(OcrParseError::ListPage)));
    assert_eq!(meta.reason_code, Some(crate::v2::ReasonCode::ListPage));

    // 支持包正常详情输入但零订阅：通过前置闸门后落 NoRule / no_rule_matched。
    for package in [WECHAT, ALIPAY] {
        let (res, meta) = run(package, &simple_pay_page("-35.20"));
        assert!(matches!(res, Err(OcrParseError::NoRule)), "{package}");
        assert_eq!(
            meta.reason_code,
            Some(crate::v2::ReasonCode::NoRuleMatched),
            "{package}"
        );
    }

    // 同一结果经由公开候选入口与伴随诊断一致。
    let lines = simple_pay_page("-35.20");
    let raw = input(WECHAT, VER, &lines);
    let err = crate::ocr::parse_ocr_candidates_with_diag(&raw, &cands, &Overrides::empty())
        .expect_err("only NoRule without subscriptions");
    assert!(matches!(err, OcrParseError::NoRule));
}
