#![allow(clippy::unwrap_used, clippy::expect_used)]
use super::ocr_test_support::*;
use super::*;
use crate::panel_photo::{lock_panel_photo, run_confirm_with_photos, ConfirmError, PhotoError};
use rstar_autoparse::ocr::OcrLine;
use std::path::Path;

const T0: i64 = 1_796_000_200_000;

fn usd_page(tag: &str) -> Vec<OcrLine> {
    en_pay_lines(
        "Payment Successful",
        "US$12.34",
        &format!("Synthetic-rb2-{tag}"),
        "2026-12-16 12:34:56",
        Some(&format!(
            "420000{}",
            tag.chars()
                .filter(|c| c.is_ascii_digit())
                .collect::<String>()
        )),
    )
}

fn cny_page(tag: &str) -> Vec<OcrLine> {
    cn_pay_lines(
        "-35.20",
        &format!("合成商户-rb2-{tag}"),
        "2026-12-16 12:34:56",
        None,
    )
}

fn confirm_ocr_draft(
    conn: &Connection,
    draft_id: i64,
    amount_cents: i64,
) -> Result<StoreResult, ConfirmDraftError> {
    confirm_draft_on(
        conn,
        draft_id,
        0,
        amount_cents,
        0,
        0,
        0,
        "",
        None,
        T0 + 5_000,
        Lang::Zh,
    )
}

fn assert_side_keys(conn: &Connection, draft_id: i64, currency: &str, book_id: i64) {
    assert_eq!(
        config_value(conn, &ocr_draft_currency_key(draft_id)).as_deref(),
        Some(currency)
    );
    assert_eq!(
        config_value(conn, &ocr_draft_book_key(draft_id)).as_deref(),
        Some(book_id.to_string().as_str())
    );
}

fn assert_side_keys_absent(conn: &Connection, draft_id: i64) {
    assert!(config_value(conn, &ocr_draft_currency_key(draft_id)).is_none());
    assert!(config_value(conn, &ocr_draft_book_key(draft_id)).is_none());
}

fn assert_draft_absent(conn: &Connection, draft_id: i64) {
    assert!(get_draft(conn, draft_id).unwrap().is_none());
    assert!(config_value(conn, &format!("{DRAFT_PREFIX}{draft_id}")).is_none());
    assert!(config_value(conn, &format!("{DRAFT_ROW_PREFIX}{draft_id}")).is_none());
}

#[test]
fn ocr_draft_usd_saved_target_switched_cny_confirm_rejected_no_write() {
    let _guard = ocr_test_lock();
    let db = temp_db("rb2_usd_to_cny");
    let (book_usd, draft_id);
    {
        let conn = open_conn(&db);
        let (book, _) = create_currency_book(&conn, "USD", 0, "rb2_usd_to_cny");
        book_usd = book;
        enable_auto(&conn, book_usd, "draft");
        draft_id = create_ocr_draft(&db, &usd_page("usd_to_cny"), T0, "sig-rb2-usd-to-cny");
        let conn = open_conn(&db);
        assert_side_keys(&conn, draft_id, "USD", book_usd);
    }
    let conn = open_conn(&db);
    let (book_cny, _) = create_currency_book(&conn, "CNY", 0, "rb2_usd_to_cny_target");
    set_auto_book(&conn, book_cny);
    let draft = get_draft(&conn, draft_id).unwrap().unwrap();
    let error = confirm_ocr_draft(&conn, draft_id, draft.amount_cents).unwrap_err();
    assert!(matches!(error, ConfirmDraftError::BookCurrencyMismatch(_)));
    assert_eq!(
        crate::ocr_result::confirm_error_code(&ConfirmError::Core(error)),
        crate::ocr_result::CONFIRM_BOOK_CURRENCY_MISMATCH
    );
    assert_eq!(details_in_book(&conn, book_usd), 0);
    assert_eq!(details_in_book(&conn, book_cny), 0);
    assert!(get_draft(&conn, draft_id).unwrap().is_some());
    assert_side_keys(&conn, draft_id, "USD", book_usd);
}

#[test]
fn ocr_draft_cny_saved_target_switched_usd_confirm_rejected_no_write() {
    let _guard = ocr_test_lock();
    let db = temp_db("rb2_cny_to_usd");
    let draft_id;
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "draft");
        draft_id = create_ocr_draft(&db, &cny_page("cny_to_usd"), T0, "sig-rb2-cny-to-usd");
        let conn = open_conn(&db);
        assert_side_keys(&conn, draft_id, "CNY", seed::DEFAULT_BOOK_ID);
    }
    let conn = open_conn(&db);
    let (book_usd, _) = create_currency_book(&conn, "USD", 0, "rb2_cny_to_usd_target");
    set_auto_book(&conn, book_usd);
    let draft = get_draft(&conn, draft_id).unwrap().unwrap();
    let error = confirm_ocr_draft(&conn, draft_id, draft.amount_cents).unwrap_err();
    assert!(matches!(error, ConfirmDraftError::BookCurrencyMismatch(_)));
    assert_eq!(details_in_book(&conn, seed::DEFAULT_BOOK_ID), 0);
    assert_eq!(details_in_book(&conn, book_usd), 0);
    assert!(get_draft(&conn, draft_id).unwrap().is_some());
    assert_side_keys(&conn, draft_id, "CNY", seed::DEFAULT_BOOK_ID);
}

#[test]
fn ocr_draft_same_currency_different_book_confirm_rejected_no_write() {
    let _guard = ocr_test_lock();
    let db = temp_db("rb2_same_currency_other_book");
    let (book_a, draft_id);
    {
        let conn = open_conn(&db);
        let (book, _) = create_currency_book(&conn, "USD", 0, "rb2_same_currency_other_book_a");
        book_a = book;
        enable_auto(&conn, book_a, "draft");
        draft_id = create_ocr_draft(
            &db,
            &usd_page("same_currency_other_book"),
            T0,
            "sig-rb2-other-book",
        );
        let conn = open_conn(&db);
        assert_side_keys(&conn, draft_id, "USD", book_a);
    }
    let conn = open_conn(&db);
    let (book_b, _) = create_currency_book(&conn, "USD", 0, "rb2_same_currency_other_book_b");
    set_auto_book(&conn, book_b);
    let draft = get_draft(&conn, draft_id).unwrap().unwrap();
    let error = confirm_ocr_draft(&conn, draft_id, draft.amount_cents).unwrap_err();
    assert!(matches!(error, ConfirmDraftError::BookCurrencyMismatch(_)));
    assert_eq!(details_in_book(&conn, book_a), 0);
    assert_eq!(details_in_book(&conn, book_b), 0);
    assert!(get_draft(&conn, draft_id).unwrap().is_some());
    assert_side_keys(&conn, draft_id, "USD", book_a);
}

#[test]
fn ocr_draft_same_book_same_currency_confirm_ok() {
    let _guard = ocr_test_lock();
    let db = temp_db("rb2_same_book_ok");
    let (book_id, draft_id);
    {
        let conn = open_conn(&db);
        let (book, _) = create_currency_book(&conn, "USD", 0, "rb2_same_book_ok");
        book_id = book;
        enable_auto(&conn, book_id, "draft");
        draft_id = create_ocr_draft(&db, &usd_page("same_book_ok"), T0, "sig-rb2-same-book-ok");
    }
    let conn = open_conn(&db);
    let draft = get_draft(&conn, draft_id).unwrap().unwrap();
    let result = confirm_ocr_draft(&conn, draft_id, draft.amount_cents).unwrap();
    let StoreResult::Stored { detail_id, .. } = result else {
        panic!("expected stored");
    };
    assert_eq!(details_in_book(&conn, book_id), 1);
    let detail = DetailRepo::new(&conn).get(detail_id).unwrap();
    assert_eq!(detail.book_id, book_id);
    assert_eq!(detail.from_src, source::AUTO);
    assert_eq!(
        DetailRepo::new(&conn).currency_snapshot(detail_id).unwrap(),
        (100_000_000, String::new(), "identity".into(), false)
    );
    assert_draft_absent(&conn, draft_id);
    assert_side_keys_absent(&conn, draft_id);
}

#[test]
fn ocr_draft_currency_side_keys_cleaned_on_discard() {
    let _guard = ocr_test_lock();
    let db = temp_db("rb2_discard");
    let (book_id, draft_id);
    {
        let conn = open_conn(&db);
        let (book, _) = create_currency_book(&conn, "USD", 0, "rb2_discard");
        book_id = book;
        enable_auto(&conn, book_id, "draft");
        draft_id = create_ocr_draft(&db, &usd_page("discard"), T0, "sig-rb2-discard");
    }
    let conn = open_conn(&db);
    assert_side_keys(&conn, draft_id, "USD", book_id);
    delete_draft(&conn, draft_id).unwrap();
    assert_draft_absent(&conn, draft_id);
    assert_side_keys_absent(&conn, draft_id);
}

#[test]
fn ocr_draft_currency_side_keys_cleaned_on_prune() {
    let _guard = ocr_test_lock();
    let db = temp_db("rb2_prune_cleanup");
    let (book_id, draft_id);
    {
        let conn = open_conn(&db);
        let (book, _) = create_currency_book(&conn, "USD", 0, "rb2_prune_cleanup");
        book_id = book;
        enable_auto(&conn, book_id, "draft");
        draft_id = create_ocr_draft(&db, &usd_page("prune_cleanup"), T0, "sig-rb2-prune-cleanup");
    }
    let conn = open_conn(&db);
    assert_side_keys(&conn, draft_id, "USD", book_id);
    // 损坏的旧草稿在 prune 时连同侧键一起清理。
    ConfigRepo::new(&conn)
        .set(&format!("{DRAFT_PREFIX}{draft_id}"), "corrupt")
        .unwrap();
    prune_drafts(&ConfigRepo::new(&conn)).unwrap();
    assert_draft_absent(&conn, draft_id);
    assert_side_keys_absent(&conn, draft_id);
}

#[test]
fn ocr_draft_currency_side_keys_cleaned_on_confirm_success() {
    let _guard = ocr_test_lock();
    let db = temp_db("rb2_confirm_cleanup");
    let (book_id, draft_id);
    {
        let conn = open_conn(&db);
        let (book, _) = create_currency_book(&conn, "USD", 0, "rb2_confirm_cleanup");
        book_id = book;
        enable_auto(&conn, book_id, "draft");
        draft_id = create_ocr_draft(
            &db,
            &usd_page("confirm_cleanup"),
            T0,
            "sig-rb2-confirm-cleanup",
        );
    }
    let conn = open_conn(&db);
    assert_side_keys(&conn, draft_id, "USD", book_id);
    let draft = get_draft(&conn, draft_id).unwrap().unwrap();
    assert!(matches!(
        confirm_ocr_draft(&conn, draft_id, draft.amount_cents).unwrap(),
        StoreResult::Stored { .. }
    ));
    assert_draft_absent(&conn, draft_id);
    assert_side_keys_absent(&conn, draft_id);
}

#[test]
fn ocr_draft_missing_or_corrupt_side_keys_fails_closed() {
    let _guard = ocr_test_lock();
    let db = temp_db("rb2_side_fail_closed");
    let (book_id, draft_id);
    {
        let conn = open_conn(&db);
        let (book, _) = create_currency_book(&conn, "USD", 0, "rb2_side_fail_closed");
        book_id = book;
        enable_auto(&conn, book_id, "draft");
        draft_id = create_ocr_draft(&db, &usd_page("side_fail_closed"), T0, "sig-rb2-side-fail");
    }
    let conn = open_conn(&db);
    let repo = ConfigRepo::new(&conn);
    let currency_key = ocr_draft_currency_key(draft_id);
    let book_key = ocr_draft_book_key(draft_id);
    let draft = get_draft(&conn, draft_id).unwrap().unwrap();

    repo.delete(&book_key).unwrap();
    let error = confirm_ocr_draft(&conn, draft_id, draft.amount_cents).unwrap_err();
    assert!(matches!(error, ConfirmDraftError::CurrencyUnavailable(_)));
    assert_eq!(details_in_book(&conn, book_id), 0);
    assert!(get_draft(&conn, draft_id).unwrap().is_some());
    assert_eq!(config_value(&conn, &currency_key).as_deref(), Some("USD"));
    assert!(config_value(&conn, &book_key).is_none());

    repo.delete(&currency_key).unwrap();
    repo.set(&book_key, &book_id.to_string()).unwrap();
    let error = confirm_ocr_draft(&conn, draft_id, draft.amount_cents).unwrap_err();
    assert!(matches!(error, ConfirmDraftError::CurrencyUnavailable(_)));
    assert_eq!(details_in_book(&conn, book_id), 0);

    repo.set(&currency_key, "usd").unwrap();
    repo.set(&book_key, "abc").unwrap();
    let error = confirm_ocr_draft(&conn, draft_id, draft.amount_cents).unwrap_err();
    assert!(matches!(error, ConfirmDraftError::CurrencyUnavailable(_)));
    assert_eq!(details_in_book(&conn, book_id), 0);

    repo.set(&currency_key, "USD").unwrap();
    repo.set(&book_key, "-1").unwrap();
    let error = confirm_ocr_draft(&conn, draft_id, draft.amount_cents).unwrap_err();
    assert!(matches!(error, ConfirmDraftError::CurrencyUnavailable(_)));
    assert_eq!(details_in_book(&conn, book_id), 0);
    assert!(get_draft(&conn, draft_id).unwrap().is_some());
}

#[test]
fn legacy_draft_without_side_keys_confirm_unchanged() {
    let _guard = ocr_test_lock();
    let db = temp_db("rb2_legacy_confirm");
    let conn = open_conn(&db);
    set_default_cny_audit(&conn, 0);
    enable_auto(&conn, seed::DEFAULT_BOOK_ID, "draft");
    let draft = AutoDraft {
        id: 0,
        pkg: "com.tencent.mm".into(),
        kind: 0,
        amount_cents: 880,
        time_ms: T0,
        account_name: String::new(),
        target_name: String::new(),
        category_name: String::new(),
        note: "legacy".into(),
        created_ms: T0,
    };
    let id = save_draft(&conn, &draft).unwrap();
    assert_side_keys_absent(&conn, id);
    let result =
        confirm_draft_on(&conn, id, 0, 880, 0, 0, 0, "", None, T0 + 1_000, Lang::Zh).unwrap();
    let StoreResult::Stored { detail_id, .. } = result else {
        panic!("expected stored");
    };
    assert_eq!(details_in_book(&conn, seed::DEFAULT_BOOK_ID), 1);
    assert_eq!(
        DetailRepo::new(&conn).get(detail_id).unwrap().from_src,
        source::AUTO
    );
    assert_draft_absent(&conn, id);
    assert_side_keys_absent(&conn, id);
}

#[test]
fn confirm_draft_legacy_audit_pending_first() {
    let _guard = ocr_test_lock();
    let db = temp_db("rb2_legacy_audit_first");
    let (book_id, draft_id);
    {
        let conn = open_conn(&db);
        let (book, _) = create_currency_book(&conn, "USD", 1, "rb2_legacy_audit_first");
        book_id = book;
        enable_auto(&conn, book_id, "draft");
        let draft = AutoDraft {
            id: 0,
            pkg: "com.tencent.mm".into(),
            kind: 0,
            amount_cents: 880,
            time_ms: T0,
            account_name: String::new(),
            target_name: String::new(),
            category_name: String::new(),
            note: String::new(),
            created_ms: T0,
        };
        draft_id = save_draft(&conn, &draft).unwrap();
        let repo = ConfigRepo::new(&conn);
        repo.set(&ocr_draft_currency_key(draft_id), "usd").unwrap();
        repo.set(&ocr_draft_book_key(draft_id), "corrupt").unwrap();
    }
    let conn = open_conn(&db);
    let error = confirm_ocr_draft(&conn, draft_id, 880).unwrap_err();
    assert!(matches!(error, ConfirmDraftError::LegacyAuditPending(_)));
    assert_eq!(
        crate::ocr_result::confirm_error_code(&ConfirmError::Core(error)),
        crate::ocr_result::CONFIRM_FAILED
    );
    assert_eq!(details_in_book(&conn, book_id), 0);
    assert!(get_draft(&conn, draft_id).unwrap().is_some());
    assert_eq!(
        config_value(&conn, &ocr_draft_currency_key(draft_id)).as_deref(),
        Some("usd")
    );
    assert_eq!(
        config_value(&conn, &ocr_draft_book_key(draft_id)).as_deref(),
        Some("corrupt")
    );
}

#[test]
fn confirm_draft_book_currency_invalid_code3_keeps_draft() {
    let _guard = ocr_test_lock();
    let db = temp_db("rb2_book_currency_invalid");
    let draft_id;
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "draft");
        draft_id = create_ocr_draft(
            &db,
            &cny_page("book_currency_invalid"),
            T0,
            "sig-rb2-book-currency-invalid",
        );
    }
    let conn = open_conn(&db);
    conn.execute(
        "UPDATE currencies SET code = 'ZZZ' WHERE id = ?1",
        [seed::RMB_ID],
    )
    .unwrap();
    let draft = get_draft(&conn, draft_id).unwrap().unwrap();
    let error = confirm_ocr_draft(&conn, draft_id, draft.amount_cents).unwrap_err();
    assert!(matches!(error, ConfirmDraftError::CurrencyUnavailable(_)));
    assert_eq!(
        crate::ocr_result::confirm_error_code(&ConfirmError::Core(error)),
        crate::ocr_result::CONFIRM_CURRENCY_UNAVAILABLE
    );
    assert_eq!(details_in_book(&conn, seed::DEFAULT_BOOK_ID), 0);
    assert!(get_draft(&conn, draft_id).unwrap().is_some());
    assert_side_keys(&conn, draft_id, "CNY", seed::DEFAULT_BOOK_ID);
}

#[test]
fn ocr_draft_no_order_side_keys_survive_prune() {
    let _guard = ocr_test_lock();
    let db = temp_db("rb2_no_order_prune");
    let draft_id;
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "draft");
        draft_id = create_ocr_draft(
            &db,
            &cny_page("no_order_prune"),
            T0,
            "sig-rb2-no-order-prune",
        );
    }
    let conn = open_conn(&db);
    assert!(config_value(&conn, &format!("{DRAFT_ROW_PREFIX}{draft_id}")).is_none());
    prune_drafts(&ConfigRepo::new(&conn)).unwrap();
    assert!(get_draft(&conn, draft_id).unwrap().is_some());
    assert_side_keys(&conn, draft_id, "CNY", seed::DEFAULT_BOOK_ID);
}

#[test]
fn legacy_draft_reusing_id_has_no_stale_side_keys() {
    let _guard = ocr_test_lock();
    let db = temp_db("rb2_reuse_id");
    let draft_id;
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "draft");
        draft_id = create_ocr_draft(&db, &cny_page("reuse_id"), T0, "sig-rb2-reuse-id");
    }
    let conn = open_conn(&db);
    delete_draft(&conn, draft_id).unwrap();
    let repo = ConfigRepo::new(&conn);
    repo.set(&ocr_draft_currency_key(draft_id), "USD").unwrap();
    repo.set(&ocr_draft_book_key(draft_id), "777").unwrap();
    let legacy = AutoDraft {
        id: draft_id,
        pkg: "com.tencent.mm".into(),
        kind: 0,
        amount_cents: 880,
        time_ms: T0,
        account_name: String::new(),
        target_name: String::new(),
        category_name: String::new(),
        note: String::new(),
        created_ms: T0,
    };
    let saved_id = save_draft(&conn, &legacy).unwrap();
    assert_eq!(saved_id, draft_id);
    assert_side_keys_absent(&conn, draft_id);
    assert!(get_draft(&conn, draft_id).unwrap().is_some());
    let confirmed = confirm_draft_on(
        &conn,
        draft_id,
        0,
        880,
        0,
        0,
        0,
        "",
        None,
        T0 + 1_000,
        Lang::Zh,
    )
    .unwrap();
    assert!(matches!(confirmed, StoreResult::Stored { .. }));
    assert_eq!(details_in_book(&conn, seed::DEFAULT_BOOK_ID), 1);
}

#[test]
fn ocr_draft_orphan_side_keys_pruned_and_id_reuse_safe() {
    let _guard = ocr_test_lock();
    let db = temp_db("rb2_orphan_reuse");
    let conn = open_conn(&db);
    set_default_cny_audit(&conn, 0);
    enable_auto(&conn, seed::DEFAULT_BOOK_ID, "draft");
    let id = 424_242i64;
    let repo = ConfigRepo::new(&conn);
    repo.set(&ocr_draft_currency_key(id), "USD").unwrap();
    repo.set(&ocr_draft_book_key(id), "999").unwrap();
    prune_drafts(&repo).unwrap();
    assert_side_keys_absent(&conn, id);
    let legacy = AutoDraft {
        id,
        pkg: "com.tencent.mm".into(),
        kind: 0,
        amount_cents: 880,
        time_ms: T0,
        account_name: String::new(),
        target_name: String::new(),
        category_name: String::new(),
        note: String::new(),
        created_ms: T0,
    };
    assert_eq!(save_draft(&conn, &legacy).unwrap(), id);
    assert_side_keys_absent(&conn, id);
    let confirmed =
        confirm_draft_on(&conn, id, 0, 880, 0, 0, 0, "", None, T0 + 1_000, Lang::Zh).unwrap();
    assert!(matches!(confirmed, StoreResult::Stored { .. }));
}

#[test]
fn confirm_draft_after_book_switch_idempotent_confirm_rejected() {
    let _guard = ocr_test_lock();
    let db = temp_db("rb2_idempotent_switch");
    let (book_usd, draft_id, existing_id);
    {
        let conn = open_conn(&db);
        let (book, _) = create_currency_book(&conn, "USD", 0, "rb2_idempotent_switch");
        book_usd = book;
        enable_auto(&conn, book_usd, "draft");
        draft_id = create_ocr_draft(
            &db,
            &usd_page("idempotent_switch"),
            T0,
            "sig-rb2-idempotent-switch",
        );
        let conn = open_conn(&db);
        existing_id = insert_auto_detail(&conn, book_usd, 1234, None, T0);
        ConfigRepo::new(&conn)
            .set(
                &format!("{CONFIRMED_PREFIX}{draft_id}"),
                &format!("{}:{existing_id}", T0),
            )
            .unwrap();
    }
    let conn = open_conn(&db);
    let (book_cny, _) = create_currency_book(&conn, "CNY", 0, "rb2_idempotent_switch_target");
    set_auto_book(&conn, book_cny);
    let draft = get_draft(&conn, draft_id).unwrap().unwrap();
    let error = confirm_ocr_draft(&conn, draft_id, draft.amount_cents).unwrap_err();
    assert!(matches!(error, ConfirmDraftError::BookCurrencyMismatch(_)));
    assert_eq!(details_in_book(&conn, book_usd), 1);
    assert_eq!(details_in_book(&conn, book_cny), 0);
    assert!(get_draft(&conn, draft_id).unwrap().is_some());
    assert_side_keys(&conn, draft_id, "USD", book_usd);
    assert!(config_value(&conn, &format!("{CONFIRMED_PREFIX}{draft_id}")).is_some());
}

#[test]
fn confirm_draft_idempotent_hit_checks_side_keys_and_cleans() {
    let _guard = ocr_test_lock();
    let db = temp_db("rb2_idempotent_hit");
    let (book_usd, draft_id, existing_id);
    {
        let conn = open_conn(&db);
        let (book, _) = create_currency_book(&conn, "USD", 0, "rb2_idempotent_hit");
        book_usd = book;
        enable_auto(&conn, book_usd, "draft");
        draft_id = create_ocr_draft(
            &db,
            &usd_page("idempotent_hit"),
            T0,
            "sig-rb2-idempotent-hit",
        );
        let conn = open_conn(&db);
        existing_id = insert_auto_detail(&conn, book_usd, 1234, None, T0);
        ConfigRepo::new(&conn)
            .set(
                &format!("{CONFIRMED_PREFIX}{draft_id}"),
                &format!("{}:{existing_id}", T0),
            )
            .unwrap();
    }
    let conn = open_conn(&db);
    let draft = get_draft(&conn, draft_id).unwrap().unwrap();
    let result = confirm_ocr_draft(&conn, draft_id, draft.amount_cents).unwrap();
    let StoreResult::Stored { detail_id, notice } = result else {
        panic!("expected stored");
    };
    assert_eq!(detail_id, existing_id);
    assert!(notice.is_empty());
    assert_eq!(details_in_book(&conn, book_usd), 1);
    assert_eq!(active_details_count(&conn), 1);
    assert_draft_absent(&conn, draft_id);
    assert_side_keys_absent(&conn, draft_id);
    assert!(config_value(&conn, &format!("{CONFIRMED_PREFIX}{draft_id}")).is_some());
}

#[test]
fn ocr_draft_side_keys_written_in_same_tx_or_rollback() {
    let _guard = ocr_test_lock();
    let db = temp_db("rb2_same_tx_rollback");
    {
        let conn = open_conn(&db);
        set_default_cny_audit(&conn, 0);
        enable_auto(&conn, seed::DEFAULT_BOOK_ID, "draft");
        conn.execute_batch(
            "CREATE TRIGGER block_ocr_book_side BEFORE INSERT ON configs
             WHEN NEW.key LIKE 'ocr_draft_book:%'
             BEGIN SELECT RAISE(ABORT, 'synthetic abort'); END;",
        )
        .unwrap();
    }
    let lines = cny_page("same_tx_rollback");
    let parsed = parse_page(WECHAT, VER, &lines).unwrap();
    let mut diag = Vec::new();
    let result = store_parsed(
        &db,
        WECHAT,
        &lines,
        &parsed,
        T0,
        "sig-rb2-same-tx-rollback",
        Lang::Zh,
        &mut diag,
    );
    assert!(matches!(result, Err(OcrStoreError::Storage(_))));
    let conn = open_conn(&db);
    assert_eq!(active_details_count(&conn), 0);
    assert!(list_drafts(&conn).unwrap().is_empty());
    assert_eq!(config_prefix_count(&conn, "auto_draft:"), 0);
    assert_eq!(config_prefix_count(&conn, "ocr_draft_currency:"), 0);
    assert_eq!(config_prefix_count(&conn, "ocr_draft_book:"), 0);
    assert_eq!(config_prefix_count(&conn, "auto_event:"), 0);
}

#[test]
fn prune_drafts_noncanonical_corrupt_key_keeps_canonical_draft() {
    let _guard = ocr_test_lock();
    let db = temp_db("rb2_prune_noncanonical");
    let (book_id, draft_id);
    {
        let conn = open_conn(&db);
        let (book, _) = create_currency_book(&conn, "USD", 0, "rb2_prune_noncanonical");
        book_id = book;
        enable_auto(&conn, book_id, "draft");
        draft_id = create_ocr_draft(
            &db,
            &usd_page("prune_noncanonical"),
            T0,
            "sig-rb2-prune-noncanonical",
        );
    }
    let conn = open_conn(&db);
    let repo = ConfigRepo::new(&conn);
    let canonical_key = format!("{DRAFT_PREFIX}{draft_id}");
    let canonical_value = repo.get(&canonical_key).unwrap().unwrap();
    let row_key = format!("{DRAFT_ROW_PREFIX}{draft_id}");
    repo.set(&row_key, "synthetic-order").unwrap();
    let noncanonical_zero = format!("{DRAFT_PREFIX}0{draft_id}");
    let noncanonical_plus = format!("{DRAFT_PREFIX}+{draft_id}");
    repo.set(&noncanonical_zero, "corrupt").unwrap();
    repo.set(&noncanonical_plus, "corrupt").unwrap();
    prune_drafts(&repo).unwrap();
    assert_eq!(
        repo.get(&canonical_key).unwrap().as_deref(),
        Some(canonical_value.as_str())
    );
    assert!(get_draft(&conn, draft_id).unwrap().is_some());
    assert_side_keys(&conn, draft_id, "USD", book_id);
    assert_eq!(
        config_value(&conn, &row_key).as_deref(),
        Some("synthetic-order")
    );
    assert!(config_value(&conn, &noncanonical_zero).is_none());
    assert!(config_value(&conn, &noncanonical_plus).is_none());
}

#[test]
fn confirm_draft_missing_target_book_currency_unavailable_code3() {
    let _guard = ocr_test_lock();
    let db = temp_db("rb2_missing_book");
    let (book_id, draft_id);
    {
        let conn = open_conn(&db);
        let (book, _) = create_currency_book(&conn, "USD", 0, "rb2_missing_book");
        book_id = book;
        enable_auto(&conn, book_id, "draft");
        draft_id = create_ocr_draft(&db, &usd_page("missing_book"), T0, "sig-rb2-missing-book");
    }
    let conn = open_conn(&db);
    set_auto_book(&conn, 9_999_999);
    let draft = get_draft(&conn, draft_id).unwrap().unwrap();
    let error = confirm_ocr_draft(&conn, draft_id, draft.amount_cents).unwrap_err();
    assert!(matches!(error, ConfirmDraftError::CurrencyUnavailable(_)));
    assert_eq!(
        crate::ocr_result::confirm_error_code(&ConfirmError::Core(error)),
        crate::ocr_result::CONFIRM_CURRENCY_UNAVAILABLE
    );
    assert_eq!(details_in_book(&conn, book_id), 0);
    assert_eq!(active_details_count(&conn), 0);
    assert!(get_draft(&conn, draft_id).unwrap().is_some());
    assert_side_keys(&conn, draft_id, "USD", book_id);

    // 旧非 OCR 草稿（无侧键）同场景语义变更：此前 Storage::Invalid→码1，现统一码3。
    let legacy = AutoDraft {
        id: 0,
        pkg: "com.tencent.mm".into(),
        kind: 0,
        amount_cents: 880,
        time_ms: T0,
        account_name: String::new(),
        target_name: String::new(),
        category_name: String::new(),
        note: "legacy missing book".into(),
        created_ms: T0,
    };
    let legacy_id = save_draft(&conn, &legacy).unwrap();
    let legacy_error = confirm_draft_on(
        &conn,
        legacy_id,
        0,
        880,
        0,
        0,
        0,
        "",
        None,
        T0 + 1_000,
        Lang::Zh,
    )
    .unwrap_err();
    assert!(matches!(
        legacy_error,
        ConfirmDraftError::CurrencyUnavailable(_)
    ));
    assert_eq!(
        crate::ocr_result::confirm_error_code(&ConfirmError::Core(legacy_error)),
        crate::ocr_result::CONFIRM_CURRENCY_UNAVAILABLE
    );
    assert_eq!(active_details_count(&conn), 0);
    assert!(get_draft(&conn, legacy_id).unwrap().is_some());
}

#[test]
fn claim_conflict_tx2_revalidates_target_book_and_side_keys() {
    let _guard = ocr_test_lock();
    let db = temp_db("rb2_tx2_revalidate");
    let (book_usd, draft_id);
    {
        let conn = open_conn(&db);
        let (book, _) = create_currency_book(&conn, "USD", 0, "rb2_tx2_revalidate");
        book_usd = book;
        enable_auto(&conn, book_usd, "draft");
        draft_id = create_ocr_draft(
            &db,
            &usd_page("tx2_revalidate"),
            T0,
            "sig-rb2-tx2-revalidate",
        );
    }
    let conn = open_conn(&db);
    let existing_id = insert_auto_detail(&conn, book_usd, 1234, None, T0);
    let confirmed_key = format!("{CONFIRMED_PREFIX}{draft_id}");
    ConfigRepo::new(&conn)
        .set(&confirmed_key, &format!("{}:{existing_id}", T0))
        .unwrap();

    // 回滚后 tx2 前目标账本被切到 CNY：tx2 重校验拒绝，草稿/侧键保留。
    let (book_cny, _) = create_currency_book(&conn, "CNY", 0, "rb2_tx2_revalidate_cny");
    set_auto_book(&conn, book_cny);
    let error =
        reconcile_confirmed_claim_on(&conn, draft_id, &confirmed_key, None, "并发备注", T0 + 10)
            .unwrap_err();
    assert!(matches!(error, ConfirmDraftError::BookCurrencyMismatch(_)));
    assert!(get_draft(&conn, draft_id).unwrap().is_some());
    assert_side_keys(&conn, draft_id, "USD", book_usd);
    assert_eq!(details_in_book(&conn, book_usd), 1);

    // 目标账本切回后，tx2 前侧键被并发改坏：同样 fail-closed 为码3。
    set_auto_book(&conn, book_usd);
    ConfigRepo::new(&conn)
        .set(&ocr_draft_currency_key(draft_id), "usd")
        .unwrap();
    let error =
        reconcile_confirmed_claim_on(&conn, draft_id, &confirmed_key, None, "并发备注", T0 + 20)
            .unwrap_err();
    assert!(matches!(error, ConfirmDraftError::CurrencyUnavailable(_)));
    assert!(get_draft(&conn, draft_id).unwrap().is_some());

    // 侧键恢复后 tx2 正常结算：合并备注、清理草稿/侧键、不新增明细。
    ConfigRepo::new(&conn)
        .set(&ocr_draft_currency_key(draft_id), "USD")
        .unwrap();
    let result =
        reconcile_confirmed_claim_on(&conn, draft_id, &confirmed_key, None, "并发备注", T0 + 30)
            .unwrap();
    assert!(matches!(
        result,
        StoreResult::Stored { detail_id, .. } if detail_id == existing_id
    ));
    assert_draft_absent(&conn, draft_id);
    assert_side_keys_absent(&conn, draft_id);
    assert_eq!(details_in_book(&conn, book_usd), 1);
}

fn find_jpgs(dir: &Path) -> Vec<std::path::PathBuf> {
    let mut out = Vec::new();
    let Ok(entries) = std::fs::read_dir(dir) else {
        return out;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            out.extend(find_jpgs(&path));
        } else if path.extension().and_then(|e| e.to_str()) == Some("jpg") {
            out.push(path);
        }
    }
    out
}

fn stage_manifest(token: &str, seqs: &[u32]) -> String {
    let items: Vec<String> = seqs
        .iter()
        .map(|seq| format!("\"{token}/{seq}.jpg\""))
        .collect();
    format!("{{\"s\":[{}]}}", items.join(","))
}

#[test]
fn confirm_error_preserves_mismatch_and_unavailable_codes_through_photos() {
    let _guard = ocr_test_lock();
    let db = temp_db("rb2_photos_codes");
    let files_dir = temp_panel_dir("rb2_photos_codes");
    let (book_usd, draft_id);
    {
        let conn = open_conn(&db);
        let (book, _) = create_currency_book(&conn, "USD", 0, "rb2_photos_codes");
        book_usd = book;
        enable_auto(&conn, book_usd, "draft");
        draft_id = create_ocr_draft(&db, &usd_page("photos_codes"), T0, "sig-rb2-photos-codes");
    }
    let token = test_panel_token(1);
    write_stage_file(&files_dir, &token, 0, b"synthetic-photo-a");
    let manifest = stage_manifest(&token, &[0]);
    let conn = open_conn(&db);
    let draft = get_draft(&conn, draft_id).unwrap().unwrap();
    let (book_cny, _) = create_currency_book(&conn, "CNY", 0, "rb2_photos_codes_cny");
    set_auto_book(&conn, book_cny);
    {
        let _photo_lock = lock_panel_photo();
        let error = run_confirm_with_photos::<StoreResult, ConfirmDraftError, _>(
            &conn,
            &files_dir,
            book_cny,
            &manifest,
            T0 + 10_000,
            |photos| {
                confirm_draft_on(
                    &conn,
                    draft_id,
                    0,
                    draft.amount_cents,
                    0,
                    0,
                    0,
                    "",
                    photos,
                    T0 + 10_010,
                    Lang::Zh,
                )
            },
        )
        .unwrap_err();
        match error {
            ConfirmError::Core(ref core) => {
                assert!(matches!(core, ConfirmDraftError::BookCurrencyMismatch(_)));
            }
            ConfirmError::Photo(ref photo) => panic!("expected core mismatch, got {photo:?}"),
        }
        assert_eq!(error.confirm_code(), 2);
    }
    assert!(find_jpgs(&files_dir.join("rstar-photos")).is_empty());

    set_auto_book(&conn, book_usd);
    ConfigRepo::new(&conn)
        .set(&ocr_draft_currency_key(draft_id), "usd")
        .unwrap();
    {
        let _photo_lock = lock_panel_photo();
        let error = run_confirm_with_photos::<StoreResult, ConfirmDraftError, _>(
            &conn,
            &files_dir,
            book_usd,
            &manifest,
            T0 + 20_000,
            |photos| {
                confirm_draft_on(
                    &conn,
                    draft_id,
                    0,
                    draft.amount_cents,
                    0,
                    0,
                    0,
                    "",
                    photos,
                    T0 + 20_010,
                    Lang::Zh,
                )
            },
        )
        .unwrap_err();
        match error {
            ConfirmError::Core(ref core) => {
                assert!(matches!(core, ConfirmDraftError::CurrencyUnavailable(_)));
            }
            ConfirmError::Photo(ref photo) => panic!("expected core unavailable, got {photo:?}"),
        }
        assert_eq!(error.confirm_code(), 3);
    }
    assert!(find_jpgs(&files_dir.join("rstar-photos")).is_empty());
    assert_eq!(details_in_book(&conn, book_usd), 0);
    assert_eq!(details_in_book(&conn, book_cny), 0);
    assert!(get_draft(&conn, draft_id).unwrap().is_some());

    let _photo_lock = lock_panel_photo();
    let photo_error = run_confirm_with_photos::<StoreResult, ConfirmDraftError, _>(
        &conn,
        &files_dir,
        book_usd,
        "{\"s\":[\"bad\"]}",
        T0 + 30_000,
        |_| {
            Err(ConfirmDraftError::Storage(
                rstar_storage::StorageError::Invalid("should not run".into()),
            ))
        },
    )
    .unwrap_err();
    assert!(matches!(
        photo_error,
        ConfirmError::Photo(PhotoError::Param(_))
    ));
    assert_eq!(photo_error.confirm_code(), 1);
    std::fs::remove_dir_all(&files_dir).ok();
}

#[test]
fn confirm_photo_failure_cleans_created_keeps_draft_and_code1() {
    let _guard = ocr_test_lock();
    let db = temp_db("rb2_photo_fail_cleanup");
    let files_dir = temp_panel_dir("rb2_photo_fail_cleanup");
    let (book_usd, draft_id);
    {
        let conn = open_conn(&db);
        let (book, _) = create_currency_book(&conn, "USD", 0, "rb2_photo_fail_cleanup");
        book_usd = book;
        enable_auto(&conn, book_usd, "draft");
        draft_id = create_ocr_draft(
            &db,
            &usd_page("photo_fail_cleanup"),
            T0,
            "sig-rb2-photo-fail-cleanup",
        );
    }
    let token = test_panel_token(2);
    write_stage_file(&files_dir, &token, 0, b"synthetic-photo-ok");
    write_stage_file(&files_dir, &token, 1, b"synthetic-photo-conflict");
    // 预置 seq=1 最终文件为不同内容，落盘第 2 张时失败；本次已创建的 seq=0 必须被清理。
    let photos_dir =
        rstar_storage::photo_sync::ensure_current_photos_dir(&files_dir.join("rstar-photos"), T0)
            .unwrap();
    let book_dir = photos_dir.join(format!("book_{book_usd}"));
    std::fs::create_dir_all(&book_dir).unwrap();
    std::fs::write(
        book_dir.join(format!("panel_{token}_1.jpg")),
        b"existing-other-bytes",
    )
    .unwrap();
    let manifest = stage_manifest(&token, &[0, 1]);
    let conn = open_conn(&db);
    let draft = get_draft(&conn, draft_id).unwrap().unwrap();
    let _photo_lock = lock_panel_photo();
    let error = run_confirm_with_photos::<StoreResult, ConfirmDraftError, _>(
        &conn,
        &files_dir,
        book_usd,
        &manifest,
        T0 + 10_000,
        |photos| {
            confirm_draft_on(
                &conn,
                draft_id,
                0,
                draft.amount_cents,
                0,
                0,
                0,
                "",
                photos,
                T0 + 10_010,
                Lang::Zh,
            )
        },
    )
    .unwrap_err();
    assert!(matches!(error, ConfirmError::Photo(PhotoError::Storage(_))));
    assert_eq!(error.confirm_code(), 1);
    assert!(!book_dir.join(format!("panel_{token}_0.jpg")).exists());
    assert_eq!(details_in_book(&conn, book_usd), 0);
    assert!(get_draft(&conn, draft_id).unwrap().is_some());
    assert_side_keys(&conn, draft_id, "USD", book_usd);
    assert!(config_value(&conn, &format!("{CONFIRMED_PREFIX}{draft_id}")).is_none());
    drop(_photo_lock);
    std::fs::remove_dir_all(&files_dir).ok();
}
