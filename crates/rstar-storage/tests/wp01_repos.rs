//! WP-01 仓储层集成测试：内存库覆盖增删改查、余额重算（转账/借贷/isNotInclude）、
//! 月度聚合与 monthStart 账单月归属。全部使用合成数据。

#![allow(clippy::unwrap_used)]

use rstar_core::detail_type;
use rstar_storage::repo::{
    Account, AccountRepo, AutoMapRepo, Book, BookRepo, BudgetRepo, CategoryRepo, CurrencyRepo,
    CycleRepo, Detail, DetailRepo, MemberRepo, ShopRepo, TagRepo,
};
use rstar_storage::{open_memory, seed, timeutil};
use rusqlite::Connection;

/// 内存库 + v1 schema + 建账种子（合成数据）。
fn seeded() -> Connection {
    let conn = open_memory().unwrap();
    seed::seed_default_data(&conn).unwrap();
    conn
}

/// 2026 年某月某日 UTC 午时的毫秒值。
fn ms2026(m: u32, d: u32) -> i64 {
    timeutil::days_from_civil(2026, m, d) * timeutil::DAY_MS + 12 * 3_600_000
}

#[test]
fn book_crud_and_soft_delete() {
    let conn = seeded();
    let repo = BookRepo::new(&conn);
    let mut b = Book {
        name: "出差账本".into(),
        month_start: 25,
        ..Default::default()
    };
    let id = repo.insert(&b).unwrap();
    assert!(id > 1, "默认账本 id=1 已占");
    b.id = id;
    b.name = "旅行账本".into();
    repo.update(&b).unwrap();
    let got = repo.get(id).unwrap();
    assert_eq!(got.name, "旅行账本");
    assert_eq!(got.month_start, 25);
    assert_eq!(repo.list_all().unwrap().len(), 2);
    repo.soft_delete(id).unwrap();
    // get 不过滤软删（回收站仍需可读），列表过滤
    assert!(repo.get(id).unwrap().deleted);
    assert_eq!(repo.list_all().unwrap().len(), 1);
}

#[test]
fn currency_defaults_and_crud() {
    let conn = seeded();
    let repo = CurrencyRepo::new(&conn);
    let rmb = repo.get(seed::RMB_ID).unwrap();
    assert_eq!((rmb.code.as_str(), rmb.name.as_str()), ("CNY", "人民币"));
    assert_eq!(rmb.rate_x1000, 1000);
    let usd = rstar_storage::repo::Currency {
        code: "USD".into(),
        name: "美元".into(),
        rate_x1000: 725,
        enabled: true,
        ..Default::default()
    };
    let id = repo.insert(&usd).unwrap();
    assert_ne!(id, 0);
    let mut got = repo.get(id).unwrap();
    got.rate_x1000 = 730;
    repo.update(&got).unwrap();
    assert_eq!(repo.get(id).unwrap().rate_x1000, 730);
    assert_eq!(repo.list_all().unwrap().len(), 2);
    assert!(repo.soft_delete(seed::RMB_ID).is_err(), "人民币不可删");
    repo.soft_delete(id).unwrap();
    assert_eq!(repo.list_all().unwrap().len(), 1);
}

#[test]
fn category_list_and_find_by_name() {
    let conn = seeded();
    let repo = CategoryRepo::new(&conn);
    // 种子：支出 10 组、收入 1 组
    let expense_groups = repo
        .list_groups(seed::DEFAULT_BOOK_ID, detail_type::EXPENSE)
        .unwrap();
    assert_eq!(expense_groups.len(), 10);
    assert_eq!(expense_groups[0].name, "餐饮");
    // 餐饮下 16 个二级分类
    let foods = repo.list_categories_by_group(expense_groups[0].id).unwrap();
    assert_eq!(foods.len(), 16);
    // 借入可按名称命中（借贷语义识别依赖）
    let borrow_in = repo
        .find_category_by_name(seed::DEFAULT_BOOK_ID, seed::BORROW_IN)
        .unwrap()
        .unwrap();
    assert_eq!(borrow_in.detail_type, detail_type::BORROW);
    let g = repo.get_group(borrow_in.group_id).unwrap();
    assert_eq!(g.name, "借贷");
    assert!(repo
        .find_category_by_name(seed::DEFAULT_BOOK_ID, "不存在的分类")
        .unwrap()
        .is_none());
    // 全量统计
    let all = repo
        .list_categories_by_book(seed::DEFAULT_BOOK_ID, detail_type::EXPENSE)
        .unwrap();
    assert_eq!(all.len(), 136);
}

#[test]
fn category_group_soft_delete_cascades() {
    let conn = seeded();
    let repo = CategoryRepo::new(&conn);
    let gid = repo
        .insert_group(&rstar_storage::repo::CategoryGroup {
            book_id: 1,
            detail_type: detail_type::EXPENSE,
            name: "临时组".into(),
            ..Default::default()
        })
        .unwrap();
    let c1 = repo
        .insert_category(&rstar_storage::repo::Category {
            book_id: 1,
            detail_type: detail_type::EXPENSE,
            group_id: gid,
            name: "临时项".into(),
            ..Default::default()
        })
        .unwrap();
    repo.soft_delete_group(gid).unwrap();
    assert!(repo.get_group(gid).unwrap().deleted);
    assert!(repo.get_category(c1).unwrap().deleted, "级联软删");
}

#[test]
fn account_crud() {
    let conn = seeded();
    let repo = AccountRepo::new(&conn);
    let a = Account {
        book_id: 1,
        kind: 1,
        name: "工资卡".into(),
        ..Default::default()
    };
    let id = repo.insert(&a).unwrap();
    let mut got = repo.get(id).unwrap();
    assert_eq!(got.name, "工资卡");
    assert_eq!(got.kind, 1);
    got.remark = Some("主卡".into());
    repo.update(&got).unwrap();
    assert_eq!(repo.get(id).unwrap().remark.as_deref(), Some("主卡"));
    let list = repo.list_by_book(1).unwrap();
    assert_eq!(list.len(), 2, "种子现金 + 新账户");
    repo.soft_delete(id).unwrap();
    assert_eq!(repo.list_by_book(1).unwrap().len(), 1);
}

/// 构造一条明细。
fn make_detail(kind: i32, time_ms: i64, amount: i64, account: i64) -> Detail {
    Detail {
        book_id: 1,
        detail_type: kind,
        time_ms,
        amount_cents: amount,
        account_id: Some(account),
        ..Default::default()
    }
}

#[test]
fn balance_transfer_borrow_and_not_include() {
    let conn = seeded();
    let accounts = AccountRepo::new(&conn);
    let details = DetailRepo::new(&conn);
    let cats = CategoryRepo::new(&conn);
    let acct2 = accounts
        .insert(&Account {
            book_id: 1,
            name: "招行卡".into(),
            ..Default::default()
        })
        .unwrap();

    let cat = |name: &str| cats.find_category_by_name(1, name).unwrap().map(|c| c.id);

    let t = ms2026(1, 15);
    details
        .insert(&make_detail(detail_type::EXPENSE, t, 5_000, 1))
        .unwrap(); // 支出 -5000
    details
        .insert(&make_detail(detail_type::INCOME, t, 20_000, 1))
        .unwrap(); // 收入 +20000
    details
        .insert(&Detail {
            book_id: 1,
            detail_type: detail_type::TRANSFER,
            time_ms: t,
            amount_cents: 3_000,
            account_id: Some(1),
            target_account_id: Some(acct2),
            ..Default::default()
        })
        .unwrap(); // 转出 -3000（acct2 +3000）
    details
        .insert(&Detail {
            book_id: 1,
            detail_type: detail_type::BORROW,
            time_ms: t,
            amount_cents: 1_000,
            category_id: cat(seed::BORROW_IN),
            account_id: Some(1),
            ..Default::default()
        })
        .unwrap(); // 借入 +1000
    details
        .insert(&Detail {
            book_id: 1,
            detail_type: detail_type::BORROW,
            time_ms: t,
            amount_cents: 500,
            category_id: cat(seed::LEND_OUT),
            account_id: Some(1),
            ..Default::default()
        })
        .unwrap(); // 借出 -500
    details
        .insert(&Detail {
            book_id: 1,
            detail_type: detail_type::BORROW,
            time_ms: t,
            amount_cents: 200,
            category_id: cat(seed::COLLECT),
            account_id: Some(1),
            ..Default::default()
        })
        .unwrap(); // 收款 +200
    details
        .insert(&Detail {
            book_id: 1,
            detail_type: detail_type::BORROW,
            time_ms: t,
            amount_cents: 100,
            category_id: cat(seed::REPAY),
            account_id: Some(1),
            ..Default::default()
        })
        .unwrap(); // 还款 -100
    details
        .insert(&Detail {
            book_id: 1,
            detail_type: detail_type::SYSTEM,
            time_ms: t,
            amount_cents: 60_000,
            category_id: cat("余额变更"),
            account_id: Some(1),
            ..Default::default()
        })
        .unwrap(); // 余额变更 +60000
    let mut excl = make_detail(detail_type::EXPENSE, t, 999, 1);
    excl.not_include = true;
    details.insert(&excl).unwrap(); // isNotInclude → 不计入
    let deleted = make_detail(detail_type::EXPENSE, t, 777, 1);
    let deleted_id = details.insert(&deleted).unwrap();
    details.soft_delete(deleted_id).unwrap(); // 软删 → 不计入

    // S2（源 AccountEntity::f）：余额只排软删/未结算 pre，not_include 仍入账。
    // acct1: -5000 + 20000 - 3000 + 1000 - 500 + 200 - 100 + 60000 - 999 = 71601
    assert_eq!(accounts.recalc_balance(1).unwrap(), 71_601);
    assert_eq!(accounts.recalc_balance(acct2).unwrap(), 3_000, "转账双向");
    assert_eq!(accounts.get(1).unwrap().balance_cents, 71_601, "写回缓存");
}

#[test]
fn detail_transfer_requires_target() {
    let conn = seeded();
    let details = DetailRepo::new(&conn);
    let bad = make_detail(detail_type::TRANSFER, ms2026(1, 1), 100, 1);
    assert!(matches!(
        details.insert(&bad),
        Err(rstar_storage::StorageError::Invalid(_))
    ));
    let mut negative = make_detail(detail_type::EXPENSE, ms2026(1, 1), -1, 1);
    negative.amount_cents = -1;
    assert!(details.insert(&negative).is_err(), "金额为负应拒绝");
}

#[test]
fn detail_crud_and_range_list() {
    let conn = seeded();
    let details = DetailRepo::new(&conn);
    let mut d = make_detail(detail_type::EXPENSE, ms2026(1, 15), 1_250, 1);
    d.remark = Some("午饭".into());
    let id = details.insert(&d).unwrap();
    let mut got = details.get(id).unwrap();
    assert_eq!(got.remark.as_deref(), Some("午饭"));
    got.amount_cents = 1_500;
    details.update(&got).unwrap();
    assert_eq!(details.get(id).unwrap().amount_cents, 1_500);

    let in_range = details
        .list_by_range(1, ms2026(1, 1) - 1, ms2026(2, 1))
        .unwrap();
    assert_eq!(in_range.len(), 1);
    let out_range = details
        .list_by_range(1, ms2026(2, 1), ms2026(3, 1))
        .unwrap();
    assert!(out_range.is_empty());
    details.soft_delete(id).unwrap();
    assert!(details.get(id).unwrap().deleted);
    assert!(details.list_by_range(1, 0, i64::MAX).unwrap().is_empty());
}

#[test]
fn month_summary_natural_month() {
    let conn = seeded();
    let details = DetailRepo::new(&conn);
    let accounts = AccountRepo::new(&conn);
    let a2 = accounts
        .insert(&Account {
            book_id: 1,
            name: "投账户".into(),
            ..Default::default()
        })
        .unwrap();
    details
        .insert(&make_detail(detail_type::INCOME, ms2026(1, 15), 3_000, 1))
        .unwrap();
    details
        .insert(&make_detail(
            detail_type::EXPENSE,
            ms2026(1, 31) + 11 * 3_600_000, // 1/31 23:00（ms2026 含 12 时基）
            500,
            1,
        ))
        .unwrap();
    // 2 月 1 日 12:00（跨月边界：属 2 月）
    details
        .insert(&make_detail(detail_type::EXPENSE, ms2026(2, 1), 700, 1))
        .unwrap();
    let mut excl = make_detail(detail_type::EXPENSE, ms2026(1, 20), 9_999, 1);
    excl.not_include = true;
    details.insert(&excl).unwrap();
    details
        .insert(&Detail {
            book_id: 1,
            detail_type: detail_type::TRANSFER,
            time_ms: ms2026(1, 10),
            amount_cents: 400,
            account_id: Some(1),
            target_account_id: Some(a2),
            ..Default::default()
        })
        .unwrap();

    let jan_start = timeutil::days_from_civil(2026, 1, 1) * timeutil::DAY_MS;
    let feb_start = timeutil::days_from_civil(2026, 2, 1) * timeutil::DAY_MS;
    let jan = details.month_summary(1, jan_start, feb_start).unwrap();
    assert_eq!(jan.income_cents, 3_000);
    assert_eq!(
        jan.expense_cents, 500,
        "1/31 23:00 属 1 月，not_include 已滤"
    );
    assert_eq!(jan.transfer_cents, 400);
    let feb = details
        .month_summary(1, feb_start, feb_start + 29 * timeutil::DAY_MS)
        .unwrap();
    assert_eq!(feb.expense_cents, 700);
    assert_eq!(feb.income_cents, 0);
}

#[test]
fn month_summary_with_month_start_25() {
    let conn = seeded();
    let books = BookRepo::new(&conn);
    let details = DetailRepo::new(&conn);
    let book2 = books
        .insert(&Book {
            name: "老板本".into(),
            month_start: 25,
            ..Default::default()
        })
        .unwrap();

    // 1 月 20 日 < month_start(25) → 属上个账单月（2025-12-25 起）
    let mut d1 = make_detail(detail_type::EXPENSE, ms2026(1, 20), 800, 1);
    d1.book_id = book2;
    details.insert(&d1).unwrap();
    // 1 月 31 日 >= 25 → 属 2026-01-25 起的账单月
    let mut d2 = make_detail(detail_type::EXPENSE, ms2026(1, 31), 300, 1);
    d2.book_id = book2;
    details.insert(&d2).unwrap();

    let w1 = (
        timeutil::days_from_civil(2025, 12, 25) * timeutil::DAY_MS,
        timeutil::days_from_civil(2026, 1, 25) * timeutil::DAY_MS,
    );
    let w2 = (
        timeutil::days_from_civil(2026, 1, 25) * timeutil::DAY_MS,
        timeutil::days_from_civil(2026, 2, 25) * timeutil::DAY_MS,
    );
    let prev = details.month_summary(book2, w1.0, w1.1).unwrap();
    assert_eq!(prev.expense_cents, 800);
    let cur = details.month_summary(book2, w2.0, w2.1).unwrap();
    assert_eq!(cur.expense_cents, 300);
    // 区间查询同样按窗口过滤
    assert_eq!(details.list_by_range(book2, w1.0, w1.1).unwrap().len(), 1);
    assert_eq!(details.list_by_range(book2, w2.0, w2.1).unwrap().len(), 1);
}

#[test]
fn tag_link_and_list() {
    let conn = seeded();
    let tags = TagRepo::new(&conn);
    let details = DetailRepo::new(&conn);
    let tag_id = tags
        .insert(&rstar_storage::repo::Tag {
            book_id: 1,
            name: "出差".into(),
            ..Default::default()
        })
        .unwrap();
    let d = details
        .insert(&make_detail(detail_type::EXPENSE, ms2026(1, 15), 100, 1))
        .unwrap();
    tags.link_detail(d, tag_id).unwrap();
    tags.link_detail(d, tag_id).unwrap(); // 幂等
    let linked = tags.list_for_detail(d).unwrap();
    assert_eq!(linked.len(), 1);
    assert_eq!(linked[0].name, "出差");
    tags.unlink_detail(d, tag_id).unwrap();
    assert!(tags.list_for_detail(d).unwrap().is_empty());
}

#[test]
fn shop_crud_and_find_by_name() {
    let conn = seeded();
    let shops = ShopRepo::new(&conn);
    let id = shops
        .insert(&rstar_storage::repo::Shop {
            book_id: 1,
            name: "测试超市".into(),
            ..Default::default()
        })
        .unwrap();
    let found = shops.find_by_name(1, "测试超市").unwrap().unwrap();
    assert_eq!(found.id, id);
    assert!(shops.find_by_name(1, "不存在").unwrap().is_none());
    let mut got = shops.get(id).unwrap();
    got.name = "测试商城".into();
    shops.update(&got).unwrap();
    assert_eq!(shops.get(id).unwrap().name, "测试商城");
    shops.soft_delete(id).unwrap();
    assert!(shops.find_by_name(1, "测试商城").unwrap().is_none());
}

#[test]
fn member_list_and_detail_shares() {
    let conn = seeded();
    let members = MemberRepo::new(&conn);
    let details = DetailRepo::new(&conn);
    let all = members.list_by_book(1).unwrap();
    assert_eq!(all.len(), 6, "种子成员：自己/孩子/父母/亲戚/朋友/家庭公共");
    assert!(all[0].is_default && all[0].name == "自己");

    let d = details
        .insert(&make_detail(detail_type::EXPENSE, ms2026(1, 15), 9_000, 1))
        .unwrap();
    members
        .set_detail_shares(
            d,
            &[
                rstar_storage::repo::DetailMemberShare {
                    detail_id: d,
                    member_id: all[0].id,
                    amount_cents: 6_000,
                    is_custom: true,
                },
                rstar_storage::repo::DetailMemberShare {
                    detail_id: d,
                    member_id: all[1].id,
                    amount_cents: 3_000,
                    is_custom: false,
                },
            ],
        )
        .unwrap();
    let shares = members.list_detail_shares(d).unwrap();
    assert_eq!(shares.len(), 2);
    assert_eq!(shares[0].amount_cents, 6_000);
    assert!(shares[0].is_custom);
    // 覆盖式写入
    members
        .set_detail_shares(
            d,
            &[rstar_storage::repo::DetailMemberShare {
                detail_id: d,
                member_id: all[2].id,
                amount_cents: 9_000,
                is_custom: false,
            }],
        )
        .unwrap();
    assert_eq!(members.list_detail_shares(d).unwrap().len(), 1);
}

#[test]
fn cycle_crud() {
    let conn = seeded();
    let repo = CycleRepo::new(&conn);
    let c = rstar_storage::repo::Cycle {
        book_id: 1,
        account_id: Some(1),
        amount_cents: 2_000,
        cycle_type: 1,
        start_ms: Some(ms2026(2, 1)),
        detail_type: detail_type::EXPENSE,
        ..Default::default()
    };
    let id = repo.insert(&c).unwrap();
    let mut got = repo.get(id).unwrap();
    assert_eq!(got.amount_cents, 2_000);
    got.is_pause = true;
    repo.update(&got).unwrap();
    assert!(repo.get(id).unwrap().is_pause);
    assert_eq!(repo.list_by_book(1).unwrap().len(), 1);
    repo.soft_delete(id).unwrap();
    assert!(repo.list_by_book(1).unwrap().is_empty());
}

#[test]
fn budget_group_month_and_item_crud() {
    let conn = seeded();
    let repo = BudgetRepo::new(&conn);
    let gid = repo
        .insert_group(&rstar_storage::repo::BudgetGroup {
            book_id: 1,
            name: "默认".into(),
            ..Default::default()
        })
        .unwrap();
    let bid = repo
        .insert_budget(&rstar_storage::repo::Budget {
            book_id: 1,
            month: "2026-01".into(),
            kind: 0,
            limit_cents: 500_000,
            ..Default::default()
        })
        .unwrap();
    let iid = repo
        .insert_item(&rstar_storage::repo::BudgetItem {
            book_id: 1,
            group_id: Some(gid),
            name: "月度餐饮预算".into(),
            amount_cents: 100_000,
            is_repeat: true,
            period_type: 0,
            ..Default::default()
        })
        .unwrap();
    let mut got = repo.get_budget(bid).unwrap();
    got.limit_cents = 600_000;
    repo.update_budget(&got).unwrap();
    assert_eq!(repo.get_budget(bid).unwrap().limit_cents, 600_000);
    let mut item = repo.get_item(iid).unwrap();
    item.amount_cents = 120_000;
    repo.update_item(&item).unwrap();
    assert_eq!(repo.get_item(iid).unwrap().amount_cents, 120_000);
    assert_eq!(repo.get_group(gid).unwrap().name, "默认");
    let jan = repo.list_budgets_by_month(1, "2026-01").unwrap();
    assert_eq!(jan.len(), 1);
    assert!(repo.list_budgets_by_month(1, "2026-02").unwrap().is_empty());
    repo.soft_delete_budget(bid).unwrap();
    assert!(repo.list_budgets_by_month(1, "2026-01").unwrap().is_empty());
    repo.soft_delete_group(gid).unwrap();
    repo.soft_delete_item(iid).unwrap();
}

#[test]
fn automap_upsert_and_find() {
    let conn = seeded();
    let repo = AutoMapRepo::new(&conn);
    let t = ms2026(1, 1);
    let id = repo
        .upsert(
            rstar_storage::repo::automap::kind::ACCOUNT,
            "com.tencent.mm",
            "零钱通",
            7,
            t,
        )
        .unwrap();
    // 先插一条不同 kind 的行，把 last_insert_rowid 刷成新行；旧实现（用
    // last_insert_rowid 返回）在下面的 UPDATE 分支会误报这一行的 id。
    let other = repo
        .upsert(
            rstar_storage::repo::automap::kind::CATEGORY,
            "com.tencent.mm",
            "餐饮",
            5,
            t,
        )
        .unwrap();
    assert_ne!(other, id);
    let id2 = repo
        .upsert(
            rstar_storage::repo::automap::kind::ACCOUNT,
            "com.tencent.mm",
            "零钱通",
            9,
            t,
        )
        .unwrap();
    assert_eq!(id2, id, "更新分支应返回原映射 id，不是上一条 INSERT 的 id");
    let found = repo
        .find(
            rstar_storage::repo::automap::kind::ACCOUNT,
            "com.tencent.mm",
            "零钱通",
        )
        .unwrap();
    assert_eq!(found, Some(9), "同文本覆盖旧映射");
    assert_eq!(
        repo.list_by_kind(rstar_storage::repo::automap::kind::ACCOUNT)
            .unwrap()
            .len(),
        1
    );
    let got = repo.get(id).unwrap();
    assert_eq!(got.target_id, 9);
    assert_eq!(got.app_package, "com.tencent.mm");
    assert!(repo
        .find(
            rstar_storage::repo::automap::kind::ACCOUNT,
            "com.alipay",
            "零钱通"
        )
        .unwrap()
        .is_none());
    repo.delete(
        rstar_storage::repo::automap::kind::ACCOUNT,
        "com.tencent.mm",
        "零钱通",
    )
    .unwrap();
    assert!(repo
        .find(
            rstar_storage::repo::automap::kind::ACCOUNT,
            "com.tencent.mm",
            "零钱通"
        )
        .unwrap()
        .is_none());
}

#[test]
fn file_db_roundtrip_and_version() {
    let dir = std::env::temp_dir().join(format!(
        "rstar_wp01_test_{}",
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("ledger.db");

    {
        let conn = rstar_storage::open(&path).unwrap();
        assert_eq!(
            rstar_storage::migrate::current_version(&conn).unwrap(),
            rstar_storage::migrate::SCHEMA_VERSION
        );
        seed::seed_default_data(&conn).unwrap();
        let details = DetailRepo::new(&conn);
        details
            .insert(&make_detail(detail_type::EXPENSE, ms2026(1, 15), 1_005, 1))
            .unwrap();
    }
    // 重新打开：版本与数据持久
    let conn = rstar_storage::open(&path).unwrap();
    assert_eq!(
        rstar_storage::migrate::current_version(&conn).unwrap(),
        rstar_storage::migrate::SCHEMA_VERSION
    );
    let details = DetailRepo::new(&conn);
    assert_eq!(
        details
            .month_summary(1, ms2026(1, 1), ms2026(2, 1))
            .unwrap()
            .expense_cents,
        1_005
    );
    assert!(
        rstar_storage::seed::seed_default_data(&conn).is_ok(),
        "种子幂等"
    );
    drop(conn); // Windows 上必须先关闭句柄才能删临时目录
    std::fs::remove_dir_all(&dir).unwrap();
}
