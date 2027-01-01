# 排障：错误码、退出码与常见问题

规范语义、字段表、校验顺序与错误码的冻结清单在
[rule-pack-v2.md](../../../docs/rules/v2/rule-pack-v2.md)；本页把常见现象与工具行为对照起来。
编写步骤见 [v2-authoring-guide.md](v2-authoring-guide.md)，字段速查见
[v2-fields-quick-reference.md](v2-fields-quick-reference.md)，发布/更新见
[publishing-and-updates.md](publishing-and-updates.md)。

## 工具与退出码

| 命令 | 0 | 1 | 2 |
|---|---|---|---|
| `validate_rule_pack.py <path> [--json] [--human] [--lint] [--all-errors]` | 合法（`--json` 输出 `{"ok":true}`；加 `--lint` 输出 `{"ok":true,"warnings":[...]}`；`--lint` 只做静态提示） | 内容非法（`file_too_large`、`invalid_utf8`、JSON5、压缩魔数、严格 JSON/schema/字段错误、旧版 `schema: 1` 报 `unsupported_schema`） | 环境/用法错（缺参、未知参数含已移除的 `--schema`、`--human` 与 `--json` 同时使用、路径不存在、不可读、目录） |
| `simulate_rule_pack.py --pack <file> (--fixture <file> \| --batch <dir\|file>) [--overrides <file>] [--json] [--check-expect] [--summary]` | 模拟完成（含合法无命中：`draft:null` + `reason`） | 内容非法（pack 超限/坏 UTF-8/编译失败；fixture 或 overrides 坏 JSON/形状错；`--check-expect` 期望不符） | 参数/IO/路径/目录错误；fixture 或 overrides 文件 >2 MiB；批量超过 500 例 |
| `make_fixture.py --mode <a11y\|notice\|ocr> --package <pkg> --out <file\|-> [--expect <matched\|no_match>] [--text <text>]... [--scene <scene-id>] [--version-name <s>] [--version-code <int>]` | 写出最小合成 `.case.json` | 生成内容不合法或参数取值不合法 | 参数/IO/路径错误 |
| `self_test.py [--root <dir>] [--v2]` | 规范 sha、纯 v2 向量、示例、模板与合成 fixture、工具层自测全部通过，输出一行 `PASS`（`--v2` 为兼容别名，输出相同） | 任一断言失败 | 参数错误或找不到仓库根 / Skill 根 |

- validate/simulate 的错误输出不含绝对路径、输入原文、完整 URL 或 token；`--json` 时 validate 错误形状为
  `{"ok":false,"errors":[{"code":"...","path":"...","detail":"..."}]}`，simulate 输出固定键序紧凑 JSON。
- 两个 CLI 都不修改输入文件；不需要第三方 Python 包，不联网、不起子进程、不使用 `eval`/`exec`/`datetime`/
  locale。要求 Python 3.8+。
- Windows 上若 `python3` 不存在或指向不可用别名，依次尝试 `python`、`py -3`。
- 冻结规范与 sha 文件必须使用 LF 行尾，只接受原始字节 SHA-256 严格匹配，不做 CRLF→LF 规范化；工作树被
  改成 CRLF 会报 `sha256_mismatch`。可运行 `sha256sum -c v2/rule-pack-v2.sha256` 复核。

## 校验稳定错误码

| 错误码 | 常见原因 | 处理 |
|---|---|---|
| `file_too_large` | 规则包原始字节 >1 MiB | 精简规则/示例；不要把图片/日志塞进包 |
| `zip_unsupported` | 输入以 gzip `1F 8B` 或 zip `PK\x03\x04` 魔数开头 | 提交纯 JSON 文本，不要提交压缩包 |
| `invalid_utf8` | 文件不是合法 UTF-8（例如 GBK 中文） | 用 UTF-8（无 BOM 或仅单个开头 BOM）重新保存 |
| `json5_unsupported` | 出现注释、单引号字符串/键、无引号键或尾逗号 | 改成严格 JSON：双引号、无注释、无尾逗号 |
| `invalid_json` | 严格 JSON 语法/限额、字段类型/必填/长度/枚举/模板静态语法/数字范围/重复 rule id/重复键/孤立代理/尾垃圾/控制字符 | 看 `errors[0].path` 的首错字段；按规范修正 |
| `unsupported_schema` | 顶层 `schema` 不是 2（包括旧版 `schema: 1`） | 顶层写 `"schema": 2`，同时写 `"minEngine": 2` |
| `min_engine_required` | 缺 `minEngine` 或 `minEngine` 为 0/1 | 写 `"minEngine": 2` |
| `min_engine_too_new` | `minEngine > 2` | 写 `"minEngine": 2` |
| `unsupported_rule_feature` | 未知字段或旧版字段（规则级 `extract`、`activityIds`、`emit.item` 等），按输入顺序首个未知键 | 删除未知键或按 v2 规范改写；顶层未知键在 `schema == 2` 检查之后、其它顶层字段错误之前扫描 |
| `invalid_scene` | `scenes` 缺失/空/超限、scene `id` 非法/重复、rule 引用未声明或跨 App 的 scene | 在本 App 显式声明被引用的 scene；id 仅 `[A-Za-z0-9_.:-]{1,128}` 且整包唯一 |
| `too_many_rules` | App 数 >50 或包内总规则数 >200 | 拆分规则包或合并规则 |

校验顺序与首错：顶层先判 `schema == 2`（缺 `schema` 报 `invalid_json@schema`，非 2 报
`unsupported_schema@schema`），再按输入顺序扫描顶层未知键（`unsupported_rule_feature`），
然后按固定字段顺序短路：`id` → `name` → `version` → `minEngine` → `defs` → `apps` →
`updateUrl` → `checkUpdateUrl` → `author` → `supportUri`。
因此未知顶层键先于缺 `apps`，`apps` 先于 `updateUrl`，`apps[0]` 先于 `apps[1]`。
`minEngine` 负数/非整数报 `invalid_json`（`minEngine must be non-negative` / `expected integer`），
仅大于 2 才报 `min_engine_too_new`。

## 模拟结果中的 `reason` 与 OCR 8/10 区别

- 前置闸门（`page` 为 `None`、命中 ID 为 `null`、`draft` 为 `null`）：`no_text`（空文本/全空白；
  OCR 全行空）、`own_ui`、`ignored_page`、`unsupported_package`、`list_page`、`notification_gate`。
- 无匹配组/无候选规则 → `version_not_matched`；没有任何候选规则且不属上述 → `no_rule_matched`。
- 有候选规则逐条评估失败时，`reason` 取最后一条被评估规则的失败阶段：`condition_failed`、
  `extract_failed`、`template_failed`、`amount_invalid`，并保留该规则的命中 ID 与 page。
- 覆盖禁用只在草稿产出后判断：`scene_disabled`（先判 scene）或 `mode_disabled`，此时 `blocked` 非空、
  `draft` 为 `null`、`reason` 为 `null`，保留命中 ID 与 page，不回退其它规则/组/包。
- **OCR 币种分层**（对应运行时结果码 8 与 10 的区别）：
  - `emit.currency` 缺失、模板解析失败或模板结果为空串 → 默认 `CNY`；
  - 非空结果 trim 后为空或不是合法 ISO-4217 活跃代码 → `reason:"ocr_invalid_currency"`、
    `draft:null`、`blocked:null`，保留命中规则 ID；运行时为 `OCR_STORAGE_ERROR(8)`；
  - 合法 ISO-4217 但 ≠ `ledgerCurrency` → `reason:"ocr_currency_mismatch"`、`draft:null`、
    `blocked:null`，保留命中 ID；运行时为 `OCR_CURRENCY_MISMATCH(10)`；
  - 合法且等于主币 → 产出 `draft.currency` 为规范化大写代码，`reason:null`。
- `a11y`/`notice` 不读币种，`draft.currency` 为 `null`；写 `emit.currency` 只会得到 lint 警告。

## lint 警告（`--lint`，退出 0）

`warnings` 是 `{code,path,detail}` 数组，固定谓词与代码：

- `missing_app_name`：`apps[]` 缺少 `name`。
- `no_positive_when`：规则的 `when` 缺少正向条件（`activityIds`/`all`/`any` 或任何 v2 原子条件）。
- `missing_examples`：规则缺 `examples` 或 `examples` 为空数组。
- `missing_generic_version`：同一 `(scene, mode)` 组里只有带 `version` 的规则，缺少不带 `version` 的通用兜底；仅以 `codes.max` 声明旧版退役上界的组除外。

警告不改变退出码，也不影响运行时；按提示补齐即可。

## 版本组与手动选择排障

- 未知版本（`versionName` 空/空白、`versionCode` 负数）只匹配通用组；如果所有规则都有 `version` 约束，
  结果是 `version_not_matched`，不会回退“全部规则”。给未知版本保留一条无 `version` 的通用规则。
- 自动优先级：`names.any` → `names.prefix`（字符数更长优先）→ 版本码条件 → 通用组；同优先级按首次声明
  顺序；组失败继续下一匹配组，遇到首个合法草稿即止。
- `ignoreVersionPackages` 开启后按 App 声明顺序尝试当前模式规则，忽略版本条件与分组。
- `overrides.scenes` 的 `{enabled:false}` → `scene_disabled`；`modesOff` 含当前模式 → `mode_disabled`。

## 模拟输出字段与排障命令（`reasonCode` / `expectPath` / `expect.draft.occurredAtMs`）

- **`simulate_rule_pack.py` 的 `--json` 与 `--summary` 互斥**（同时传会退出 `2`）；`--fixture` 与 `--batch`
  也互斥。批量排障用 `--batch <dir> --check-expect --json`，读 `cases[].result.reasonCode`
  （simulate 输出**无顶层 `reason` 字段**，也没有 `result.reason`；`reason` 仅在 validate 的 step 里有），
  以及 `cases[].expectPath`（期望不符时的首个失配路径，如 `$.draft.occurredAtMs`）；单件排障用
  `--fixture <f> --check-expect --json`。需要中文覆盖表时改传 `--summary`（不要与 `--json` 同传）。
- 期望时间写 **`expect.draft.occurredAtMs`**（不是顶层 `timeMs`，也不是 `expect.timeMs`）：由
  `compare_case_expect` 按子集语义对照模拟结果的 `result.draft.occurredAtMs`。期望不符时 `expectPath`
  会指向具体子路径，按它回查规则的时间步骤或 fixture 的 `nowMs`/`utcOffsetMs`。

## fixture / overrides CLI 排障

- `--fixture` 文件是 simulate case 对象（至少包含 `fixture` 对象；`expect` 与 `packs` 被忽略）；
  `fixture` 必填字段：`mode`、`package`、`activity`、`versionName`、`versionCode`、`nowMs`、`ledgerCurrency`；
  `texts` / `lines` 默认空数组。
- `--overrides` 文件是 overrides 对象，提供时**整体替代** fixture 里的 `overrides`。
- 坏 JSON/形状错返回退出码 `1`（`invalid_json`）；路径不存在/目录/无权限、参数缺失/未知参数、fixture 或
  overrides 文件 >2 MiB 返回 `2`。
- `--batch` 收集目录内 `*.case.json`（递归子目录、忽略隐藏目录；或单个文件），单次最多 500 例、单文件 ≤2 MiB，编译一次 pack 后复用；
  `--summary` 输出中文覆盖表。

## `notification_gate` 拒绝词排障

- `notification_gate` 是引擎硬闸门：通知文本命中 `NOTIF_DENY_STATUS` 拒绝词或营销词就直接前置判
  `notification_gate`（`draft:null`），**不能靠 `when` 绕过**。`NOTIF_DENY_STATUS` 共 28 词保持不变：
  「退款 / 退回 / 待支付 / 待付款 / 未支付 / 支付失败 / 付款失败 / 交易失败 / 交易关闭 / 订单已关闭 /
  已取消 / 验证码 / 物流 / 派送 / 签收 / 发货 / 账单提醒 / 还款 / 提现 / 转出 / 取出 / 充值 / 转入 /
  提额 / 额度 / 报告 / 收益 / 先用后付」。
- **强收款定向豁免（`NOTIF_RECEIVE_STRONG`）**：通知文本含「已成功收款 / 收款成功 / 收款到账」任一词时，
  **仅**豁免 `NOTIF_DENY_STATUS` 中的「转入」（例如支付宝收款通知正文「已转入余额 会员海报免费领>>」），
  并同时豁免营销词（`NOTIF_DENY_MARKETING` 7 词：「优惠券 / 消费券 / 红包 / 立减 / 满减 / 抽奖 / 积分」，
  相当于按正向支出词处理）；`NOTIF_DENY_STATUS` 其余 **27 词在任何情况下绝不豁免**（即使同时命中强收款
  词也照常拒绝，如「退款」+「已成功收款」+「转入」仍判 `notification_gate`）；不含强收款词时，含「转入」
  仍被拒绝。
- 强收款词只限上述 3 个，**不含**宽泛的「入账」「的收入」：理财/基金自动转入（如含「已入账」）、余额宝 /
  零钱通转入、零钱提现等仍会被闸门拦下。这类通知**不能靠规则绕过**（加 `when` 也不行）：如实告诉用户它被
  引擎硬闸门拦下，可改用 `a11y` / `ocr` 方式识别；若是合法收款通知仍被判 `notification_gate`，先核对是否
  命中其余 27 词或营销词，或正文缺少上述 3 个强收款词。
- 排障时先用 `--batch <dir> --check-expect --json` 看 `cases[].result.reasonCode` 是否落在
  `notification_gate`（`draft:null`），再对照 `when`/正文是否含上述拒绝词或营销词；给规则加 `when`
  收窄状态词不能解除闸门，只能确认被拒的原因。

## 真机采样与待真机验证

- 真机采集通过 R星 App 开发者通道本机进行（不收集不上传，不修改手机或账本）。**仅当用户把 R星「开发者选项」
  页显示的连接命令原样贴给 Agent、或明确同意后**，才执行一次按页面实际端口的只读 `adb forward`（默认
  `18765`，占用时顺延），同会话只读采集不再重复问；用户未明确同意前不提、不用任何 adb 命令，改用粘贴
  脱敏文本或 `make_fixture.py` 合成样本。
  完整 JSON 先存本机 `work/raw/`，脱敏成最小正例/反例 fixture 后清理原始物与通道缓存；通道操作、
  `meta` 截断重试、OCR 不支持提示与错误码见 [device-sampling-optional.md](device-sampling-optional.md)。
- 通道开不了或连不上时，先查 R星「设置 → 通用 → 关于上方『开发者选项』」开关、无障碍/通知权限、
  用户是否允许了 USB 调试、转发端口是否指向实际端口；不要把采集退回 adb 截图或界面 dump 模拟
  （`adb shell input`/`uiautomator`/`screencap`/`push` 一律禁止）。
- 深度不够时读 `meta.truncated`/`reason`，用 `?depth=40`/`?depth=64` 重试（a11y 失败须逐页试探）；仍采不全就如实告诉用户
  「页面太深或节点太多，没采全」。OCR 返回 `api_below_31`/`no_arm64`/`engine_unavailable` 时用人话说明
  本机不支持，不要绕回 adb 截图。OCR 返回的 `activity` 可能滞后，不要用于 OCR 规则判断。
- 暂未连机时用 `make_fixture.py` 分别生成最小正例（`--expect matched`）与反例（`--expect no_match`，
  配一段不会命中的 `--text`）；它只是合成推测，交付时对尚未真机确认的内容标「待真机验证」。
- 规则与示例脱敏、不含个人隐私：不把真实账单、截图、商户、订单号、账户或令牌写入规则、示例或对话。
- 不需要先搭 AVD 或拉全量 golden。

## 打包、门禁与自测（维护者）

Skill 的打包、门禁、SkillHub 变体与独立仓库同步属于维护者流程，见
[docs/maintenance/rule-skill-dev.md](https://github.com/SSRYLJRSS/rstar-jizhang/blob/main/docs/maintenance/rule-skill-dev.md)。
`self_test.py` 只跑纯 v2 向量与资产，成功输出 `PASS`；对外发布须仓库 owner 明确请求。
