//! WP-05 验收集成测试（无 UI）：金额键盘 → 草稿 → 入库(from=0) → 余额重算 → 汇总可见。
//!
//! 与 `ui/mod.rs::save_draft` 同一条链路；UI 接线由模拟器/宿主预览人工验证。

use rstar_android::amount::Key;
use rstar_android::timefmt::{now_utc_ms, TimeEditor};
use rstar_core::detail_type;
use rstar_core::source::MANUAL;
use rstar_storage::repo::account::AccountRepo;
use rstar_storage::repo::detail::{Detail, DetailRepo};
use rstar_storage::seed::{seed_default_data, DEFAULT_ACCOUNT_ID, DEFAULT_BOOK_ID};
use rstar_storage::timeutil::{billing_month_start_ms, next_billing_month_start_ms};

#[test]
fn keyboard_input_saves_expense_and_recalc_balance() {
    let conn = rstar_storage::open_memory().unwrap_or_else(|e| panic!("{e}"));
    seed_default_data(&conn).unwrap_or_else(|e| panic!("{e}"));

    // 模拟金额键盘输入 12.34
    let mut amount = rstar_android::amount::AmountInput::new();
    for k in [
        Key::Digit(1),
        Key::Digit(2),
        Key::Dot,
        Key::Digit(3),
        Key::Digit(4),
    ] {
        amount.push(k);
    }
    let amount_cents = amount.cents();
    assert_eq!(amount_cents, 1234);

    // 时间编辑器默认当前
    let editor = TimeEditor::new(now_utc_ms(), 0);
    let time_ms = editor.value_ms();

    // save_draft 同构：支出、from=0 手动、现金账户
    let detail = Detail {
        book_id: DEFAULT_BOOK_ID,
        detail_type: detail_type::EXPENSE,
        from_src: MANUAL,
        time_ms,
        amount_cents,
        currency_id: 0,
        currency_rate_x1000: 1000,
        account_id: Some(DEFAULT_ACCOUNT_ID),
        last_update_ms: now_utc_ms(),
        ..Default::default()
    };
    let id = DetailRepo::new(&conn)
        .insert(&detail)
        .unwrap_or_else(|e| panic!("{e}"));
    let saved = DetailRepo::new(&conn)
        .get(id)
        .unwrap_or_else(|e| panic!("{e}"));
    assert_eq!(saved.amount_cents, 1234);
    assert_eq!(saved.from_src, MANUAL);
    assert_eq!(saved.time_ms, time_ms);
    assert!(!saved.deleted);

    // 余额重算：现金 0 → -12.34
    let balance = AccountRepo::new(&conn)
        .recalc_balance(DEFAULT_ACCOUNT_ID)
        .unwrap_or_else(|e| panic!("{e}"));
    assert_eq!(balance, -1234);

    // 今日/本月汇总可见（timeutil 自然月窗口）
    let now = time_ms;
    let start = billing_month_start_ms(now, 1);
    let end = next_billing_month_start_ms(now, 1);
    let summary = DetailRepo::new(&conn)
        .month_summary(DEFAULT_BOOK_ID, start, end)
        .unwrap_or_else(|e| panic!("{e}"));
    assert_eq!(summary.expense_cents, 1234);
    assert_eq!(summary.income_cents, 0);
    assert_eq!(summary.transfer_cents, 0);
}

#[test]
fn keyboard_input_saves_transfer_and_moves_both_balances() {
    let conn = rstar_storage::open_memory().unwrap_or_else(|e| panic!("{e}"));
    seed_default_data(&conn).unwrap_or_else(|e| panic!("{e}"));

    // 第二个账户：工资卡
    let accounts = AccountRepo::new(&conn)
        .list_by_book(DEFAULT_BOOK_ID)
        .unwrap_or_else(|e| panic!("{e}"));
    let salary_id = {
        let mut a = accounts
            .first()
            .unwrap_or_else(|| panic!("种子账户缺失"))
            .clone();
        a.id = 0;
        a.name = "工资卡".into();
        a.kind = 1;
        AccountRepo::new(&conn)
            .insert(&a)
            .unwrap_or_else(|e| panic!("{e}"))
    };

    // 金额键盘输入 100
    let mut amount = rstar_android::amount::AmountInput::new();
    for k in [Key::Digit(1), Key::Digit(0), Key::Digit(0)] {
        amount.push(k);
    }
    assert_eq!(amount.cents(), 10_000);

    let detail = Detail {
        book_id: DEFAULT_BOOK_ID,
        detail_type: detail_type::TRANSFER,
        from_src: MANUAL,
        time_ms: now_utc_ms(),
        amount_cents: amount.cents(),
        currency_id: 0,
        currency_rate_x1000: 1000,
        account_id: Some(DEFAULT_ACCOUNT_ID),
        target_account_id: Some(salary_id),
        last_update_ms: now_utc_ms(),
        ..Default::default()
    };
    DetailRepo::new(&conn)
        .insert(&detail)
        .unwrap_or_else(|e| panic!("{e}"));

    let a_repo = AccountRepo::new(&conn);
    let cash = a_repo
        .recalc_balance(DEFAULT_ACCOUNT_ID)
        .unwrap_or_else(|e| panic!("{e}"));
    let salary = a_repo
        .recalc_balance(salary_id)
        .unwrap_or_else(|e| panic!("{e}"));
    assert_eq!(cash, -10_000, "转出账户减");
    assert_eq!(salary, 10_000, "转入账户加");

    // 转账不计收支，只进转出合计
    let now = now_utc_ms();
    let summary = DetailRepo::new(&conn)
        .month_summary(
            DEFAULT_BOOK_ID,
            billing_month_start_ms(now, 1),
            next_billing_month_start_ms(now, 1),
        )
        .unwrap_or_else(|e| panic!("{e}"));
    assert_eq!(summary.expense_cents, 0);
    assert_eq!(summary.transfer_cents, 10_000);

    // 转账草稿校验：缺对方账户应被存储层拒绝
    let bad = Detail {
        detail_type: detail_type::TRANSFER,
        account_id: Some(DEFAULT_ACCOUNT_ID),
        amount_cents: 1,
        ..Default::default()
    };
    assert!(
        DetailRepo::new(&conn).insert(&bad).is_err(),
        "转账缺对方账户应报 Invalid"
    );
}
