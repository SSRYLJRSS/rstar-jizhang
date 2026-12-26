# ADR-0104：规则包 v2 的 golden 对齐契约修订

- 状态：已接受（owner 2026-12-26 批准；V2-5F1 落地，部分修订 ADR-0103）
- 背景：V2-5 的 golden 对齐审计发现，规则包 v2 的若干未发版运行期细节与内置 v1.91 行为存在差异：`a11y` 详情页闸门分散在规则求值前后，`parse_other` 过旧页的 hints 收敛不完整，OCR 失败页在版本检查之后才判定，`select.anchor` 无法用变量引用过滤后序列下标，`intCmp` 只接受 `int`，OCR 几何在 Rust 与 Python 中有不同实现，且极端坐标可能溢出。规则包 v2 尚未公开发版，没有需要兼容的外部 schema 2 客户端；本次直接修订未发版契约，同时保持 `schema: 2`、`minEngine: 2` 和 9 个 v1 冻结文件不变。

## 决策

### 1. `a11y` 只保留单一后置硬闸门

- 删除规则求值前对 `收款详情` 的阶段 1 预拦截。`a11y` 规则与 `validate` 先正常执行；规则内的 `onFail: "stop"` 先于任何命中发生，命中前触发时仍返回 `stopped`。
- 在 `a11y` 的 `Matched` 提交前、`apply_override_block` 之前执行唯一不可关闭的后置硬闸门。该顺序是 v2 的冻结例外：闸门命中时返回 `draft: null`、`blocked: null`，不执行场景/方式覆盖阻断。
- 白名单包为 `com.eg.android.AlipayGphone`、`com.mybank.android.phone`、`com.tencent.mm`，与内置 `build_outcome` 的账户 hint 保留范围一致。白名单包的 `detail_like = page == BillDetail || texts 含 "收款详情"`；满足 `detail_like` 且详情时间过旧（`nowMs - t > 1_800_000`）时判 `detail_stale`，否则若 `page == BillDetail` 且命中退款强标记（`common::is_refund_marker`，不收裸“退款”）判 `ignored_page` / `reasonText: "refund_marker"`。
- 非白名单包（`parse_other`）仅在 `page == BillDetail` 且详情时间过旧时触发 `detail_stale`；不因非 `BillDetail` 页的 `收款详情` 触发过旧，也不增加退款拦截。
- 闸门命中的返回形状固定为：`draft = null`、`blocked = null`、`target_account_name = null`、`category_name = null`、`merchant = null`、`order_id = null`；白名单包保留 `account_name`，非白名单包同时将 `account_name = null`（五个 hints 全空）。`page`、`scene_id` 与命中规则信息保留，闸门短路后续候选。
- `detail_stale`（`reasonText: null`）优先于 `ignored_page` / `refund_marker`。未命中闸门的 `Matched` 才进入 `apply_override_block`。

### 2. OCR 版本前探针与声明序

- OCR 规则在 `when` 命中后，先统计前导连续探针步骤：`op == "validate"`、`onFail == "continue"`、`reason` 省略或为 `"ocr:FailedPage"`，且每个 check 都是 `present` 或 `absent`。探针通用适用于任意 OCR 规则，不是单条规则特判。
- 探针在检查 `rule.version` 前求值，与后续步骤共享同一条预算链和 `when` 参与行，但不保存变量帧。探针失败时按 `validate` 的正常规则结束当前候选：带 `ocr:FailedPage` 的失败写入 `(FailedPage, validation_failed)`，无 `reason` 的锚点失败写入 `(NoRule, validation_failed)`；跳过版本检查，不记 `VersionMismatch`。探针通过后才执行版本检查，再从 `steps[probe_len..]` 继续求值，已消耗的探针预算不重复计费。
- `onFail: "stop"` 不进入探针，仍按 `Stop` 三态提前终止；`when` 为假时不进入探针。探针不改变 OCR 槽位聚合、`version_unknown`、`reasonText` 或 trace 的既有约定，只把“失败页先于版本/锚点”变为可观察顺序。
- 现有 6 条 OCR 规则把原 `when.none` 的失败/待处理原子迁到步 0 的 `ocr:FailedPage` 探针；`wechat.ocr.merchant_transfer` 保留 `when` 仅含“商家转账”，步 1 为无 `reason` 的详情锚点探针，步 2 才做 `orderLines`。

### 3. `select.anchor.at` 支持过滤后序列的整数变量

- `select.anchor.at` 允许 `"value:<intPath>"`，与既有非负整数及 `"last"` 共存。下标域是**过滤后序列位置**：先按 `afterIndex` 截取，再按 `where` 过滤，再取 `at`，最后叠加顶层 `select.offset`；`anchor.at` 不带 `anchor.offset`。
- `defs.selectors` 定义期只校验 `"value:<varPath>"` 语法；调用点按调用帧校验 `BaseType::Int`。未声明变量、非 `int` 或 `amountCents` 均报 `invalid_json` 于 `...anchor.at`。
- 运行期变量为 `Missing`、非 `Int`、负数、超出过滤后序列长度，或叠加顶层 `offset` 后越界，统一视为 `NotFound`，交 `onMissing` 处理；静态可判定时仍按既有选择器字段报错。
- `select.anchor.at` 的变量下标不改变 `matchedIndex` 语义：`matchedIndex` 仍绑定原 `source` 的 0-based 下标。

### 4. `intCmp` 同型约束

- `intCmp.left` 仍必须是 `"value:<path>"`，类型为 `int` 或 `amountCents`；`right` 可为整数字面量或 `"value:<path>"`。
- `right` 为变量时必须与 `left` 属于同一基础类型（同为 `int` 或同为 `amountCents`）；左错报 `invalid_json` 于 `...left`，右错报于 `...right`。运行期 `Missing` 仍判 `false`。仅 `when`/`branch` 元组允许 `intCmp`；元素级 `select.where` 与 `terminal` 仍禁止。

### 5. OCR 几何与有序源统一

- Rust 以 `crate::ocr::OrderedLines` 作为唯一几何实现：`height = max(bottom - top, 1)`；`sameRow` 在垂直重叠为正时比较 `overlap * 2 >= min(height)`，否则比较 `|centerY1 - centerY2| <= min(height)`；初排按 `(top + bottom, left, top, index)`，遍历全部已有行查找首个同行，行序按成员 `(top, bottom, left, index)` 的最小子序排序，行内按 `(left, top, index)` 排序。
- Python 模拟器只保留同一份 `_v2_make_ordered` 逻辑；`select(sort:"ocrRows")`、`time(builtinPage|englishOcrTime)`、`when(source:"ocr.lines")` 与 v1 兼容 OCR `when` 共用该几何序。`eval_when` 仅对显式 `ocr.lines`（以及 OCR 模式省略 `source` 时的默认 `OcrLines`）按几何序取首个命中；`value:<subset>` 与普通数组保持自身顺序，参与行和 `first_hit_idx` 始终保存原 `origIdx`。
- OCR 运行时以 `crate::ocr::OrderedLines` 的 `i64` 中间算术防止差值、中心和与重叠溢出；模拟器把任意 `i64` fixture 坐标夹紧到 `COORD_CLAMP = 536_870_911 = i32::MAX / 4`，`conf_permille` 夹紧到 `[0, 1000]` 后再 `i32::try_from`，不使用 `as`。生产 `V2Record::OcrLine` 只由原生 `i32` OCR 行构造，转回 `OcrLine` 因而始终在 `i32` 范围；`4 * 536_870_911 = 2_147_483_644 <= i32::MAX` 是模拟入口夹紧与几何计算的安全界。测试 fixture 与生产共用同一几何实现，确保 ±10^12 输入下 Rust、Python 与 expect 一致。
- `extract` 删除第二套几何包装，标签同行/下行关系委托 `crate::ocr`；`time` 以 `(orig_idx, text)` 解包有序行，解析结果回填原始下标，确保 `minConfPermille` 对应原行。

## 影响与兼容

- 公共结果结构不变；`a11y` 的可观察变化是规则内 `Stop` 先于后置闸门，白名单包和非白名单包的 hints 收敛按上述边界分别执行。
- OCR 的可观察变化是失败页与版本错配同时出现时优先保留 `FailedPage`，干净缺锚点不再误记 `VersionMismatch`，以及多命中时按几何阅读序选择并计参与行。
- 规则包协议仍为 `schema: 2`、`minEngine: 2`：2.0 未公开发版，没有外部 schema 2 客户端需要迁移；已发布 v1.91 的 9 个 v1 冻结文件及 v1 运行行为不变。
- F1 以 228 条 validation 与 202 条 simulate 的 Rust == Python == expect 对拍回归覆盖本 ADR；F2 再以 191 条 golden 与 38/38 表达力审计验证官方包对齐。`expressiveness-cases-v2.json` 与既有 golden 输入/期望字节不变。

## 备选与否决理由

- 不保留 `a11y` 阶段 1 预拦截：它会让规则内 `Stop` 与过旧/退款结果依赖规则外预扫描，违背单一后置闸门和既有 `validate stop` 优先级；仅保留后置闸门并对白名单包收敛 hints，才能与内置边界一致。
- 不把 OCR 探针做成规则特判或版本前全局扫描：规则声明序要求 `when` 先命中，探针只覆盖前导 `Continue` 的 `Present/Absent` 校验，可避免对无关页面误记 `VersionMismatch`。
- 不把 `anchor.at` 解释为原数组下标或允许 `amountCents` 自动转下标：过滤后序列是既有常量 `at` 的下标域，类型混用会破坏静态确定性与 `onMissing` 回退边界。
- 不放松 `OrderedLines` 的夹紧与整数中间算术：直接截断极端坐标或依赖两套几何实现会在金库外的合成极端行上出现 Rust/Python 分歧。
- 不临时升 `schema` 或增加 v2 兼容分支：2.0 未发版，直接修订未发版契约并保留 v1 冻结兼容，比制造无用户的兼容包袱更可验证。

## 回滚

F1 改动可按本地提交逐个回退到 V2-5 WIP 之前的 `3fdb7e95`；回滚时不得覆盖 F2 未提交资产。ADR-0103 的其余条文继续有效，本 ADR 只取代其中与单一后置闸门、OCR 版本前探针、变量 `anchor.at`、`intCmp` 同型及几何统一相冲突的部分。
