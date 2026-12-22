# 排障：错误码、退出码与常见问题

规范语义、字段表、校验顺序与错误码的冻结清单在
[rule-pack-v1.md](../../../docs/rules/rule-pack-v1.md) §3/§4/§7/附录 A；本页把常见现象与工具行为对照起来。
写规则步骤见 [authoring-tutorial.md](authoring-tutorial.md)，首次使用与三套 shell 完整命令见
[onboarding.md](onboarding.md)，发布/更新见 [publishing-and-updates.md](publishing-and-updates.md)。

## 工具与退出码

| 命令 | 0 | 1 | 2 |
|---|---|---|---|
| `validate_rule_pack.py <path> [--json] [--lint]` | 合法（`--lint` 精确输出 `{"ok":true,"warnings":[]}`；`--json` 输出 `{"ok":true}`；`--lint` 是纯语法静态 lint，与表格严格 context 无关，不是最终规则交付） | 内容非法（含 >1 MiB `file_too_large`、坏 UTF-8 `invalid_utf8`、JSON5、zip/gzip 魔数、严格 JSON/schema/字段错误） | 环境/用法错（缺参、未知参数、路径不存在、不可读、目录） |
| `simulate_rule_pack.py --pack <file> --fixture <file> [--overrides <file>] [--json]` | 模拟完成（含合法无命中：`draft:null` + `reason`） | 内容非法（pack >1 MiB/坏 UTF-8/compile 失败；fixture 或 overrides 坏 JSON/形状错） | 参数/IO/路径/目录错误；fixture 或 overrides 文件 >2 MiB |
| `collect_evidence.py --input <dir> --out <evidence.json> --fixtures-dir <dir> --scenario <id>` | 只读本地导出校验通过，写 evidence/expectations/fixture 并输出单行 JSON（含原始文件 SHA-256、模式、activity、evidence/expectations SHA 与清理/保留清单） | 原始文件缺失/非法、包名/版本/页面文本/通知/OCR 坐标/截屏尺寸与清单不符 | 参数/IO 错误或未知场景 |
| `verify_rule_evidence.py --pack <file> --evidence <dir> --fixtures <dir> --receipt-dir <dir>` | 证据/清单哈希、期望与只读清单逐项一致，全部场景与 50 项分支回放匹配，stdout 单行 JSON 含 `"ok":true,"verdict":"ok","scenarios":3,"branches":50`，receipt `verdict:"ok"` | 缺文件、手写/篡改 expectations、哈希或期望不符、fixture 非由 evidence 派生、pack 输出不符 | 参数/IO 错误（含传入 `--expectations`） |
| `self_test.py [--root <dir>]` | 规范 sha、信封/下限/必需 id、validation+simulate 用例、examples、证据 self-test 与 AST 纯度全部通过；输出规范 SHA + `validation: 130 cases`、`simulate: 55 cases`、`override: 21 cases (envelope only)`、`examples: 2` 五行（没有 `PASS` 行，也没有 `{"ok":true}`） | 任一断言失败，只输出 suite 与 id/码 | 参数错误或找不到仓库根 / Skill 根 |
| `package_rule_skill.py [--out <zip>]` | 打包成功并打印规范 sha256、files 与 zip sha256 | 规范 sha 不一致或输入缺失 | 参数/IO 错误 |

- validate/simulate 的错误输出不含绝对路径、输入原文、完整 URL 或 token；`--json` 时 validate 错误形状为
  `{"ok":false,"errors":[{"code":"...","path":"...","detail":"..."}]}`，simulate 输出固定键序紧凑 JSON。
- 两个 CLI 都不修改输入文件；不需要第三方 Python 包，不联网、不起子进程、不使用 `eval`/`exec`/`datetime`/
  locale。要求 Python 3.8+。
- Windows 上若 `python3` 不存在或指向不可用别名，依次尝试 `python`、`py -3`；门禁脚本会自动探测可执行的
  `python3` / `python` / `py -3`。脚本路径在 Windows 上用正斜杠或相对路径。
- 打包器与 `self_test.py` 校验规范 md 与 `.sha256`：冻结规范与 sha 文件必须使用 LF 行尾（根 `.gitattributes`
  固定 `docs/rules/** -text` 与 `skills/** -text`，禁用 Windows autocrlf），且只接受原始字节
  `sha256(rule-pack-v1.md)` 严格等于 sha 文件记录值，不做 CRLF→LF 规范化；工作树被改成 CRLF 会报
  `sha256_mismatch`。可在 `docs/rules/` 或解压包 `references/` 下运行 `sha256sum -c rule-pack-v1.sha256` 复核。
  若仍报 `sha256_mismatch`，先确认 `rule-pack-v1.md` 与 `rule-pack-v1.sha256` 未被改动或改行尾；没有明确
  ADR/owner 批准不要修改规范字节或校验和。

## 校验/导入稳定错误码

| 错误码 | 常见原因 | 处理 |
|---|---|---|
| `file_too_large` | 规则包原始字节 >1 MiB（或 wrapper/更新响应/CLI 各自上限） | 精简规则/示例；`examples` 只是文档，可缩短或删除；不要把图片/日志塞进包 |
| `zip_unsupported` | 输入以 gzip `1F 8B` 或 zip `PK\x03\x04` 魔数开头 | 提交纯 JSON 文本，不要提交压缩包 |
| `invalid_utf8` | 文件不是合法 UTF-8（例如 GBK 中文） | 用 UTF-8（无 BOM 或仅单个开头 BOM）重新保存 |
| `json5_unsupported` | 出现 `//` / `/* */` 注释、单引号字符串/键、无引号键或尾逗号 | 改成严格 JSON：双引号、无注释、无尾逗号 |
| `invalid_json` | 严格 JSON 语法/限额映射错、字段类型/必填/长度/枚举/模板静态语法/数字范围/重复 rule id/重复键/孤立代理/尾垃圾/其它位置 BOM/控制字符 | 看 `errors[0].path` 的**首错**字段；按规范 §2/§3 修正；内部子码 `json_too_deep`、`json_too_long`、`unsupported_number` 公共码都是 `invalid_json` |
| `unsupported_schema` | `schema != 1` | 顶层写 `"schema": 1`（整数或数学整数 `1.0`；不要字符串/布尔） |
| `min_engine_too_new` | `minEngine > 1` 或负数/非整数 | 使用 0 或 1；负数/非整数是 `invalid_json` |
| `unsupported_rule_feature` | 未知字段或已删除字段（`apps[].modes`、`apps[].icon`、`rules[].modes`、`emit.item`、`emit.channel`、`when.engine` 等），按输入文档顺序首个未知键 | 删除未知键或按冻结规范改名；注意未知键扫描先于其它字段错误 |
| `invalid_scene` | `scenes` 缺失/空/超限、scene `id` 非法/重复、aliases 形状错、`rule.scene` 缺失/非法/未声明/跨 App（内置 scene id 也必须声明） | 在本 App 显式声明被引用的 scene；id 仅 `[A-Za-z0-9_.:-]{1,128}` 且整包唯一 |
| `too_many_rules` | App 数 >50（越界元素处）或包内总规则数 >200（第 201 条处） | 拆分规则包或合并规则 |

校验顺序与首错：每个对象先按输入文档顺序扫描未知键 → 按固定字段顺序短路 → 跨字段关系；顶层
`schema → id → name → version → minEngine → apps → updateUrl → checkUpdateUrl → author → supportUri`；
App `packageNames → scenes → rules → name`；Rule `id → name → mode → scene → version → when → extract → emit → examples`；
其余对象顺序见规范 §3.1。常见首错例子：`order-top-author-before-supporturi` 报 `author`；
`order-app0-before-app1` 报 `apps[0].name`；未知顶层键先于缺 `schema` 报 `extra`。

## 常见严格 JSON / 模板 / 字段问题

- **数字**：`01`、`-01`、`+1`、`.5`、`1.`、`1e3` 都报 `invalid_json`；`-0` 合法且为 0，`1.0` 对整数字段合法
  （数学整数 1），`1.5` 对整数字段报 `invalid_json`；数字 token ≤64 字节。
- **深度/长度/集合**：根容器算第 1 层，第 33 层拒绝；字符串按 UTF-8 字节计 ≤4096（中文 1 字符 3 字节，不能
  按字符数估）；对象/数组最多 2000 项。校验向量里 `depth-32-ok` / `string-4096-ok` / `collection-2000-ok` 用
  未知顶层键承载边界值，期望是 `unsupported_rule_feature`，表示严格层通过但结构校验拒绝。
- **重复键**：`{"a":1,"a":2}` 与 `{"a":1,"\u0061":2}` 都报 `invalid_json`（按解码后的键判断；第二例中 `\u0061` 解码后同为键 `a`）。
- **控制字符**：任意解码字符串（键或值）含 `U+0000–001F` 或 `U+007F–009F` 报 `invalid_json`，例如转义
  `"\u0001"` 解码后仍非法；模板里也不要放控制字符。
- **模板**：`emit.type` 必须是字面量 `expense|income|transfer`（写 `{kind}` 报 `invalid_json`）；`emit.amount`
  必填且非空；`emit` 其它可选字段出现即 1..512 非空字符串；`{ amount }`、`{}`、`{{amount}}`、未闭合 `{`、
  多余 `}`、`{now?}`、未声明变量、对普通变量写 `{var}` 但该 extract 字段不存在，全部报 `invalid_json`；
  字面空格保留，但括号内不能有空白；模板结果为空串视为缺失/失败。
- **extract**：`from` 仅 `label`/`lineAfter.label`/`notice.title`/`notice.text`/`now`；`label`/`take` 只允许
  label 来源（其它来源出现即使 `null` 也报 `invalid_json`）；`from=now` 只允许默认/`string`；`optional`
  必须是布尔，`null` 非法；`extract` 本身可省略但出现不得为 `null`。
- **省略与 null**：可选对象字段（`version`、`extract`）用省略表示缺省；显式写 `null` 一律
  `invalid_json`。`when`/`emit` 必填；`when` 可为空对象 `{}`，但运行期仍受空文本闸门约束。
- **URL 字段**：`updateUrl`/`checkUpdateUrl`/`supportUri` 原样存储，首尾有 ASCII 空白或长度为 0 / >2048 即
  `invalid_json`；协议/host 不在静态校验里判定。
- **label/pair**：按规范 §4.3；label 存储前 ASCII trim；整行等于 label 时 `sameLine` 立即返回 `None` 并终止
  搜索，不继续看后面的行；标签后余串去掉前导 `:`/`：`/ASCII 空白后非空立即返回（不看 `take`）；不要用
  U+3000 空格期待被 trim。
- **金额/时间/订单号**：见 [authoring-tutorial.md](authoring-tutorial.md) 第 2.4 节；`emit.amount` ≤0 或解析
  失败是 `amount_invalid`，`emit.amount` 模板缺失/空串是 `template_failed`；`extract` 非 optional 失败是
  `extract_failed`；`when` 不满足是 `condition_failed`。

## 模拟结果中的 `reason` 与 OCR 8/10 区别

- 前置闸门（`page` 为 `None`、命中 ID 为 `null`、`draft` 为 `null`）：`no_text`（空文本/全 ASCII 空白；
  OCR 全行空）、`own_ui`、`ignored_page`、`unsupported_package`、`list_page`、`notification_gate`。
- 手动组：当前模式无规则 → `manual_group_missing_for_mode`（IDs 为 null）；有规则但全失败 →
  `manual_group_no_draft`（保留最后评估规则的 ID/scene/page）。
- 自动路径没有匹配组/无候选规则 → `version_not_matched`；没有任何候选规则且不属上述 → `no_rule_matched`
  （如 packs 为空或包不匹配）。
- 有候选规则逐条评估失败时，`reason` 取**最后一条被评估规则**的失败阶段：`condition_failed`、
  `extract_failed`、`template_failed`、`amount_invalid`，并保留该规则的 `matchedPackId`/`matchedRuleId`/
  `sceneId`/`page`。
- 覆盖禁用只在草稿产出后判断：`scene_disabled`（先判 scene）或 `mode_disabled`，此时 `blocked` 非空、
  `draft` 为 `null`、`reason` 为 `null`，保留命中 ID 与 page，不回退其它规则/组/包。
- **OCR 币种分层**（对应 Rust 结果码区别）：
  - `emit.currency` 缺失、模板解析失败或模板结果为空串 → 默认 `CNY`；
  - 非空结果 ASCII trim + 大写后为空（如字面量 `"   "`）或不是合法 ISO-4217 活跃代码（如 `US`、`ZZZ`）
    → 模拟 `reason:"ocr_invalid_currency"`、`draft:null`、`blocked:null`，保留命中规则 ID；Rust 运行路径为
    `OCR_STORAGE_ERROR(8)` / `invalid parsed currency`；
  - 合法 ISO-4217 但 ≠ `ledgerCurrency`（如默认 CNY 遇到 USD 账本）→ 模拟
    `reason:"ocr_currency_mismatch"`、`draft:null`、`blocked:null`，保留命中 ID；Rust 为
    `OCR_CURRENCY_MISMATCH(10)` / `FX_ERR:ocr_currency_mismatch`；
  - 合法且等于主币 → 产出 `draft.currency` 为规范化大写代码，`reason:null`。
  - `a11y`/`notice` 不读币种，`draft.currency` 为 `null`；写 `emit.currency` 只会得到 lint 警告。
- `draft` 字段语义：`kind`、`amountCents`、`occurredAtMs`、`note`、`merchant`、`accountName`、
  `targetAccountName`、`categoryName`、`orderId`（无则 `null`）、`currency`（a11y/notice 为 `null`，OCR 为大写）；
  无值的字符串字段为 `""`，账户未映射保留提取名或 `""`。

## lint 警告（`--lint`，退出 0）

`warnings` 是 `{code,path,detail}` 数组，固定谓词与代码：

- `no_positive_when`：`activityIds`、`all`、`any` 全空（`none`、`excludeActivityIds`、`pageKind` 不算正向）。
- `unused_scene`：声明的 scene 未被本 App 任何规则引用（校验通过后编译会丢弃）。
- `missing_examples`：规则缺 `examples` 或 `examples` 为空数组。
- `currency_ignored`：非 `ocr` 规则写了 `emit.currency`。

警告不改变退出码，也不影响运行时；如非有意，补条件 / 删未用 scene / 补合成 examples / 删除非 OCR 币种。

## 版本组与手动选择排障

- 未知版本（`versionName` 空/空白、`versionCode` 负数）只匹配通用组；如果所有规则都有 `version` 约束，
  结果是 `version_not_matched`，不会回退“全部规则”。给未知版本保留一条无 `version` 的通用规则。
- 手动选择组 id 必须是 64 位小写 hex（`sha256(canonical JSON)`）；写错/过期（stale）会按自动路径运行，
  模拟器不会报错。`manual_group_missing_for_mode` 表示该组在该模式下没有规则；`manual_group_no_draft` 表示
  该组规则当前模式全失败，且不会回退自动组/通用组。
- 自动优先级：`names.any` → `names.prefix`（字符数更长优先）→ 版本码条件 → 通用组；同优先级按首次声明
  顺序；组失败继续下一匹配组，遇到首个合法草稿即止。
- `ignoreVersionPackages` 开启后按 App 声明顺序尝试当前模式规则，忽略版本条件与分组；模拟里可用前缀
  spec（以 `.` 结尾）覆盖多个包。
- `overrides.scenes` 的 `{enabled:false}` → `scene_disabled`；`modesOff` 含当前模式 → `mode_disabled`；
  scene 查找先精确包名段、再无则最长 `.` 后缀前缀段；`overrides.versionGroups` 的 key 是
  `sub:<pack_id>:<app_index>`，精确匹配不做前缀回退。

## fixture / overrides CLI 排障

- `--fixture` 文件是 simulate case 对象（至少包含 `fixture` 对象；`expect` 与 `packs` 被忽略）；`fixture`
  必填字段：`mode`、`package`、`activity`、`versionName`、`versionCode`、`nowMs`、`ledgerCurrency`；`texts` /
  `lines` 默认空数组（出现则必须是正确类型的数组/对象数组）。
- `--overrides` 文件是 overrides 对象，提供时**整体替代** fixture 里的 `overrides`；fixture 内 `overrides`
  省略或 `null` 等同空覆盖。
- 坏 JSON/形状错返回退出码 `1`（`invalid_json`）；路径不存在/目录/无权限、参数缺失/未知参数、fixture 或
  overrides 文件 >2 MiB 返回 `2`。
- `--pack` 文件 >1 MiB 返回 `1`（`file_too_large`）；坏 UTF-8 返回 `1`（`invalid_utf8`）。
- 模拟器只模拟订阅规则，不含内置规则；`a11y`/`notice` 读 `texts`，`ocr` 读 `lines`；`notice` 会把
  `texts[0]`（ASCII trim）与后续文本空格连接后过通知内容闸门。

## 合成证据采集与回放排障

- `collect_evidence.py` 报 `raw_missing`/`raw_too_large`/`xml_invalid`/`png_invalid`：重新按夹具 README 用固定
  合成 App 导出三个场景的 `package.txt`/`pay.xml`/`notices.txt`/`ocr.xml`/`ocr.png`；不要把真实设备或真实 App 的
  原始输出交给 collector，也不要用 PowerShell/CMD 本机 `>` 重定向文本 dump（应设备端重定向再 `adb pull`）。
- `package_mismatch`/`version_mismatch`：检查安装的是固定包 `com.rstar.skillfixture`、版本 `1.0.0`/`1`；
  不要私自改版本或复用真实 App。
- `page_text_mismatch`/`notice_mismatch`/`ocr_lines_mismatch`/`ocr_bounds_mismatch`/`png_dimensions_mismatch`：
  页面文本顺序、通知标题/正文、OCR 行文本/bounds 或截图尺寸与只读 `scenarios.v1.json` 不一致；回到固定合成场景
  重新导出，不要改清单或手写 evidence/fixture/expectations。
- `expectations_missing`/`evidence_hash_mismatch`/`scenarios_hash_mismatch`/`expectation_mismatch`/
  `fixture_mismatch`/`expectation_mismatch`：`verify_rule_evidence.py` 自动读取 `--evidence` 下 collector 生成的
  `<scenario>.expectations.json`，不接受命令行 `--expectations`。删掉手写 expectations，重新运行 collector 生成；
  不要手改 evidence、expectations、fixture 或清单哈希。
- 原始临时物与保留物二分：`work/raw-evidence/` 与设备 `/sdcard/` 原始 dump/截图采集后即删；
  `work/receipts/evidence/` 与 `work/receipts/fixtures/` 最小合成 evidence/fixture/expectations 默认保留 30 天，
  可手动删两个目录；不要为了“清理”删掉交付验收需要重放的 evidence/fixture。

## 打包、门禁与自测

- `bash scripts/check-rule-skill.sh` 失败时：确认 Python 可执行（`python3`/`python`/`py -3` 至少一个能运行
  且版本 ≥3.8）；检查 `skills/**/*.md` 相对链接是否指向仓库真实存在的文件；检查 `docs/rules/rule-pack-v1.md`
  与 `.sha256` 未被改动；检查打包 zip 顶层是否只有 `rstar-rule-author/`、`SHA256SUMS` 是否覆盖全部文件。
  Windows 上 `bash` 门禁只能在 Git Bash / macOS / Linux 运行，首启教程不依赖它，不要把 `bash` 粘贴到 CMD。
- 解压后 `self_test.py --root <解压目录>/rstar-rule-author` 失败只输出 suite 与 id/码：检查是否打包了旧向量
  或手工改了规范 md/示例；仓库内 `python skills/rstar-rule-author/scripts/self_test.py --root .` 应同样通过。
- `self_test.py` 校验三个向量信封（`vectorSchema=1`、`suite`、`spec="rule-pack-v1"`）、下限（validation ≥80、
  simulate ≥40、override ≥15）、id 唯一与必需 id；执行全部 validation 与 simulate 用例和 examples；override
  只校验信封/必需 id/下限/形状，不执行语义（语义由 Rust/Dart 测试消费）。
- 打包/门禁问题不要通过删步骤、降下限、放宽规范或跳过 Android 检查来解决；按门禁脚本给出的重跑命令修复。
- 发布边界（Q4）：今天可构建测试 ZIP 自用并跑门禁/解压自检；不做 Release、tag、上传或公开发布（含 SkillHub/GitHub），对外发布须仓库 owner 明确请求。
- 清理与保留：设备 `/sdcard/` 原始 dump/截图与本地 `work/raw-evidence/` 用完即删；`work/receipts/evidence/`（含 `*.expectations.json`）与 `work/receipts/fixtures/` 最小合成证据默认保留 30 天、可手动删；交付验收要求原始临时物已清理且保留证据可重放，不要写成“本地临时证据全部删除”。
