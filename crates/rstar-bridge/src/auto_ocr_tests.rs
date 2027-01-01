#![allow(clippy::unwrap_used, clippy::expect_used)]
use super::ocr_test_support::*;
use super::*;
use rstar_autoparse::ocr::{ocr_page_signature, OcrParseError};
use rstar_storage::repo::DetailRepo;

const T0: i64 = 1_796_000_000_000;

fn draft_for_newest(conn: &Connection) -> AutoDraft {
    list_drafts(conn).unwrap().into_iter().next().unwrap()
}

fn assert_no_ocr_writes(conn: &Connection) {
    assert_eq!(active_details_count(conn), 0);
    assert_eq!(list_drafts(conn).unwrap().len(), 0);
    assert_eq!(config_prefix_count(conn, "auto_event:"), 0);
    assert_eq!(config_prefix_count(conn, "ocr_draft_currency:"), 0);
    assert_eq!(config_prefix_count(conn, "ocr_draft_book:"), 0);
}

#[test]
fn ocr_same_page_within_5min_duplicate() {
    let _guard = ocr_test_lock();
    let db = temp_db("same_page");
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "save");
    }
    let lines = cn_pay_lines("-35.20", "合成商户-same_page", "2026-12-16 12:34:56", None);
    let signature = ocr_page_signature(&lines);
    let mut diag = Vec::new();
    assert_eq!(
        store_page_code(
            &db,
            WECHAT,
            VER,
            &lines,
            T0,
            &signature,
            Lang::Zh,
            &mut diag
        ),
        2
    );
    assert_eq!(
        store_page_code(
            &db,
            WECHAT,
            VER,
            &lines,
            T0 + 299_999,
            &signature,
            Lang::Zh,
            &mut diag
        ),
        3
    );
    // 新一次扫描超过 5 分钟窗口：同页允许再识别（事件身份是扫描时刻）。
    assert_eq!(
        store_page_code(
            &db,
            WECHAT,
            VER,
            &lines,
            T0 + 300_001,
            &signature,
            Lang::Zh,
            &mut diag
        ),
        2
    );
    let conn = open_conn(&db);
    assert_eq!(active_details_count(&conn), 2);
    assert!(diag.iter().any(|line| line.contains("reason=SamePage")));
}

#[test]
fn ocr_cancel_then_rescan_after_signature_ttl_creates_draft() {
    let _guard = ocr_test_lock();
    let db = temp_db("cancel_rescan");
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "draft");
    }
    let lines = cn_pay_lines(
        "-18.80",
        "合成商户-cancel_rescan",
        "2026-12-16 12:34:56",
        None,
    );
    let signature = ocr_page_signature(&lines);
    let mut diag = Vec::new();
    assert_eq!(
        store_page_code(
            &db,
            WECHAT,
            VER,
            &lines,
            T0,
            &signature,
            Lang::Zh,
            &mut diag
        ),
        1
    );
    let conn = open_conn(&db);
    let draft_id = draft_for_newest(&conn).id;
    delete_draft(&conn, draft_id).unwrap();
    assert!(list_drafts(&conn).unwrap().is_empty());
    drop(conn);
    assert_eq!(
        store_page_code(
            &db,
            WECHAT,
            VER,
            &lines,
            T0 + 1_000,
            &signature,
            Lang::Zh,
            &mut diag
        ),
        3
    );
    assert_eq!(
        store_page_code(
            &db,
            WECHAT,
            VER,
            &lines,
            T0 + 300_001,
            &signature,
            Lang::Zh,
            &mut diag
        ),
        1
    );
    let conn = open_conn(&db);
    let draft = draft_for_newest(&conn);
    assert_eq!(
        config_value(&conn, &ocr_draft_currency_key(draft.id)).as_deref(),
        Some("CNY")
    );
    assert_eq!(
        config_value(&conn, &ocr_draft_book_key(draft.id)).as_deref(),
        Some(seed::DEFAULT_BOOK_ID.to_string().as_str())
    );
}

#[test]
fn ocr_same_page_a_b_a_multi_slot_duplicate() {
    let _guard = ocr_test_lock();
    let db = temp_db("multi_slot");
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "save");
    }
    let lines_a = cn_pay_lines("-11.11", "合成商户-slot-a", "2026-12-16 12:34:56", None);
    let lines_b = cn_pay_lines("-22.22", "合成商户-slot-b", "2026-12-16 12:34:57", None);
    let sig_a = ocr_page_signature(&lines_a);
    let sig_b = ocr_page_signature(&lines_b);
    let mut diag = Vec::new();
    assert_eq!(
        store_page_code(&db, WECHAT, VER, &lines_a, T0, &sig_a, Lang::Zh, &mut diag),
        2
    );
    assert_eq!(
        store_page_code(
            &db,
            WECHAT,
            VER,
            &lines_b,
            T0 + 1_000,
            &sig_b,
            Lang::Zh,
            &mut diag
        ),
        2
    );
    assert_eq!(
        store_page_code(
            &db,
            WECHAT,
            VER,
            &lines_a,
            T0 + 2_000,
            &sig_a,
            Lang::Zh,
            &mut diag
        ),
        3
    );
    let conn = open_conn(&db);
    assert_eq!(active_details_count(&conn), 2);
}

#[test]
fn signature_keeps_long_merchant_time_order_lines() {
    let _guard = ocr_test_lock();
    let long_a = "合成超长商户名称用于验证去重签名不会截断超过二十个字符的行";
    let long_b = "合成超长商户名称另一个不同尾部用于验证签名差异";
    let base_time = "2026-12-16 12:34:56";
    let lines_a = cn_pay_lines(
        "-35.20",
        &format!("{long_a}-sig-long"),
        base_time,
        Some("4200001234567890"),
    );
    let mut lines_b = cn_pay_lines(
        "-35.20",
        &format!("{long_b}-sig-long"),
        base_time,
        Some("4200001234567890"),
    );
    let sig_a = ocr_page_signature(&lines_a);
    let sig_b = ocr_page_signature(&lines_b);
    assert_ne!(sig_a, sig_b);
    let mut diff_time = lines_a.clone();
    diff_time.retain(|l| l.text != base_time);
    diff_time.push(line("2026-12-16 12:35:57", 480, 280));
    assert_ne!(sig_a, ocr_page_signature(&diff_time));
    let mut diff_order = lines_a.clone();
    diff_order.retain(|l| l.text != "4200001234567890");
    diff_order.push(line("4200001234567891", 480, 340));
    assert_ne!(sig_a, ocr_page_signature(&diff_order));
    lines_b.retain(|l| l.text != base_time);
    assert!(!lines_b.is_empty());
}

#[test]
fn same_page_across_minute_boundary_with_top_clock_change_is_duplicate() {
    let _guard = ocr_test_lock();
    let db = temp_db("clock_dup");
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "draft");
    }
    let mut lines1 = vec![line("12:34", 80, 10)];
    lines1.extend(cn_pay_lines(
        "-35.20",
        "合成商户-clock_dup",
        "2026-12-16 12:34:56",
        None,
    ));
    let mut lines2 = vec![line("12:35", 80, 10)];
    lines2.extend(cn_pay_lines(
        "-35.20",
        "合成商户-clock_dup",
        "2026-12-16 12:34:56",
        None,
    ));
    let sig1 = ocr_page_signature(&lines1);
    let sig2 = ocr_page_signature(&lines2);
    assert_eq!(sig1, sig2);
    let mut diag = Vec::new();
    assert_eq!(
        store_page_code(&db, WECHAT, VER, &lines1, T0, &sig1, Lang::Zh, &mut diag),
        1
    );
    assert_eq!(
        store_page_code(
            &db,
            WECHAT,
            VER,
            &lines2,
            T0 + 60_000,
            &sig2,
            Lang::Zh,
            &mut diag
        ),
        3
    );
    let conn = open_conn(&db);
    assert_eq!(list_drafts(&conn).unwrap().len(), 1);
}

#[test]
fn same_merchant_amount_different_trade_time_not_swallowed() {
    let _guard = ocr_test_lock();
    let db = temp_db("diff_time");
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "save");
    }
    let lines_a = cn_pay_lines("-35.20", "合成商户-diff_time", "2026-12-16 12:34:56", None);
    let lines_b = cn_pay_lines("-35.20", "合成商户-diff_time", "2026-12-16 12:35:56", None);
    let sig_a = ocr_page_signature(&lines_a);
    let sig_b = ocr_page_signature(&lines_b);
    assert_ne!(sig_a, sig_b);
    let mut diag = Vec::new();
    assert_eq!(
        store_page_code(&db, WECHAT, VER, &lines_a, T0, &sig_a, Lang::Zh, &mut diag),
        2
    );
    assert_eq!(
        store_page_code(
            &db,
            WECHAT,
            VER,
            &lines_b,
            T0 + 1_000,
            &sig_b,
            Lang::Zh,
            &mut diag
        ),
        2
    );
    let conn = open_conn(&db);
    assert_eq!(active_details_count(&conn), 2);
}

#[test]
fn same_minute_same_amount_two_pages_both_kept() {
    let _guard = ocr_test_lock();
    let db = temp_db("same_minute");
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "draft");
    }
    let lines_a = cn_pay_lines("-35.20", "合成商户-minute-a", "2026-12-16 12:34:10", None);
    let lines_b = cn_pay_lines("-35.20", "合成商户-minute-b", "2026-12-16 12:34:40", None);
    let sig_a = ocr_page_signature(&lines_a);
    let sig_b = ocr_page_signature(&lines_b);
    let mut diag = Vec::new();
    assert_eq!(
        store_page_code(&db, WECHAT, VER, &lines_a, T0, &sig_a, Lang::Zh, &mut diag),
        1
    );
    assert_eq!(
        store_page_code(
            &db,
            WECHAT,
            VER,
            &lines_b,
            T0 + 1_000,
            &sig_b,
            Lang::Zh,
            &mut diag
        ),
        1
    );
    let conn = open_conn(&db);
    assert_eq!(list_drafts(&conn).unwrap().len(), 2);
}

#[test]
fn two_pages_same_time_and_amount_both_kept() {
    let _guard = ocr_test_lock();
    let db = temp_db("same_time_amount");
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "save");
    }
    let lines_a = cn_pay_lines(
        "-35.20",
        "合成商户-same_time_amount",
        "2026-12-16 12:34:56",
        Some("4200001234567001"),
    );
    let lines_b = cn_pay_lines(
        "-35.20",
        "合成商户-same_time_amount",
        "2026-12-16 12:34:56",
        Some("4200001234567002"),
    );
    let sig_a = ocr_page_signature(&lines_a);
    let sig_b = ocr_page_signature(&lines_b);
    assert_ne!(sig_a, sig_b);
    let mut diag = Vec::new();
    assert_eq!(
        store_page_code(&db, WECHAT, VER, &lines_a, T0, &sig_a, Lang::Zh, &mut diag),
        2
    );
    assert_eq!(
        store_page_code(
            &db,
            WECHAT,
            VER,
            &lines_b,
            T0 + 1_000,
            &sig_b,
            Lang::Zh,
            &mut diag
        ),
        2
    );
    let conn = open_conn(&db);
    assert_eq!(active_details_count(&conn), 2);
}

#[test]
fn ocr_then_notify_keeps_one() {
    let _guard = ocr_test_lock();
    let db = temp_db("ocr_then_notify");
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "draft");
    }
    let order = "4200001234567101";
    let lines = cn_pay_lines(
        "-35.20",
        "合成商户-ocr_then_notify",
        "2026-12-16 12:34:56",
        Some(order),
    );
    let parsed = parse_page(WECHAT, VER, &lines).unwrap();
    let draft = parsed.outcome.draft.as_ref().unwrap().clone();
    let mut diag = Vec::new();
    let result = store_parsed(
        &db,
        WECHAT,
        &lines,
        &parsed,
        T0,
        "sig-ocr-then-notify",
        Lang::Zh,
        &mut diag,
    )
    .unwrap();
    assert!(matches!(result, StoreResult::Drafted { .. }));
    let second = store_draft_with_order(
        &db,
        WECHAT,
        "notify-fp-ocr-then-notify",
        Channel::Notification,
        &draft,
        None,
        None,
        None,
        Some(order),
        T0 + 1_000,
        Lang::Zh,
    )
    .unwrap();
    assert!(matches!(second, StoreResult::CrossChannelDuplicate));
    let conn = open_conn(&db);
    assert_eq!(list_drafts(&conn).unwrap().len(), 1);
}

#[test]
fn notify_then_a11y_then_ocr_keeps_one() {
    let _guard = ocr_test_lock();
    let db = temp_db("three_channels");
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "draft");
    }
    let order = "4200001234567102";
    let lines = cn_pay_lines(
        "-35.20",
        "合成商户-three_channels",
        "2026-12-16 12:34:56",
        Some(order),
    );
    let parsed = parse_page(WECHAT, VER, &lines).unwrap();
    let draft = parsed.outcome.draft.as_ref().unwrap().clone();
    let first = store_draft_with_order(
        &db,
        WECHAT,
        "notify-fp-three",
        Channel::Notification,
        &draft,
        None,
        None,
        None,
        Some(order),
        T0,
        Lang::Zh,
    )
    .unwrap();
    assert!(matches!(first, StoreResult::Drafted { .. }));
    let second = store_draft_with_order(
        &db,
        WECHAT,
        "a11y-fp-three",
        Channel::A11y,
        &draft,
        None,
        None,
        None,
        Some(order),
        T0 + 500,
        Lang::Zh,
    )
    .unwrap();
    assert!(matches!(second, StoreResult::CrossChannelDuplicate));
    let mut diag = Vec::new();
    let third = store_page_code(
        &db,
        WECHAT,
        VER,
        &lines,
        T0 + 1_000,
        "sig-three-channels",
        Lang::Zh,
        &mut diag,
    );
    assert_eq!(third, 3);
    let conn = open_conn(&db);
    assert_eq!(list_drafts(&conn).unwrap().len(), 1);
}

#[test]
fn order_hit_order_key_keeps_marker_and_blocks_third_channel() {
    let _guard = ocr_test_lock();
    let db = temp_db("order_marker");
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "draft");
    }
    let order = "4200001234567103";
    let lines = cn_pay_lines(
        "-35.20",
        "合成商户-order_marker",
        "2026-12-16 12:34:56",
        Some(order),
    );
    let parsed = parse_page(WECHAT, VER, &lines).unwrap();
    let draft = parsed.outcome.draft.as_ref().unwrap().clone();
    let marker_key = format!(
        "{XCHAN_PREFIX}wechat|{}|{}|{order}",
        bill_kind_code(draft.kind),
        draft.amount
    );
    let first = store_draft_with_order(
        &db,
        WECHAT,
        "notify-fp-marker",
        Channel::Notification,
        &draft,
        None,
        None,
        None,
        Some(order),
        T0,
        Lang::Zh,
    )
    .unwrap();
    assert!(matches!(first, StoreResult::Drafted { .. }));
    let second = store_draft_with_order(
        &db,
        WECHAT,
        "a11y-fp-marker",
        Channel::A11y,
        &draft,
        None,
        None,
        None,
        Some(order),
        T0 + 100,
        Lang::Zh,
    )
    .unwrap();
    assert!(matches!(second, StoreResult::CrossChannelDuplicate));
    let conn = open_conn(&db);
    let marker = config_value(&conn, &marker_key).unwrap();
    assert!(marker.ends_with(":notify"));
    drop(conn);
    let mut diag = Vec::new();
    let third = store_page_code(
        &db,
        WECHAT,
        VER,
        &lines,
        T0 + 200,
        "sig-order-marker",
        Lang::Zh,
        &mut diag,
    );
    assert_eq!(third, 3);
    let conn = open_conn(&db);
    assert!(config_value(&conn, &marker_key).is_some());
    assert_eq!(list_drafts(&conn).unwrap().len(), 1);
}

#[test]
fn order_hit_legacy_base_consumes_marker_and_allows_next_real_order() {
    let _guard = ocr_test_lock();
    let db = temp_db("legacy_base");
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "draft");
        let base = format!("{XCHAN_PREFIX}wechat|0|3520");
        ConfigRepo::new(&conn)
            .set(&base, &format!("{T0}:notify"))
            .unwrap();
    }
    let order_a = "4200001234567104";
    let order_b = "4200001234567105";
    let lines_a = cn_pay_lines(
        "-35.20",
        "合成商户-legacy_base",
        "2026-12-16 12:34:56",
        Some(order_a),
    );
    let parsed = parse_page(WECHAT, VER, &lines_a).unwrap();
    let draft = parsed.outcome.draft.as_ref().unwrap().clone();
    let base = format!("{XCHAN_PREFIX}wechat|0|3520");
    let first = store_draft_with_order(
        &db,
        WECHAT,
        "a11y-fp-legacy-a",
        Channel::A11y,
        &draft,
        None,
        None,
        None,
        Some(order_a),
        T0 + 100,
        Lang::Zh,
    )
    .unwrap();
    assert!(matches!(first, StoreResult::CrossChannelDuplicate));
    let conn = open_conn(&db);
    assert!(config_value(&conn, &base).is_none());
    let legacy_key = format!("{base}|{order_a}");
    assert!(config_value(&conn, &legacy_key).is_none());
    drop(conn);
    let second = store_draft_with_order(
        &db,
        WECHAT,
        "a11y-fp-legacy-b",
        Channel::A11y,
        &draft,
        None,
        None,
        None,
        Some(order_b),
        T0 + 200,
        Lang::Zh,
    )
    .unwrap();
    assert!(matches!(second, StoreResult::Drafted { .. }));
    let conn = open_conn(&db);
    assert_eq!(list_drafts(&conn).unwrap().len(), 1);
}

#[test]
fn different_order_same_amount_within_window_both_kept() {
    let _guard = ocr_test_lock();
    let db = temp_db("diff_order_same_amount");
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "draft");
    }
    let order_a = "4200001234567106";
    let order_b = "4200001234567107";
    let lines = cn_pay_lines(
        "-35.20",
        "合成商户-diff_order_same_amount",
        "2026-12-16 12:34:56",
        Some(order_a),
    );
    let parsed = parse_page(WECHAT, VER, &lines).unwrap();
    let draft = parsed.outcome.draft.as_ref().unwrap().clone();
    let first = store_draft_with_order(
        &db,
        WECHAT,
        "notify-fp-diff-order",
        Channel::Notification,
        &draft,
        None,
        None,
        None,
        Some(order_a),
        T0,
        Lang::Zh,
    )
    .unwrap();
    assert!(matches!(first, StoreResult::Drafted { .. }));
    let second = store_draft_with_order(
        &db,
        WECHAT,
        "a11y-fp-diff-order",
        Channel::A11y,
        &draft,
        None,
        None,
        None,
        Some(order_b),
        T0 + 1_000,
        Lang::Zh,
    )
    .unwrap();
    assert!(matches!(second, StoreResult::Drafted { .. }));
    let conn = open_conn(&db);
    assert_eq!(list_drafts(&conn).unwrap().len(), 2);
}

#[test]
fn cross_channel_different_order_log_has_no_amount() {
    let _guard = ocr_test_lock();
    let db = temp_db("cross_log");
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "draft");
    }
    let order_a = "4200001234567108";
    let order_b = "4200001234567109";
    let lines = cn_pay_lines(
        "-35.20",
        "合成商户-cross_log",
        "2026-12-16 12:34:56",
        Some(order_a),
    );
    let lines_c = cn_pay_lines(
        "-35.20",
        "合成商户-cross_log",
        "2026-12-16 12:34:58",
        Some("4200001234567199"),
    );
    let parsed = parse_page(WECHAT, VER, &lines).unwrap();
    let draft = parsed.outcome.draft.as_ref().unwrap().clone();
    let mut diag: Vec<String> = Vec::new();
    let _ = store_draft_with_order(
        &db,
        WECHAT,
        "notify-fp-cross-log",
        Channel::Notification,
        &draft,
        None,
        None,
        None,
        Some(order_a),
        T0,
        Lang::Zh,
    )
    .unwrap();
    let _ = store_draft_with_order(
        &db,
        WECHAT,
        "a11y-fp-cross-log",
        Channel::A11y,
        &draft,
        None,
        None,
        None,
        Some(order_b),
        T0 + 1_000,
        Lang::Zh,
    )
    .unwrap();
    let conn = open_conn(&db);
    let details = active_details_count(&conn);
    assert_eq!(details, 0);
    // log::info 不走 on_diag 回调；直接验证实际日志构造函数不含金额/单号。
    let log_line = cross_channel_diff_order_log("wechat");
    assert!(log_line.contains("app=wechat"));
    assert!(!log_line.contains("35.20"));
    assert!(!log_line.contains("3520"));
    assert!(!log_line.contains("amount"));
    let code = store_page_code(
        &db,
        WECHAT,
        VER,
        &lines_c,
        T0 + 2_000,
        "sig-cross-log",
        Lang::Zh,
        &mut diag,
    );
    assert_eq!(code, 1);
}

#[test]
fn ocr_after_saved_detail_same_order_no_new_draft() {
    let _guard = ocr_test_lock();
    let db = temp_db("saved_same_order");
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "save");
    }
    let order = "4200001234567110";
    let lines = cn_pay_lines(
        "-35.20",
        "合成商户-saved_same_order",
        "2026-12-16 12:34:56",
        Some(order),
    );
    let parsed = parse_page(WECHAT, VER, &lines).unwrap();
    let mut diag = Vec::new();
    let first = store_parsed(
        &db,
        WECHAT,
        &lines,
        &parsed,
        T0,
        "sig-saved-order",
        Lang::Zh,
        &mut diag,
    )
    .unwrap();
    assert!(matches!(first, StoreResult::Stored { .. }));
    let second = store_parsed(
        &db,
        WECHAT,
        &lines,
        &parsed,
        T0 + 20_000,
        "sig-saved-order-2",
        Lang::Zh,
        &mut diag,
    )
    .unwrap();
    assert!(matches!(second, StoreResult::Duplicate));
    let conn = open_conn(&db);
    assert_eq!(active_details_count(&conn), 1);
    assert!(list_drafts(&conn).unwrap().is_empty());
    assert!(diag.iter().any(|line| line.contains("DuplicateOrder")));
}

#[test]
fn ocr_duplicate_draft_row_key_blocked() {
    let _guard = ocr_test_lock();
    let db = temp_db("dup_draft_row");
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "draft");
    }
    let order = "4200001234567111";
    let lines = cn_pay_lines(
        "-35.20",
        "合成商户-dup_draft_row",
        "2026-12-16 12:34:56",
        Some(order),
    );
    let parsed = parse_page(WECHAT, VER, &lines).unwrap();
    let mut diag = Vec::new();
    let first = store_parsed(
        &db,
        WECHAT,
        &lines,
        &parsed,
        T0,
        "sig-dup-draft-1",
        Lang::Zh,
        &mut diag,
    )
    .unwrap();
    assert!(matches!(first, StoreResult::Drafted { .. }));
    let second = store_parsed(
        &db,
        WECHAT,
        &lines,
        &parsed,
        T0 + 20_000,
        "sig-dup-draft-2",
        Lang::Zh,
        &mut diag,
    )
    .unwrap();
    assert!(matches!(second, StoreResult::Duplicate));
    let conn = open_conn(&db);
    assert_eq!(list_drafts(&conn).unwrap().len(), 1);
    assert!(diag.iter().any(|line| line.contains("DuplicateOrder")));
}

#[test]
fn ocr_soft_deleted_detail_same_order_not_blocked() {
    let _guard = ocr_test_lock();
    let db = temp_db("soft_deleted_order");
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "save");
    }
    let order = "4200001234567112";
    let lines = cn_pay_lines(
        "-35.20",
        "合成商户-soft_deleted_order",
        "2026-12-16 12:34:56",
        Some(order),
    );
    let parsed = parse_page(WECHAT, VER, &lines).unwrap();
    let mut diag = Vec::new();
    let first = store_parsed(
        &db,
        WECHAT,
        &lines,
        &parsed,
        T0,
        "sig-soft-deleted-1",
        Lang::Zh,
        &mut diag,
    )
    .unwrap();
    let StoreResult::Stored { detail_id, .. } = first else {
        panic!("expected stored");
    };
    let conn = open_conn(&db);
    conn.execute("UPDATE details SET deleted = 1 WHERE id = ?1", [detail_id])
        .unwrap();
    drop(conn);
    let second = store_parsed(
        &db,
        WECHAT,
        &lines,
        &parsed,
        T0 + 20_000,
        "sig-soft-deleted-2",
        Lang::Zh,
        &mut diag,
    )
    .unwrap();
    assert!(matches!(second, StoreResult::Stored { .. }));
    let conn = open_conn(&db);
    assert_eq!(active_details_count(&conn), 1);
    let total: i64 = conn
        .query_row("SELECT COUNT(*) FROM details", [], |r| r.get(0))
        .unwrap();
    assert_eq!(total, 2);
}

#[test]
fn ocr_other_book_same_order_not_blocked() {
    let _guard = ocr_test_lock();
    let db = temp_db("other_book_order");
    let other_book;
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "save");
        let (book_id, _currency) = create_currency_book(&conn, "CNY", 0, "other_book_order");
        other_book = book_id;
        insert_auto_detail(&conn, other_book, 3520, Some("wechat:4200001234567113"), T0);
    }
    let lines = cn_pay_lines(
        "-35.20",
        "合成商户-other_book_order",
        "2026-12-16 12:34:56",
        Some("4200001234567113"),
    );
    let parsed = parse_page(WECHAT, VER, &lines).unwrap();
    let mut diag = Vec::new();
    let result = store_parsed(
        &db,
        WECHAT,
        &lines,
        &parsed,
        T0 + 20_000,
        "sig-other-book",
        Lang::Zh,
        &mut diag,
    )
    .unwrap();
    assert!(matches!(result, StoreResult::Stored { .. }));
    let conn = open_conn(&db);
    assert_eq!(details_in_book(&conn, seed::DEFAULT_BOOK_ID), 1);
    assert_eq!(details_in_book(&conn, other_book), 1);
}

#[test]
fn ocr_notify_no_order_within_window_keeps_one_draft() {
    let _guard = ocr_test_lock();
    let db = temp_db("notify_no_order");
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "draft");
    }
    let lines = cn_pay_lines(
        "-35.20",
        "合成商户-notify_no_order",
        "2026-12-16 12:34:56",
        None,
    );
    let parsed = parse_page(WECHAT, VER, &lines).unwrap();
    let draft = parsed.outcome.draft.as_ref().unwrap().clone();
    let mut diag = Vec::new();
    let first = store_parsed(
        &db,
        WECHAT,
        &lines,
        &parsed,
        T0,
        "sig-notify-no-order",
        Lang::Zh,
        &mut diag,
    )
    .unwrap();
    assert!(matches!(first, StoreResult::Drafted { .. }));
    let second = store_draft_with_order(
        &db,
        WECHAT,
        "notify-fp-no-order",
        Channel::Notification,
        &draft,
        None,
        None,
        None,
        None,
        T0 + 1_000,
        Lang::Zh,
    )
    .unwrap();
    assert!(matches!(second, StoreResult::CrossChannelDuplicate));
    let conn = open_conn(&db);
    assert_eq!(list_drafts(&conn).unwrap().len(), 1);
    assert!(config_value(&conn, &format!("{XCHAN_PREFIX}wechat|0|3520")).is_none());
}

#[test]
fn low_confidence_success_returns_drafted_code_not_zero() {
    let _guard = ocr_test_lock();
    let db = temp_db("low_conf");
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "save");
    }
    let mut lines = cn_pay_lines("-35.20", "合成商户-low_conf", "2026-12-16 12:34:56", None);
    for l in lines.iter_mut() {
        if l.text == "支付成功" {
            l.conf_permille = 500;
        }
    }
    let parsed = parse_page(WECHAT, VER, &lines).unwrap();
    assert!(parsed.notes.low_confidence);
    let mut diag = Vec::new();
    let result = store_parsed(
        &db,
        WECHAT,
        &lines,
        &parsed,
        T0,
        "sig-low-conf",
        Lang::Zh,
        &mut diag,
    )
    .unwrap();
    assert!(matches!(result, StoreResult::Drafted { .. }));
    assert_eq!(crate::ocr_result::store_result_code(&result), 1);
    let conn = open_conn(&db);
    assert_eq!(active_details_count(&conn), 0);
    assert_eq!(list_drafts(&conn).unwrap().len(), 1);
}

/// 官方 v5 微信 OCR 全部位于无约束组：版本名缺失时通用账单样式仍命中，
/// `version_unknown` 仅在声明了版本约束却缺证据时置位，这里应为 false。
#[test]
fn version_missing_v5_generic_ocr_still_returns_store_code() {
    let _guard = ocr_test_lock();
    let db = temp_db("version_unknown");
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "save");
    }
    let lines = cn_pay_lines(
        "-35.20",
        "合成商户-version_unknown",
        "2026-12-16 12:34:56",
        None,
    );
    let parsed = parse_page(WECHAT, "", &lines).unwrap();
    assert!(!parsed.notes.version_unknown);
    let mut diag = Vec::new();
    let result = store_parsed(
        &db,
        WECHAT,
        &lines,
        &parsed,
        T0,
        "sig-version-unknown",
        Lang::Zh,
        &mut diag,
    )
    .unwrap();
    assert_eq!(crate::ocr_result::store_result_code(&result), 2);

    let db2 = temp_db("version_unknown_draft");
    {
        let conn = open_conn(&db2);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "draft");
    }
    let result2 = store_parsed(
        &db2,
        WECHAT,
        &lines,
        &parsed,
        T0,
        "sig-version-unknown-draft",
        Lang::Zh,
        &mut diag,
    )
    .unwrap();
    assert_eq!(crate::ocr_result::store_result_code(&result2), 1);
}

#[test]
fn ocr_empty_lines_returns_no_text_code7() {
    let _guard = ocr_test_lock();
    let error = parse_page(WECHAT, VER, &[]).unwrap_err();
    assert_eq!(error, OcrParseError::NoText);
    assert_eq!(crate::ocr_result::parse_error_code(&error), 7);
    let blank = vec![line("   ", 80, 100), line("", 80, 160)];
    let error = parse_page(WECHAT, VER, &blank).unwrap_err();
    assert_eq!(crate::ocr_result::parse_error_code(&error), 7);
}

fn mismatch_setup(tag: &str, book_code: &str) -> (std::path::PathBuf, i64) {
    let db = temp_db(tag);
    let conn = open_conn(&db);
    let (book_id, _) = create_currency_book(&conn, book_code, 0, tag);
    enable_auto(&conn, book_id, "save");
    (db, book_id)
}

#[test]
fn ocr_cny_book_cny_page_ok() {
    let _guard = ocr_test_lock();
    let db = temp_db("cny_cny");
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "save");
    }
    let lines = cn_pay_lines(
        "-35.20",
        "合成商户-cny_cny",
        "2026-12-16 12:34:56",
        Some("4200001234567201"),
    );
    let mut diag = Vec::new();
    assert_eq!(
        store_page_code(
            &db,
            WECHAT,
            VER,
            &lines,
            T0,
            "sig-cny-cny",
            Lang::Zh,
            &mut diag
        ),
        2
    );
    let conn = open_conn(&db);
    assert_eq!(active_details_count(&conn), 1);
    let id = conn
        .query_row("SELECT id FROM details WHERE deleted = 0", [], |r| r.get(0))
        .unwrap();
    let detail = DetailRepo::new(&conn).get(id).unwrap();
    assert_eq!(detail.from_src, source::AUTO);
    assert_eq!(detail.book_id, seed::DEFAULT_BOOK_ID);
    assert_eq!(
        DetailRepo::new(&conn).currency_snapshot(id).unwrap(),
        (100_000_000, String::new(), "identity".into(), false)
    );
}

#[test]
fn ocr_cny_book_usd_page_mismatch_code10() {
    let _guard = ocr_test_lock();
    let db = temp_db("cny_usd");
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "save");
    }
    let lines = en_pay_lines(
        "Payment Successful",
        "US$12.34",
        "Synthetic-cny_usd",
        "2026-12-16 12:34:56",
        Some("4200001234567202"),
    );
    let mut diag = Vec::new();
    assert_eq!(parse_page(WECHAT, VER, &lines).unwrap().currency, "USD");
    assert_eq!(
        store_page_code(
            &db,
            WECHAT,
            VER,
            &lines,
            T0,
            "sig-cny-usd",
            Lang::Zh,
            &mut diag
        ),
        10
    );
    let conn = open_conn(&db);
    assert_no_ocr_writes(&conn);
}

#[test]
fn ocr_usd_book_usd_page_ok() {
    let _guard = ocr_test_lock();
    let db = temp_db("usd_usd");
    let book_id;
    {
        let conn = open_conn(&db);
        let (book, _) = create_currency_book(&conn, "USD", 0, "usd_usd");
        book_id = book;
        enable_auto(&conn, book_id, "save");
    }
    let lines = en_pay_lines(
        "Payment Successful",
        "US$12.34",
        "Synthetic-usd_usd",
        "2026-12-16 12:34:56",
        Some("4200001234567203"),
    );
    let mut diag = Vec::new();
    assert_eq!(
        store_page_code(
            &db,
            WECHAT,
            VER,
            &lines,
            T0,
            "sig-usd-usd",
            Lang::Zh,
            &mut diag
        ),
        2
    );
    let conn = open_conn(&db);
    assert_eq!(details_in_book(&conn, book_id), 1);
    let detail = DetailRepo::new(&conn)
        .get(
            conn.query_row("SELECT id FROM details WHERE deleted = 0", [], |r| r.get(0))
                .unwrap(),
        )
        .unwrap();
    assert_eq!(detail.currency_rate_x1000, 1000);
    assert_eq!(detail.from_src, source::AUTO);
}

#[test]
fn ocr_usd_book_cny_page_mismatch_code10() {
    let _guard = ocr_test_lock();
    let db = temp_db("usd_cny");
    let book_id;
    {
        let conn = open_conn(&db);
        let (book, _) = create_currency_book(&conn, "USD", 0, "usd_cny");
        book_id = book;
        enable_auto(&conn, book_id, "save");
    }
    let lines = cn_pay_lines("-35.20", "合成商户-usd_cny", "2026-12-16 12:34:56", None);
    let mut diag = Vec::new();
    assert_eq!(
        store_page_code(
            &db,
            WECHAT,
            VER,
            &lines,
            T0,
            "sig-usd-cny",
            Lang::Zh,
            &mut diag
        ),
        10
    );
    let conn = open_conn(&db);
    assert_eq!(details_in_book(&conn, book_id), 0);
    assert_no_ocr_writes(&conn);
}

#[test]
fn ocr_gbp_book_gbp_page_ok() {
    let _guard = ocr_test_lock();
    let db = temp_db("gbp_gbp");
    let book_id;
    {
        let conn = open_conn(&db);
        let (book, _) = create_currency_book(&conn, "GBP", 0, "gbp_gbp");
        book_id = book;
        enable_auto(&conn, book_id, "save");
    }
    let lines = en_pay_lines(
        "Payment Successful",
        "£12.34",
        "Synthetic-gbp_gbp",
        "2026-12-16 12:34:56",
        Some("4200001234567204"),
    );
    let mut diag = Vec::new();
    assert_eq!(
        store_page_code(
            &db,
            WECHAT,
            VER,
            &lines,
            T0,
            "sig-gbp-gbp",
            Lang::Zh,
            &mut diag
        ),
        2
    );
    let conn = open_conn(&db);
    assert_eq!(details_in_book(&conn, book_id), 1);
}

#[test]
fn ocr_jpy_book_jpy_page_ok() {
    let _guard = ocr_test_lock();
    let db = temp_db("jpy_jpy");
    let book_id;
    {
        let conn = open_conn(&db);
        let (book, _) = create_currency_book(&conn, "JPY", 0, "jpy_jpy");
        book_id = book;
        enable_auto(&conn, book_id, "save");
    }
    let lines = en_pay_lines(
        "Payment Successful",
        "JPY 1234",
        "Synthetic-jpy_jpy",
        "2026-12-16 12:34:56",
        Some("4200001234567205"),
    );
    let mut diag = Vec::new();
    assert_eq!(
        store_page_code(
            &db,
            WECHAT,
            VER,
            &lines,
            T0,
            "sig-jpy-jpy",
            Lang::Zh,
            &mut diag
        ),
        2
    );
    let conn = open_conn(&db);
    assert_eq!(details_in_book(&conn, book_id), 1);
}

#[test]
fn ocr_english_template_explicit_usd_ok() {
    let _guard = ocr_test_lock();
    let db = temp_db("en_usd_ok");
    let book_id;
    {
        let conn = open_conn(&db);
        let (book, _) = create_currency_book(&conn, "USD", 0, "en_usd_ok");
        book_id = book;
        enable_auto(&conn, book_id, "save");
    }
    let lines = en_pay_lines(
        "Payment Successful",
        "US$12.34",
        "Synthetic-en_usd_ok",
        "2026-12-16 12:34:56",
        None,
    );
    let mut diag = Vec::new();
    assert_eq!(
        store_page_code(
            &db,
            WECHAT,
            VER,
            &lines,
            T0,
            "sig-en-usd-ok",
            Lang::Zh,
            &mut diag
        ),
        2
    );
    assert_eq!(details_in_book(&open_conn(&db), book_id), 1);
}

#[test]
fn ocr_english_template_bare_dollar_rejected_code5() {
    let _guard = ocr_test_lock();
    let db = temp_db("en_bare_dollar");
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "save");
    }
    let lines = en_pay_lines(
        "Payment Successful",
        "$12.34",
        "Synthetic-bare_dollar",
        "2026-12-16 12:34:56",
        None,
    );
    let error = parse_page(WECHAT, VER, &lines).unwrap_err();
    assert_eq!(error, OcrParseError::CurrencyAmbiguous);
    assert_eq!(crate::ocr_result::parse_error_code(&error), 5);
    let conn = open_conn(&db);
    assert_no_ocr_writes(&conn);
}

#[test]
fn ocr_cny_template_explicit_usd_on_usd_book_ok() {
    let _guard = ocr_test_lock();
    let db = temp_db("cny_template_usd_book");
    let book_id;
    {
        let conn = open_conn(&db);
        let (book, _) = create_currency_book(&conn, "USD", 0, "cny_template_usd_book");
        book_id = book;
        enable_auto(&conn, book_id, "save");
    }
    let lines = cn_pay_lines(
        "US$12.34",
        "合成商户-cny_template_usd_book",
        "2026-12-16 12:34:56",
        None,
    );
    let parsed = parse_page(WECHAT, VER, &lines).unwrap();
    assert_eq!(parsed.currency, "USD");
    let mut diag = Vec::new();
    assert_eq!(
        store_page_code(
            &db,
            WECHAT,
            VER,
            &lines,
            T0,
            "sig-cny-template-usd-ok",
            Lang::Zh,
            &mut diag
        ),
        2
    );
    assert_eq!(details_in_book(&open_conn(&db), book_id), 1);
}

#[test]
fn ocr_cny_template_explicit_usd_on_cny_book_mismatch_code10() {
    let _guard = ocr_test_lock();
    let db = temp_db("cny_template_usd_cny");
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "save");
    }
    let lines = cn_pay_lines(
        "US$12.34",
        "合成商户-cny_template_usd_cny",
        "2026-12-16 12:34:56",
        None,
    );
    let parsed = parse_page(WECHAT, VER, &lines).unwrap();
    assert_eq!(parsed.currency, "USD");
    let mut diag = Vec::new();
    assert_eq!(
        store_page_code(
            &db,
            WECHAT,
            VER,
            &lines,
            T0,
            "sig-cny-template-usd-mismatch",
            Lang::Zh,
            &mut diag
        ),
        10
    );
    let conn = open_conn(&db);
    assert_no_ocr_writes(&conn);
}

#[test]
fn ocr_currency_mismatch_has_no_writes() {
    let _guard = ocr_test_lock();
    let (db, _book) = mismatch_setup("mismatch_writes", "GBP");
    let lines = en_pay_lines(
        "Payment Successful",
        "US$12.34",
        "Synthetic-mismatch_writes",
        "2026-12-16 12:34:56",
        Some("4200001234567206"),
    );
    let mut diag = Vec::new();
    assert_eq!(
        store_page_code(
            &db,
            WECHAT,
            VER,
            &lines,
            T0,
            "sig-mismatch-writes",
            Lang::Zh,
            &mut diag
        ),
        10
    );
    let conn = open_conn(&db);
    assert_no_ocr_writes(&conn);
    assert_eq!(config_prefix_count(&conn, "auto_event:"), 0);
    assert!(diag.iter().any(|line| line.contains("CurrencyMismatch")));
}

#[test]
fn ocr_currency_check_after_c6_gate_no_bypass() {
    let _guard = ocr_test_lock();
    let db = temp_db("c6_gate_currency");
    {
        let conn = open_conn(&db);
        let (book, _) = create_currency_book(&conn, "USD", 1, "c6_gate_currency");
        enable_auto(&conn, book, "save");
    }
    let lines_usd = en_pay_lines(
        "Payment Successful",
        "US$12.34",
        "Synthetic-c6_gate",
        "2026-12-16 12:34:56",
        None,
    );
    let lines_cny = cn_pay_lines("-35.20", "合成商户-c6_gate", "2026-12-16 12:34:56", None);
    let mut diag = Vec::new();
    // 旧非 RMB audit=1 必须在币种比较之前返回 Disabled（码 4），不是 mismatch（10）。
    assert_eq!(
        store_page_code(
            &db,
            WECHAT,
            VER,
            &lines_usd,
            T0,
            "sig-c6-gate-usd",
            Lang::Zh,
            &mut diag
        ),
        4
    );
    assert_eq!(
        store_page_code(
            &db,
            WECHAT,
            VER,
            &lines_cny,
            T0 + 1_000,
            "sig-c6-gate-cny",
            Lang::Zh,
            &mut diag
        ),
        4
    );
    let conn = open_conn(&db);
    assert_no_ocr_writes(&conn);
}

#[test]
fn ocr_legacy_non_rmb_audit1_disabled() {
    let _guard = ocr_test_lock();
    let db = temp_db("legacy_audit_disabled");
    {
        let conn = open_conn(&db);
        let (book, _) = create_currency_book(&conn, "USD", 1, "legacy_audit_disabled");
        enable_auto(&conn, book, "draft");
    }
    let lines = cn_pay_lines(
        "-35.20",
        "合成商户-legacy_audit",
        "2026-12-16 12:34:56",
        None,
    );
    let mut diag = Vec::new();
    assert_eq!(
        store_page_code(
            &db,
            WECHAT,
            VER,
            &lines,
            T0,
            "sig-legacy-audit-disabled",
            Lang::Zh,
            &mut diag
        ),
        4
    );
    let conn = open_conn(&db);
    assert_no_ocr_writes(&conn);
}

#[test]
fn ocr_legacy_non_rmb_audit1_bare_dollar_parse_code5_no_write() {
    let _guard = ocr_test_lock();
    let db = temp_db("legacy_bare_dollar");
    {
        let conn = open_conn(&db);
        let (book, _) = create_currency_book(&conn, "USD", 1, "legacy_bare_dollar");
        enable_auto(&conn, book, "save");
    }
    let lines = en_pay_lines(
        "Payment Successful",
        "$12.34",
        "Synthetic-legacy_bare",
        "2026-12-16 12:34:56",
        None,
    );
    let mut diag = Vec::new();
    // parse-first：裸 $ 在解析阶段返回币种歧义码 5，不进入 C6 门、不写库。
    let code = store_page_code(
        &db,
        WECHAT,
        VER,
        &lines,
        T0,
        "sig-legacy-bare",
        Lang::Zh,
        &mut diag,
    );
    assert_eq!(code, 5);
    let conn = open_conn(&db);
    assert_no_ocr_writes(&conn);
}

#[test]
fn ocr_cny_book_audit1_ok() {
    let _guard = ocr_test_lock();
    let db = temp_db("cny_audit1");
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 1);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "save");
    }
    let lines = cn_pay_lines("-35.20", "合成商户-cny_audit1", "2026-12-16 12:34:56", None);
    let mut diag = Vec::new();
    assert_eq!(
        store_page_code(
            &db,
            WECHAT,
            VER,
            &lines,
            T0,
            "sig-cny-audit1",
            Lang::Zh,
            &mut diag
        ),
        2
    );
    assert_eq!(active_details_count(&open_conn(&db)), 1);
}

#[test]
fn ocr_confirm_keeps_identity_snapshot() {
    let _guard = ocr_test_lock();
    let db = temp_db("confirm_identity");
    let book_id;
    {
        let conn = open_conn(&db);
        let (book, _) = create_currency_book(&conn, "USD", 0, "confirm_identity");
        book_id = book;
        enable_auto(&conn, book_id, "draft");
    }
    let lines = en_pay_lines(
        "Payment Successful",
        "US$12.34",
        "Synthetic-confirm_identity",
        "2026-12-16 12:34:56",
        Some("4200001234567207"),
    );
    let mut diag = Vec::new();
    let result = parse_and_store(
        &db,
        WECHAT,
        VER,
        &lines,
        T0,
        "sig-confirm-identity",
        Lang::Zh,
        &mut diag,
    )
    .unwrap()
    .unwrap();
    assert!(matches!(result, StoreResult::Drafted { .. }));
    let conn = open_conn(&db);
    let draft = draft_for_newest(&conn);
    let confirmed = confirm_draft_on(
        &conn,
        draft.id,
        draft.kind,
        draft.amount_cents,
        0,
        0,
        0,
        "",
        None,
        T0 + 1_000,
        Lang::Zh,
    )
    .unwrap();
    let StoreResult::Stored { detail_id, .. } = confirmed else {
        panic!("expected stored");
    };
    let detail = DetailRepo::new(&conn).get(detail_id).unwrap();
    assert_eq!(detail.book_id, book_id);
    assert_eq!(detail.from_src, source::AUTO);
    assert_eq!(detail.currency_rate_x1000, 1000);
    assert_eq!(
        DetailRepo::new(&conn).currency_snapshot(detail_id).unwrap(),
        (100_000_000, String::new(), "identity".into(), false)
    );
}

#[test]
fn book_currency_code_missing_empty_invalid_fails_closed() {
    let _guard = ocr_test_lock();
    let db = temp_db("book_currency_invalid");
    let conn = open_conn(&db);
    assert_eq!(lookup_book_currency_code(&conn, 999_999).unwrap(), None);
    set_default_cny_audit(&conn, 0);
    enable_auto(&conn, seed::DEFAULT_BOOK_ID, "save");
    conn.execute("UPDATE currencies SET code = '' WHERE id = 0", [])
        .unwrap();
    assert_eq!(
        lookup_book_currency_code(&conn, seed::DEFAULT_BOOK_ID).unwrap(),
        None
    );
    conn.execute("UPDATE currencies SET code = 'ZZZ' WHERE id = 0", [])
        .unwrap();
    assert_eq!(
        lookup_book_currency_code(&conn, seed::DEFAULT_BOOK_ID).unwrap(),
        None
    );
    let lines = cn_pay_lines(
        "-35.20",
        "合成商户-book_currency_invalid",
        "2026-12-16 12:34:56",
        None,
    );
    let mut diag = Vec::new();
    assert_eq!(
        store_page_code(
            &db,
            WECHAT,
            VER,
            &lines,
            T0,
            "sig-book-currency-invalid",
            Lang::Zh,
            &mut diag
        ),
        8
    );
    assert!(diag
        .iter()
        .any(|line| line.contains("book_currency_invalid")));
    assert_no_ocr_writes(&conn);
    drop(conn);
    let conn = open_conn(&db);
    conn.execute_batch("PRAGMA foreign_keys = OFF; DELETE FROM currencies WHERE id = 0;")
        .unwrap();
    assert_eq!(
        lookup_book_currency_code(&conn, seed::DEFAULT_BOOK_ID).unwrap(),
        None
    );
}

#[test]
fn book_currency_code_trim_uppercase_ok() {
    let _guard = ocr_test_lock();
    let db = temp_db("book_currency_trim");
    let book_id;
    let currency_id;
    {
        let conn = open_conn(&db);
        let (book, currency) = create_currency_book(&conn, "USD", 0, "book_currency_trim");
        book_id = book;
        currency_id = currency;
        conn.execute(
            "UPDATE currencies SET code = ' usd ' WHERE id = ?1",
            [currency_id],
        )
        .unwrap();
        enable_auto(&conn, book_id, "save");
        assert_eq!(
            lookup_book_currency_code(&conn, book_id).unwrap(),
            Some("USD".to_string())
        );
    }
    let lines = en_pay_lines(
        "Payment Successful",
        "US$12.34",
        "Synthetic-book_currency_trim",
        "2026-12-16 12:34:56",
        None,
    );
    let mut diag = Vec::new();
    assert_eq!(
        store_page_code(
            &db,
            WECHAT,
            VER,
            &lines,
            T0,
            "sig-book-currency-trim",
            Lang::Zh,
            &mut diag
        ),
        2
    );
    assert_eq!(details_in_book(&open_conn(&db), book_id), 1);
}

#[test]
fn ocr_redacted_diag_excludes_sensitive_tokens() {
    let _guard = ocr_test_lock();
    let db = temp_db("redacted_diag");
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "save");
    }
    let merchant = "合成敏感商户-不可入诊断";
    let account_name = "合成敏感账户";
    let category_name = "合成敏感分类";
    let order = "4200009876543210";
    let lines = cn_pay_lines("-35.20", merchant, "2026-12-16 12:34:56", Some(order));
    let parsed = parse_page(WECHAT, VER, &lines).unwrap();
    let draft = parsed.outcome.draft.as_ref().unwrap();
    let mut diag = Vec::new();
    let mut on_diag = |line: &str| diag.push(line.to_string());
    let result = store_ocr(
        &db,
        WECHAT,
        "sig-redacted-diag",
        T0,
        draft,
        Some(account_name),
        None,
        Some(category_name),
        Some(order),
        &parsed.currency,
        false,
        Lang::Zh,
        &mut on_diag,
    )
    .unwrap();
    assert!(matches!(result, StoreResult::Stored { .. }));
    let joined = diag.join("\n");
    for token in [
        merchant,
        account_name,
        category_name,
        order,
        "35.20",
        "cat=",
        "acct=",
        "amount=",
    ] {
        assert!(!joined.contains(token), "diag leaked {token}: {joined}");
    }
    assert!(joined.contains("auto_ocr book="));
    assert!(joined.contains("cat_match="));
    assert!(joined.contains("amatch="));
    assert!(joined.contains("src=auto:wechat:ocr_bill_detail_generic"));
}

#[test]
fn ocr_from_src_auto_and_quick_entry_manual_not_mixed() {
    let _guard = ocr_test_lock();
    let db = temp_db("source_isolation");
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "save");
    }
    let lines = cn_pay_lines(
        "-35.20",
        "合成商户-source_isolation",
        "2026-12-16 12:34:56",
        None,
    );
    let parsed = parse_page(WECHAT, VER, &lines).unwrap();
    let mut diag = Vec::new();
    let auto_result = store_parsed(
        &db,
        WECHAT,
        &lines,
        &parsed,
        T0,
        "sig-source-isolation",
        Lang::Zh,
        &mut diag,
    )
    .unwrap();
    let StoreResult::Stored {
        detail_id: auto_id, ..
    } = auto_result
    else {
        panic!("expected stored");
    };
    let conn = open_conn(&db);
    let manual_id = quick_entry_on(
        &conn,
        seed::DEFAULT_BOOK_ID,
        0,
        1234,
        0,
        seed::DEFAULT_ACCOUNT_ID,
        0,
        "合成手工",
        None,
        T0 + 1_000,
    )
    .unwrap();
    let auto_detail = DetailRepo::new(&conn).get(auto_id).unwrap();
    let manual_detail = DetailRepo::new(&conn).get(manual_id).unwrap();
    assert_eq!(auto_detail.from_src, source::AUTO);
    assert_eq!(manual_detail.from_src, source::MANUAL);
    assert_receipt_fields(&auto_detail, &manual_detail);
}

fn assert_receipt_fields(
    auto_detail: &rstar_storage::repo::Detail,
    manual_detail: &rstar_storage::repo::Detail,
) {
    assert_eq!(auto_detail.detail_type, detail_type::EXPENSE);
    assert_eq!(manual_detail.detail_type, detail_type::EXPENSE);
    assert_eq!(manual_detail.import_row_key, None);
}
