# ADR-0108：App 停止 v1 规则运行时、顶层 schema 优先与全 App P1 包名护栏

- 状态：已接受（2026-12-29 owner 确认规划 v16 的 D1=删除 App v1 运行时、D2=P1、D3=历史资产冻结隔离）
- 关联：[ADR-0082](ADR-0082-auto-rule-catalog-and-overrides.md)、[ADR-0084](ADR-0084-rule-pack-v1-freeze-version-binding-and-format-errors.md)、[ADR-0101](ADR-0101-remove-builtin-rules.md)、[ADR-0102](ADR-0102-rule-pack-v2.md)、[ADR-0103](ADR-0103-rule-pack-v2-runtime-clarifications.md)、[ADR-0106](ADR-0106-auto-disabled-apps-universal-switch.md)

## 背景

App 已以 v2 作为官方规则与既有用户订阅的运行目标，但编译结果仍由 `V1RulePack` 包装、`v1rules.rs` 仍保留完整 v1 编译与求值分支，Dart 导入仍接受 `schema: 1`。这会把已经退役的运行时兼容承诺继续带入发布二进制，也会让同一输入在顶层 `schema` 与未知键之间产生旧版首错分派。

同时，v2 静态校验只准 `CANONICAL_APPS` 包/前缀，阻止用户为普通第三方 App 编写规则；仅删除白名单又会留下过宽前缀、系统 UI、输入法和自家包误匹配风险。规则包运行时因此需要一层可判定、双端一致、范围小于系统禁用开关语义的 P1 护栏。

## 决策

### 1. App 只保留 v2 规则运行时

- 删除 `crates/rstar-autoparse/src/v1rules.rs`、`V1RulePack`、`compile_pack_v1_legacy`、`_validateV1` 与 `parseSubscriptionPackV1Legacy`；Rust 订阅、来源优先、OCR 与 bridge 消费统一持有 `V2CompiledPack`，入口统一调用 `compile_v2_pack`。不改变 FRB/JNI 签名或生成物。
- Rust 共用错误、版本约束/版本组、金额与订单号辅助迁至 `rule_common.rs`；版本组仍保持 ADR-0103 的自动优先与 tie-break 语义，但其载体不再依赖 v1 规则类型。
- Dart `auto_subscription_parser.dart` 删除 v1 结构校验与 v1 入口，只保留严格 JSON 共享层和 v2 最小封套；`schema` 缺失或非数学整数报 `invalid_json@schema`，其它非 2 整数（含 1）报 `unsupported_schema@schema`。语义权威仍是写盘前的 Rust `compile_v2_pack`。
- 共享基础设施不随 v1 运行时删除：`v1json.rs`、`overrides.toml` 的 `schema=1`、`docs/rules/test-vectors/override-cases.json`、`source_priority.json` 的 `schema=1` 与订阅 wrapper 的 `storageVersion: 1` 均继续有效。
- 历史 v1 feed、规范、示例、向量、冻结审计产物按 D3 路 A 保留；它们不再构成 App 导入兼容承诺。Card 3a 将在主仓库建立 repo-only `scripts/rule_v1_legacy/` 承接冻结门禁的 Python 导入闭包，并保持 v1 冻结产物零 diff；本 ADR 只预留该迁移，不在 App v1 删除卡中移动脚本或冻结产物。

### 2. 替代与收窄的 ADR 范围

- 本决策替代 [ADR-0082](ADR-0082-auto-rule-catalog-and-overrides.md)、[ADR-0084](ADR-0084-rule-pack-v1-freeze-version-binding-and-format-errors.md)、[ADR-0101](ADR-0101-remove-builtin-rules.md)（第 10、32、49 行）与 [ADR-0102](ADR-0102-rule-pack-v2.md)（第 19–20、23、61、143、148、157 行）中“App 继续提供 v1 订阅运行时兼容”的承诺。历史 ADR 正文不原地改写，引用处由本 ADR 收窄解释。
- 对 [ADR-0101](ADR-0101-remove-builtin-rules.md) 第 33 行作窄修订：`audit-v1` 脚本本体与冻结产物仍不改，未来只允许把其 Python 导入闭包迁至 repo-only `scripts/rule_v1_legacy/`，迁移后产物必须零 diff。
- [ADR-0102](ADR-0102-rule-pack-v2.md) §7.6 O5 修订为 P1 全 App 护栏：v2 的 `packageNames` 不再限定 `CANONICAL_APPS`，而须通过本文定义的静态与运行期护栏。ADR-0102 的官方 v2 单轨、归档、闸门与发布规则继续有效。
- [ADR-0103](ADR-0103-rule-pack-v2-runtime-clarifications.md) 的版本组顺序不变；`version_groups`/`VersionGroup` 的实现位置改至 `rstar-autoparse::rule_common`，对订阅与 v2 规则共用。本文不恢复 v1 运行时。
- [ADR-0106](ADR-0106-auto-disabled-apps-universal-switch.md) 的全应用禁用集合契约不变；本文 P1 护栏只约束可运行的 v2 规则包，是更窄的真子集，不替代其 API、归一化、256 上限或三通道用户禁用门禁。

### 3. 顶层 schema 优先

Rust `v2compile.rs`、Python `rule_validate.py` 与 Dart v2 封套统一先验证顶层 `schema == 2`，再扫描顶层未知键；顶层非法 schema 即使同时含未知键也报 `unsupported_schema@schema`。非顶层嵌套对象保持未知键优先。该顺序适用于当前 v2 编译入口，不改变冻结 v1 历史脚本的旧首错顺序。

### 4. P1 全 App 包名护栏

基础谓词 `is_allowed_v2_pkg_spec` 对全模式共用：

1. `is_valid_pkg_spec` 通过且包含 `.`；终止点前缀去掉尾点后至少两段。
2. 禁止自家包 `com.cxincx.rstar` 及其祖先/子包匹配。
3. ASCII 小写后含 `systemui` 或 `inputmethod` 的 spec 禁止；`com.android.` 等覆盖 `com.android.systemui` 的前缀禁止，但 `com.android.vending`、`com.android.chrome` 等精确包不被误杀。
4. 非 canonical 前缀不得包含任一 canonical 包/前缀；如 `com.tencent.`、`com.eg.` 被拒绝，canonical 自有前缀 `com.sankuai.` 与 `com.ss.android.ugc.` 合法。

按模式谓词 `is_allowed_v2_pkg_spec_for_mode` 在其上收窄：`a11y` 允许通过基础护栏的非 canonical 两段以上前缀；`notice`/`ocr` 对非 canonical 应用只允许精确包名。同一 App 只要声明了 `notice` 或 `ocr` 规则，就不能使用非 canonical 前缀。

`package_spec_contains` 与 `package_specs_overlap` 的规范实现由 bridge 迁至 `rstar-autoparse::catalog` 公开复用，Python 完整移植同一谓词与辅助函数。Rust、Python 与共享向量必须对 18 组 P1 正反例一致。

静态每包去重后的唯一 package spec 上限为 `MAX_UNIQUE_PKGS_PER_PACK = 100`，超限报 `invalid_json@apps`。运行期 `subscription.rs::compute_sets` 仍按当前规则 mode 过滤，三类集合各上限 512；满载截断且向 `WatchedRefresh.warnings` 追加稳定码 `watched_set_limit_exceeded`、`notice_set_limit_exceeded`、`ocr_set_limit_exceeded`。Android 监听集合实现与 `RstarAccessibilityService.java` 行数上限不变。

## 影响（迁移、兼容、测试）

- 旧 `schema: 1` 规则包、wrapper 内旧 pack 与官方 v1 归档均由 App 以 `unsupported_schema` 拒绝并保持 fail-closed；当前有效 wrapper 不被删除，用户可导入合法 v2 包恢复或替换。历史冻结资产仍可由冻结脚本读取。
- 既有 v2 canonical 规则、官方 feed、wrapper `storageVersion: 1`、覆盖文件与来源优先文件无需迁移。
- `docs/rules/v2/rule-pack-v2.md` 与冻结 SHA、`rule-pack-v2.sha256`、validation/schema 向量、Python/JS/脚本摘要与 `scripts/test-floor.txt` 同卡刷新；`schema-cases.skeleton.json` 与三端实现顺序一致。
- 源码边界扫描同时覆盖 Rust 与 `app/lib/src/pages/auto`，阻止 v1 运行时符号回流。双 ABI `librstar_bridge.so` 须按维护文档带路径清理参数重编并刷新 `scripts/native-artifacts.lock`。

## 备选与否决理由

- **继续保留 v1 第三方订阅运行时**：双引擎静态与求值长期分叉，且用户侧已无 v1 作者交付路径；否决。
- **直接把 v2 白名单扩成任意字符串**：可写入 `com.`、系统 UI、输入法或吞并 canonical 的前缀，运行期误采集风险不可接受；否决。
- **让 `notice`/`ocr` 接受任意非 canonical 前缀**：监听与截图采集缺少页面场景约束，前缀跨 App 面过宽；P1 仅向 `a11y` 开放此类前缀，否决更宽方案。
- **删除 v1 冻结文件以消灭兼容文案**：破坏历史审计与发布资产的可复现性；采用 D3 路 A 冻结隔离，否决删除。
