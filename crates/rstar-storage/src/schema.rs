//! SQLite schema：v1 全量建表 SQL。
//!
//! 按 `docs/research/app-data-model.md` §7 草案定稿：
//! - 金额列后缀 `_cents`（i64 分），时间列后缀 `_ms`（i64 毫秒 UTC）；
//! - 去掉原 App 的冗余显示字段与缓存汇总字段（实时 SQL 聚合，见 §4）；
//! - 布尔列统一 INTEGER 0/1，软删列统一 `deleted`。
//!
//! 命名保留原 App 概念：明细表用 `details`（原 DetailEntity）、一级分类用
//! `type_groups`（原 TypeEntity）、二级分类用 `categories`（原 ItemTypeEntity）。

/// v1 初始 schema：全部 CREATE TABLE + 索引。
pub const SCHEMA_SQL: &str = r#"
-- 账本（原 AccountBookEntity）
CREATE TABLE books (
    id          INTEGER PRIMARY KEY,
    name        TEXT    NOT NULL,
    icon        TEXT,
    currency_id INTEGER NOT NULL DEFAULT 0 REFERENCES currencies(id),
    month_start INTEGER NOT NULL DEFAULT 1,   -- 账单月起算日 1..31
    theme       INTEGER NOT NULL DEFAULT 0,
    sort        INTEGER NOT NULL DEFAULT 0,
    disabled    INTEGER NOT NULL DEFAULT 0,
    hidden      INTEGER NOT NULL DEFAULT 0,
    deleted     INTEGER NOT NULL DEFAULT 0
);

-- 币种（原 CurrencyEntity，id=0 固定为人民币 CNY，rate 为对人民币汇率×1000）
CREATE TABLE currencies (
    id         INTEGER PRIMARY KEY,
    code       TEXT    NOT NULL,
    name       TEXT    NOT NULL,
    rate_x1000 INTEGER NOT NULL DEFAULT 1000,
    use        INTEGER NOT NULL DEFAULT 1,
    auto       INTEGER NOT NULL DEFAULT 0,
    custom     INTEGER NOT NULL DEFAULT 0,
    sort       INTEGER NOT NULL DEFAULT 0,
    deleted    INTEGER NOT NULL DEFAULT 0
);

-- 一级分类（原 TypeEntity）
CREATE TABLE type_groups (
    id          INTEGER PRIMARY KEY,
    book_id     INTEGER NOT NULL REFERENCES books(id),
    detail_type INTEGER NOT NULL,            -- 0支出/1收入/2转账/3借贷/4系统
    icon        TEXT,
    name        TEXT    NOT NULL,
    color       TEXT,
    sort        INTEGER NOT NULL DEFAULT 0,
    deleted     INTEGER NOT NULL DEFAULT 0
);

-- 二级分类（原 ItemTypeEntity）
CREATE TABLE categories (
    id          INTEGER PRIMARY KEY,
    book_id     INTEGER NOT NULL REFERENCES books(id),
    detail_type INTEGER NOT NULL,
    group_id    INTEGER NOT NULL REFERENCES type_groups(id),
    icon        TEXT,
    name        TEXT    NOT NULL,
    color       TEXT,
    sort        INTEGER NOT NULL DEFAULT 0,
    common_sort INTEGER NOT NULL DEFAULT 0,  -- 常用排序（原 commonlyOrder）
    use_count   INTEGER NOT NULL DEFAULT 0,
    deleted     INTEGER NOT NULL DEFAULT 0
);

-- 账户（原 AccountEntity；余额为缓存，可由 AccountRepo::recalc_balance 实时重算）
CREATE TABLE accounts (
    id             INTEGER PRIMARY KEY,
    book_id        INTEGER NOT NULL REFERENCES books(id),
    books_json     TEXT,                     -- 多账本归属（原 books List<Long>）
    type           INTEGER NOT NULL DEFAULT 0, -- 0现金/1储蓄卡/2信用卡/3净资产/4投资/5储值卡/6虚拟/7借款负债
    name           TEXT    NOT NULL,
    icon           TEXT,
    icon_res       TEXT,
    currency_id    INTEGER NOT NULL DEFAULT 0,
    balance_cents  INTEGER NOT NULL DEFAULT 0,
    limit_cents    INTEGER,                 -- 信用卡额度
    max_limit_cents INTEGER,
    billing_date   INTEGER,                 -- 信用卡账单日 1..31
    repay_date     INTEGER,                 -- 信用卡还款日 1..31
    repay_day_type INTEGER,                 -- 0固定日/1延后
    include_in_net INTEGER NOT NULL DEFAULT 1, -- 计入净资产（原 isInclude）
    hide_type      INTEGER NOT NULL DEFAULT 0,
    delete_state   INTEGER NOT NULL DEFAULT 0, -- 0正常/1已删/2删除不显示
    card_num       TEXT,
    other_info     TEXT,
    remark         TEXT,
    sort           INTEGER NOT NULL DEFAULT 0,
    expire_date    INTEGER,                 -- 卡有效期，毫秒
    recent_used_at INTEGER,                 -- 最近使用时间，毫秒
    deleted        INTEGER NOT NULL DEFAULT 0
);

-- 明细/账单（原 DetailEntity，去掉 amountDisplay 等冗余显示字段）
CREATE TABLE details (
    id                    INTEGER PRIMARY KEY,
    book_id               INTEGER NOT NULL REFERENCES books(id),
    detail_type           INTEGER NOT NULL,  -- 见 rstar_core::detail_type
    from_src              INTEGER NOT NULL DEFAULT 0, -- 0手动/1语音/2自动/3周期/4导入/5退款系统行/6小星导入
    time_ms               INTEGER NOT NULL,  -- 发生时间（毫秒 UTC）
    amount_cents          INTEGER NOT NULL,  -- 基准币种金额（分）
    currency_id           INTEGER NOT NULL DEFAULT 0,
    currency_amount_cents INTEGER,           -- 原币种金额（多币种时）
    currency_rate_x1000   INTEGER NOT NULL DEFAULT 1000,
    group_id              INTEGER REFERENCES type_groups(id),
    category_id           INTEGER REFERENCES categories(id),
    account_id            INTEGER REFERENCES accounts(id),
    target_account_id     INTEGER REFERENCES accounts(id), -- 转账对方账户
    shop_id               INTEGER REFERENCES shops(id),
    shop_name             TEXT,
    remark                TEXT,
    img_json              TEXT,
    member_amount_json    TEXT,
    refund_account_id     INTEGER,
    refund_amount_cents   INTEGER,
    bx_state              INTEGER NOT NULL DEFAULT 0, -- 报销状态 0无/1等待/2完成
    is_reimburse          INTEGER NOT NULL DEFAULT 0,
    not_include           INTEGER NOT NULL DEFAULT 0, -- 不计入收支（原 isNotInclude）
    is_pre                INTEGER NOT NULL DEFAULT 0,
    installment           INTEGER,           -- 期数
    cycle_id              INTEGER,           -- 来源周期账单
    borrow_date           INTEGER,           -- 借款日（毫秒）
    last_update_ms        INTEGER NOT NULL DEFAULT 0,
    deleted               INTEGER NOT NULL DEFAULT 0
);

-- 明细↔标签（原 ToMany tags）
CREATE TABLE detail_tags (
    detail_id INTEGER NOT NULL REFERENCES details(id) ON DELETE CASCADE,
    tag_id    INTEGER NOT NULL REFERENCES tags(id)    ON DELETE CASCADE,
    PRIMARY KEY (detail_id, tag_id)
);

-- 明细↔成员分摊（原 ToMany members + memberAmount）
CREATE TABLE detail_members (
    detail_id   INTEGER NOT NULL REFERENCES details(id)  ON DELETE CASCADE,
    member_id   INTEGER NOT NULL REFERENCES members(id)  ON DELETE CASCADE,
    amount_cents INTEGER NOT NULL DEFAULT 0,
    is_custom   INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (detail_id, member_id)
);

-- 标签（原 TagEntity/TagGroupEntity）
CREATE TABLE tag_groups (
    id      INTEGER PRIMARY KEY,
    book_id INTEGER NOT NULL REFERENCES books(id),
    name    TEXT    NOT NULL,
    deleted INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE tags (
    id       INTEGER PRIMARY KEY,
    book_id  INTEGER NOT NULL REFERENCES books(id),
    group_id INTEGER REFERENCES tag_groups(id),
    name     TEXT    NOT NULL,
    sort     INTEGER NOT NULL DEFAULT 0,
    deleted  INTEGER NOT NULL DEFAULT 0
);

-- 商家（原 ShopEntity/ShopGroupEntity）
CREATE TABLE shop_groups (
    id      INTEGER PRIMARY KEY,
    book_id INTEGER NOT NULL REFERENCES books(id),
    name    TEXT    NOT NULL,
    deleted INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE shops (
    id       INTEGER PRIMARY KEY,
    book_id  INTEGER NOT NULL REFERENCES books(id),
    group_id INTEGER REFERENCES shop_groups(id),
    name     TEXT    NOT NULL,
    sort     INTEGER NOT NULL DEFAULT 0,
    deleted  INTEGER NOT NULL DEFAULT 0
);

-- 成员（原 MemberEntity）
CREATE TABLE members (
    id         INTEGER PRIMARY KEY,
    book_id    INTEGER NOT NULL REFERENCES books(id),
    name       TEXT    NOT NULL,
    is_default INTEGER NOT NULL DEFAULT 0,
    deleted    INTEGER NOT NULL DEFAULT 0
);

-- 周期账单（原 CycleEntity；金额为每期基准值，变额清单存 data_json）
CREATE TABLE cycles (
    id                  INTEGER PRIMARY KEY,
    book_id             INTEGER NOT NULL REFERENCES books(id),
    account_id          INTEGER REFERENCES accounts(id),
    amount_cents        INTEGER NOT NULL DEFAULT 0,
    data_json           TEXT,
    cycle_type          INTEGER NOT NULL DEFAULT 0,
    recent_type         INTEGER NOT NULL DEFAULT 0,
    start_ms            INTEGER,
    end_ms              INTEGER,
    next_create_ms      INTEGER,
    num                 INTEGER NOT NULL DEFAULT 0,
    detail_type         INTEGER NOT NULL DEFAULT 0,
    end_mode            INTEGER NOT NULL DEFAULT 0,
    execute_count       INTEGER NOT NULL DEFAULT 0,
    add_count           INTEGER NOT NULL DEFAULT 0,
    is_pause            INTEGER NOT NULL DEFAULT 0,
    disabled            INTEGER NOT NULL DEFAULT 0,
    error               INTEGER NOT NULL DEFAULT 0,
    error_msg           TEXT,
    not_include_sum_cents INTEGER NOT NULL DEFAULT 0,
    handle_fee_cents    INTEGER NOT NULL DEFAULT 0,
    handle_fee_type     INTEGER NOT NULL DEFAULT 0,
    sort                INTEGER NOT NULL DEFAULT 0,
    deleted             INTEGER NOT NULL DEFAULT 0
);

-- 模板账单（原 TemplateEntity；完整字段待后续工作包按需扩展，当前存明细快照 JSON）
CREATE TABLE templates (
    id          INTEGER PRIMARY KEY,
    book_id     INTEGER NOT NULL REFERENCES books(id),
    name        TEXT    NOT NULL,
    detail_json TEXT,
    sort        INTEGER NOT NULL DEFAULT 0,
    deleted     INTEGER NOT NULL DEFAULT 0
);

-- 预算分组（原 BudgetGroupEntity）
CREATE TABLE budget_groups (
    id      INTEGER PRIMARY KEY,
    book_id INTEGER NOT NULL REFERENCES books(id),
    name    TEXT    NOT NULL,
    sort    INTEGER NOT NULL DEFAULT 0,
    deleted INTEGER NOT NULL DEFAULT 0
);

-- 预算（原 BudgetEntity：某月总额/分类限额；date 为 "yyyy-MM" 文本，与原 App 一致）
CREATE TABLE budgets (
    id               INTEGER PRIMARY KEY,
    book_id          INTEGER NOT NULL REFERENCES books(id),
    month            TEXT    NOT NULL,       -- "yyyy-MM"
    type             INTEGER NOT NULL DEFAULT 0, -- 0总预算/1一级分类/2二级分类
    limit_cents      INTEGER NOT NULL DEFAULT 0,
    class_group_id   INTEGER REFERENCES type_groups(id),
    class_category_id INTEGER REFERENCES categories(id),
    sort             INTEGER NOT NULL DEFAULT 0,
    deleted          INTEGER NOT NULL DEFAULT 0
);

-- 预算项（原 BudgetItemEntity：周期性预算定义，含结转）
CREATE TABLE budget_items (
    id                  INTEGER PRIMARY KEY,
    book_id             INTEGER NOT NULL REFERENCES books(id),
    group_id            INTEGER REFERENCES budget_groups(id),
    name                TEXT    NOT NULL,
    icon                TEXT,
    amount_cents        INTEGER NOT NULL DEFAULT 0,
    detail_type         INTEGER NOT NULL DEFAULT 0,
    start_ms            INTEGER,
    end_ms              INTEGER,
    is_repeat           INTEGER NOT NULL DEFAULT 0,
    period_type         INTEGER NOT NULL DEFAULT 0, -- 原 type：0月/1年/2周/3日
    is_carry_over       INTEGER NOT NULL DEFAULT 0,
    next_carry_over_ms  INTEGER,
    carry_over_cents    INTEGER NOT NULL DEFAULT 0,
    transfer_valid_ms   INTEGER,
    show_home           INTEGER NOT NULL DEFAULT 1,
    is_default          INTEGER NOT NULL DEFAULT 0,
    deleted             INTEGER NOT NULL DEFAULT 0
);

-- 自动记账映射（合并原 Auto*MapEntity：kind 区分 account/type/shop/tag/member/book/remark）
CREATE TABLE auto_maps (
    id          INTEGER PRIMARY KEY,
    map_kind    TEXT    NOT NULL,
    app_package TEXT    NOT NULL DEFAULT '',  -- 空 = 全局
    text        TEXT    NOT NULL,
    target_id   INTEGER NOT NULL,
    updated_ms  INTEGER NOT NULL DEFAULT 0,
    UNIQUE (map_kind, app_package, text)
);

-- 全局配置（替代原 ConfigEntity + SharedPreferences）
CREATE TABLE configs (
    key   TEXT PRIMARY KEY,
    value TEXT NOT NULL
);

CREATE INDEX idx_type_groups_book    ON type_groups(book_id, detail_type, deleted);
CREATE INDEX idx_categories_book     ON categories(book_id, detail_type, deleted);
CREATE INDEX idx_categories_group    ON categories(group_id);
CREATE INDEX idx_accounts_book       ON accounts(book_id, deleted);
CREATE INDEX idx_details_book_time   ON details(book_id, time_ms);
CREATE INDEX idx_details_account     ON details(account_id);
CREATE INDEX idx_details_target      ON details(target_account_id);
CREATE INDEX idx_details_category    ON details(category_id);
CREATE INDEX idx_tags_group          ON tags(group_id);
CREATE INDEX idx_shops_group         ON shops(group_id);
CREATE INDEX idx_detail_tags_tag     ON detail_tags(tag_id);
CREATE INDEX idx_detail_members_member ON detail_members(member_id);
CREATE INDEX idx_cycles_book         ON cycles(book_id);
CREATE INDEX idx_budgets_book        ON budgets(book_id);
CREATE INDEX idx_budget_items_book   ON budget_items(book_id);
CREATE INDEX idx_automaps_lookup     ON auto_maps(map_kind, text);
"#;
