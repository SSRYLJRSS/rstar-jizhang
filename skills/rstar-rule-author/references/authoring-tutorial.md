# 规则包 v1 作者教程

本教程面向第一次为 R星记账编写规则包 v1 的作者，按「调研 → 写规则 → 校验 → 模拟 → 打包/安装 →
发布/更新/排障」6 步推进；首次使用（含 Python 自检、三套 shell 单行命令、合成 AVD、collector 与清理）
先看 [onboarding.md](onboarding.md)，错误恢复见 [troubleshooting.md](troubleshooting.md)。唯一语义依据是冻结规范
[rule-pack-v1.md](../../../docs/rules/rule-pack-v1.md)；本教程只给操作步骤与常见陷阱，遇到歧义以规范为准。
全程只用**测试设备与合成数据**，不要接触真实账单、真实截图、真实订单号、真实商户、账号或令牌。不含截图（截图等界面定稿后另做）。

## 第 1 步：调研与证据采集

1. 明确目标应用与要识别的页面，决定采集模式：
   - `a11y`：无障碍节点文本（支付成功页、账单详情页等），按屏幕从上到下取文本。
   - `notice`：通知标题 + 正文（标题是 `texts[0]`，其余文本用单个空格连接正文）。
   - `ocr`：截图识别出的文本行与坐标（`text/left/top/right/bottom/confPermille`），运行时按
     `(top, left)` 稳定排序后参与匹配。
2. 在**测试设备**上安装固定纯合成测试 App（`fixtures/android-rstar-skill-lab/`，三场景 `pay_success` / `notice_success` / `ocr_demo`；构建、AVD 启动与三套 shell 导出命令见 [onboarding.md](onboarding.md) 与 [fixtures/android-rstar-skill-lab/README.md](../fixtures/android-rstar-skill-lab/README.md)；不要对真实应用的真实账单取证，也不要修改原 App 数据），按 [evidence-collection.md](evidence-collection.md) 用 `scripts/collect_evidence.py` 采集页面文本、activity、通知内容、OCR 行与最小 evidence/fixture/expectations。
3. 采集版本证据（`versionName` / `versionCode`）：
   - 直接看合成测试应用的版本号，或在测试设备执行 `adb shell dumpsys package <合成包名>`，从
     `versionName=` 与 `versionCode=` 字段读取。合成示例（不要照抄真实包名）：

     ```text
     Packages:
       Package [com.example.demo.pay] (a1b2c3d4):
         versionCode=100 minSdk=24 targetSdk=34
         versionName=8.0.50
         codePath=/data/app/~~synthetic==/com.example.demo.pay-synthetic==/base.apk
     ```

     对应版本证据为 `name = "8.0.50"`、`code = 100`。如果读取失败或页面取不到版本，运行时按未知版本处理：
     `versionName` 为空/全空白或 `versionCode < 0` 时视为无对应证据。
4. 采样时只记录规则需要的结构化信息（文本、activity、版本、通知字段、OCR 坐标），不要把真实页面的原文
   粘贴进规则或 fixture；用合成文本替换敏感内容，并记录哪些是合成数据。
5. 取证结束立即清理：删除测试设备 `/sdcard/window.xml`、临时截图与本地临时 JSON/fixture，见
   [evidence-collection.md](evidence-collection.md) 的清理清单。

## 第 2 步：写规则

从模板 [minimal.json](../templates/minimal.json) 或 [multi-version.json](../templates/multi-version.json)
开始（设备证据回放请以 canonical 规则 `fixtures/android-rstar-skill-lab/rules/lab-pack.json` 为起点，见 [onboarding.md](onboarding.md)；`templates/minimal.json` 只作语法示例），逐字段按规范 §3 填写：

### 2.1 顶层与 App

- 必需字段与固定顺序：`schema`(=1)、`id`、`name`、`version`、`minEngine`(0 或 1)、`apps`；
  可选 `updateUrl`、`checkUpdateUrl`、`author`、`supportUri`。
- `id` 必须匹配 `^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$`，整个更新周期保持不变；`version` 是非负 u32 整数，
  更新时必须严格前进。
- `apps[]` 的 `packageNames` 是精确包名或以 `.` 结尾的前缀 spec（如 `com.example.demo.`），长度 1..20 且
  互异；`scenes[]` 至少 1 个；`rules[]` 非空，整包总规则数 ≤200。
- 每个 App 的 `scenes` 必须显式声明其规则引用的所有 scene（即使 id 与内置 scene 同名也要声明），否则报
  `invalid_scene`；声明了但没被任何规则引用的 scene 会触发 lint 警告。

### 2.2 规则、匹配与提取

- `rule.id` 整包唯一；`mode` 只能是 `a11y`、`notice`、`ocr`；`scene` 属于本 App 的 `scenes`。
- `when` 可写空对象 `{}`，但注意运行期还有模式闸门：`a11y`/`notice` 的 `texts` 为空或全部为 ASCII 空白时
  不产出；`a11y` 还会跳过自家界面与忽略页；`ocr` 全行空白返回 `no_text`，`is_list_page` 返回 `list_page`。
- `when.activityIds` 非空时要求输入 activity 精确等于其中一项；`excludeActivityIds` 命中则拒绝（输入无
  activity 时不拒绝）；`all` 全部满足、`any` 任一满足、`none` 全部不满足；`pageKind` 只覆盖输出页面类型，
  **不参与过滤**。
- 条件项只能是 `{"text": "..."}` 或 `{"pair": {"label": "...", "value": "nextLine|sameLine|nextText"}}`；
  一个条件对象只能有一个键；`text` 按原始文本子串匹配，不 trim、大小写敏感。
- `extract` 字段只有 `amount`、`merchant`、`orderId`、`time`、`account`、`accountTo`、`note`；每个字段的
  `from` 只能是 `label`、`lineAfter.label`、`notice.title`、`notice.text`、`now`。`label`/`take` 只允许
  label 来源；`from=now` 只允许默认或 `string` 类型。
- `extract` 的所有非 `optional` 字段都必须成功，任一失败整条规则不产出；`optional: true` 失败/空返回 `None`
  不中止规则。`string` 类型要求来源原样非空（不 trim，全空白也算成功）；`int` 允许可选 `+/-` 与前导零；
  `decimal` 使用 v1 金额解析；`epochMs` 使用 v1 时间解析。
- `emit.type` 必须是字面量 `expense`、`income`、`transfer`（不能写 `{type}` 模板）；`emit.amount` 必填；
  其余字段可选但出现即必须是非空字符串 1..512。模板只允许 `{var}`、`{var?}` 与字面文本，变量必须已在
  `extract` 声明或为 `now`；括号内**不能有任何空白**（`{ amount }` 非法），`{}`、`{{amount}}`、未闭合 `{`、
  多余 `}`、`{now?}` 都非法；模板结果为空串视为失败/缺失（`emit.amount` 为 `template_failed`）。
- 建议每条规则写 `examples`（0..5 项，每项 `texts` 1..50 条、每条 1..512 字符），既方便复查也避免 lint
  的缺 examples 警告；`examples` 只是文档，不参与运行。

### 2.3 多版本规则组

- 省略 `version` 的规则属于通用组（`none`）。出现 `version` 时不得为 `null`/空对象，键仅
  `names`、`codes`、`excludeCodes`，至少一项非空；可混合声明。
  - `names.prefix`：ASCII trim 后 1..64；`names.any`：1..50 个互异字符串，每项 trim 后 1..64。
  - `codes.min`/`codes.max`/`codes.any` 与 `excludeCodes`：非负 i64，`min <= max`，数组项互异。
- 同一 App 内规范化约束完全相同的规则归为一组；组 id = `sha256(canonical JSON)`（见规范 §5.1 固定向量）。
- 自动选择优先级（只考虑含当前模式规则的候选组）：`names.any` → `names.prefix`（同 tier 前缀字符数长者在
  前）→ 版本码/排除码 → 通用组；同 tier 按首次声明顺序。只尝试版本匹配的组（通用组总匹配），组失败继续
  下一组，命中首个合法草稿即止。
- 版本证据：`versionName` ASCII trim 后非空为 name 证据，`versionCode` 非负为 code 证据；两者都缺即“完全未知版本”。
  完全未知版本只可能匹配通用组（`none`）；若没有通用组，本包无结果（`version_not_matched`），不会回退到
  “全部规则”。给未知版本保留一条无 `version` 的通用规则。
- 诊断字段 `version_unknown` 按 §4.9 收窄语义，不等同于“版本完全未知”：仅当 `ignore_version=false`、手动
  选择无效（无或 stale）、自动评估最终命中通用组（`none`），且本 App **当前模式**存在至少一个约束组因所需
  证据缺失未参与自动匹配时为 `true`；跨模式约束组不计。约束组需 name（`names.any`/`prefix`）而 name 证据
  缺失，或需 code（`codes.min`/`codes.max`/`codes.any`/`excludeCodes`）而 code 证据缺失，都算缺少对应证据；
  自动匹配按已声明条件 AND，因此“部分证据缺失”也可能触发（例如只有 name 有证据、缺 code，而某当前模式组
  只约束版本码；或反之），不要求 name/code 同时缺失。`ignore_version=true`、有效手选、命中约束组或应用无约束
  时为 `false`。
- 手动选择组（`overrides.versionGroups` 中的 64 位小写 hex 组 id）会**跳过版本校验**，只跑该组当前模式规则，
  且不回退自动组；该组当前模式无规则 → `manual_group_missing_for_mode`，规则全失败 →
  `manual_group_no_draft`。存储值不在本 App 分组中视为 stale，按自动评估（模拟器同样按自动路径）。
- 开启忽略版本（`ignoreVersionPackages` 包含该包/前缀）时忽略版本条件与分组，按 App 声明顺序尝试当前模式
  规则。
- 关于 `extract` 变量与版本组：版本条件只决定选哪组规则，不改变 `extract`/`emit` 的求值。

### 2.4 金额、时间与订单号（易错点）

- **金额**（`parse_v1_amount`）：先做 ASCII trim；可选 `+`/`-`；整数部至少 1 位 ASCII 数字；可选 `.`
  后跟 0 位及以上数字（`12.` 合法，`.5` 拒绝）；不允许逗号、千分位、内部空白、货币符号、科学计数与
  Unicode 数字。分 = 整数×100 + 前两位小数，第 3 位小数 ≥5 时按绝对值进 1 分（忽略后续位），负号最后施加；
  `-12.345` → `-1235`。全程 checked i64 溢出失败。`extract.decimal` 解析成功格式化为两位小数
  （`-1235` → `"-12.35"`）；`emit.amount` 解析结果必须 > 0，否则 `amount_invalid`。
- **时间**（`epochMs`）：先 ASCII trim。整串能按 `parse_i64_ascii` 解析（可选 `+/-`、允许前导零，如
  `+0001` → 1ms、`-0` → 0）就直接当 UTC 毫秒；否则必须严格是 19 字符 `YYYY-MM-DD HH:MM:SS`，按
  proleptic Gregorian 校验（年份 0000..9999，`0000-02-29` 合法、`0000-02-30` 非法），按固定 **UTC+8**
  解释并减 8 小时。`emit.time` 解析失败/空串/字面量 `"now"` 一律回退 `nowMs`。
- **订单号**：`emit.orderId` 模板结果非空优先，否则用 `extract.orderId`；随后净化：ASCII trim、长度 1..128、
  字符仅 `[A-Za-z0-9._:-]`。净化失败直接得 `None`，**不再**尝试其它模板/来源。
- **emit 回退顺序**：`merchant`：emit → extract → None；`note`：emit.note → extract.note → emit.merchant →
  extract.merchant → `""`；`accountFrom`：emit → extract.account → None；`accountTo`：emit →
  extract.accountTo → None；`categoryHint`：emit → None。
- **币种**：仅 `ocr` 读取 `emit.currency`。缺失、模板解析失败或模板结果为空串 → 默认 `CNY`；否则 ASCII
  trim + ASCII 大写，trim 后为空或不是合法 ISO-4217 活跃代码 → `ocr_invalid_currency`（运行时结果码 8）；
  合法 ISO 但不等于当前账本主币 → `ocr_currency_mismatch`（运行时结果码 10）。`a11y`/`notice` 忽略币种并触发
  lint 警告。

### 2.5 严格 JSON 陷阱

规范 §2 的严格 JSON 与普通格式化工具的习惯不同：

- 只允许 RFC 8259 空白（空格、TAB、LF、CR）；VT/FF 不能当空白；文件开头只允许剥除单个 UTF-8 BOM，
  其它位置出现 BOM 非法。
- 不接受注释、单引号、无引号键、尾逗号（命中 JSON5 语法探针报 `json5_unsupported`）；不接受 `NaN`/
  `Infinity`、重复键（按解码后键判断，如 `{"a":1,"\u0061":2}` 中 `\u0061` 解码后同为键 `a`，报 `invalid_json`）、孤立代理与尾垃圾。
- 深度按容器层数计数：根容器 = 第 1 层，最多 32 层，第 33 层拒绝（`invalid_json`）；标量根合法但规则包
  还必须顶层是对象。
- 集合（数组/对象）最多 2000 项，第 2001 项拒绝；任意解码字符串（键与值）按 **UTF-8 字节**最多 4096。
- 数字 token 文法固定为 `-?(0|[1-9][0-9]*)(\.[0-9]+)?`：拒绝前导零（`01`/`-01`）、`+1`、`.5`、`1.`、
  指数（`1e3`/`1E3`）；`-0` 合法且值为 0，`1.0` 合法且数学值为整数 1；整数字段要求数学整数且在 i64 范围，
  小数部分非零或越界都报 `invalid_json`。数字 token 最长 64 字节。
- 未知字段按输入文档顺序扫描并在其它字段错误之前拒绝（`unsupported_rule_feature`）；已删除字段（如
  `apps[].modes`、`apps[].icon`、`rules[].modes`、`emit.item`、`emit.channel` 等）同样报
  `unsupported_rule_feature`。不要用 `"version": null` / `"extract": null` 表示省略，直接省略字段。
- 字符串值含控制字符（`U+0000–001F`、`U+007F–009F`，包括 `\u0001` 这类转义后的结果）一律 `invalid_json`。
- 规范有两套空白规则：`name`/`author`/label/`names.prefix`/`names.any`/aliases 等做 ASCII trim 后存储并判
  长度；`updateUrl`/`checkUpdateUrl`/`supportUri` 原样存储且首尾出现 ASCII 空白即拒；`when.text`、
  `emit` 模板、`examples[].texts`、活动 ID 原样不 trim。长度按 Unicode 标量计数（Python 码点），不截断。

## 第 3 步：校验

在解压后的 Skill 根目录或仓库根执行（Python 3.8+，只用标准库，零第三方依赖，不联网）：

```sh
# Skill 根（解压后的 rstar-rule-author/）
python3 scripts/validate_rule_pack.py path/to/pack.json --lint
# 仓库根（把路径换成仓库内脚本）
python3 skills/rstar-rule-author/scripts/validate_rule_pack.py path/to/pack.json --lint
```

Windows 用 `py -3 scripts\validate_rule_pack.py path\to\pack.json --lint`（或 `py -3 skills\rstar-rule-author\scripts\...`）；没有 `py` 时用 `python`。不要复制 POSIX 续行。

- 退出码 `0` 合法；`--lint` 精确输出 `{"ok":true,"warnings":[]}`（纯语法/静态 lint，不是最终规则交付），否则 `--json` 输出 `{"ok":true}`。
- 退出码 `1` 内容非法：`--json` 输出 `{"ok":false,"errors":[{"code":"...","path":"...","detail":"..."}]}`；
  `path` 是首错字段路径（如 `author`、`apps[0].rules[0].id`），没有可定位字段时为 `null`。
- 退出码 `2` 是用法/环境错：缺参数、未知参数、路径不存在、不可读、路径是目录等；错误信息不含绝对路径。
- 不加 `--json` 时错误以 `code: path: detail` 形式逐行输出，同样不含输入原文。
- 校验不修改输入文件。

`--lint` 只在通过全部静态校验后返回，固定谓词（warning 形状 `{code,path,detail}`）：
- `no_positive_when`：规则没有正向条件（`activityIds`、`all`、`any` 都为空；`none`、`excludeActivityIds`、
  `pageKind` 不算正向条件）。
- `unused_scene`：App 声明的 scene 没有被任何规则引用（校验通过后会被编译器丢弃）。
- `missing_examples`：规则缺少 `examples` 或为空数组。
- `currency_ignored`：非 `ocr` 规则写了 `emit.currency`。

## 第 4 步：模拟

写一个 simulate case 形状的 fixture 文件（只保留 `fixture` 与可选 `overrides`；`expect` 会被忽略）：

```json
{
  "fixture": {
    "mode": "a11y",
    "package": "com.example.demo.pay",
    "activity": "com.example.demo.pay.PayResultActivity",
    "versionName": "8.0.50",
    "versionCode": 100,
    "nowMs": 1760000000000,
    "hour": 12,
    "utcOffsetMs": 0,
    "texts": ["支付成功", "金额", "12.34", "商户", "示例商户"],
    "lines": [],
    "ledgerCurrency": "CNY"
  },
  "overrides": {
    "ignoreVersionPackages": [],
    "versionGroups": {},
    "scenes": {}
  }
}
```

运行（Windows 把 `python3 scripts/...` 换成 `py -3 scripts\...` 并改用 `\` 路径；以下为单行命令）：

```sh
python3 scripts/validate_rule_pack.py path/to/pack.json
python3 scripts/simulate_rule_pack.py --pack path/to/pack.json --fixture path/to/case.json --json
```

带版本证据的 fixture 示例（`ocr` 按 `lines` 文本 + `(top,left)` 稳定排序；未知版本用空/全空白
`versionName` 与负 `versionCode` 表示）：

```json
{
  "fixture": {
    "mode": "ocr",
    "package": "com.example.demo.wallet",
    "activity": "com.example.demo.wallet.DetailActivity",
    "versionName": "8.0.50",
    "versionCode": 100,
    "nowMs": 1760000000000,
    "hour": 12,
    "utcOffsetMs": 0,
    "texts": [],
    "lines": [
      {"text": "账单详情", "left": 10, "top": 10, "right": 200, "bottom": 40, "confPermille": 990},
      {"text": "金额", "left": 10, "top": 50, "right": 80, "bottom": 80, "confPermille": 990},
      {"text": "45.60", "left": 10, "top": 90, "right": 120, "bottom": 120, "confPermille": 990},
      {"text": "商户", "left": 10, "top": 130, "right": 80, "bottom": 160, "confPermille": 990},
      {"text": "示例商户", "left": 10, "top": 170, "right": 180, "bottom": 200, "confPermille": 990}
    ],
    "ledgerCurrency": "CNY"
  },
  "overrides": {
    "ignoreVersionPackages": [],
    "versionGroups": {"sub:template.multi_version.pack:0": "0000000000000000000000000000000000000000000000000000000000000000"},
    "scenes": {
      "com.example.demo.wallet": {
        "template.wallet.ocr_detail": {"enabled": true, "modesOff": []}
      }
    }
  }
}
```

CLI 契约：

- `--pack` 是单个 v1 规则包文件，按 `importedAtMs=0` 包装为单元素 packs；fixture 内 `packs` 被忽略。
- `--fixture` 读取其中的 `fixture` 与 `overrides`；`--overrides` 文件是 JSON overrides 对象，提供时**整体替代**
  fixture 的 `overrides`。
- 输出固定键序：`matchedPackId`、`matchedRuleId`、`sceneId`、`page`、`blocked`、`versionUnknown`、`draft`、
  `reason`；`draft` 键序：`kind`、`amountCents`、`occurredAtMs`、`note`、`merchant`、`accountName`、
  `targetAccountName`、`categoryName`、`orderId`、`currency`。`--json` 为紧凑单行。
- 退出码 `0`：模拟完成（含合法无命中：`draft:null` + `reason`）；`1`：pack 或 fixture/overrides 内容非法
  （pack >1 MiB、坏 UTF-8、坏 JSON、compile 失败等）；`2`：参数/IPC/路径/目录错误或 fixture/overrides 文件
  >2 MiB。`--overrides` 的坏 JSON 是退出码 `1`。
- `reason` 枚举：`no_text`、`own_ui`、`ignored_page`、`unsupported_package`、`list_page`、`notification_gate`、
  `manual_group_missing_for_mode`、`manual_group_no_draft`、`version_not_matched`、`condition_failed`、
  `extract_failed`、`template_failed`、`amount_invalid`、`ocr_invalid_currency`、`ocr_currency_mismatch`、
  `no_rule_matched`。覆盖禁用时 `blocked` 为 `scene_disabled` 或 `mode_disabled`，此时 `draft` 与 `reason` 为
  `null` 并保留命中 ID。
- 工具不改输入文件、不联网、不起子进程、不使用 `eval`/`exec`/`datetime`/locale。

合成设备闭环（纯合成 App `fixtures/android-rstar-skill-lab/`、只读清单 `scenarios.v1.json`、canonical 规则
`rules/lab-pack.json`；完整三套 shell 导出/清理命令见 [onboarding.md](onboarding.md)、[evidence-collection.md](evidence-collection.md) 与夹具 README；Windows 把 `python3 scripts/...` 换成 `py -3 scripts\...`）：

```sh
python3 scripts/collect_evidence.py --input work/raw-evidence --out work/receipts/evidence/pay.json --fixtures-dir work/receipts/fixtures --scenario pay_success
python3 scripts/collect_evidence.py --input work/raw-evidence --out work/receipts/evidence/notice.json --fixtures-dir work/receipts/fixtures --scenario notice_success
python3 scripts/collect_evidence.py --input work/raw-evidence --out work/receipts/evidence/ocr.json --fixtures-dir work/receipts/fixtures --scenario ocr_demo
python3 scripts/verify_rule_evidence.py --pack work/rule/pack.json --evidence work/receipts/evidence --fixtures work/receipts/fixtures --receipt-dir work/receipts
```

collector 只读本地导出文件、不调用 adb/网络/子进程；`verify_rule_evidence.py` 不接受任何命令行 expectations 路径，
自动读取 `--evidence` 下 collector 生成的 `<scenario>.expectations.json` 并与只读清单逐项比对；成功退出 0 且
stdout 单行 JSON 含 `"ok":true,"verdict":"ok","scenarios":3,"branches":50`、receipt `verdict:"ok"`（矩阵为三场景 + 47 分支 = 50 项），手写/篡改 expectations、哈希/期望不符或 fixture 非由 evidence 派生均非 0 失败。

## 第 5 步：打包与安装（仓库根维护步骤，非首启必需）

在仓库根执行（零依赖、不联网；把路径换成你本机实际仓库路径）：

```powershell
cd C:\rstar-repo
py -3 scripts\package_rule_skill.py
```

```bat
cd /d C:\rstar-repo
py -3 scripts\package_rule_skill.py
```

```sh
cd /path/to/rust-rewrite
python3 scripts/package_rule_skill.py
```

打包成功输出 `rule-pack-v1.md sha256:`、`files:` 与 `zip sha256:`；默认输出 `dist/rstar-rule-author-skill-<version>.zip`（版本取自 `VERSION`），`dist/` 不提交。

维护者门禁在 Git Bash / macOS / Linux 运行（会打包到临时目录、解压、逐项断言并运行包内自测）；Windows 首启不需要它，不要把 `bash` 粘贴到 CMD，未提供 PowerShell wrapper 前只在 Git Bash 执行：

```sh
bash scripts/check-rule-skill.sh
bash scripts/check-docs.sh
python3 scripts/package_skillhub.py --check
```

打包器行为：临时目录顶层固定 `rstar-rule-author/`；逐字节复制 `docs/rules/rule-pack-v1.md` →
`references/rule-pack-v1.md` 与 `rule-pack-v1.sha256` → `references/rule-pack-v1.sha256`（无头注、无改写），
复制 `examples/`、`test-vectors/`、`scripts/`、`templates/`、`fixtures/`（含合成 Android 测试 App、清单与 canonical 规则）、`references/`（含 `onboarding.md`、`troubleshooting.md`）、仓库源 Skill 说明（打包为包内 `SKILL.md`；仓库
`../../docs/rules/` 链接改为包内本地相对链接，其他内容不改）、`VERSION`、`LICENSE`、`README.md`、
`QUICKSTART.md`（快速上手页，相对链接改写为包内路径或仓库地址）；生成 `references/SOURCES.md` 与覆盖全部文件
（除自身外）的 `SHA256SUMS`
（可通过 `sha256sum -c SHA256SUMS` 在包根校验）；打包前校验规范 md 的 SHA-256 与 sha 文件一致。
冻结规范 md 与 `.sha256` 必须保持 LF（根
`.gitattributes` 固定 `docs/rules/** -text` 与 `skills/** -text`，禁用 Windows autocrlf）；打包前只接受原始字节
`sha256(rule-pack-v1.md)` 与 sha 文件记录严格相等，不做 CRLF→LF 规范化，工作树为 CRLF 时会失败。

安装：解压 zip，把 `rstar-rule-author/` 整个目录复制到你的 agent harness skills 目录即可。不要把 zip 或
规范/示例/向量副本提交回仓库的 `skills/rstar-rule-author/`。**Q4 边界**：今天可正常构建测试 ZIP 自用并跑门禁/解压自检；不做 Release、tag、上传或公开发布（含 SkillHub/GitHub），对外发布必须先获得仓库 owner 的明确请求。

## 第 6 步：发布、更新与故障排查

- 自测：在解压后的 Skill 根运行 `python3 scripts/self_test.py --root .`（Windows `py -3 scripts\self_test.py --root .`）；仓库根运行 `python3 skills/rstar-rule-author/scripts/self_test.py --root .`。两者都必须退出 `0`，输出以下五行（规范 SHA + 四项计数；没有 `PASS` 行，也没有 `{"ok":true}`）：

  ```text
  rule-pack-v1.md sha256: ba60be4f2a1593efda6061573a6d3264d7d04bcd7ae1d938fe3e3d824c44ec1b
  validation: 130 cases
  simulate: 55 cases
  override: 21 cases (envelope only)
  examples: 2
  ```

  后续增向量时以脚本实际输出更新教程与门禁。
- 更新协议要点：链接订阅以本地 wrapper 的 `sourceUrl` 为更新基准；文件订阅首次由用户确认包内 `updateUrl`
  并固化为 `updateBaseUrl`；`checkUpdateUrl` 只允许相对基准解析后同 host 的 `https`，非法/跨 host/协议相对则
  跳过检查回退全量。检查响应 ≤64 KiB，必须是严格 JSON 对象且恰有 `id`（1..128 非空无控制字符）与 `version`
  （非负 i64 整数）；本地 `id` 必须一致且 `version` 严格前进才能替换；失败保留旧包旧锚点。不自动后台轮询。
- 隐私与备份：v4 明文备份包含规则覆盖、订阅及 `sourceUrl` / `updateBaseUrl` 等 URL，任何拿到文件的人可读；
  不携带 token，但发布说明与界面需明确提醒。日志与错误只显示脱敏 URL（scheme+host+path，隐藏 query/
  fragment 与疑似 token 段），不写完整 URL、token 或原文。
- 预发布旧格式包不兼容：旧字段/宽松 JSON/未声明场景等旧写法需按冻结规范重新导出后再导入；旧 wrapper 原
  文件只读保留、不进入 catalog，重导合法包会原子替换；含旧格式订阅的 `.rstar` v3/v4 备份仍可恢复，损坏项
  可单独删除。
- 排障：错误码、退出码、首错字段顺序、OCR 8/10 区别与 lint 警告详见 [troubleshooting.md](troubleshooting.md)。
- 清理清单（与 [evidence-collection.md](evidence-collection.md) 一致）：测试设备 `/sdcard/` 原始 dump/截图、
  `adb` 拉取到本地的 `work/raw-evidence/` XML/截图/通知 dump、临时 pack/fixture/overrides JSON、解压的临时 zip
  工作目录在交付前删除；最小合成 evidence/fixture/expectations 保留在 `work/receipts/`（默认 30 天，可手动删）；
  不提交任何真实数据、凭据、个人路径或令牌。
