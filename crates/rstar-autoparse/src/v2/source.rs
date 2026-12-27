//! `emit.sourcePolicy` 运行期来源派生（规范 §6.10）。

use crate::catalog::RuleMode;
use crate::v2::ir::V2SourcePolicy;
use crate::PageKind;

/// 官方规则包稳定 ID。
pub(crate) const OFFICIAL_PACK_ID: &str = "rstar.official";

/// 按包 ID、规则 ID、模式、来源包名、页面类型与 `sourcePolicy` 派生草稿 `source`。
#[allow(dead_code)]
pub(crate) fn derive_source(
    pack_id: &str,
    rule_id: &str,
    mode: RuleMode,
    package: &str,
    page: PageKind,
    policy: V2SourcePolicy,
) -> String {
    if pack_id != OFFICIAL_PACK_ID {
        return format!("auto:sub:{pack_id}:{rule_id}");
    }
    match policy {
        V2SourcePolicy::RedPacketIn => "auto:wechat:redpacket_in".to_string(),
        V2SourcePolicy::RedPacketOut => "auto:wechat:redpacket_out".to_string(),
        V2SourcePolicy::Default => match mode {
            RuleMode::A11y => format!(
                "auto:{}:{}",
                package.rsplit('.').next().unwrap_or(package),
                crate::common::page_kind_name(page),
            ),
            RuleMode::Notice => format!(
                "auto:{}:notification",
                package.rsplit('.').next().unwrap_or(package),
            ),
            RuleMode::Ocr => {
                let mut parts = rule_id.split('.');
                let app = parts.next().unwrap_or("unknown");
                let rest: Vec<&str> = parts.collect();
                format!("auto:{app}:{}", rest.join("_"))
            }
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn derives_official_and_third_party_sources() {
        assert_eq!(
            derive_source(
                "third.party",
                "foo.bar",
                RuleMode::A11y,
                "com.tencent.mm",
                PageKind::PaySuccess,
                V2SourcePolicy::Default,
            ),
            "auto:sub:third.party:foo.bar"
        );
        assert_eq!(
            derive_source(
                OFFICIAL_PACK_ID,
                "wechat.a11y.red_packet_receive",
                RuleMode::A11y,
                "com.tencent.mm",
                PageKind::ReceiveSuccess,
                V2SourcePolicy::RedPacketIn,
            ),
            "auto:wechat:redpacket_in"
        );
        assert_eq!(
            derive_source(
                OFFICIAL_PACK_ID,
                "wechat.a11y.red_packet_send",
                RuleMode::A11y,
                "com.tencent.mm",
                PageKind::PaySuccess,
                V2SourcePolicy::RedPacketOut,
            ),
            "auto:wechat:redpacket_out"
        );
        assert_eq!(
            derive_source(
                OFFICIAL_PACK_ID,
                "alipay.a11y.pay",
                RuleMode::A11y,
                "com.eg.android.AlipayGphone",
                PageKind::PaySuccess,
                V2SourcePolicy::Default,
            ),
            "auto:AlipayGphone:支付成功"
        );
        assert_eq!(
            derive_source(
                OFFICIAL_PACK_ID,
                "wechat.notice.pay",
                RuleMode::Notice,
                "com.tencent.mm",
                PageKind::PaySuccess,
                V2SourcePolicy::Default,
            ),
            "auto:mm:notification"
        );
        assert_eq!(
            derive_source(
                OFFICIAL_PACK_ID,
                "wechat.ocr.pay_detail",
                RuleMode::Ocr,
                "com.tencent.mm",
                PageKind::PaySuccess,
                V2SourcePolicy::Default,
            ),
            "auto:wechat:ocr_pay_detail"
        );
    }
}
