# 规则包文档与作者入口

本目录是 R星记账规则包 v1 的唯一事实源。规则作者、校验器、模拟器、共享测试向量与打包 Skill 都以这里的冻结规范为准。

## 冻结规范与校验和

- [`rule-pack-v1.md`](rule-pack-v1.md)：规则包 v1 冻结规范正文（严格 JSON 限额、字段表、校验顺序、运行语义、版本组、更新协议、错误码、测试向量信封与 CLI 契约）。
- `rule-pack-v1.sha256`：`rule-pack-v1.md` 原始字节的 SHA-256，格式为 `<64 位小写 hex>  rule-pack-v1.md`。在 `docs/rules/` 下可运行 `sha256sum -c rule-pack-v1.sha256` 校验。
- 规范语义已冻结（2026-12-18 owner 批准公共边界，见 `docs/adr/ADR-0084-rule-pack-v1-freeze-version-binding-and-format-errors.md` 与 `docs/adr/ADR-0082-auto-rule-catalog-and-overrides.md`）。修改规范字节须同步更新校验和；改变校验/运行语义须新 ADR 或新 schema 版本，不得原地变更 v1 语义。

## 示例（严格 JSON，合成数据）

- [`examples/minimal.json`](examples/minimal.json)：最小可用规则包，单 App、单场景、一条 `a11y` 规则及提取/输出/示例字段。
- [`examples/multi-version.json`](examples/multi-version.json)：多版本组示例，展示 `a11y`/`notice`/`ocr` 三种模式、精确版本 `names.any`、前缀 `names.prefix`、版本码 `codes`/`excludeCodes`、混合约束与通用回退组，以及可选元数据、别名与示例文本。

两个示例均使用合成包名（`com.example.*`）、合成商户/账户/文本与保留域名，不含真实账单、真实商户、原始截图、凭据、个人路径、令牌或任何 PII。示例只用于说明规范，不会在运行时自动加载；作者应复制后改成自己的合成包并校验。

## 校验、模拟与 Skill 工具

以下目录与脚本由后续实施卡片创建和维护，规则包 v1 冻结规范已锁定其契约（入口路径用代码路径文字列出，本页暂不设链接）：

- `docs/rules/test-vectors/{validation,simulate,override}-cases.json`：三端共享的严格 JSON 测试向量（信封 `vectorSchema=1`、`suite`、`spec="rule-pack-v1"`、唯一 kebab-case `id`；下限 validation ≥80、simulate ≥40、override ≥15，必需 id 见规范附录 A）。
- `docs/rules/CHANGELOG.md`：规则规范/作者工具变更记录（只追加）。
- `skills/rstar-rule-author/`：仓库 Skill 源（`SKILL.md`、`VERSION`、`references/`、`templates/`、`scripts/{validate_rule_pack.py,simulate_rule_pack.py,self_test.py}`）；不提交规范/示例/向量的副本。
- `scripts/package_rule_skill.py` 与 `scripts/check-rule-skill.sh`：零依赖打包 zip（规范 Markdown 与 sha 文件逐字节原样复制、`SHA256SUMS`、包内自测）与门禁检查。
- `docs/rules/rule-pack-v1.md` 附录 A 给出 `simulate` fixture/overrides/expect 形状、`reason` 枚举与优先级、OCR 币种分层、`validation` 的 `inputBase64` 形状及 CLI 契约。

计划中的校验/模拟用法（Python 3.8+ 标准库、零第三方、无网络/无子进程、不改输入文件；具体以 Skill 内脚本为准）：

```sh
python3 skills/rstar-rule-author/scripts/validate_rule_pack.py path/to/pack.json --lint
python3 skills/rstar-rule-author/scripts/simulate_rule_pack.py --pack path/to/pack.json --fixture path/to/fixture.json --json
```

- `validate_rule_pack.py` 退出码：0 合法（`--lint` 返回 `{ok:true,warnings}`），1 内容非法（含 >1 MiB `file_too_large`、坏 UTF-8 `invalid_utf8`、JSON/schema/字段错；`--json` 输出 `{ok:false,errors:[{code,path,detail}]}`），2 环境/用法错（缺参/未知参数/路径不存在/不可读/目录）。
- `simulate_rule_pack.py` 退出码同 validate：0 包含合法无命中（`draft:null`+`reason`）；`--pack` 按 `importedAtMs=0` 包装成单元素 packs（fixture 内 packs 忽略）；`--fixture` 读取 fixture/overrides 而忽略 expect；`--overrides` 提供时整体替代 fixture 的 overrides；fixture/overrides 文件 >2 MiB 或 IO/参数错误为退出码 2，内容非法为 1。
- 共享向量由 Rust/Dart/Python 三端断言信封、下限、必需 id 与同码结果；`self_test.py --root <dir>` 支持仓库根与打包 Skill 根双探测，断言规范 sha256、跑全部 validation/simulate 用例与 examples，并校验 override 信封/必需 id/下限（override 语义由 Rust/Dart 测试消费）。打包后的 Skill 目录复制到 harness skills 目录即可使用；对外分发 zip 需先获 owner 明确请求。

## 隐私与排障约定

- 只用合成规则、合成商户/订单号与测试设备取证；不要提交真实账单、真实截图、真实包内敏感数据、凭据或令牌。测试设备取证后清理临时文件（如 `/sdcard/window.xml` 与本地临时副本）。
- 工具错误与日志只输出稳定错误码、字段路径和简短 detail，不含绝对路径、输入原文、完整 URL/token；v4 明文备份包含规则/订阅及来源 URL，任何拿到文件的人可读，需向用户明示。
- 常见校验错误优先查 `rule-pack-v1.md` §3（字段表/校验顺序）、§4（运行语义）、§7（稳定错误码）与附录 A（向量/CLI）；示例非法应在 C0 修订示例，而不是在后续卡片改示例或放宽冻结规范。
