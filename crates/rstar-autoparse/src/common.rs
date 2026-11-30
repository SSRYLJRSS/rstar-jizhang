//! 公共解析设施（移植自原 App `a4/e.java`，见 docs/research/app-autoparser.md §1/§5）。

use crate::PageKind;

/// 金额文本有效性（原 e.t）：`^-?([1-9]\d*\.\d*|0\.\d*[1-9]\d*|0?\.0+|0)$` 或 `^(-?[1-9]\d*)|0$` + 上限。
pub fn is_amount_text(s: &str) -> bool {
    let neg = s.starts_with('-');
    let body = s.strip_prefix('-').unwrap_or(s);
    let digits = |v: &str| !v.is_empty() && v.chars().all(|c| c.is_ascii_digit());
    // 整数分支 ^(-?[1-9]\d*)|0$
    let int_re = if neg {
        digits(body) && !body.starts_with('0')
    } else {
        body == "0" || (digits(body) && !body.starts_with('0'))
    };
    // 小数分支 ^-?( [1-9]\d*\.\d* | 0\.\d*[1-9]\d* | 0?\.0+ )$
    let dec = match body.split_once('.') {
        Some((i, f)) => {
            (digits(i) && !i.starts_with('0') && digits(f))
                || (i == "0"
                    && !f.is_empty()
                    && f.chars().all(|c| c.is_ascii_digit())
                    && f.chars().any(|c| c != '0'))
                || ((i.is_empty() || i == "0") && !f.is_empty() && f.chars().all(|c| c == '0'))
        }
        None => false,
    };
    let ok = if s.contains('.') { dec } else { int_re };
    ok && parse_amount(s)
        .map(|v| v.abs() <= 999_999_900)
        .unwrap_or(false)
}

/// 金额文本 → 分（i64）。四舍五入到分（原 q2.d.A 的行为按分值化实现）。
pub fn parse_amount(s: &str) -> Option<i64> {
    let t = s.trim();
    let neg = t.starts_with('-');
    let body = t.strip_prefix('-').unwrap_or(t);
    let (yuan, fen) = match body.split_once('.') {
        Some((y, f)) => {
            let mut f2 = f.to_string();
            while f2.len() < 2 {
                f2.push('0');
            }
            // 第三位四舍五入
            let (keep, rest) = f2.split_at(2);
            let mut cents: i64 = keep.parse().ok()?;
            if let Some(r) = rest.chars().next() {
                if r.is_ascii_digit() && r >= '5' {
                    cents += 1;
                }
            }
            (y.parse::<i64>().ok()?, cents)
        }
        None => (body.parse::<i64>().ok()?, 0),
    };
    let v = yuan.checked_mul(100)?.checked_add(fen)?;
    Some(if neg { -v } else { v })
}

/// 噪声过滤（原 e.i）：空/¥/￥/含空格/纯 ASCII 符号数字串 → 视为"跳过"。
pub fn is_noise_token(s: &str) -> bool {
    if s.is_empty() || s == "¥" || s == "￥" {
        return true;
    }
    if s.contains(' ') {
        return false; // 原逻辑：含空格 → false（不当作金额跳过，但仍不参与抽取）
    }
    s.chars()
        .all(|c| c.is_ascii_alphanumeric() || "+/=-_.*~!@#$%^&()[]{}|;:,<>?\\\"'".contains(c))
}

/// 自我保护（原 e.g）：识别自家界面，避免自触发。
pub fn is_own_ui(texts: &[String]) -> bool {
    if texts.len() >= 4 {
        let a = &texts[1];
        let b = &texts[2];
        let last = &texts[texts.len() - 1];
        if a == "支出" && b == "收入" && last == "保存" {
            return true;
        }
    }
    // 自家通知（标题为应用名 + 「该账单已添加」）：新品牌 R星记账/Rstar，
    // 旧品牌 小星记账 仍识别，避免改名前的残留通知触发二次记账。
    if texts.len() >= 2
        && matches!(texts[0].as_str(), "R星记账" | "Rstar" | "小星记账")
        && texts[1] == "该账单已添加"
    {
        return true;
    }
    false
}

/// 忽略页清单（原 e.h）：这些 activity/页面特征直接跳过解析。
pub fn is_ignored_page(package: &str, activity: &str, texts: &[String]) -> bool {
    let act_matches = |a: &str| activity == a;
    match package {
        "com.unionpay" if act_matches("com.unionpay.activity.UPActivityMain") => return true,
        "com.tencent.mm" if act_matches("com.tencent.mm.ui.LauncherUI") => {
            // 微信主界面仍可能在聊天里打开账单页：仅在含浮窗/搜索特征时忽略
            if has_all(texts, &["浮窗"]) && has_all(texts, &["搜索"]) {
                return true;
            }
        }
        "com.eg.android.AlipayGphone" => {
            if act_matches("com.alipay.mobile.bill.list.ui.BillMainListActivity")
                || act_matches("com.eg.android.AlipayGphone.AlipayLogin")
                || act_matches("com.alipay.mobile.quinox.LauncherActivity")
            {
                return true;
            }
            if has_all(texts, &["扫一扫"]) && has_all(texts, &["收付款"]) {
                return true;
            }
            if has_all(texts, &["发红包"]) && has_all(texts, &["向TA转账"]) {
                return true;
            }
        }
        _ => {}
    }
    // 通用首页类 activity（无视包名）
    const IGNORED_ACTS: &[&str] = &[
        "com.jd.jrapp.bm.mainbox.main.MainActivity",
        "com.sankuai.waimai.business.page.homepage.MainActivity",
        "com.meituan.android.pt.homepage.activity.MainActivity",
        "com.xunmeng.pinduoduo.ui.activity.HomeActivity",
        "com.ss.android.ugc.aweme.wallet.ui.WalletActivity",
        "com.ss.android.ugc.aweme.main.MainActivity",
        "com.ss.android.ugc.live.main.MainActivity",
        "com.ss.android.ugc.live.wallet.ui.WalletAndDiamondActivity",
        "com.taobao.tao.TBMainActivity",
        "cn.gov.pbc.dcep.main.activity.MainActivity",
        "com.ss.android.ugc.aweme.splash.SplashActivity",
    ];
    if IGNORED_ACTS.iter().any(|a| act_matches(a)) {
        return true;
    }
    if act_matches("com.tmall.wireless.maintab.module.TMMainTabActivity")
        && texts.first().map(|t| t != "购物车").unwrap_or(false)
    {
        return true;
    }
    // 云闪付首页"账单/全部"
    if package == "com.unionpay" && texts.len() > 2 && texts[0] == "账单" && texts[1] == "全部"
    {
        return true;
    }
    false
}

/// 去重窗口参数（原 e.j）：同金额(from=auto, ±2 元内) 60 秒视为重复。
pub const DEDUP_WINDOW_MS: i64 = 60_000;
/// 金额去重下界偏移（d-2.0 元）
pub const DEDUP_AMOUNT_SLACK_CENTS: i64 = 200;

/// 页面指纹（原 AutoService.g）：≤20 字符节点以 '#' 连接（用于同页相似度）。
pub fn fingerprint(texts: &[String]) -> String {
    let mut it = texts.iter();
    let mut sb = match it.next() {
        Some(first) => first.clone(),
        None => return String::new(),
    };
    let mut size = texts.len();
    if size > 5 {
        size -= 2;
    }
    for t in texts.iter().take(size).skip(1) {
        if t.is_empty() || t.chars().count() <= 20 {
            sb.push('#');
            sb.push_str(t);
        }
    }
    sb
}

/// 前缀相似度（原 AutoService.f）：公共前缀比例 ≥0.5 视为同页。
pub fn same_page(a: &str, b: &str) -> bool {
    let ac: Vec<char> = a.chars().collect();
    let bc: Vec<char> = b.chars().collect();
    let min = ac.len().min(bc.len());
    if min == 0 {
        return false;
    }
    let mut same = 0usize;
    for i in 0..min {
        if ac[i] == bc[i] {
            same += 1;
        } else {
            break;
        }
    }
    // 前缀比例 ≥ 0.5（整数运算避免浮点）
    same * 2 >= min
}

/// 通用判定工具：texts 是否包含任一关键词（原 k0.a.w：完全相等的节点）。
pub fn has_any(texts: &[String], keys: &[&str]) -> bool {
    keys.iter().any(|k| texts.iter().any(|t| t == k))
}

/// texts 是否包含全部关键词。
pub fn has_all(texts: &[String], keys: &[&str]) -> bool {
    keys.iter().all(|k| texts.iter().any(|t| t == k))
}

/// texts 是否存在以 key 开头的节点（原 k0.a.t/s：starts_with 变体）。
pub fn has_prefix(texts: &[String], key: &str) -> bool {
    texts.iter().any(|t| t.starts_with(key))
}

/// texts 是否存在包含 key 的节点（原 k0.a.q）。
pub fn has_contains(texts: &[String], key: &str) -> bool {
    texts.iter().any(|t| t.contains(key))
}

/// 查找等于 key 的第一个下标（原 k0.a.x）。
pub fn index_of(texts: &[String], key: &str) -> Option<usize> {
    texts.iter().position(|t| t == key)
}

/// 页面类型展示名（测试与日志用）。
pub fn page_kind_name(p: PageKind) -> &'static str {
    match p {
        PageKind::PaySuccess => "支付成功",
        PageKind::ReceiveSuccess => "收款成功",
        PageKind::TransferSuccess => "转账",
        PageKind::BillDetail => "账单详情",
        PageKind::Unknown => "未识别",
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)] // 测试断言允许 unwrap
    use super::*;

    #[test]
    fn amounts() {
        assert!(is_amount_text("23.45"));
        assert!(is_amount_text("-1"));
        assert!(is_amount_text("0.05"));
        assert!(!is_amount_text("12."));
        assert!(!is_amount_text("12,345"));
        assert!(!is_amount_text("hello"));
        assert!(!is_amount_text("99999999"));
        assert_eq!(parse_amount("23.45"), Some(2345));
        assert_eq!(parse_amount("23.4"), Some(2340));
        assert_eq!(parse_amount("23.456"), Some(2346)); // 四舍五入
        assert_eq!(parse_amount("-2"), Some(-200));
        assert_eq!(parse_amount("100"), Some(10000));
    }

    #[test]
    fn noise_and_own_ui() {
        assert!(is_noise_token("¥"));
        assert!(!is_noise_token("微信支付"));
        let own = vec!["小星记账".to_string(), "该账单已添加".to_string()];
        assert!(is_own_ui(&own), "旧品牌通知也应识别");
        let own_new = vec!["R星记账".to_string(), "该账单已添加".to_string()];
        assert!(is_own_ui(&own_new), "新品牌通知应识别");
        let own_en = vec!["Rstar".to_string(), "该账单已添加".to_string()];
        assert!(is_own_ui(&own_en), "英文品牌通知应识别");
        let own2 = vec!["x".into(), "支出".into(), "收入".into(), "保存".into()];
        assert!(is_own_ui(&own2));
    }

    #[test]
    fn fingerprints() {
        let t = vec![
            "支付成功".to_string(),
            "¥23.45".to_string(),
            "完成".to_string(),
        ];
        assert_eq!(fingerprint(&t), "支付成功#¥23.45#完成");
        assert!(same_page("支付成功#完成", "支付成功#返回"));
        assert!(!same_page("账单详情", "零钱提现"));
    }

    #[test]
    fn helpers() {
        let t = vec![
            "支付成功".to_string(),
            "交易方式".to_string(),
            "完成".to_string(),
        ];
        assert!(has_all(&t, &["支付成功", "完成"]));
        assert!(has_any(&t, &["交易方式", "付款方式"]));
        assert_eq!(index_of(&t, "交易方式"), Some(1));
        assert!(has_prefix(&t, "交易"));
    }
}
