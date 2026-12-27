# ADR-0058：自动记账规则增量覆盖层（C3）

- 状态：已批准（2026-12-07 用户明确确认 C1+C2+C3+C4）
- 修订/扩展：用户覆盖 `auto_overrides.ini` 与订阅规则由 [ADR-0082](ADR-0082-auto-rule-catalog-and-overrides.md) 规定；`auto_rules.ini` 不纳入 `.rstar` 备份且恢复不触碰，既有决策继续有效。
- 相关：`rstar-autoparse`、`rstar-bridge`
- 实施：`Ruleset`（纯数据）、`parse_with_rules`、`rules.rs`（文件解析）、
  `files/rules/auto_rules.ini`

## 背景

页面关键词/activity 名单变化频繁，硬编码在 Rust 里每次都要重编译。但把
`require_all/require_any/reject_any` 这类页面判定整体数据化，PC 校验器只能查语法、
查不了语义，写错会静默关闭某类页面。`rstar-autoparse` 的约束是零 IO、无新依赖。

## 决策

1. `rstar-autoparse` 新增**纯数据** `Ruleset`：
   - `extra_ali_activities: Vec<String>`（支付宝扩展 activity）
   - `category_overrides: Vec<(String, Vec<String>)>`（分类名 → 关键词，文件顺序）
   空 `Ruleset` 必须与现有 `parse()` 逐字段一致。
2. 新增 `parse_with_rules(input, &Ruleset)`；`parse(input)` 仍用 `Ruleset::builtin()`，
   现有调用/测试不改。`parse_with_rules` 只做两件事：
   - 把 `extra_ali_activities` 并入 `PageInput`；
   - 按草稿 `note` 命中分类关键词时覆盖 `category_name`（`Vec` 保序，先匹配先得）。
3. `rstar-bridge` 新增 `rules.rs`：零依赖 INI 解析器，只接受 `=`、整行 `#` 注释、
   无续行/插值/行内注释；UTF-8 无 BOM。
   （当前实现：`[meta]` 只做记录，**不校验** `schema`/`version`；未知 section/key
   **静默忽略**，尚无告警。）
4. 第一期只消费 `[*.activities]` 的 `extra` 与 `[categories]`；`[apps]`/`ignore`
   **当前未解析**（`rules.rs` 无对应分支，后续再加）。页面谓词仍留在 Rust。
5. 加载：`nativeOnEvent` 每次检查 `files/rules/auto_rules.ini` 的 `mtime+len`，
   变化才重读；解析失败回退内置并 `log::warn!`（进 logcat，**未写 DiagLog 文件**）。
   版本只记录/展示，**不拒绝旧版本**（否则 `.bak` 回滚自相矛盾）。
6. 推送：PC 先校验，再原子写 `tmp` + `rename`；`.bak` 只保留最后一次校验通过的版本。

## 影响

- PC 可改“支付宝扩展 activity / 分类关键词”而不重编译；页面判定仍受 Rust 回归保护。
- 规则文件损坏不会让记账停摆，只会回退内置。
- 新增文件格式属于持久契约，后续加字段只能追加、不能改语义。

## 备选与否决理由

- 全量规则 DSL/脚本：语义无法校验，写错静默失效；否决。
- JSON + serde：引入新依赖，违反零依赖约束；否决。
- 只从 `configs` 读 `extra_ali_activities`：能修一个点，但无法承载分类/后续活动名单；
  作为 C3 的退化方案保留。

## 预留（多币种 Stage 1）

- Stage 1 只预留 `automap::kind::CURRENCY = "currency"` 常量与 `rules.rs` 的
  忽略段/旧样例回归测试；`auto_maps` schema 与 CRUD 不变，`[currency]` 等未知
  section/key 继续按前向兼容忽略，未来可在规则文件追加 `[currency]` 段。
- 本期不做：`DraftBill`/`ParseOutcome`/`AutoDraft` 编码、通知路径规则接入、
  panel JSON/JNI、规则 UI/设置入口/占位页/假按钮/l10n 空键。
- Stage 1 自动确认写入按账本主币直记 identity 快照（不是外币选择），写入门禁与
  快照回归由 ADR-0077 覆盖。
