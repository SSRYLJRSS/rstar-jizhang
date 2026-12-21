//! 建账默认数据（移植原 App `c3/h.java` 建账逻辑 + `c3/e.java` 首启初始化）。
//!
//! 注意：本模块的中文常量是**数据库种子数据**（移植原 App 的默认分类/成员清单，
//! 与导入器对账保真），不是 UI 文案；UI 文案归 `rstar-core::i18n`（后续工作包）。
//!
//! 原始出处（只读参考 `reference/jadx/`）：
//! - `c3/e.java` 首启 init：账本「日常账本」(id=1, theme=1)、账户「现金」(type=0)、
//!   成员（h.B）、标签分组（h.F）、商家分组（h.C）、系统分类（h.E）、
//!   支出（h.D）/收入（h.A）/转账（h.G）/借贷（h.y）分类。
//! - `ItemTypeEntity(bookId, name, detailType, long)` 第 4 参是 `useCount`（常用度）；
//!   `ItemTypeEntity(bookId, name, detailType, String)` 第 4 参是 `icon`（如 KTV→卡拉OK）。

use rusqlite::Connection;

use crate::StorageError;

/// 人民币的固定 id（原 App 约定）。
pub const RMB_ID: i64 = 0;
/// 默认账本 id（原 App 首启固定为 1）。
pub const DEFAULT_BOOK_ID: i64 = 1;
/// 默认现金账户 id（首启第一个插入的账户）。
pub const DEFAULT_ACCOUNT_ID: i64 = 1;
/// 历史 seed 默认标签/商家分组名（v12 不再插入，迁移按此名排除 seed 噪声）。
pub const SEED_DEFAULT_GROUP_NAME: &str = "默认分组";

/// 借贷类二级分类名（原 App 用名称区分借入/借出/收款/还款，见调研报告 §4）。
pub const BORROW_IN: &str = "借入";
/// 借出
pub const LEND_OUT: &str = "借出";
/// 还款
pub const REPAY: &str = "还款";
/// 收款
pub const COLLECT: &str = "收款";

/// 二级分类种子定义。
pub struct SeedCategory {
    /// 分类名
    pub name: &'static str,
    /// 常用度计数（原 App 种子里的 useCount 预设，0 = 未设置）
    pub use_count: i64,
    /// 图标名；`None` = 用分类名本身（原 App 3 参构造的行为）
    pub icon: Option<&'static str>,
}

/// 一级分类种子定义。
pub struct SeedGroup {
    /// 分组名
    pub name: &'static str,
    /// 图标名（原 TypeEntity.ICON 枚举名）
    pub icon: &'static str,
    /// detail_type（0支出/1收入/2转账/3借贷/4系统）
    pub detail_type: i32,
    /// 二级分类清单（顺序即插入顺序）
    pub items: &'static [SeedCategory],
}

/// 全部默认分类（移植 `c3/h.java` 的 D/A/G/y/E 五个函数）。
pub const SEED_GROUPS: &[SeedGroup] = &[
    // ---- h.D：支出（detailType=0）----
    SeedGroup {
        name: "餐饮",
        icon: "Food",
        detail_type: 0,
        items: &[
            SeedCategory {
                name: "早餐",
                use_count: 9_999_999_999,
                icon: None,
            },
            SeedCategory {
                name: "午餐",
                use_count: 999_999_999,
                icon: None,
            },
            SeedCategory {
                name: "晚餐",
                use_count: 99_999_999,
                icon: None,
            },
            SeedCategory {
                name: "夜宵",
                use_count: 9_999_999,
                icon: None,
            },
            SeedCategory {
                name: "买菜原料",
                use_count: 2,
                icon: None,
            },
            SeedCategory {
                name: "饮料",
                use_count: 1,
                icon: None,
            },
            SeedCategory {
                name: "水果",
                use_count: 1,
                icon: None,
            },
            SeedCategory {
                name: "下午茶",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "零食",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "油盐酱醋",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "餐卡充值",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "伙食费",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "外卖会员",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "小吃",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "酒水",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "餐饮其它",
                use_count: 0,
                icon: None,
            },
        ],
    },
    SeedGroup {
        name: "交通",
        icon: "Car",
        detail_type: 0,
        items: &[
            SeedCategory {
                name: "公交",
                use_count: 1,
                icon: None,
            },
            SeedCategory {
                name: "打车",
                use_count: 1,
                icon: None,
            },
            SeedCategory {
                name: "加油",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "充电",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "停车费",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "地铁",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "火车",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "长途汽车",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "飞机",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "自行车",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "船舶",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "保养维修",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "过路过桥",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "罚款赔偿",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "车款车贷",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "车险",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "洗车",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "公交卡充值",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "交通其它",
                use_count: 0,
                icon: None,
            },
        ],
    },
    SeedGroup {
        name: "购物",
        icon: "Shopping",
        detail_type: 0,
        items: &[
            SeedCategory {
                name: "服饰鞋包",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "家居百货",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "电器",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "生活用品",
                use_count: 1,
                icon: None,
            },
            SeedCategory {
                name: "宝宝用品",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "化妆护肤",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "烟酒",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "电子数码",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "软件会员",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "虚拟充值",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "文具玩具",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "报刊书籍",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "珠宝首饰",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "家具家纺",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "保健用品",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "摄影文印",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "配眼镜",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "购物其它",
                use_count: 0,
                icon: None,
            },
        ],
    },
    SeedGroup {
        name: "娱乐",
        icon: "Play",
        detail_type: 0,
        items: &[
            SeedCategory {
                name: "电影",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "旅游度假",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "网游电玩",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "影视会员",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "麻将棋牌",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "洗浴足浴",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "运动健身",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "花鸟宠物",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "聚会玩乐",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "茶酒咖啡",
                use_count: 0,
                icon: None,
            },
            // 原 App：name=KTV，icon=卡拉OK（4 参 String 构造）
            SeedCategory {
                name: "KTV",
                use_count: 0,
                icon: Some("卡拉OK"),
            },
            SeedCategory {
                name: "歌舞演出",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "亲子活动",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "娱乐其它",
                use_count: 0,
                icon: None,
            },
        ],
    },
    SeedGroup {
        name: "居家",
        icon: "Home",
        detail_type: 0,
        items: &[
            SeedCategory {
                name: "水电燃气",
                use_count: 1,
                icon: None,
            },
            SeedCategory {
                name: "住宿房租",
                use_count: 1,
                icon: None,
            },
            SeedCategory {
                name: "话费",
                use_count: 1,
                icon: None,
            },
            SeedCategory {
                name: "美发美容",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "材料建材",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "房款房贷",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "快递邮政",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "电脑宽带",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "家政服务",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "物业费",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "婚纱摄影",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "运货搬家",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "手续费",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "漏记款",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "居家其它",
                use_count: 0,
                icon: None,
            },
        ],
    },
    SeedGroup {
        name: "医疗",
        icon: "Medical",
        detail_type: 0,
        items: &[
            SeedCategory {
                name: "医疗药品",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "挂号门诊",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "养身保健",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "疫苗费",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "住院费",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "体检费",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "产检费",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "养老院",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "洗牙补牙",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "医疗其它",
                use_count: 0,
                icon: None,
            },
        ],
    },
    SeedGroup {
        name: "教育",
        icon: "School",
        detail_type: 0,
        items: &[
            SeedCategory {
                name: "学杂教材",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "学费",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "培训考试",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "幼儿教育",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "家教补习",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "出国留学",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "助学贷款",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "教育其它",
                use_count: 0,
                icon: None,
            },
        ],
    },
    SeedGroup {
        name: "投资",
        icon: "Investment",
        detail_type: 0,
        items: &[
            SeedCategory {
                name: "利息支出",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "保险",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "出资",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "基金",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "股票",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "P2P",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "数字货币",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "不动产",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "理财产品",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "投资贷款",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "银行存款",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "证券期货",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "外汇",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "贵金属",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "收藏品",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "投资其它",
                use_count: 0,
                icon: None,
            },
        ],
    },
    SeedGroup {
        name: "人情",
        icon: "Money",
        detail_type: 0,
        items: &[
            SeedCategory {
                name: "礼金红包",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "物品",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "孝敬",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "请客",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "给予",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "代付款",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "慈善捐款",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "人情其它",
                use_count: 0,
                icon: None,
            },
        ],
    },
    SeedGroup {
        name: "生意",
        icon: "Store",
        detail_type: 0,
        items: &[
            SeedCategory {
                name: "进货采购",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "人工支出",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "材料辅助",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "办公费用",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "交通运输",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "工程付款",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "运营费",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "会务费",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "营销广告",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "店面租金",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "注册登记",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "生意其它",
                use_count: 0,
                icon: None,
            },
        ],
    },
    // ---- h.A：收入（detailType=1）----
    SeedGroup {
        name: "收入",
        icon: "Income",
        detail_type: 1,
        items: &[
            SeedCategory {
                name: "工资薪水",
                use_count: 10,
                icon: None,
            },
            SeedCategory {
                name: "兼职外快",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "营业收入",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "红包",
                use_count: 2,
                icon: None,
            },
            SeedCategory {
                name: "利息",
                use_count: 2,
                icon: None,
            },
            SeedCategory {
                name: "销售款",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "退款返款",
                use_count: 2,
                icon: None,
            },
            SeedCategory {
                name: "报销款",
                use_count: 2,
                icon: None,
            },
            SeedCategory {
                name: "福利补贴",
                use_count: 1,
                icon: None,
            },
            SeedCategory {
                name: "应收款",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "生活费",
                use_count: 1,
                icon: None,
            },
            SeedCategory {
                name: "奖金",
                use_count: 1,
                icon: None,
            },
            SeedCategory {
                name: "基金",
                use_count: 1,
                icon: None,
            },
            SeedCategory {
                name: "礼金",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "租金",
                use_count: 1,
                icon: None,
            },
            SeedCategory {
                name: "股票",
                use_count: 1,
                icon: None,
            },
            SeedCategory {
                name: "保险",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "工程款",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "赔付款",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "漏记款",
                use_count: 1,
                icon: None,
            },
            SeedCategory {
                name: "其它",
                use_count: 0,
                icon: None,
            },
        ],
    },
    // ---- h.G：转账（detailType=2）----
    SeedGroup {
        name: "转账",
        icon: "Transfer",
        detail_type: 2,
        items: &[
            SeedCategory {
                name: "账户互转",
                use_count: 9_999_999_999,
                icon: None,
            },
            SeedCategory {
                name: "信用还款",
                use_count: 999_999_999,
                icon: None,
            },
            SeedCategory {
                name: "理财买入",
                use_count: 99_999_999,
                icon: None,
            },
            SeedCategory {
                name: "理财赎回",
                use_count: 9_999_999,
                icon: None,
            },
        ],
    },
    // ---- h.y：借贷（detailType=3）----
    SeedGroup {
        name: "借贷",
        icon: "Borrow",
        detail_type: 3,
        items: &[
            SeedCategory {
                name: BORROW_IN,
                use_count: 9_999_999_999,
                icon: None,
            },
            SeedCategory {
                name: LEND_OUT,
                use_count: 999_999_999,
                icon: None,
            },
            SeedCategory {
                name: REPAY,
                use_count: 99_999_999,
                icon: None,
            },
            SeedCategory {
                name: COLLECT,
                use_count: 9_999_999,
                icon: None,
            },
        ],
    },
    // ---- h.E：系统（detailType=4，图标沿用 Borrow）----
    SeedGroup {
        name: "系统",
        icon: "Borrow",
        detail_type: 4,
        items: &[
            SeedCategory {
                name: "余额变更",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "退款",
                use_count: 0,
                icon: None,
            },
            SeedCategory {
                name: "账单分期",
                use_count: 0,
                icon: None,
            },
        ],
    },
];

/// 默认成员清单（移植 `c3/h.java` B()）。
pub const SEED_MEMBERS: &[(&str, bool)] = &[
    ("自己", true),
    ("孩子", false),
    ("父母", false),
    ("亲戚", false),
    ("朋友", false),
    ("家庭公共", false),
];

/// 预置币种定义（ADR-0077 Stage 1）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PresetCurrency {
    /// ISO 代码
    pub code: &'static str,
    /// 显示名
    pub name: &'static str,
    /// 显示符号（空串时由上层退化为代码）
    pub symbol: &'static str,
    /// 小数位（仅 0 或 2）
    pub decimals: i64,
    /// 排序
    pub sort: i64,
}

/// 首批预置 15 币种；CNY 固定 id=0，其余按 sort 顺序。
pub const PRESET_CURRENCIES: &[PresetCurrency] = &[
    PresetCurrency {
        code: "CNY",
        name: "人民币",
        symbol: "¥",
        decimals: 2,
        sort: 0,
    },
    PresetCurrency {
        code: "USD",
        name: "美元",
        symbol: "US$",
        decimals: 2,
        sort: 1,
    },
    PresetCurrency {
        code: "EUR",
        name: "欧元",
        symbol: "€",
        decimals: 2,
        sort: 2,
    },
    PresetCurrency {
        code: "JPY",
        name: "日元",
        symbol: "¥",
        decimals: 0,
        sort: 3,
    },
    PresetCurrency {
        code: "HKD",
        name: "港币",
        symbol: "HK$",
        decimals: 2,
        sort: 4,
    },
    PresetCurrency {
        code: "GBP",
        name: "英镑",
        symbol: "£",
        decimals: 2,
        sort: 5,
    },
    PresetCurrency {
        code: "KRW",
        name: "韩元",
        symbol: "₩",
        decimals: 0,
        sort: 6,
    },
    PresetCurrency {
        code: "TWD",
        name: "新台币",
        symbol: "NT$",
        decimals: 2,
        sort: 7,
    },
    PresetCurrency {
        code: "SGD",
        name: "新加坡元",
        symbol: "S$",
        decimals: 2,
        sort: 8,
    },
    PresetCurrency {
        code: "AUD",
        name: "澳大利亚元",
        symbol: "A$",
        decimals: 2,
        sort: 9,
    },
    PresetCurrency {
        code: "CAD",
        name: "加拿大元",
        symbol: "C$",
        decimals: 2,
        sort: 10,
    },
    PresetCurrency {
        code: "THB",
        name: "泰铢",
        symbol: "฿",
        decimals: 2,
        sort: 11,
    },
    PresetCurrency {
        code: "MYR",
        name: "马来西亚林吉特",
        symbol: "RM",
        decimals: 2,
        sort: 12,
    },
    PresetCurrency {
        code: "RUB",
        name: "俄罗斯卢布",
        symbol: "₽",
        decimals: 2,
        sort: 13,
    },
    PresetCurrency {
        code: "VND",
        name: "越南盾",
        symbol: "₫",
        decimals: 0,
        sort: 14,
    },
];

/// 幂等写入预置币种：按 `UPPER(code)` 查重（含软删行），已存在任何状态都不覆盖、
/// 不重插，因此用户软删预置币种后不会复活。 CNY 固定 id=0；其余币种预置为启用、
/// 自动汇率开启、无缓存汇率（未取率前由上层返回缺率错误，绝不静默 1:1）。
pub fn ensure_preset_currencies(conn: &Connection) -> Result<(), StorageError> {
    let tx = conn.unchecked_transaction()?;
    for p in PRESET_CURRENCIES {
        let exists: i64 = tx.query_row(
            "SELECT COUNT(*) FROM currencies WHERE UPPER(code) = ?1",
            [p.code],
            |r| r.get(0),
        )?;
        if exists > 0 {
            continue;
        }
        if p.code == "CNY" {
            tx.execute(
                "INSERT OR IGNORE INTO currencies(
                     id, code, name, rate_x1000, use, auto, custom, sort, deleted,
                     symbol, decimals, decimals_unknown, rate_e8, rate_source, rate_date, rate_updated_ms)
                 VALUES (0, 'CNY', ?1, 1000, 1, 0, 0, ?2, 0, ?3, 2, 0, 100000000, 'base', '', 0)",
                rusqlite::params![p.name, p.sort, p.symbol],
            )?;
        } else {
            tx.execute(
                "INSERT INTO currencies(
                     code, name, rate_x1000, use, auto, custom, sort, deleted,
                     symbol, decimals, decimals_unknown, rate_e8, rate_source, rate_date, rate_updated_ms)
                 VALUES (?1, ?2, 0, 1, 1, 0, ?3, 0, ?4, ?5, 0, 0, '', '', 0)",
                rusqlite::params![p.code, p.name, p.sort, p.symbol, p.decimals],
            )?;
        }
    }
    tx.commit()?;
    Ok(())
}

/// 建账默认数据：人民币(id=0)、默认账本(id=1)、默认现金账户、默认分类与成员/分组。
///
/// 幂等：默认账本已存在时直接返回，不重复插入。
pub fn seed_default_data(conn: &Connection) -> Result<(), StorageError> {
    let already: i64 = conn.query_row(
        "SELECT COUNT(*) FROM books WHERE id = ?1",
        [DEFAULT_BOOK_ID],
        |r| r.get(0),
    )?;
    if already > 0 {
        return Ok(());
    }
    let tx = conn.unchecked_transaction()?;
    // 人民币（原 App 硬编码 RMB=(0, "人民币", "CNY", 1.0f) → rate_x1000=1000；
    // v11 CNY 元数据同步写全，供新库直接按基准币种读取）
    tx.execute(
        "INSERT OR IGNORE INTO currencies(
             id, code, name, rate_x1000, use, auto, custom, sort,
             symbol, decimals, decimals_unknown, rate_e8, rate_source, rate_date, rate_updated_ms)
         VALUES (0, 'CNY', '人民币', 1000, 1, 0, 0, 0, '¥', 2, 0, 100000000, 'base', '', 0)",
        [],
    )?;
    // 默认账本（c3/e.java：AccountBookEntity(1, "日常账本"), theme=1；icon 留空）
    tx.execute(
        "INSERT INTO books(id, name, currency_id, month_start, theme, sort)
         VALUES (?1, '日常账本', 0, 1, 1, 0)",
        [DEFAULT_BOOK_ID],
    )?;
    // 默认现金账户（c3/e.java：new AccountEntity("现金", 0, 0, 1L, false)）
    tx.execute(
        "INSERT INTO accounts(id, book_id, type, name, currency_id, include_in_net)
         VALUES (?1, ?1, 0, '现金', 0, 1)",
        [DEFAULT_ACCOUNT_ID],
    )?;
    // 默认分类（一级 + 二级）
    for group in SEED_GROUPS {
        tx.execute(
            "INSERT INTO type_groups(book_id, detail_type, icon, name, sort) VALUES (?1, ?2, ?3, ?4, 0)",
            rusqlite::params![DEFAULT_BOOK_ID, group.detail_type, group.icon, group.name],
        )?;
        let group_id = tx.last_insert_rowid();
        for item in group.items {
            let icon = item.icon.unwrap_or(item.name);
            tx.execute(
                "INSERT INTO categories(book_id, detail_type, group_id, icon, name, sort, use_count)
                 VALUES (?1, ?2, ?3, ?4, ?5, 0, ?6)",
                rusqlite::params![
                    DEFAULT_BOOK_ID,
                    group.detail_type,
                    group_id,
                    icon,
                    item.name,
                    item.use_count
                ],
            )?;
        }
    }
    // 默认成员（h.B）
    for (name, is_default) in SEED_MEMBERS {
        tx.execute(
            "INSERT INTO members(book_id, name, is_default) VALUES (?1, ?2, ?3)",
            rusqlite::params![DEFAULT_BOOK_ID, name, *is_default as i64],
        )?;
    }
    // v12：标签/商家退场，不再插入旧分组（ADR-0081）。
    tx.commit()?;
    Ok(())
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use super::*;
    use crate::testutil::seeded_conn;

    fn count(conn: &Connection, sql: &str) -> i64 {
        conn.query_row(sql, [], |r| r.get(0)).unwrap()
    }

    #[test]
    fn seed_is_idempotent() {
        let conn = seeded_conn();
        seed_default_data(&conn).unwrap();
        assert_eq!(count(&conn, "SELECT COUNT(*) FROM books"), 1);
        assert_eq!(count(&conn, "SELECT COUNT(*) FROM categories"), 168);
    }

    #[test]
    fn seed_matches_original_app_manifest() {
        let conn = seeded_conn();
        // 移植保真：一级分类 14 组（支出10 + 收入/转账/借贷/系统），二级分类 168 项
        assert_eq!(count(&conn, "SELECT COUNT(*) FROM type_groups"), 14);
        assert_eq!(count(&conn, "SELECT COUNT(*) FROM categories"), 168);
        assert_eq!(
            count(
                &conn,
                "SELECT COUNT(*) FROM categories WHERE detail_type = 0"
            ),
            136
        );
        assert_eq!(
            count(
                &conn,
                "SELECT COUNT(*) FROM categories WHERE detail_type = 1"
            ),
            21
        );
        assert_eq!(
            count(
                &conn,
                "SELECT COUNT(*) FROM categories WHERE detail_type = 2"
            ),
            4
        );
        assert_eq!(
            count(
                &conn,
                "SELECT COUNT(*) FROM categories WHERE detail_type = 3"
            ),
            4
        );
        assert_eq!(
            count(
                &conn,
                "SELECT COUNT(*) FROM categories WHERE detail_type = 4"
            ),
            3
        );
        // 成员 6；v12 后旧分组表已删除
        assert_eq!(count(&conn, "SELECT COUNT(*) FROM members"), 6);
        let old_tables: i64 = count(
            &conn,
            "SELECT COUNT(*) FROM sqlite_master WHERE type='table'
               AND name IN ('tag_groups','shop_groups','tags','shops','detail_tags')",
        );
        assert_eq!(old_tables, 0);
    }

    #[test]
    fn seed_names_are_unique_and_non_blank_within_type() {
        let conn = seeded_conn();
        for table in ["type_groups", "categories"] {
            let mut stmt = conn
                .prepare(&format!("SELECT detail_type, name FROM {table}"))
                .unwrap();
            let rows: Vec<(i32, String)> = stmt
                .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
                .unwrap()
                .map(|r| r.unwrap())
                .collect();
            assert!(!rows.is_empty(), "{table} 应有种子数据");
            let mut seen = std::collections::HashSet::new();
            for (detail_type, name) in &rows {
                assert_eq!(
                    name.trim(),
                    name.as_str(),
                    "{table} 名称不应带首尾空白: {name:?}"
                );
                assert!(
                    !name.trim().is_empty(),
                    "{table} 名称不能为空白: detail_type={detail_type}"
                );
                assert!(
                    seen.insert((*detail_type, name.trim().to_string())),
                    "{table} detail_type={detail_type} 存在重复名称: {name:?}"
                );
            }
        }
    }

    #[test]
    fn seed_cross_type_duplicate_names_are_legal_and_exact() {
        let conn = seeded_conn();
        let mut stmt = conn
            .prepare(
                "SELECT name, COUNT(*), COUNT(DISTINCT detail_type)
                 FROM categories
                 GROUP BY name
                 HAVING COUNT(DISTINCT detail_type) > 1
                 ORDER BY name",
            )
            .unwrap();
        let rows: Vec<(String, i64, i64)> = stmt
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
            .unwrap()
            .map(|r| r.unwrap())
            .collect();
        let names: Vec<&str> = rows.iter().map(|(name, _, _)| name.as_str()).collect();
        assert_eq!(names, vec!["保险", "基金", "漏记款", "股票"]);
        for (name, total, types) in &rows {
            assert_eq!(*total, 2, "{name} 应恰好出现两次");
            assert_eq!(*types, 2, "{name} 应跨两个账单类型");
            let mut stmt = conn
                .prepare(
                    "SELECT DISTINCT detail_type FROM categories WHERE name = ?1 ORDER BY detail_type",
                )
                .unwrap();
            let dts: Vec<i32> = stmt
                .query_map([name], |r| r.get(0))
                .unwrap()
                .map(|r| r.unwrap())
                .collect();
            assert_eq!(dts, vec![0, 1], "{name} 同名应位于支出与收入");
        }
        // 一级组跨类型同名不在种子中（4 对同名仅二级分类）。
        let cross_groups: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM (
                     SELECT name FROM type_groups GROUP BY name
                     HAVING COUNT(DISTINCT detail_type) > 1
                 )",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(cross_groups, 0);
    }

    #[test]
    fn seed_defaults_present() {
        let conn = seeded_conn();
        // 人民币 id=0，CNY，rate×1000=1000
        let (code, rate): (String, i64) = conn
            .query_row(
                "SELECT code, rate_x1000 FROM currencies WHERE id = 0",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!((code.as_str(), rate), ("CNY", 1000));
        // 默认账本「日常账本」，month_start=1，theme=1
        let (name, ms, theme): (String, i32, i32) = conn
            .query_row(
                "SELECT name, month_start, theme FROM books WHERE id = 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap();
        assert_eq!((name.as_str(), ms, theme), ("日常账本", 1, 1));
        // 默认现金账户余额 0
        let (name, ty, bal): (String, i32, i64) = conn
            .query_row(
                "SELECT name, type, balance_cents FROM accounts WHERE id = 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap();
        assert_eq!((name.as_str(), ty, bal), ("现金", 0, 0));
        // 「自己」是默认成员；KTV 的图标是卡拉OK
        let is_def: i64 = conn
            .query_row(
                "SELECT is_default FROM members WHERE name = '自己'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(is_def, 1);
        let ktv_icon: String = conn
            .query_row("SELECT icon FROM categories WHERE name = 'KTV'", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(ktv_icon, "卡拉OK");
    }

    #[test]
    fn preset_seed_inserts_15_enabled_and_is_idempotent() {
        let conn = crate::open_memory().unwrap();
        ensure_preset_currencies(&conn).unwrap();
        assert_eq!(count(&conn, "SELECT COUNT(*) FROM currencies"), 15);
        assert_eq!(
            count(
                &conn,
                "SELECT COUNT(*) FROM currencies WHERE use = 1 AND deleted = 0"
            ),
            15,
            "Stage 1 预置全部启用"
        );
        assert_eq!(
            count(
                &conn,
                "SELECT COUNT(*) FROM currencies WHERE decimals_unknown = 1"
            ),
            0
        );
        assert_eq!(
            count(&conn, "SELECT COUNT(*) FROM currencies WHERE custom = 1"),
            0
        );
        assert_eq!(
            count(&conn, "SELECT COUNT(*) FROM currencies WHERE decimals = 0"),
            3,
            "JPY/KRW/VND 为 0 位小数"
        );

        let cny: (i64, String, String, String, i64, i64, i64, String, i64, i64) = conn
            .query_row(
                "SELECT id, code, name, symbol, decimals, decimals_unknown, rate_e8,
                        rate_source, rate_x1000, auto
                 FROM currencies WHERE UPPER(code) = 'CNY'",
                [],
                |r| {
                    Ok((
                        r.get(0)?,
                        r.get(1)?,
                        r.get(2)?,
                        r.get(3)?,
                        r.get(4)?,
                        r.get(5)?,
                        r.get(6)?,
                        r.get(7)?,
                        r.get(8)?,
                        r.get(9)?,
                    ))
                },
            )
            .unwrap();
        assert_eq!(
            cny,
            (
                0,
                "CNY".into(),
                "人民币".into(),
                "¥".into(),
                2,
                0,
                100_000_000,
                "base".into(),
                1000,
                0
            )
        );
        let usd: (i64, String, String, i64, i64, i64, i64) = conn
            .query_row(
                "SELECT sort, symbol, name, decimals, rate_e8, auto, use
                 FROM currencies WHERE code = 'USD'",
                [],
                |r| {
                    Ok((
                        r.get(0)?,
                        r.get(1)?,
                        r.get(2)?,
                        r.get(3)?,
                        r.get(4)?,
                        r.get(5)?,
                        r.get(6)?,
                    ))
                },
            )
            .unwrap();
        assert_eq!(
            usd,
            (1, "US$".into(), "美元".into(), 2, 0, 1, 1),
            "非 CNY 预置启用、自动汇率开、缓存汇率留空"
        );
        let jpy: (i64, String, i64, i64) = conn
            .query_row(
                "SELECT decimals, symbol, sort, rate_x1000 FROM currencies WHERE code = 'JPY'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .unwrap();
        assert_eq!(jpy, (0, "¥".into(), 3, 0));

        // 重复调用不重复插入、不改值
        conn.execute(
            "UPDATE currencies SET name = '美元改名' WHERE code = 'USD'",
            [],
        )
        .unwrap();
        ensure_preset_currencies(&conn).unwrap();
        assert_eq!(count(&conn, "SELECT COUNT(*) FROM currencies"), 15);
        let usd_name: String = conn
            .query_row("SELECT name FROM currencies WHERE code = 'USD'", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(usd_name, "美元改名", "已存在行不得被预置覆盖");
    }

    #[test]
    fn preset_delete_does_not_resurrect() {
        let conn = crate::open_memory().unwrap();
        ensure_preset_currencies(&conn).unwrap();
        let eur_id: i64 = conn
            .query_row("SELECT id FROM currencies WHERE code = 'EUR'", [], |r| {
                r.get(0)
            })
            .unwrap();
        crate::repo::CurrencyRepo::new(&conn)
            .soft_delete(eur_id)
            .unwrap();

        ensure_preset_currencies(&conn).unwrap();
        assert_eq!(count(&conn, "SELECT COUNT(*) FROM currencies"), 15);
        assert_eq!(
            count(&conn, "SELECT COUNT(*) FROM currencies WHERE deleted = 0"),
            14
        );
        let eur_rows: Vec<(i64, i64)> = {
            let mut stmt = conn
                .prepare("SELECT id, deleted FROM currencies WHERE UPPER(code) = 'EUR'")
                .unwrap();
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
                .unwrap()
                .map(|r| r.unwrap())
                .collect()
        };
        assert_eq!(eur_rows, vec![(eur_id, 1)], "软删后不得复活或重插");
    }

    #[test]
    fn preset_skips_existing_codes_including_deleted() {
        let conn = crate::open_memory().unwrap();
        conn.execute_batch(
            "INSERT INTO currencies(id, code, name, rate_x1000) VALUES (0, 'CNY', '人民币', 1000);
             INSERT INTO currencies(code, name, rate_x1000, deleted)
                 VALUES ('usd', '旧美元', 7000, 1);",
        )
        .unwrap();
        ensure_preset_currencies(&conn).unwrap();
        // CNY 保持旧值不被覆盖（由迁移回填负责）；小写 usd 软删行阻止新增 USD。
        let cny: (String, i64) = conn
            .query_row(
                "SELECT symbol, rate_e8 FROM currencies WHERE id = 0",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(cny, (String::new(), 0));
        let usd_count: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM currencies WHERE UPPER(code) = 'USD'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(usd_count, 1, "按 UPPER(code) 查重含 deleted=1");
        let usd_deleted: i64 = conn
            .query_row(
                "SELECT deleted FROM currencies WHERE UPPER(code) = 'USD'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(usd_deleted, 1);
        // 15 条预置中 CNY 与 USD 已存在（不覆盖/不重插），其余 13 条新增。
        assert_eq!(count(&conn, "SELECT COUNT(*) FROM currencies"), 15);
    }

    #[test]
    fn new_seed_cny_has_v11_metadata_and_book_audit_zero() {
        let conn = seeded_conn();
        let cny: (String, i64, i64, i64, String, i64) = conn
            .query_row(
                "SELECT symbol, decimals, decimals_unknown, rate_e8, rate_source, rate_x1000
                 FROM currencies WHERE id = 0",
                [],
                |r| {
                    Ok((
                        r.get(0)?,
                        r.get(1)?,
                        r.get(2)?,
                        r.get(3)?,
                        r.get(4)?,
                        r.get(5)?,
                    ))
                },
            )
            .unwrap();
        assert_eq!(cny, ("¥".into(), 2, 0, 100_000_000, "base".into(), 1000));
        let book: (i64, i64) = conn
            .query_row(
                "SELECT currency_audit, currency_audit_ms FROM books WHERE id = 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(book, (0, 0), "新装默认账本无待审计标记");
    }
}
