//! 旧版导出包的兼容口令派生（ADR-0044）。
//!
//! 小星 v4.0.8 导出 `.lch` 时使用应用内置的固定口令：
//! `x9/l.m()` 取 `x9/l.u(3)` 返回值去掉前 2 个字符，再拼 `"w@"`；
//! `u(3)` 的返回值是下面这段证书 DER 的十六进制文本（与参数无关的常量）。
//! 原版导出 `h4/b.smali` 与恢复流程都调用同一个函数，因此旧包都可以用该
//! 口令打开。
//!
//! 边界（必须与 ADR-0044 一起读）：
//! - 只在用户**没有输入口令**时使用（空口令 = 兼容模式）；
//! - 只用于用户主动选择的 `.lch`，不联网、不写日志/报告/回执/备份包；
//! - 口令可从安装包逆向提取，不是机密；不能用于任何访问控制；
//! - 不把派生结果暴露到 DTO/UI，也不新增任何调试输出。
//!
//! 本常量是原版内置证书文本，不是用户密钥。

use std::borrow::Cow;

/// 原版 `x9/l.u(3)` 返回的证书 DER 十六进制文本。
///
/// 保留完整文本（含前两位）以便与原版 `substring(2)` 的派生一一对应；
/// 实际口令由 [`legacy_export_password`] 在运行时拼出。
const LEGACY_CERT_HEX: &str = concat!(
    "308202bb308201a3a0030201020204607d5316300d06092a864886f70d01010b0500300d310b30090603550407130278",
    "6d3020170d3231303730353038343535365a180f33303139313130363038343535365a300d310b300906035504071302",
    "786d30820122300d06092a864886f70d01010105000382010f003082010a0282010100b8fa9a390665754ba15957a07d",
    "cab016c1d2efef4d25790127226bbedea1be9cc8cca16041676631e4944ade4a9fd998f862b8b8e3943dc4af6b3f0f04",
    "cb982c0c7c68f069d8cf63110232d9bf681665a3a88c32e49fe93adb8d45bee17b08daee68ffbb0c17055e2856d3b1d6",
    "2a88606c9a1708ae811cc0c6879df5472b16cba7f57f17fb97739aa395fd75fa01e2274021979adcec3ae17652677bb3",
    "bfbc43445c82f6a6920ad1425c33af80c1dc2b94afe2d6b1a5e3d35e0441508856f71fdcad6d99b5f4b72e296468ac0a",
    "4bfe922309c8963fcc2e77018d608acb77e75cb329ecc521235f2031691eb8e1045a84b0cb437a1483535647f1ef779f",
    "6002a90203010001a321301f301d0603551d0e04160414b0e58231ef6d9c343ce4af581785c08cfb837bbb300d06092a",
    "864886f70d01010b0500038201010022b7bfad34d967658d67d2ec0cb97a673fb5eba2c4f19127cf2064494b29b1db52",
    "952d503fec9005d40cf6a15ddb3f339498e988821a7f9dbdc3094af8d51da0224a788c5f39015d1fd5d38a415f1a5a6f",
    "b03e3a4e0552063bc6b15a6366f1d59a9de7f3949513c3f16990dc23e1520bc39aa85cf078632f14112f53e3311b2f56",
    "144daf005f69c69d0cadbe997eed4f7856b9ff2689ca42174305b1e2429dbdb64eba68fdcc5b9f6cc885431984b3976b",
    "598768bad5e693238d67254536d513cc78351e1208b7f18c2a5d88b7a4b7d25aad0f53b956be4835ef75b3d2c6f8902f",
    "c40aaf8cb571f8ce316e8e07031a8bcb93cce3b6d08d9ba6cb7433fdb67a84",
);

/// 从原版内置证书派生旧版导出包口令。
///
/// 返回值只在本次解密调用中存在，调用方不得写入日志、配置或 DTO。
pub fn legacy_export_password() -> String {
    format!("{}w@", &LEGACY_CERT_HEX[2..])
}

/// 解析用户输入：空 = 兼容模式（旧版内置口令），非空 = 用户自己的口令。
///
/// 只有完全空的输入才回退；用户输入了内容就按原样使用，避免悄悄换钥匙
/// 导致“明明输了口令却打开了另一个包”。
pub fn resolve_password(user_input: &str) -> Cow<'_, str> {
    if user_input.is_empty() {
        Cow::Owned(legacy_export_password())
    } else {
        Cow::Borrowed(user_input)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn legacy_password_matches_original_derivation_shape() {
        let pw = legacy_export_password();
        assert_eq!(pw.len(), LEGACY_CERT_HEX.len() - 2 + 2);
        assert!(pw.ends_with("w@"));
        assert!(!pw.contains(' '));
        // 不要断言具体字符，避免把口令固化进测试快照。
    }

    #[test]
    fn empty_input_uses_legacy_but_explicit_input_is_kept() {
        assert_eq!(resolve_password("").as_ref(), legacy_export_password());
        assert_eq!(resolve_password("user-pass").as_ref(), "user-pass");
        assert_eq!(resolve_password(" ").as_ref(), " ");
    }
}
