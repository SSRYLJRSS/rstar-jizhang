//! 规则目录（ADR-0082）：规则/包名事实、活跃采集集合、稳定场景与方式。
//!
//! 本模块是纯数据、零 IO、零用户文案。`CANONICAL_APPS` 只描述规则支持的应用与包名
//! 事实；「是否正在采集」由 `ACTIVE_WATCHED_APPS` / `BUILTIN_OCR_PACKAGES` 单独定义，
//! 不从全表推导。场景名只放 l10n 键（`name_key`），中文/英文文案在 Dart l10n。

/// 规则域方式名（`a11y` / `notice` / `ocr`）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum RuleMode {
    /// 无障碍事件。
    A11y,
    /// 通知监听。
    Notice,
    /// 截图 OCR。
    Ocr,
}

impl RuleMode {
    /// 稳定小写名称（覆盖/订阅 JSON/诊断共用）。
    pub fn as_str(self) -> &'static str {
        match self {
            RuleMode::A11y => "a11y",
            RuleMode::Notice => "notice",
            RuleMode::Ocr => "ocr",
        }
    }

    /// 解析稳定小写名称；只接受三值。
    pub fn parse_str(value: &str) -> Option<Self> {
        match value.trim().to_ascii_lowercase().as_str() {
            "a11y" => Some(RuleMode::A11y),
            "notice" => Some(RuleMode::Notice),
            "ocr" => Some(RuleMode::Ocr),
            _ => None,
        }
    }
}

/// 包名匹配规格：精确包名或规范前缀（以 `.` 结尾）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PackageSpec {
    /// 精确包名（大小写敏感）。
    Exact(&'static str),
    /// 前缀族（以 `.` 结尾）。
    Prefix(&'static str),
}

impl PackageSpec {
    /// 运行匹配模式字符串（前缀保留末尾 `.`）。
    pub fn pattern(self) -> &'static str {
        match self {
            PackageSpec::Exact(p) | PackageSpec::Prefix(p) => p,
        }
    }

    /// 运行时包名是否命中。
    pub fn matches(self, pkg: &str) -> bool {
        match self {
            PackageSpec::Exact(p) => pkg == p,
            PackageSpec::Prefix(p) => pkg.starts_with(p),
        }
    }
}

/// 单个 canonical 应用的规则/包名事实。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AppSpec {
    /// 稳定应用 key。
    pub key: &'static str,
    /// 运行时匹配包/前缀。
    pub packages: &'static [PackageSpec],
    /// 已装探测候选包（前缀族用已知具体包探测）。
    pub probe_packages: &'static [&'static str],
    /// 用户覆盖写入键（精确包名或前缀 spec）。
    pub override_keys: &'static [&'static str],
}

const ALIPAY_PKGS: &[PackageSpec] = &[PackageSpec::Exact("com.eg.android.AlipayGphone")];
const WECHAT_PKGS: &[PackageSpec] = &[PackageSpec::Exact("com.tencent.mm")];
const JD_PKGS: &[PackageSpec] = &[
    PackageSpec::Exact("com.jingdong.app.mall"),
    PackageSpec::Exact("com.jd.jrapp"),
    PackageSpec::Exact("com.jd.waimai"),
];
const TAOBAO_PKGS: &[PackageSpec] = &[
    PackageSpec::Exact("com.taobao.taobao"),
    PackageSpec::Exact("com.tmall.wireless"),
];
const MEITUAN_PKGS: &[PackageSpec] = &[
    PackageSpec::Prefix("com.sankuai."),
    PackageSpec::Exact("com.dianping.v1"),
];
const DOUYIN_PKGS: &[PackageSpec] = &[PackageSpec::Prefix("com.ss.android.ugc.")];
const PDD_PKGS: &[PackageSpec] = &[PackageSpec::Exact("com.xunmeng.pinduoduo")];
const DCEP_PKGS: &[PackageSpec] = &[PackageSpec::Exact("cn.gov.pbc.dcep")];
const UNIONPAY_PKGS: &[PackageSpec] = &[PackageSpec::Exact("com.unionpay")];
const MYBANK_PKGS: &[PackageSpec] = &[PackageSpec::Exact("com.mybank.android.phone")];

/// 规则/包名事实全表（10 个应用；不含「是否正在采集」语义）。
pub static CANONICAL_APPS: &[AppSpec] = &[
    AppSpec {
        key: "alipay",
        packages: ALIPAY_PKGS,
        probe_packages: &["com.eg.android.AlipayGphone"],
        override_keys: &["com.eg.android.AlipayGphone"],
    },
    AppSpec {
        key: "wechat",
        packages: WECHAT_PKGS,
        probe_packages: &["com.tencent.mm"],
        override_keys: &["com.tencent.mm"],
    },
    AppSpec {
        key: "jd",
        packages: JD_PKGS,
        probe_packages: &["com.jingdong.app.mall", "com.jd.jrapp", "com.jd.waimai"],
        override_keys: &["com.jingdong.app.mall", "com.jd.jrapp", "com.jd.waimai"],
    },
    AppSpec {
        key: "taobao",
        packages: TAOBAO_PKGS,
        probe_packages: &["com.taobao.taobao", "com.tmall.wireless"],
        override_keys: &["com.taobao.taobao", "com.tmall.wireless"],
    },
    AppSpec {
        key: "meituan",
        packages: MEITUAN_PKGS,
        probe_packages: &[
            "com.sankuai.meituan",
            "com.sankuai.meituan.takeoutnew",
            "com.dianping.v1",
            "com.sankuai.youxuan",
        ],
        override_keys: &["com.sankuai.", "com.dianping.v1"],
    },
    AppSpec {
        key: "pdd",
        packages: PDD_PKGS,
        probe_packages: &["com.xunmeng.pinduoduo"],
        override_keys: &["com.xunmeng.pinduoduo"],
    },
    AppSpec {
        key: "dcep",
        packages: DCEP_PKGS,
        probe_packages: &["cn.gov.pbc.dcep"],
        override_keys: &["cn.gov.pbc.dcep"],
    },
    AppSpec {
        key: "unionpay",
        packages: UNIONPAY_PKGS,
        probe_packages: &["com.unionpay"],
        override_keys: &["com.unionpay"],
    },
    AppSpec {
        key: "douyin",
        packages: DOUYIN_PKGS,
        probe_packages: &["com.ss.android.ugc.aweme"],
        override_keys: &["com.ss.android.ugc."],
    },
    AppSpec {
        key: "mybank",
        packages: MYBANK_PKGS,
        probe_packages: &["com.mybank.android.phone"],
        override_keys: &["com.mybank.android.phone"],
    },
];

/// 活跃采集应用集合（照搬既有 `AUTO_APPS` 五项；不是从全表推导）。
pub static ACTIVE_WATCHED_APPS: &[(&str, &[&str])] = &[
    ("alipay", &["com.eg.android.AlipayGphone"]),
    ("wechat", &["com.tencent.mm"]),
    (
        "jd",
        &["com.jingdong.app.mall", "com.jd.jrapp", "com.jd.waimai"],
    ),
    ("taobao", &["com.taobao.taobao", "com.tmall.wireless"]),
    ("meituan", &["com.sankuai.", "com.dianping.v1"]),
];

/// 内置 OCR 前台白名单（与既有 `OcrForegroundResolver` 一致）。
pub static BUILTIN_OCR_PACKAGES: &[&str] = &["com.tencent.mm", "com.eg.android.AlipayGphone"];

/// 按 key 查 canonical 应用。
pub fn canonical_app(key: &str) -> Option<&'static AppSpec> {
    CANONICAL_APPS.iter().find(|app| app.key == key)
}

fn pkg_matches_pattern(pattern: &str, pkg: &str) -> bool {
    if pattern.ends_with('.') {
        pkg.starts_with(pattern)
    } else {
        pkg == pattern
    }
}

/// 全量（规则事实）包名查询：精确优先、再无则最长前缀；10 个应用均可返回 `Some`。
pub fn app_key_for_pkg(pkg: &str) -> Option<&'static str> {
    for app in CANONICAL_APPS {
        if app.packages.iter().any(|spec| match spec {
            PackageSpec::Exact(p) => *p == pkg,
            PackageSpec::Prefix(_) => false,
        }) {
            return Some(app.key);
        }
    }
    let mut best: Option<(usize, &'static str)> = None;
    for app in CANONICAL_APPS {
        for spec in app.packages {
            if let PackageSpec::Prefix(p) = spec {
                if pkg.starts_with(p) && best.is_none_or(|(len, _)| p.len() > len) {
                    best = Some((p.len(), app.key));
                }
            }
        }
    }
    best.map(|(_, key)| key)
}

/// 活跃（watched）包名查询：只看 `ACTIVE_WATCHED_APPS`。
pub fn watched_app_key_for_pkg(pkg: &str) -> Option<&'static str> {
    for (key, patterns) in ACTIVE_WATCHED_APPS {
        if patterns.iter().any(|p| pkg_matches_pattern(p, pkg)) {
            return Some(*key);
        }
    }
    None
}

/// 是否属于活跃采集集合。
pub fn is_watched_pkg(pkg: &str) -> bool {
    watched_app_key_for_pkg(pkg).is_some()
}

/// 活跃采集集合展开后的包/前缀列表（去重、保留大小写）。
pub fn active_watched_packages() -> Vec<&'static str> {
    let mut out = Vec::new();
    for (_, patterns) in ACTIVE_WATCHED_APPS {
        for p in *patterns {
            if !out.contains(p) {
                out.push(*p);
            }
        }
    }
    out
}

/// 内置通知可放行包（活跃包中既有 `notification_allowed` 覆盖的集合）。
pub fn builtin_notice_packages() -> Vec<&'static str> {
    vec![
        "com.tencent.mm",
        "com.eg.android.AlipayGphone",
        "com.jingdong.app.mall",
        "com.jd.jrapp",
        "com.jd.waimai",
        "com.sankuai.meituan",
        "com.sankuai.meituan.takeoutnew",
        "com.dianping.v1",
    ]
}

/// 规则版本约束摘要。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VersionSpec {
    /// 无版本约束。
    Any,
    /// versionName 前缀（只声明时校验）。
    Prefix(&'static str),
}

impl VersionSpec {
    /// `RuleVersionDto.kind` 稳定值。
    pub fn kind(self) -> &'static str {
        match self {
            VersionSpec::Any => "none",
            VersionSpec::Prefix(_) => "prefix",
        }
    }

    /// 前缀原文（仅 Prefix）。
    pub fn prefix(self) -> Option<&'static str> {
        match self {
            VersionSpec::Any => None,
            VersionSpec::Prefix(p) => Some(p),
        }
    }
}

/// 场景内单条候选规则元数据。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RuleMeta {
    /// 稳定规则 id。
    pub rule_id: &'static str,
    /// 声明方式。
    pub mode: RuleMode,
    /// 版本约束。
    pub version: VersionSpec,
}

/// 内置场景目录条目。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SceneSpec {
    /// 稳定 scene_id。
    pub id: &'static str,
    /// 所属 canonical 应用 key。
    pub app_key: &'static str,
    /// l10n 键（Rust 不写中文）。
    pub name_key: &'static str,
    /// 场景声明的方式（非空）。
    pub modes: &'static [RuleMode],
    /// 候选规则元数据。
    pub rules: &'static [RuleMeta],
}

const M_A11Y: RuleMode = RuleMode::A11y;
const M_NOTICE: RuleMode = RuleMode::Notice;
const M_OCR: RuleMode = RuleMode::Ocr;
const V_ANY: VersionSpec = VersionSpec::Any;
const V_WECHAT_OCR: VersionSpec = VersionSpec::Prefix("8.0.");

const fn meta(rule_id: &'static str, mode: RuleMode, version: VersionSpec) -> RuleMeta {
    RuleMeta {
        rule_id,
        mode,
        version,
    }
}

static WECHAT_PAY_RULES: &[RuleMeta] = &[
    meta("wechat.a11y.pay_success", M_A11Y, V_ANY),
    meta("wechat.notice.pay_success", M_NOTICE, V_ANY),
    meta("wechat.ocr.pay_detail", M_OCR, V_WECHAT_OCR),
    meta("wechat.ocr.pay_detail_en", M_OCR, V_WECHAT_OCR),
];
static WECHAT_RECEIVE_RULES: &[RuleMeta] = &[
    meta("wechat.a11y.receive", M_A11Y, V_ANY),
    meta("wechat.notice.receive", M_NOTICE, V_ANY),
    meta("wechat.ocr.receive_detail_en", M_OCR, V_WECHAT_OCR),
];
static WECHAT_RP_RECEIVE_RULES: &[RuleMeta] =
    &[meta("wechat.a11y.red_packet_receive", M_A11Y, V_ANY)];
static WECHAT_RP_SEND_RULES: &[RuleMeta] = &[meta("wechat.a11y.red_packet_send", M_A11Y, V_ANY)];
static WECHAT_TRANSFER_RULES: &[RuleMeta] = &[meta("wechat.a11y.transfer", M_A11Y, V_ANY)];
static WECHAT_BILL_RULES: &[RuleMeta] = &[
    meta("wechat.a11y.bill_detail", M_A11Y, V_ANY),
    meta("wechat.ocr.bill_detail", M_OCR, V_WECHAT_OCR),
];
static WECHAT_MERCHANT_RULES: &[RuleMeta] =
    &[meta("wechat.ocr.merchant_transfer", M_OCR, V_WECHAT_OCR)];

static ALIPAY_PAY_RULES: &[RuleMeta] = &[
    meta("alipay.a11y.pay_success", M_A11Y, V_ANY),
    meta("alipay.notice.pay_success", M_NOTICE, V_ANY),
];
static ALIPAY_TRANSFER_RULES: &[RuleMeta] = &[meta("alipay.a11y.transfer", M_A11Y, V_ANY)];
static ALIPAY_BILL_RULES: &[RuleMeta] = &[meta("alipay.a11y.bill_detail", M_A11Y, V_ANY)];
static ALIPAY_RECEIVE_RULES: &[RuleMeta] = &[meta("alipay.notice.receive", M_NOTICE, V_ANY)];
static ALIPAY_OCR_RULES: &[RuleMeta] = &[meta("alipay.ocr.bill_detail", M_OCR, V_ANY)];

static JD_PAY_RULES: &[RuleMeta] = &[
    meta("jd.a11y.pay_success", M_A11Y, V_ANY),
    meta("jd.notice.pay_success", M_NOTICE, V_ANY),
];
static JD_BILL_RULES: &[RuleMeta] = &[meta("jd.a11y.bill_detail", M_A11Y, V_ANY)];
static JD_RECEIVE_RULES: &[RuleMeta] = &[meta("jd.notice.receive", M_NOTICE, V_ANY)];

static MEITUAN_BILL_RULES: &[RuleMeta] = &[
    meta("meituan.a11y.bill_detail", M_A11Y, V_ANY),
    meta("meituan.notice.bill_detail", M_NOTICE, V_ANY),
];
static MEITUAN_RECEIVE_RULES: &[RuleMeta] = &[meta("meituan.notice.receive", M_NOTICE, V_ANY)];

static TAOBAO_PAY_RULES: &[RuleMeta] = &[meta("taobao.a11y.pay_success", M_A11Y, V_ANY)];
static DOUYIN_PAY_RULES: &[RuleMeta] = &[meta("douyin.a11y.pay_success", M_A11Y, V_ANY)];
static DOUYIN_BILL_RULES: &[RuleMeta] = &[meta("douyin.a11y.bill_detail", M_A11Y, V_ANY)];
static DOUYIN_RECEIVE_RULES: &[RuleMeta] = &[meta("douyin.notice.receive", M_NOTICE, V_ANY)];
static PDD_BILL_RULES: &[RuleMeta] = &[meta("pdd.a11y.bill_detail", M_A11Y, V_ANY)];
static DCEP_PAY_RULES: &[RuleMeta] = &[meta("dcep.a11y.pay_success", M_A11Y, V_ANY)];
static DCEP_BILL_RULES: &[RuleMeta] = &[meta("dcep.a11y.bill_detail", M_A11Y, V_ANY)];
static UNIONPAY_PAY_RULES: &[RuleMeta] = &[meta("unionpay.a11y.pay_success", M_A11Y, V_ANY)];
static UNIONPAY_BILL_RULES: &[RuleMeta] = &[meta("unionpay.a11y.bill_detail", M_A11Y, V_ANY)];
static MYBANK_PAY_RULES: &[RuleMeta] = &[meta("mybank.a11y.pay_success", M_A11Y, V_ANY)];
static MYBANK_TRANSFER_RULES: &[RuleMeta] = &[meta("mybank.a11y.transfer", M_A11Y, V_ANY)];
static MYBANK_BILL_RULES: &[RuleMeta] = &[meta("mybank.a11y.bill_detail", M_A11Y, V_ANY)];

const MODES_ALL: &[RuleMode] = &[M_A11Y, M_NOTICE, M_OCR];
const MODES_A11Y_NOTICE: &[RuleMode] = &[M_A11Y, M_NOTICE];
const MODES_A11Y_ONLY: &[RuleMode] = &[M_A11Y];
const MODES_NOTICE_ONLY: &[RuleMode] = &[M_NOTICE];
const MODES_A11Y_OCR: &[RuleMode] = &[M_A11Y, M_OCR];
const MODES_OCR_ONLY: &[RuleMode] = &[M_OCR];

/// 内置场景目录。
pub static SCENES: &[SceneSpec] = &[
    SceneSpec {
        id: "wechat.pay_success",
        app_key: "wechat",
        name_key: "autoSceneWechatPaySuccess",
        modes: MODES_ALL,
        rules: WECHAT_PAY_RULES,
    },
    SceneSpec {
        id: "wechat.receive",
        app_key: "wechat",
        name_key: "autoSceneWechatReceive",
        modes: MODES_ALL,
        rules: WECHAT_RECEIVE_RULES,
    },
    SceneSpec {
        id: "wechat.red_packet_receive",
        app_key: "wechat",
        name_key: "autoSceneWechatRedPacketReceive",
        modes: MODES_A11Y_ONLY,
        rules: WECHAT_RP_RECEIVE_RULES,
    },
    SceneSpec {
        id: "wechat.red_packet_send",
        app_key: "wechat",
        name_key: "autoSceneWechatRedPacketSend",
        modes: MODES_A11Y_ONLY,
        rules: WECHAT_RP_SEND_RULES,
    },
    SceneSpec {
        id: "wechat.transfer",
        app_key: "wechat",
        name_key: "autoSceneWechatTransfer",
        modes: MODES_A11Y_ONLY,
        rules: WECHAT_TRANSFER_RULES,
    },
    SceneSpec {
        id: "wechat.bill_detail",
        app_key: "wechat",
        name_key: "autoSceneWechatBillDetail",
        modes: MODES_A11Y_OCR,
        rules: WECHAT_BILL_RULES,
    },
    SceneSpec {
        id: "wechat.merchant_transfer",
        app_key: "wechat",
        name_key: "autoSceneWechatMerchantTransfer",
        modes: MODES_OCR_ONLY,
        rules: WECHAT_MERCHANT_RULES,
    },
    SceneSpec {
        id: "alipay.pay_success",
        app_key: "alipay",
        name_key: "autoSceneAlipayPaySuccess",
        modes: MODES_A11Y_NOTICE,
        rules: ALIPAY_PAY_RULES,
    },
    SceneSpec {
        id: "alipay.transfer",
        app_key: "alipay",
        name_key: "autoSceneAlipayTransfer",
        modes: MODES_A11Y_ONLY,
        rules: ALIPAY_TRANSFER_RULES,
    },
    SceneSpec {
        id: "alipay.bill_detail",
        app_key: "alipay",
        name_key: "autoSceneAlipayBillDetail",
        modes: MODES_A11Y_ONLY,
        rules: ALIPAY_BILL_RULES,
    },
    SceneSpec {
        id: "alipay.receive",
        app_key: "alipay",
        name_key: "autoSceneAlipayReceive",
        modes: MODES_NOTICE_ONLY,
        rules: ALIPAY_RECEIVE_RULES,
    },
    SceneSpec {
        id: "alipay.ocr_detail",
        app_key: "alipay",
        name_key: "autoSceneAlipayOcrDetail",
        modes: MODES_OCR_ONLY,
        rules: ALIPAY_OCR_RULES,
    },
    SceneSpec {
        id: "jd.pay_success",
        app_key: "jd",
        name_key: "autoSceneJdPaySuccess",
        modes: MODES_A11Y_NOTICE,
        rules: JD_PAY_RULES,
    },
    SceneSpec {
        id: "jd.bill_detail",
        app_key: "jd",
        name_key: "autoSceneJdBillDetail",
        modes: MODES_A11Y_ONLY,
        rules: JD_BILL_RULES,
    },
    SceneSpec {
        id: "jd.receive",
        app_key: "jd",
        name_key: "autoSceneJdReceive",
        modes: MODES_NOTICE_ONLY,
        rules: JD_RECEIVE_RULES,
    },
    SceneSpec {
        id: "meituan.bill_detail",
        app_key: "meituan",
        name_key: "autoSceneMeituanBillDetail",
        modes: MODES_A11Y_NOTICE,
        rules: MEITUAN_BILL_RULES,
    },
    SceneSpec {
        id: "meituan.receive",
        app_key: "meituan",
        name_key: "autoSceneMeituanReceive",
        modes: MODES_NOTICE_ONLY,
        rules: MEITUAN_RECEIVE_RULES,
    },
    SceneSpec {
        id: "taobao.pay_success",
        app_key: "taobao",
        name_key: "autoSceneTaobaoPaySuccess",
        modes: MODES_A11Y_ONLY,
        rules: TAOBAO_PAY_RULES,
    },
    SceneSpec {
        id: "douyin.pay_success",
        app_key: "douyin",
        name_key: "autoSceneDouyinPaySuccess",
        modes: MODES_A11Y_ONLY,
        rules: DOUYIN_PAY_RULES,
    },
    SceneSpec {
        id: "douyin.bill_detail",
        app_key: "douyin",
        name_key: "autoSceneDouyinBillDetail",
        modes: MODES_A11Y_ONLY,
        rules: DOUYIN_BILL_RULES,
    },
    SceneSpec {
        id: "douyin.receive",
        app_key: "douyin",
        name_key: "autoSceneDouyinReceive",
        modes: MODES_NOTICE_ONLY,
        rules: DOUYIN_RECEIVE_RULES,
    },
    SceneSpec {
        id: "pdd.bill_detail",
        app_key: "pdd",
        name_key: "autoScenePddBillDetail",
        modes: MODES_A11Y_ONLY,
        rules: PDD_BILL_RULES,
    },
    SceneSpec {
        id: "dcep.pay_success",
        app_key: "dcep",
        name_key: "autoSceneDcepPaySuccess",
        modes: MODES_A11Y_ONLY,
        rules: DCEP_PAY_RULES,
    },
    SceneSpec {
        id: "dcep.bill_detail",
        app_key: "dcep",
        name_key: "autoSceneDcepBillDetail",
        modes: MODES_A11Y_ONLY,
        rules: DCEP_BILL_RULES,
    },
    SceneSpec {
        id: "unionpay.pay_success",
        app_key: "unionpay",
        name_key: "autoSceneUnionpayPaySuccess",
        modes: MODES_A11Y_ONLY,
        rules: UNIONPAY_PAY_RULES,
    },
    SceneSpec {
        id: "unionpay.bill_detail",
        app_key: "unionpay",
        name_key: "autoSceneUnionpayBillDetail",
        modes: MODES_A11Y_ONLY,
        rules: UNIONPAY_BILL_RULES,
    },
    SceneSpec {
        id: "mybank.pay_success",
        app_key: "mybank",
        name_key: "autoSceneMybankPaySuccess",
        modes: MODES_A11Y_ONLY,
        rules: MYBANK_PAY_RULES,
    },
    SceneSpec {
        id: "mybank.transfer",
        app_key: "mybank",
        name_key: "autoSceneMybankTransfer",
        modes: MODES_A11Y_ONLY,
        rules: MYBANK_TRANSFER_RULES,
    },
    SceneSpec {
        id: "mybank.bill_detail",
        app_key: "mybank",
        name_key: "autoSceneMybankBillDetail",
        modes: MODES_A11Y_ONLY,
        rules: MYBANK_BILL_RULES,
    },
];

/// 稳定场景标识（内置场景枚举 + 订阅自定义 scene_id）。
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum SceneId {
    /// 无场景/忽略页。
    Unknown,
    /// 微信支付成功。
    WechatPaySuccess,
    /// 微信收款到账。
    WechatReceive,
    /// 微信收红包。
    WechatRedPacketReceive,
    /// 微信发红包。
    WechatRedPacketSend,
    /// 微信转账与提现。
    WechatTransfer,
    /// 微信账单详情。
    WechatBillDetail,
    /// 微信商家转账。
    WechatMerchantTransfer,
    /// 支付宝支付成功。
    AlipayPaySuccess,
    /// 支付宝转账与提现。
    AlipayTransfer,
    /// 支付宝账单详情。
    AlipayBillDetail,
    /// 支付宝收款到账（通知）。
    AlipayReceive,
    /// 支付宝截图 OCR 详情。
    AlipayOcrDetail,
    /// 京东支付成功。
    JdPaySuccess,
    /// 京东账单详情。
    JdBillDetail,
    /// 京东收款（通知）。
    JdReceive,
    /// 美团账单详情。
    MeituanBillDetail,
    /// 美团收款（通知）。
    MeituanReceive,
    /// 淘宝支付成功。
    TaobaoPaySuccess,
    /// 抖音支付成功。
    DouyinPaySuccess,
    /// 抖音账单详情。
    DouyinBillDetail,
    /// 抖音收款（通知）。
    DouyinReceive,
    /// 拼多多账单详情。
    PddBillDetail,
    /// 数字人民币支付成功。
    DcepPaySuccess,
    /// 数字人民币账单详情。
    DcepBillDetail,
    /// 云闪付支付成功。
    UnionpayPaySuccess,
    /// 云闪付账单详情。
    UnionpayBillDetail,
    /// 网商银行支付成功。
    MybankPaySuccess,
    /// 网商银行转账。
    MybankTransfer,
    /// 网商银行账单详情。
    MybankBillDetail,
    /// 订阅自定义 scene_id。
    Subscription(String),
}

impl SceneId {
    /// 稳定 scene_id 字符串（Unknown 返回空串，Subscription 返回原 id）。
    pub fn as_str(&self) -> &str {
        match self {
            SceneId::Unknown => "",
            SceneId::WechatPaySuccess => "wechat.pay_success",
            SceneId::WechatReceive => "wechat.receive",
            SceneId::WechatRedPacketReceive => "wechat.red_packet_receive",
            SceneId::WechatRedPacketSend => "wechat.red_packet_send",
            SceneId::WechatTransfer => "wechat.transfer",
            SceneId::WechatBillDetail => "wechat.bill_detail",
            SceneId::WechatMerchantTransfer => "wechat.merchant_transfer",
            SceneId::AlipayPaySuccess => "alipay.pay_success",
            SceneId::AlipayTransfer => "alipay.transfer",
            SceneId::AlipayBillDetail => "alipay.bill_detail",
            SceneId::AlipayReceive => "alipay.receive",
            SceneId::AlipayOcrDetail => "alipay.ocr_detail",
            SceneId::JdPaySuccess => "jd.pay_success",
            SceneId::JdBillDetail => "jd.bill_detail",
            SceneId::JdReceive => "jd.receive",
            SceneId::MeituanBillDetail => "meituan.bill_detail",
            SceneId::MeituanReceive => "meituan.receive",
            SceneId::TaobaoPaySuccess => "taobao.pay_success",
            SceneId::DouyinPaySuccess => "douyin.pay_success",
            SceneId::DouyinBillDetail => "douyin.bill_detail",
            SceneId::DouyinReceive => "douyin.receive",
            SceneId::PddBillDetail => "pdd.bill_detail",
            SceneId::DcepPaySuccess => "dcep.pay_success",
            SceneId::DcepBillDetail => "dcep.bill_detail",
            SceneId::UnionpayPaySuccess => "unionpay.pay_success",
            SceneId::UnionpayBillDetail => "unionpay.bill_detail",
            SceneId::MybankPaySuccess => "mybank.pay_success",
            SceneId::MybankTransfer => "mybank.transfer",
            SceneId::MybankBillDetail => "mybank.bill_detail",
            SceneId::Subscription(id) => id.as_str(),
        }
    }

    /// 是否为内置场景（非 Unknown/自定义）。
    pub fn is_builtin(&self) -> bool {
        !matches!(self, SceneId::Unknown | SceneId::Subscription(_))
    }

    /// 由字符串解析内置场景；非内置返回 None（订阅场景由调用方按需构造）。
    pub fn builtin_from_str(id: &str) -> Option<Self> {
        Some(match id {
            "wechat.pay_success" => SceneId::WechatPaySuccess,
            "wechat.receive" => SceneId::WechatReceive,
            "wechat.red_packet_receive" => SceneId::WechatRedPacketReceive,
            "wechat.red_packet_send" => SceneId::WechatRedPacketSend,
            "wechat.transfer" => SceneId::WechatTransfer,
            "wechat.bill_detail" => SceneId::WechatBillDetail,
            "wechat.merchant_transfer" => SceneId::WechatMerchantTransfer,
            "alipay.pay_success" => SceneId::AlipayPaySuccess,
            "alipay.transfer" => SceneId::AlipayTransfer,
            "alipay.bill_detail" => SceneId::AlipayBillDetail,
            "alipay.receive" => SceneId::AlipayReceive,
            "alipay.ocr_detail" => SceneId::AlipayOcrDetail,
            "jd.pay_success" => SceneId::JdPaySuccess,
            "jd.bill_detail" => SceneId::JdBillDetail,
            "jd.receive" => SceneId::JdReceive,
            "meituan.bill_detail" => SceneId::MeituanBillDetail,
            "meituan.receive" => SceneId::MeituanReceive,
            "taobao.pay_success" => SceneId::TaobaoPaySuccess,
            "douyin.pay_success" => SceneId::DouyinPaySuccess,
            "douyin.bill_detail" => SceneId::DouyinBillDetail,
            "douyin.receive" => SceneId::DouyinReceive,
            "pdd.bill_detail" => SceneId::PddBillDetail,
            "dcep.pay_success" => SceneId::DcepPaySuccess,
            "dcep.bill_detail" => SceneId::DcepBillDetail,
            "unionpay.pay_success" => SceneId::UnionpayPaySuccess,
            "unionpay.bill_detail" => SceneId::UnionpayBillDetail,
            "mybank.pay_success" => SceneId::MybankPaySuccess,
            "mybank.transfer" => SceneId::MybankTransfer,
            "mybank.bill_detail" => SceneId::MybankBillDetail,
            _ => return None,
        })
    }

    /// 由内置或订阅 scene_id 构造（内置命中枚举，否则 Subscription）。
    pub fn from_scene_str(id: &str) -> Self {
        Self::builtin_from_str(id).unwrap_or_else(|| SceneId::Subscription(id.to_string()))
    }
}

/// 按稳定 scene_id 查内置目录条目。
pub fn scene_spec(id: &str) -> Option<&'static SceneSpec> {
    SCENES.iter().find(|scene| scene.id == id)
}

/// 是否为内置场景 id。
pub fn is_builtin_scene_id(id: &str) -> bool {
    scene_spec(id).is_some()
}

/// 内置场景是否声明某方式。
pub fn builtin_scene_declares_mode(scene_id: &str, mode: RuleMode) -> bool {
    scene_spec(scene_id).is_some_and(|scene| scene.modes.contains(&mode))
}

/// 某 canonical 应用的内置场景列表。
pub fn scenes_for_app(app_key: &'static str) -> impl Iterator<Item = &'static SceneSpec> {
    SCENES.iter().filter(move |scene| scene.app_key == app_key)
}

/// 场景 id 字符串是否合法（`[A-Za-z0-9_.:-]`、长度 ≤128）。
pub fn is_valid_scene_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 128
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b':' | b'-'))
}

/// 包名规格是否合法（精确包名或前缀 spec；`[A-Za-z0-9_.-]+`，不以点开头/结尾单点）。
pub fn is_valid_pkg_spec(spec: &str) -> bool {
    if spec.is_empty()
        || spec.len() > 128
        || !spec
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-'))
    {
        return false;
    }
    // 前缀 spec 以 `.` 结尾，但 `..` / 以 `.` 开头视为非法。
    if spec.starts_with('.') || spec.contains("..") {
        return false;
    }
    if spec.ends_with('.') {
        let body = spec.strip_suffix('.').unwrap_or(spec);
        return spec.len() > 1 && !body.ends_with('.');
    }
    true
}

/// 可选方式 token 解析（覆盖/订阅共用，规范化小写）。
pub fn parse_mode_token(value: &str) -> Option<RuleMode> {
    RuleMode::parse_str(value)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn canonical_covers_ten_apps_and_active_five() {
        assert_eq!(CANONICAL_APPS.len(), 10);
        for key in [
            "alipay", "wechat", "jd", "taobao", "meituan", "pdd", "dcep", "unionpay", "douyin",
            "mybank",
        ] {
            assert!(canonical_app(key).is_some(), "missing {key}");
        }
        assert_eq!(ACTIVE_WATCHED_APPS.len(), 5);
        assert_eq!(active_watched_packages().len(), 9);
        assert_eq!(
            BUILTIN_OCR_PACKAGES,
            &["com.tencent.mm", "com.eg.android.AlipayGphone"]
        );
    }

    #[test]
    fn canonical_vs_watched_queries_are_separate() {
        assert_eq!(app_key_for_pkg("com.xunmeng.pinduoduo"), Some("pdd"));
        assert_eq!(watched_app_key_for_pkg("com.xunmeng.pinduoduo"), None);
        assert!(!is_watched_pkg("com.xunmeng.pinduoduo"));
        assert_eq!(
            app_key_for_pkg("com.sankuai.meituan.takeoutnew"),
            Some("meituan")
        );
        assert_eq!(
            watched_app_key_for_pkg("com.sankuai.meituan.takeoutnew"),
            Some("meituan")
        );
        assert_eq!(app_key_for_pkg("com.tencent.mm"), Some("wechat"));
        assert_eq!(watched_app_key_for_pkg("com.tencent.mm"), Some("wechat"));
    }

    #[test]
    fn prefix_packages_end_with_dot_and_match_package_boundary() {
        for app in CANONICAL_APPS {
            for spec in app.packages {
                if let PackageSpec::Prefix(p) = spec {
                    assert!(
                        p.ends_with('.'),
                        "{} prefix must end with dot: {p}",
                        app.key
                    );
                    assert!(spec.matches(&format!("{p}aweme")), "{}", app.key);
                    assert!(
                        !spec.matches(p.trim_end_matches('.')),
                        "{} bare prefix must not match",
                        app.key
                    );
                    assert!(
                        !spec.matches(&format!("{}x", p.trim_end_matches('.'))),
                        "{} adjacent package name must not match",
                        app.key
                    );
                }
            }
            for key in app.override_keys {
                let matches_pkg = app.packages.iter().any(|spec| match spec {
                    PackageSpec::Exact(p) => p == key,
                    PackageSpec::Prefix(p) => p == key,
                });
                assert!(
                    matches_pkg,
                    "{} override key not in packages: {key}",
                    app.key
                );
            }
        }
        assert_eq!(app_key_for_pkg("com.ss.android.ugc.aweme"), Some("douyin"));
        assert_eq!(app_key_for_pkg("com.ss.android.ugc"), None);
        assert_eq!(app_key_for_pkg("com.ss.android.ugcx"), None);
        let Some(douyin) = canonical_app("douyin") else {
            panic!("douyin missing from canonical catalog");
        };
        assert_eq!(douyin.override_keys, &["com.ss.android.ugc."]);
        assert!(douyin
            .packages
            .iter()
            .all(|spec| spec.matches("com.ss.android.ugc.aweme")));
    }

    #[test]
    fn scene_ids_unique_and_modes_declared() {
        let mut ids = Vec::new();
        for scene in SCENES {
            assert!(!ids.contains(&scene.id), "duplicate scene {}", scene.id);
            ids.push(scene.id);
            assert!(!scene.modes.is_empty());
            assert!(!scene.name_key.is_empty());
            assert!(canonical_app(scene.app_key).is_some());
            for rule in scene.rules {
                assert!(
                    scene.modes.contains(&rule.mode),
                    "rule {} mode not declared in {}",
                    rule.rule_id,
                    scene.id
                );
            }
        }
        assert_eq!(
            SceneId::builtin_from_str("wechat.pay_success"),
            Some(SceneId::WechatPaySuccess)
        );
        assert!(is_valid_scene_id("custom.scene:1"));
        assert!(!is_valid_scene_id(""));
        assert!(is_valid_pkg_spec("com.sankuai."));
        assert!(!is_valid_pkg_spec(".bad"));
        assert!(!is_valid_pkg_spec("bad..pkg"));
    }
}
