//! 用户可见文案集中表（AGENTS.md『数据与账务』：文案集中）。
//!
//! WP-05 起逐步把各页面文案收进本模块：`&'static str` 常量表，
//! 中英双语，运行时按 [`Lang`] 分派（跟随系统 locale，由平台入口探测后传入）。

/// 语言。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Lang {
    /// 中文（默认：目标用户与原 App 均为中文）。
    #[default]
    Zh,
    /// 英文。
    En,
}

impl Lang {
    /// 从 BCP-47 语言标记分派（"zh*" → 中文，其它 → 英文）。
    ///
    /// 空串/未知标记按默认（中文）处理。
    pub fn from_tag(tag: &str) -> Self {
        let t = tag.trim();
        if t.is_empty() {
            return Self::default();
        }
        if t.to_ascii_lowercase().starts_with("zh") {
            Self::Zh
        } else {
            Self::En
        }
    }
}

/// 提示消息（跨页面复用的错误/确认文案）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Msg {
    /// 请输入金额
    EnterAmount,
    /// 请选择账户
    SelectAccount,
    /// 请选择转入账户
    SelectTargetAccount,
    /// 转出与转入账户相同
    SameAccounts,
    /// 金额超过可输入上限
    AmountTooLong,
    /// 保存失败
    SaveFailed,
    /// 删除失败
    DeleteFailed,
    /// 请输入名称（WP-07 管理页表单校验）
    EnterName,
    /// 金额格式不正确（WP-10b 预算/周期表单金额文本校验）
    InvalidAmount,
    /// 请选择分类（WP-10c 借贷档：方向映射依赖二级分类名）
    SelectCategory,
}

impl Msg {
    /// 按 [`Lang`] 取文案。
    pub fn tr(self, lang: Lang) -> &'static str {
        let s = strings(lang);
        match self {
            Msg::EnterAmount => s.enter_amount,
            Msg::SelectAccount => s.select_account,
            Msg::SelectTargetAccount => s.select_target_account,
            Msg::SameAccounts => s.same_accounts,
            Msg::AmountTooLong => s.amount_too_long,
            Msg::SaveFailed => s.save_failed,
            Msg::DeleteFailed => s.delete_failed,
            Msg::EnterName => s.enter_name,
            Msg::InvalidAmount => s.invalid_amount,
            Msg::SelectCategory => s.select_category,
        }
    }
}

/// 全部用户可见文案（编译期保证中英字段齐全）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Strings {
    // ---- 通用 ----
    /// 保存
    pub save: &'static str,
    /// 返回
    pub back: &'static str,
    /// 记一笔
    pub new_entry: &'static str,
    /// 明细
    pub details: &'static str,
    /// 元（金额单位）
    pub yuan: &'static str,
    // ---- 类型 Tab ----
    /// 支出
    pub expense: &'static str,
    /// 收入
    pub income: &'static str,
    /// 转账
    pub transfer: &'static str,
    // ---- 记账页字段 ----
    /// 金额
    pub amount: &'static str,
    /// 分类
    pub category: &'static str,
    /// 账户
    pub account: &'static str,
    /// 转入账户
    pub to_account: &'static str,
    /// 时间
    pub time: &'static str,
    /// 备注
    pub remark: &'static str,
    /// 备注占位（输入框空时）
    pub remark_hint: &'static str,
    /// 重置为当前时间
    pub reset_time: &'static str,
    /// 未分类（转账等无分类场景）
    pub uncategorized: &'static str,
    // ---- 日期字段 ----
    /// 年
    pub year: &'static str,
    /// 月
    pub month: &'static str,
    /// 日
    pub day: &'static str,
    /// 时
    pub hour: &'static str,
    /// 分
    pub minute: &'static str,
    // ---- 首页 ----
    /// 今日支出
    pub today_expense: &'static str,
    /// 今日收入
    pub today_income: &'static str,
    /// 本月支出
    pub month_expense: &'static str,
    /// 本月收入
    pub month_income: &'static str,
    /// 本月转账
    pub month_transfer: &'static str,
    /// 暂无明细
    pub no_details: &'static str,
    // ---- 键盘 ----
    /// 正负/收支切换键
    pub key_sign: &'static str,
    /// 退格键
    pub key_backspace: &'static str,
    // ---- 错误提示（由 [`Msg::tr`] 取用）----
    /// 请输入金额
    pub enter_amount: &'static str,
    /// 请选择账户
    pub select_account: &'static str,
    /// 请选择转入账户
    pub select_target_account: &'static str,
    /// 转出与转入账户相同
    pub same_accounts: &'static str,
    /// 金额超过可输入上限
    pub amount_too_long: &'static str,
    /// 保存失败
    pub save_failed: &'static str,
    /// 借贷（明细列表类型标签）
    pub type_borrow: &'static str,
    /// 系统（明细列表类型标签）
    pub type_system: &'static str,
    // ---- 明细列表（WP-06）----
    /// 删除（行内按钮）
    pub delete: &'static str,
    /// 确认删除（两击确认的第二击文案）
    pub confirm_delete: &'static str,
    /// 删除失败
    pub delete_failed: &'static str,
    /// 周一
    pub weekday_1: &'static str,
    /// 周二
    pub weekday_2: &'static str,
    /// 周三
    pub weekday_3: &'static str,
    /// 周四
    pub weekday_4: &'static str,
    /// 周五
    pub weekday_5: &'static str,
    /// 周六
    pub weekday_6: &'static str,
    /// 周日
    pub weekday_7: &'static str,
    // ---- 管理页（WP-07）----
    /// 账户（管理页标题 / 首页入口）
    pub accounts: &'static str,
    /// 分类（管理页标题 / 首页入口）
    pub categories: &'static str,
    /// 账本（管理页标题 / 首页入口）
    pub books: &'static str,
    /// 净资产（账户页合计行）
    pub net_assets: &'static str,
    /// 新建账户
    pub new_account: &'static str,
    /// 编辑账户
    pub edit_account: &'static str,
    /// 编辑（通用行内按钮）
    pub edit: &'static str,
    /// 取消（通用表单按钮）
    pub cancel: &'static str,
    /// 名称（表单字段）
    pub name: &'static str,
    /// 名称占位（输入框空时）
    pub name_hint: &'static str,
    /// 列表为空占位
    pub empty_list: &'static str,
    /// 账户类型
    pub account_kind: &'static str,
    /// 现金（账户类型 0）
    pub kind_cash: &'static str,
    /// 储蓄卡（账户类型 1）
    pub kind_bank_card: &'static str,
    /// 信用卡（账户类型 2）
    pub kind_credit_card: &'static str,
    /// 净资产账户（账户类型 3）
    pub kind_net_asset: &'static str,
    /// 投资（账户类型 4）
    pub kind_investment: &'static str,
    /// 储值卡（账户类型 5）
    pub kind_stored_value: &'static str,
    /// 虚拟账户（账户类型 6）
    pub kind_virtual: &'static str,
    /// 借款负债（账户类型 7）
    pub kind_debt: &'static str,
    /// 初始余额（新建账户表单）
    pub initial_balance: &'static str,
    /// 信用额度（信用卡专属字段）
    pub credit_limit: &'static str,
    /// 计入净资产（账户表单开关）
    pub include_in_net: &'static str,
    /// 余额由明细驱动（编辑账户时余额不可改的说明）
    pub balance_by_details: &'static str,
    /// 新建一级分类
    pub new_group: &'static str,
    /// 新建二级分类
    pub new_category: &'static str,
    /// 上移（分类排序）
    pub move_up: &'static str,
    /// 下移（分类排序）
    pub move_down: &'static str,
    /// 当前（账本列表当前账本标记）
    pub current_book: &'static str,
    /// 新建账本
    pub new_book: &'static str,
    /// 月起算日（账本编辑字段）
    pub month_start_day: &'static str,
    /// 币种（账本字段 / 币种列表标题）
    pub currency: &'static str,
    /// 当前账本不可删除
    pub cannot_delete_current: &'static str,
    /// 汇率（对人民币 ×1000 的整数）
    pub rate: &'static str,
    /// 改汇率（币种行内按钮）
    pub edit_rate: &'static str,
    /// 请输入名称（表单校验错误）
    pub enter_name: &'static str,
    // ---- 统计图表（WP-08）----
    /// 图表（页面标题 / 首页入口）
    pub charts: &'static str,
    /// 月（图表档位 Tab）
    pub chart_month_tab: &'static str,
    /// 年（图表档位 Tab）
    pub chart_year_tab: &'static str,
    /// 支出分类占比
    pub expense_category_ratio: &'static str,
    /// 支出趋势
    pub expense_trend: &'static str,
    /// 其它（分类占比 Top8 之外合并项）
    pub category_other: &'static str,
    /// 暂无数据（图表空态）
    pub no_chart_data: &'static str,
    // ---- 自动记账通知（WP-10a：自 auto.rs 常量迁入）----
    /// 自动记账（通知标题 / 通知渠道显示名）
    pub auto_notice_title: &'static str,
    /// 该账单已添加（入库成功通知正文前缀）
    pub auto_notice_added: &'static str,
    /// 转账目标账户未识别，已跳过（跳过通知正文）
    pub auto_notice_skip_transfer: &'static str,
    /// 自动记账：请确认账户（账户按名匹配失败时追加到明细备注）
    pub auto_remark_confirm_account: &'static str,
    /// 自动记账：同额短窗口提示（可能被商户页与支付页各记一次）
    pub auto_remark_same_amount: &'static str,
    /// 存入草稿（悬浮窗按钮 / 草稿箱）
    pub save_draft: &'static str,
    /// 已存入草稿（悬浮窗提示/通知）
    pub auto_draft_saved: &'static str,
    /// 草稿箱（页面/分组标题）
    pub auto_draft_box: &'static str,
    /// 待确认草稿数（草稿箱摘要）
    pub auto_draft_pending: &'static str,
    /// 悬浮窗分类区提示：请选择分类
    pub auto_panel_choose_category: &'static str,
    /// 悬浮窗：更多分类（打开全部分类选择）
    pub auto_panel_more: &'static str,
    /// 悬浮窗：搜索分类（选择弹窗输入框提示）
    pub auto_panel_search: &'static str,
    /// 悬浮窗：全部分类（选择弹窗标题）
    pub auto_panel_all: &'static str,
    /// 悬浮窗：金额无效
    pub auto_invalid_amount: &'static str,
    /// 悬浮窗：保存失败
    pub auto_save_failed: &'static str,
    /// OCR 草稿确认：目标账本或主币已变更，未入账，草稿保留
    pub ocr_confirm_book_currency_mismatch: &'static str,
    /// OCR 草稿确认：草稿币种/账本侧键缺失或非法，未入账，草稿保留
    pub ocr_confirm_currency_unavailable: &'static str,
    /// 快速记账悬浮窗标题（通知常驻栏「+」，ADR-0066）
    pub quick_panel_title: &'static str,
    /// 快速记账悬浮窗分类区提示：分类可选
    pub quick_panel_choose_category: &'static str,
    /// 悬浮窗照片区标签
    pub auto_panel_photos: &'static str,
    /// 悬浮窗添加照片按钮
    pub auto_panel_photo_add: &'static str,
    /// 面板照片来源：拍照
    pub auto_panel_photo_camera: &'static str,
    /// 面板照片来源：从相册选择
    pub auto_panel_photo_gallery: &'static str,
    /// 悬浮窗删除照片按钮
    pub auto_panel_photo_delete: &'static str,
    /// 悬浮窗照片数达上限提示
    pub auto_panel_photo_limit: &'static str,
    /// 无法打开相机或相册
    pub auto_panel_photo_unavailable: &'static str,
    /// 照片为空或无法读取
    pub auto_panel_photo_empty: &'static str,
    /// 照片过大
    pub auto_panel_photo_too_large: &'static str,
    /// 照片处理失败，请重试
    pub auto_panel_photo_failed: &'static str,
    /// 正在处理照片…
    pub auto_panel_photo_busy: &'static str,
    /// 悬浮窗：时间行标签
    pub auto_panel_time: &'static str,
    /// 悬浮窗：时间选择器不可用
    pub auto_panel_time_unavailable: &'static str,
    /// 存草稿丢弃面板备注/照片确认
    pub auto_draft_drop_confirm: &'static str,
    // ---- 回收站（WP-10a）----
    /// 回收站（页面标题 / 首页入口）
    pub recycle: &'static str,
    /// 恢复（行内按钮）
    pub restore: &'static str,
    /// 彻底删除（行内按钮 = 物理 DELETE）
    pub purge: &'static str,
    /// 确认彻底删除（两击确认的第二击文案）
    pub confirm_purge: &'static str,
    /// 一级分类（回收站分类 Tab 段标题）
    pub category_group_label: &'static str,
    /// 二级分类（回收站分类 Tab 段标题）
    pub category_label: &'static str,
    // ---- 主题（WP-10a）----
    /// 主题（账本页主题区标题）
    pub theme: &'static str,
    /// 跟随系统（主题选项）
    pub theme_follow_system: &'static str,
    /// 浅色（主题选项）
    pub theme_light: &'static str,
    /// 深色（主题选项）
    pub theme_dark: &'static str,
    // ---- 预算（WP-10b）----
    /// 预算（页面标题 / 首页入口 / 回收站 Tab）
    pub budgets: &'static str,
    /// 新建预算
    pub new_budget: &'static str,
    /// 总预算（不绑定分类的月度预算）
    pub budget_total: &'static str,
    /// 已花（当期累计）
    pub budget_spent: &'static str,
    /// 剩余（限额 − 已花）
    pub budget_remaining: &'static str,
    /// 超支（红字提示）
    pub budget_overspent: &'static str,
    /// 绑定（预算作用域：总预算/一级分类/二级分类）
    pub budget_bind: &'static str,
    /// 预算组（回收站预算 Tab 分段标题）
    pub budget_group_label: &'static str,
    // ---- 周期账单（WP-10b）----
    /// 周期账单（页面标题 / 首页入口 / 回收站 Tab）
    pub cycles: &'static str,
    /// 新建周期账单
    pub new_cycle: &'static str,
    /// 周期（列表列 / 表单字段）
    pub cycle_period: &'static str,
    /// 每天
    pub period_day: &'static str,
    /// 每周
    pub period_week: &'static str,
    /// 每月
    pub period_month: &'static str,
    /// 每季
    pub period_quarter: &'static str,
    /// 每年
    pub period_year: &'static str,
    /// 下次执行
    pub next_run: &'static str,
    /// 首次执行（周期表单起始时间字段）
    pub first_run: &'static str,
    /// 启用（周期账单开关）
    pub enabled: &'static str,
    /// 导入历史，需重建（导入的旧格式周期/金额缺失行的 UI 标注）
    pub imported_history: &'static str,
    /// 金额格式不正确（表单校验）
    pub invalid_amount: &'static str,
    // ---- 报销（WP-10c）----
    /// 报销（页面标题 / 首页入口 / 支出行「标记待报销」按钮）
    pub reimburse: &'static str,
    /// 已报销（bx_state=1 行的切换按钮 → 置 2）
    pub bx_done: &'static str,
    /// 取消报销（bx_state=2 行的切换按钮 → 置 0）
    pub bx_cancel: &'static str,
    /// 待报销合计（报销页合计行）
    pub bx_total: &'static str,
    /// 请选择分类（借贷档校验，由 [`Msg::SelectCategory`] 取用）
    pub select_category: &'static str,
}

/// 中文文案表。
pub const ZH: Strings = Strings {
    save: "保存",
    back: "返回",
    new_entry: "记一笔",
    details: "明细",
    yuan: "元",
    expense: "支出",
    income: "收入",
    transfer: "转账",
    amount: "金额",
    category: "分类",
    account: "账户",
    to_account: "转入账户",
    time: "时间",
    remark: "备注",
    remark_hint: "点此输入备注…",
    reset_time: "重置为当前",
    uncategorized: "未分类",
    year: "年",
    month: "月",
    day: "日",
    hour: "时",
    minute: "分",
    today_expense: "今日支出",
    today_income: "今日收入",
    month_expense: "本月支出",
    month_income: "本月收入",
    month_transfer: "本月转账",
    no_details: "暂无明细",
    key_sign: "±",
    key_backspace: "⌫",
    // Msg::tr 使用的错误文案
    enter_amount: "请输入金额",
    select_account: "请选择账户",
    select_target_account: "请选择转入账户",
    same_accounts: "转出与转入账户相同",
    amount_too_long: "金额超出上限",
    save_failed: "保存失败，请重试",
    delete_failed: "删除失败，请重试",
    type_borrow: "借贷",
    type_system: "系统",
    // 明细列表（WP-06）
    delete: "删除",
    confirm_delete: "确认删除",
    weekday_1: "周一",
    weekday_2: "周二",
    weekday_3: "周三",
    weekday_4: "周四",
    weekday_5: "周五",
    weekday_6: "周六",
    weekday_7: "周日",
    // 管理页（WP-07）
    accounts: "账户",
    categories: "分类",
    books: "账本",
    net_assets: "净资产",
    new_account: "新建账户",
    edit_account: "编辑账户",
    edit: "编辑",
    cancel: "取消",
    name: "名称",
    name_hint: "输入名称…",
    empty_list: "暂无内容",
    account_kind: "账户类型",
    kind_cash: "现金",
    kind_bank_card: "储蓄卡",
    kind_credit_card: "信用卡",
    kind_net_asset: "净资产账户",
    kind_investment: "投资",
    kind_stored_value: "储值卡",
    kind_virtual: "虚拟账户",
    kind_debt: "借款负债",
    initial_balance: "初始余额",
    credit_limit: "信用额度",
    include_in_net: "计入净资产",
    balance_by_details: "余额由明细驱动，编辑时不改余额",
    new_group: "新建一级分类",
    new_category: "新建二级分类",
    move_up: "上移",
    move_down: "下移",
    current_book: "当前",
    new_book: "新建账本",
    month_start_day: "月起算日",
    currency: "币种",
    cannot_delete_current: "当前账本不可删",
    rate: "汇率",
    edit_rate: "改汇率",
    enter_name: "请输入名称",
    // 统计图表（WP-08）
    charts: "图表",
    chart_month_tab: "月",
    chart_year_tab: "年",
    expense_category_ratio: "支出分类占比",
    expense_trend: "支出趋势",
    category_other: "其它",
    no_chart_data: "暂无数据",
    // 自动记账通知（WP-10a）
    auto_notice_title: "自动记账",
    auto_notice_added: "该账单已添加",
    auto_notice_skip_transfer: "转账目标账户未识别，已跳过",
    auto_remark_confirm_account: "自动记账：请确认账户",
    auto_remark_same_amount: "同额账单，请核对是否重复",
    save_draft: "存入草稿",
    auto_draft_saved: "已存入草稿",
    auto_draft_box: "草稿箱",
    auto_draft_pending: "待确认草稿",
    auto_panel_choose_category: "第一次识别请选择分类",
    auto_panel_more: "更多",
    auto_panel_search: "搜索分类",
    auto_panel_all: "全部分类",
    auto_invalid_amount: "金额无效",
    auto_save_failed: "保存失败",
    ocr_confirm_book_currency_mismatch: "草稿所属账本或币种已变更，未入账，草稿已保留",
    ocr_confirm_currency_unavailable: "草稿币种信息不可用，未入账，草稿已保留",
    quick_panel_title: "快速记账",
    quick_panel_choose_category: "选择分类（可选）",
    auto_panel_photos: "照片",
    auto_panel_photo_add: "添加照片",
    auto_panel_photo_camera: "拍照",
    auto_panel_photo_gallery: "从相册选择",
    auto_panel_photo_delete: "删除照片",
    auto_panel_photo_limit: "最多 9 张",
    auto_panel_photo_unavailable: "无法打开相机或相册",
    auto_panel_photo_empty: "照片为空或无法读取",
    auto_panel_photo_too_large: "照片过大",
    auto_panel_photo_failed: "照片处理失败，请重试",
    auto_panel_photo_busy: "正在处理照片…",
    auto_panel_time: "时间",
    auto_panel_time_unavailable: "时间选择器暂时不可用，请重试",
    auto_draft_drop_confirm: "备注与照片不会随草稿保存，仍要存入草稿吗？",
    // 回收站（WP-10a）
    recycle: "回收站",
    restore: "恢复",
    purge: "彻底删除",
    confirm_purge: "确认彻底删除",
    category_group_label: "一级分类",
    category_label: "二级分类",
    // 主题（WP-10a）
    theme: "主题",
    theme_follow_system: "跟随系统",
    theme_light: "浅色",
    theme_dark: "深色",
    // 预算（WP-10b）
    budgets: "预算",
    new_budget: "新建预算",
    budget_total: "总预算",
    budget_spent: "已花",
    budget_remaining: "剩余",
    budget_overspent: "超支",
    budget_bind: "绑定",
    budget_group_label: "预算组",
    // 周期账单（WP-10b）
    cycles: "周期账单",
    new_cycle: "新建周期账单",
    cycle_period: "周期",
    period_day: "每天",
    period_week: "每周",
    period_month: "每月",
    period_quarter: "每季",
    period_year: "每年",
    next_run: "下次执行",
    first_run: "首次执行",
    enabled: "启用",
    imported_history: "导入历史，需重建",
    invalid_amount: "金额格式不正确",
    // 报销（WP-10c）
    reimburse: "报销",
    bx_done: "已报销",
    bx_cancel: "取消报销",
    bx_total: "待报销合计",
    select_category: "请选择分类",
};

/// 英文文案表。
pub const EN: Strings = Strings {
    save: "Save",
    back: "Back",
    new_entry: "New Entry",
    details: "Details",
    yuan: "yuan",
    expense: "Expense",
    income: "Income",
    transfer: "Transfer",
    amount: "Amount",
    category: "Category",
    account: "Account",
    to_account: "To Account",
    time: "Time",
    remark: "Note",
    remark_hint: "Tap to add a note…",
    reset_time: "Reset to now",
    uncategorized: "Uncategorized",
    year: "Y",
    month: "M",
    day: "D",
    hour: "h",
    minute: "m",
    today_expense: "Today Expense",
    today_income: "Today Income",
    month_expense: "Month Expense",
    month_income: "Month Income",
    month_transfer: "Month Transfer",
    no_details: "No entries yet",
    key_sign: "±",
    key_backspace: "⌫",
    enter_amount: "Enter an amount",
    select_account: "Select an account",
    select_target_account: "Select the target account",
    same_accounts: "Source and target accounts must differ",
    amount_too_long: "Amount exceeds the limit",
    save_failed: "Save failed, please retry",
    delete_failed: "Delete failed, please retry",
    type_borrow: "Loan",
    type_system: "System",
    // Details list (WP-06)
    delete: "Delete",
    confirm_delete: "Confirm delete",
    weekday_1: "Mon",
    weekday_2: "Tue",
    weekday_3: "Wed",
    weekday_4: "Thu",
    weekday_5: "Fri",
    weekday_6: "Sat",
    weekday_7: "Sun",
    // Manage pages (WP-07)
    accounts: "Accounts",
    categories: "Categories",
    books: "Books",
    net_assets: "Net assets",
    new_account: "New account",
    edit_account: "Edit account",
    edit: "Edit",
    cancel: "Cancel",
    name: "Name",
    name_hint: "Enter a name…",
    empty_list: "Nothing here yet",
    account_kind: "Account type",
    kind_cash: "Cash",
    kind_bank_card: "Debit card",
    kind_credit_card: "Credit card",
    kind_net_asset: "Net asset",
    kind_investment: "Investment",
    kind_stored_value: "Stored-value card",
    kind_virtual: "Virtual",
    kind_debt: "Debt",
    initial_balance: "Initial balance",
    credit_limit: "Credit limit",
    include_in_net: "Include in net assets",
    balance_by_details: "Balance is driven by entries; not editable here",
    new_group: "New group",
    new_category: "New subcategory",
    move_up: "Up",
    move_down: "Down",
    current_book: "Current",
    new_book: "New book",
    month_start_day: "Month starts on",
    currency: "Currency",
    cannot_delete_current: "Cannot delete current book",
    rate: "Rate",
    edit_rate: "Edit rate",
    enter_name: "Enter a name",
    // Charts (WP-08)
    charts: "Charts",
    chart_month_tab: "Month",
    chart_year_tab: "Year",
    expense_category_ratio: "Expense by category",
    expense_trend: "Expense trend",
    category_other: "Others",
    no_chart_data: "No data",
    // Auto-bookkeeping notices (WP-10a)
    auto_notice_title: "Auto bookkeeping",
    auto_notice_added: "Entry added",
    auto_notice_skip_transfer: "Transfer target not recognized, skipped",
    auto_remark_confirm_account: "Auto entry: please confirm the account",
    auto_remark_same_amount: "Same amount as a recent entry; check for duplicates",
    save_draft: "Save as draft",
    auto_draft_saved: "Saved as draft",
    auto_draft_box: "Draft box",
    auto_draft_pending: "Pending drafts",
    auto_panel_choose_category: "Pick a category on first recognition",
    auto_panel_more: "More",
    auto_panel_search: "Search categories",
    auto_panel_all: "All categories",
    auto_invalid_amount: "Invalid amount",
    auto_save_failed: "Save failed",
    ocr_confirm_book_currency_mismatch: "Draft book or currency changed; not saved. Draft kept.",
    ocr_confirm_currency_unavailable: "Draft currency info unavailable; not saved. Draft kept.",
    quick_panel_title: "Quick entry",
    quick_panel_choose_category: "Pick a category (optional)",
    auto_panel_photos: "Photos",
    auto_panel_photo_add: "Add photo",
    auto_panel_photo_camera: "Camera",
    auto_panel_photo_gallery: "Choose from gallery",
    auto_panel_photo_delete: "Delete photo",
    auto_panel_photo_limit: "Up to 9 photos",
    auto_panel_photo_unavailable: "Can't open camera or gallery",
    auto_panel_photo_empty: "Photo is empty or unreadable",
    auto_panel_photo_too_large: "Photo is too large",
    auto_panel_photo_failed: "Couldn't process photo; try again",
    auto_panel_photo_busy: "Processing photos…",
    auto_panel_time: "Time",
    auto_panel_time_unavailable: "Time picker unavailable; try again",
    auto_draft_drop_confirm: "Notes and photos won't be saved with the draft. Save draft anyway?",
    // Recycle bin (WP-10a)
    recycle: "Recycle bin",
    restore: "Restore",
    purge: "Delete forever",
    confirm_purge: "Confirm delete forever",
    category_group_label: "Groups",
    category_label: "Subcategories",
    // Theme (WP-10a)
    theme: "Theme",
    theme_follow_system: "Follow system",
    theme_light: "Light",
    theme_dark: "Dark",
    // Budgets (WP-10b)
    budgets: "Budgets",
    new_budget: "New budget",
    budget_total: "Total budget",
    budget_spent: "Spent",
    budget_remaining: "Remaining",
    budget_overspent: "Over budget",
    budget_bind: "Scope",
    budget_group_label: "Budget groups",
    // Recurring bills (WP-10b)
    cycles: "Recurring bills",
    new_cycle: "New recurring bill",
    cycle_period: "Period",
    period_day: "Daily",
    period_week: "Weekly",
    period_month: "Monthly",
    period_quarter: "Quarterly",
    period_year: "Yearly",
    next_run: "Next run",
    first_run: "First run",
    enabled: "Enabled",
    imported_history: "Imported legacy — recreate it",
    invalid_amount: "Invalid amount",
    // Reimburse (WP-10c)
    reimburse: "Reimburse",
    bx_done: "Reimbursed",
    bx_cancel: "Unmark",
    bx_total: "Pending total",
    select_category: "Select a category",
};

/// 按 [`Lang`] 取对应文案表。
pub fn strings(lang: Lang) -> &'static Strings {
    match lang {
        Lang::Zh => &ZH,
        Lang::En => &EN,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lang_dispatch() {
        assert_eq!(Lang::from_tag("zh-CN"), Lang::Zh);
        assert_eq!(Lang::from_tag("ZH"), Lang::Zh);
        assert_eq!(Lang::from_tag("en-US"), Lang::En);
        assert_eq!(Lang::from_tag(""), Lang::Zh);
    }

    #[test]
    fn all_texts_non_empty_for_both_langs() {
        // 中英表必须同步齐全且非空（新增字段忘记翻译时在此失败）。
        for lang in [Lang::Zh, Lang::En] {
            let s = strings(lang);
            for t in [
                s.save,
                s.back,
                s.new_entry,
                s.details,
                s.yuan,
                s.expense,
                s.income,
                s.transfer,
                s.amount,
                s.category,
                s.account,
                s.to_account,
                s.time,
                s.remark,
                s.remark_hint,
                s.reset_time,
                s.uncategorized,
                s.year,
                s.month,
                s.day,
                s.hour,
                s.minute,
                s.today_expense,
                s.today_income,
                s.month_expense,
                s.month_income,
                s.month_transfer,
                s.no_details,
                s.key_sign,
                s.key_backspace,
                s.type_borrow,
                s.type_system,
                s.delete,
                s.confirm_delete,
                s.delete_failed,
                s.weekday_1,
                s.weekday_2,
                s.weekday_3,
                s.weekday_4,
                s.weekday_5,
                s.weekday_6,
                s.weekday_7,
                // 管理页（WP-07）
                s.accounts,
                s.categories,
                s.books,
                s.net_assets,
                s.new_account,
                s.edit_account,
                s.edit,
                s.cancel,
                s.name,
                s.name_hint,
                s.empty_list,
                s.account_kind,
                s.kind_cash,
                s.kind_bank_card,
                s.kind_credit_card,
                s.kind_net_asset,
                s.kind_investment,
                s.kind_stored_value,
                s.kind_virtual,
                s.kind_debt,
                s.initial_balance,
                s.credit_limit,
                s.include_in_net,
                s.balance_by_details,
                s.new_group,
                s.new_category,
                s.move_up,
                s.move_down,
                s.current_book,
                s.new_book,
                s.month_start_day,
                s.currency,
                s.cannot_delete_current,
                s.rate,
                s.edit_rate,
                s.enter_name,
                // 统计图表（WP-08）
                s.charts,
                s.chart_month_tab,
                s.chart_year_tab,
                s.expense_category_ratio,
                s.expense_trend,
                s.category_other,
                s.no_chart_data,
                // 自动记账通知（WP-10a）
                s.auto_notice_title,
                s.auto_notice_added,
                s.auto_notice_skip_transfer,
                s.auto_remark_confirm_account,
                s.auto_remark_same_amount,
                // 回收站（WP-10a）
                s.recycle,
                s.restore,
                s.purge,
                s.confirm_purge,
                s.category_group_label,
                s.category_label,
                // 主题（WP-10a）
                s.theme,
                s.theme_follow_system,
                s.theme_light,
                s.theme_dark,
                // 预算（WP-10b）
                s.budgets,
                s.new_budget,
                s.budget_total,
                s.budget_spent,
                s.budget_remaining,
                s.budget_overspent,
                s.budget_bind,
                s.budget_group_label,
                // 周期账单（WP-10b）
                s.cycles,
                s.new_cycle,
                s.cycle_period,
                s.period_day,
                s.period_week,
                s.period_month,
                s.period_quarter,
                s.period_year,
                s.next_run,
                s.first_run,
                s.enabled,
                s.imported_history,
                s.invalid_amount,
                // 报销（WP-10c）
                s.reimburse,
                s.bx_done,
                s.bx_cancel,
                s.bx_total,
                s.select_category,
            ] {
                assert!(!t.is_empty(), "{lang:?} 存在空文案");
            }
            for m in [
                Msg::EnterAmount,
                Msg::SelectAccount,
                Msg::SelectTargetAccount,
                Msg::SameAccounts,
                Msg::AmountTooLong,
                Msg::SaveFailed,
                Msg::DeleteFailed,
                Msg::EnterName,
                Msg::InvalidAmount,
                Msg::SelectCategory,
            ] {
                assert!(!m.tr(lang).is_empty(), "{lang:?} 缺 Msg 文案");
            }
        }
    }

    #[test]
    fn msg_texts_differ_between_langs() {
        assert_ne!(Msg::EnterAmount.tr(Lang::Zh), Msg::EnterAmount.tr(Lang::En));
    }

    #[test]
    fn auto_panel_time_texts_are_exact() {
        let zh = strings(Lang::Zh);
        let en = strings(Lang::En);
        assert_eq!(zh.auto_panel_time, "时间");
        assert_eq!(en.auto_panel_time, "Time");
        assert_eq!(
            zh.auto_panel_time_unavailable,
            "时间选择器暂时不可用，请重试"
        );
        assert_eq!(
            en.auto_panel_time_unavailable,
            "Time picker unavailable; try again"
        );
    }
}
