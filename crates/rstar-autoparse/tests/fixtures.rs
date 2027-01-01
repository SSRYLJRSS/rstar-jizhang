//! 真机采集 fixture 回归测试。
//!
//! 每个 `tests/fixtures/*.fixture` 描述一次屏幕/通知采集，格式为逐行 `key: value`：
//!
//! ```text
//! name: alipay_msp_pay_success      # 必填，唯一
//! channel: page                     # page（默认）| notification
//! package: com.eg.android.AlipayGphone
//! activity: com.alipay...Activity   # page 通道必填
//! expect: expense                   # expense | income | transfer | none
//! amount: 2345                      # 分；expect=none 时可省略
//! account: 支付宝                    # 可选：期望的账户名（归一后）
//! note: 肯德基                        # 可选：备注包含该子串
//! versionName: 8.0.80               # 可选：版本证据；缺省为未知
//! versionCode: 3239                 # 可选：版本证据（整数）；旧版微信 a11y 样例显式 <= 3239
//! text: 支付成功                     # 可重复；notification 通道第一行是标题
//! ```
//!
//! 新增真机样例只需加文件，不改代码；类型写错/未知键会直接失败，避免样例静默失效。

#![allow(clippy::unwrap_used, clippy::expect_used)]

use std::fs;
use std::path::PathBuf;

use rstar_autoparse::overrides::Overrides;
use rstar_autoparse::v1json::{parse_raw, MAX_JSON_BYTES};
use rstar_autoparse::v2compile::compile_v2_pack;
use rstar_autoparse::{
    parse_candidates_with_overrides, parse_notification_candidates_with_overrides, PageInput,
    RuleCandidates, VersionInfo,
};
use rstar_core::BillKind;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Channel {
    Page,
    Notification,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Expect {
    Expense,
    Income,
    Transfer,
    None,
}

#[derive(Debug)]
struct Fixture {
    name: String,
    channel: Channel,
    package: String,
    activity: String,
    expect: Expect,
    amount: Option<i64>,
    account: Option<String>,
    note: Option<String>,
    version_name: Option<String>,
    version_code: Option<i64>,
    texts: Vec<String>,
}

fn parse_fixture(path: &PathBuf) -> Fixture {
    let raw = fs::read_to_string(path).unwrap_or_else(|e| panic!("读取 {path:?} 失败: {e}"));
    let mut fx = Fixture {
        name: String::new(),
        channel: Channel::Page,
        package: String::new(),
        activity: String::new(),
        expect: Expect::None,
        amount: None,
        account: None,
        note: None,
        version_name: None,
        version_code: None,
        texts: Vec::new(),
    };
    let mut expect_set = false;
    for (lineno, line) in raw.lines().enumerate() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let Some((key, value)) = line.split_once(':') else {
            panic!("{path:?}:{} 缺少 `key: value` 分隔符: {line}", lineno + 1);
        };
        let value = value.trim();
        match key.trim() {
            "name" => fx.name = value.to_string(),
            "channel" => {
                fx.channel = match value {
                    "page" => Channel::Page,
                    "notification" => Channel::Notification,
                    other => panic!("{path:?}:{} 未知 channel: {other}", lineno + 1),
                }
            }
            "package" => fx.package = value.to_string(),
            "activity" => fx.activity = value.to_string(),
            "expect" => {
                expect_set = true;
                fx.expect = match value {
                    "expense" => Expect::Expense,
                    "income" => Expect::Income,
                    "transfer" => Expect::Transfer,
                    "none" => Expect::None,
                    other => panic!("{path:?}:{} 未知 expect: {other}", lineno + 1),
                }
            }
            "amount" => {
                fx.amount =
                    Some(value.parse().unwrap_or_else(|_| {
                        panic!("{path:?}:{} 金额不是整数分: {value}", lineno + 1)
                    }))
            }
            "account" => fx.account = Some(value.to_string()),
            "note" => fx.note = Some(value.to_string()),
            "versionName" => fx.version_name = Some(value.to_string()),
            "versionCode" => {
                fx.version_code = Some(value.parse().unwrap_or_else(|_| {
                    panic!("{path:?}:{} versionCode 不是整数: {value}", lineno + 1)
                }))
            }
            "text" => fx.texts.push(value.to_string()),
            other => panic!("{path:?}:{} 未知键: {other}", lineno + 1),
        }
    }
    assert!(!fx.name.is_empty(), "{path:?} 缺少 name");
    assert!(!fx.package.is_empty(), "{path:?} 缺少 package");
    assert!(expect_set, "{path:?} 缺少 expect（none 也要显式写）");
    assert!(!fx.texts.is_empty(), "{path:?} 至少需要一条 text");
    if fx.channel == Channel::Page {
        assert!(!fx.activity.is_empty(), "{path:?} page 通道缺少 activity");
    }
    if fx.expect == Expect::None {
        assert!(fx.amount.is_none(), "{path:?} expect=none 不应写 amount");
    } else {
        assert!(fx.amount.is_some(), "{path:?} 缺少 amount");
    }
    fx
}

fn fixture_paths() -> Vec<PathBuf> {
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures");
    let mut out: Vec<PathBuf> = fs::read_dir(&dir)
        .unwrap_or_else(|e| panic!("读取 fixture 目录 {dir:?} 失败: {e}"))
        .filter_map(|e| e.ok())
        .map(|e| e.path())
        .filter(|p| p.extension().is_some_and(|e| e == "fixture"))
        .collect();
    out.sort();
    assert!(!out.is_empty(), "fixtures 目录为空");
    out
}

fn official_v2_pack() -> rstar_autoparse::V2CompiledPack {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("..")
        .join("..")
        .join("rules-source")
        .join("official-v2.json");
    let raw = fs::read(&path).unwrap_or_else(|e| panic!("读取 {path:?} 失败: {e}"));
    let doc = parse_raw(&raw, MAX_JSON_BYTES).expect("parse official-v2.json");
    compile_v2_pack(&doc).expect("compile official-v2.json v2 AST");
    let pack = compile_v2_pack(&doc).expect("compile official-v2.json rule pack");
    assert_eq!(pack.schema, 2, "official-v2.json must compile as schema 2");
    pack
}

#[test]
fn fixtures_match_expectations() {
    let pack = official_v2_pack();
    let subscriptions = [pack];
    let candidates = RuleCandidates {
        compat_rules: None,
        subscriptions: &subscriptions,
        preferred_pack_id: None,
    };
    let overrides = Overrides::empty();
    let mut failures = Vec::new();
    for path in fixture_paths() {
        let fx = parse_fixture(&path);
        let version = VersionInfo::normalized(fx.version_name.as_deref(), fx.version_code);
        let out = match fx.channel {
            Channel::Page => parse_candidates_with_overrides(
                PageInput {
                    version,
                    package: &fx.package,
                    activity: &fx.activity,
                    texts: &fx.texts,
                    now_ms: 1_760_000_000_000,
                    utc_offset_ms: 0,
                    hour: 12,
                    extra_ali_activities: &[],
                },
                &candidates,
                &overrides,
            ),
            Channel::Notification => parse_notification_candidates_with_overrides(
                &fx.package,
                &fx.texts,
                1_760_000_000_000,
                12,
                version,
                &candidates,
                &overrides,
            ),
        };
        let mut fail =
            |msg: String| failures.push(format!("{} ({}): {msg}", fx.name, path.display()));
        match (fx.expect, out.draft.as_ref()) {
            (Expect::None, None) => {}
            (Expect::None, Some(d)) => {
                fail(format!("期望不记账，实际 {:?} {} 分", d.kind, d.amount));
            }
            (_, None) => {
                fail(format!(
                    "期望 {:?}，实际无草稿（page={:?}）",
                    fx.expect, out.page
                ));
            }
            (want, Some(d)) => {
                let kind_ok = matches!(
                    (want, d.kind),
                    (Expect::Expense, BillKind::Expense)
                        | (Expect::Income, BillKind::Income)
                        | (Expect::Transfer, BillKind::Transfer)
                );
                if !kind_ok {
                    fail(format!("方向不符：期望 {want:?}，实际 {:?}", d.kind));
                }
                if let Some(amount) = fx.amount {
                    if d.amount != amount {
                        fail(format!("金额不符：期望 {amount} 分，实际 {} 分", d.amount));
                    }
                }
                if let Some(account) = fx.account.as_deref() {
                    if out.account_name.as_deref() != Some(account) {
                        fail(format!(
                            "账户不符：期望 {account}，实际 {:?}",
                            out.account_name
                        ));
                    }
                }
                if let Some(note) = fx.note.as_deref() {
                    if !d.note.contains(note) {
                        fail(format!("备注不含 {note}：{:?}", d.note));
                    }
                }
            }
        }
    }
    assert!(
        failures.is_empty(),
        "fixture 失败:\n{}",
        failures.join("\n")
    );
}
