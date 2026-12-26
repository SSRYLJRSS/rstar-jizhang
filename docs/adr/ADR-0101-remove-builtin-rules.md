# ADR-0101：删除内置规则实现并保留系统兼容层

- 状态：提议（V2-7 A 基线初稿；B 实施与 C 验收记录待补，O4 合并/发布门未解除）
- 关联：[ADR-0082](ADR-0082-auto-rule-catalog-and-overrides.md)（规则目录、覆盖与订阅运行时）、[ADR-0084](ADR-0084-rule-pack-v1-freeze-version-binding-and-format-errors.md)（v1 冻结）、[ADR-0099](ADR-0099-official-rule-mirror-fallback.md)（官方多镜像与发布门）、[ADR-0100](ADR-0100-rule-source-priority-overlay.md)（来源优先与归档）、[ADR-0102](ADR-0102-rule-pack-v2.md)（v2 单轨源）、[ADR-0104](ADR-0104-rule-pack-v2-golden-alignment.md)（v2 golden 对齐）

## 背景

官方规则已切到 v2 单轨源，随包官方 v2 种子、四镜像和白名单已完成切换；191 条冻结 golden、38 条 v2 表达能力重放与 v2 三端 parity 已承担主要行为证据。继续在发布版保留整套内置页面解析、通知解析、OCR 规则表和目录元数据，会形成第二套事实源，并让“无规则”状态被隐式兜底掩盖。

本决策只删除内置规则实现与内置目录元数据，不删除系统采集胶水、v1/v2 规则引擎、第三方订阅、覆盖层或用户数据能力。

## 决策

### 1. 删除边界

- 删除 `crates/rstar-autoparse/src/alipay.rs`、`wechat.rs`、`others.rs`、`v1export.rs`，以及 `parse`、`parse_with_rules`、`parse_with_overrides`、`parse_notification`、`parse_notification_with_overrides`、`parse_ocr`、`parse_ocr_with_overrides` 等内置入口。
- 删除 `OCR_RULES`、`OcrRule`、内置 OCR 求值器、`RuleMeta`、`VersionSpec`、内置规则数组和 `SceneSpec.{modes,rules}`；`catalog::SCENES` 只保留场景 id、`app_key`、`name_key` 与合法性词表，`CANONICAL_APPS`、活跃集合、通知/OCR 包白名单与包名前缀解析继续保留。
- `RuleCandidates` 收缩为 `compat_rules: Option<&'a Ruleset>`、`subscriptions`、`preferred_pack_id`；`OcrCandidates` 只保留 `subscriptions` 与 `preferred_pack_id`。候选函数名、返回结构与 `ParseOutcome`/`OcrParsed` 字段不变。
- `Ruleset` 仅保留 `extra_ali_activities`、`category_overrides` 与 `builtin()` 空默认兼容别名；缺失或损坏配置文件返回空 `Ruleset`，不再回退内置规则。O6 兼容项只作用于 v2 a11y/notice，不扩到 OCR 或 v1。
- `wechat` 跨渠道红包判重所需的 `RP_SOURCE_IN`、`RP_SOURCE_OUT`、`is_red_packet_source` 移到 `common.rs`，对外导出名保持不变。

### 2. 运行期无规则语义

- A11y/通知候选未命中时返回未识别，不创建草稿、不报成功；诊断在没有更早原因时写 `no_rule_matched`。通知内容闸门继续优先写 `notification_gate`，不得被普通无规则诊断覆盖。
- OCR 包支持由 `BUILTIN_OCR_PACKAGES.contains(pkg) || sub_supports` 联合判定；不支持包返回 `UnsupportedPackage`。冻结优先级固定为 `NoText → UnsupportedPackage → ListPage → 规则求值/NoRule`，支持包零订阅只有通过前三道闸门后才返回 `NoRule` / `no_rule_matched`。
- `rule_catalog_at` 仍返回 10 个系统应用行供开关管理，但系统行不再合成场景或活动方式；只有效订阅行携带场景与 `active_modes`。Dart 以“存在可见且带场景、活动方式非空的规则行”判定规则可用性。
- 无可用规则时，规则页显示“当前没有可用规则，不会自动生成账单”，并提供打开订阅页签的真实入口；系统行不进入空白伪规则详情页。系统采集开关、自定义覆盖与规则包职责在双语界面中分开说明。

### 3. 公共边界与门禁

- 不改 DB schema/迁移、备份/CSV、包名、OCR 结果码、`ParseOutcome`/`OcrParsed`、Dart DTO、FRB 签名、生成绑定或 JNI 签名；不改 `app/lib/src/rust/**`、`frb_generated.rs`，不运行 codegen。
- `v1rules.rs`/`v1json.rs` 与 v1/v2 编译、模拟、归档、来源优先逻辑全部保留；v1 第三方订阅仍有效，官方源与官方归档保持 v2。
- `audit-v1` 冻结脚本与产物不改；`expressiveness_oracle.rs` 改为 official v2 重放并保持 38 条 `ORACLE_JSON:` 字节格式。`audit-v2` 删除内置/oracle 三路旧产物，历史期望直接读冻结 `case.expect`，当前侧比较 Rust v2 与 Python v2，保持冻结 result/report 字节不变。
- `check-rules-feed.sh` 增加标准库边界扫描器，拒绝旧模块、旧入口名、旧候选字段重新进入 autoparse/bridge 源码；`check-native.sh` 缺少 NDK 即失败，并核对 15 个 JNI 名称集合、15 个声明签名摘要、逐 ABI 实际 `LOAD` 段的 `0x4000` 对齐及 Java 209 行上限。
- `scripts/test-floor.txt` 的一次性例外只用于删除内置专属测试；同提交必须附“旧测试名 → golden case / 新 v2 测试”映射，按实际存活用例总数更新，不得删活测试或降级断言。

## 影响（迁移、兼容、测试）

- 旧的内置解析单测按冻结 191 golden、38 条 v2 审计或新 v2 回归逐项映射后删除或改写；bridge 的 JNI/OCR 用例保持数量并改用 official v2/合成 v2 包。
- 新增回归固定：未知 OCR 包零订阅=`UnsupportedPackage`；微信/支付宝零订阅正常详情=`NoRule`；同支持包空文本/列表页分别=`NoText`/`ListPage`；系统行无规则且无官方包时=`NoRule`。
- 双 ABI `librstar_bridge.so` 必须按 `check-native.sh` 同口径重编并刷新 `scripts/native-artifacts.lock`，不得手改产物。
- 用户侧不承诺 APK 降级安装。行为回滚采用“发布更高 version 的 v2 修复包”或“恢复 v2 归档中的上一版”；坏包、导入或保存失败必须保留当前 wrapper/last-good，不污染 marker 与归档。
- v1/v2 feed 均保留；`rules-feed/v2/README.md` 属于冻结发布资产，其历史残留不由本决策改写，现行口径由 `release.md` 与本 ADR 解释。

## 备选与否决理由

- **保留整版内置兜底**：与 v2 单轨源形成双事实源，无法诚实呈现无规则状态，也会让覆盖/诊断继续依赖隐式回退，否决。
- **只删解析代码、保留内置目录规则元数据**：目录 API 会把已不存在的规则伪装成可管理规则，导致详情页空白或无效果开关，否决。
- **删除 v1 第三方订阅或 v1 feed**：超出本决策且破坏既有用户来源，官方单轨不等于删除第三方兼容，否决。
- **借本次删除同步移除 `Ruleset` 覆盖兼容层**：会改变 O6 既有行为和公共 DTO 语义，超出无内置规则范围，否决。

## 验收门

- B/C 的提交哈希、存活用例账本、双 ABI 产物摘要、完整 `gate.sh` 与文档证据在定稿时补记。
- 本分支完成 A/B 与文档准备不等于 77-C 完成；O4 四镜像/五资产 owner 授权校验、同签 release 升级/回滚、设备矩阵与正式分发证据未齐前，不得合并 `main`、发布或宣称完成。
