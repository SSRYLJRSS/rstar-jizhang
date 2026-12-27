# ADR-0084：规则包 v1 冻结、去 GKD 探针与格式错误归并、多版本绑定与作者工具

- 状态：**已接受**（2026-12-18 owner 明确批准公共边界，回复「批准，按 r5 方案做」；r5 方案 D1=A、D2=B+语义、D3=A、D4=A 保持）；规范/业务契约仍有效，仓库 Skill 源文件名由 `SKILL.md` 改为 `SKILL.source.md` 等结构约定被 [ADR-0105](ADR-0105-skillhub-github-import-text-only-skills.md) 取代（2026-12-27）
- 相关：[ADR-0082](ADR-0082-auto-rule-catalog-and-overrides.md)（规则目录、用户覆盖、订阅运行时与 `.rstar` 规则备份；本 ADR 修订其 v1 校验、格式探针/错误码、版本约束/运行时语义与覆盖段）、ADR-0079（截图 OCR 结果码与规则常量）、ADR-0065（JNI 自动记账结果码）、ADR-0040/0042/0050（`.rstar` 容器与恢复，本 ADR 不改变容器版本）、ADR-0058（`auto_rules.ini` 内置覆盖，本 ADR 不改变）、ADR-0037（当前 UI 视觉卡）
- 依据：`AUTORULE-UI-r5-plan.md`（r5 冻结方案）；规则包冻结正文 [rule-pack-v1.md](../rules/rule-pack-v1.md) 与校验和 [rule-pack-v1.sha256](../rules/rule-pack-v1.sha256)。
- 范围：规则包 v1 规范冻结与校验收紧（D3）、格式探针与错误码归并（D1）、`versionName`+`versionCode` 三模式贯通与多版本规则组（D2）、作者 Skill/零依赖 Python 工具/共享向量/打包契约（D4），以及相应的公共边界、迁移兼容、不做项与未验证项。
- 约束：金额 `i64` 分、时间 `i64` UTC 毫秒；不引入新 Rust/pub/Python 第三方依赖（`sha2` 仅把 workspace 既有 `0.10` 加入 `rstar-autoparse` 的直接依赖边，不新增 crate/版本）；不改包名、DB schema、CSV 列、`.rstar` 容器版本、既有结果码数值、`auto_rules.ini` 既有语义或 `common.rs` 内置解析；不手改生成物。

## 背景

1. v1 规则包尚未随任何正式版发布（v1.91 tag 早于规则 M1–M5）。在首次发布前一次性冻结并收紧校验，可以避免已发布格式背负兼容债；冻结后实现只按规范落地，不再各自解释语义。
2. 现状 v1 校验与运行时多处宽松或三端不一致：未知字段/移除字段被接受或忽略，超长文本被截断而非拒绝，`extract.take`/`emit.type`/模板变量/`apps[].rules`/包内 rule id 唯一性不严；`parse_pack_raw`/`parse_wrapper_bytes` 原样透出内部 JSON 错误码；严格 JSON 扫描器深度计数与集合/字符串限额不统一。需要把严格 JSON 共享层、校验顺序、静态模板与运行语义一次性冻结并共享测试向量。
3. 旧格式探针把第三方 JSON5 专有结构（含 GKD 结构特征）作为独立错误码 `gkd_unsupported` 对外暴露，既扩大了公开面，也让错误归并复杂化。D1=A 决定删除该专有探针与错误码，统一为 JSON5 语法错误与严格 JSON 结构错误两层。
4. 三路采集（a11y/notice/OCR）原先只有 OCR 携带 `versionName`（无 `versionCode`），无法表达同 App 多版本规则组，也不能让用户手动选择适用组。D2=B+语义 决定把 `versionName`+`versionCode` 贯通三模式与 JNI/Java/DTO，同 App 内按规范化版本约束自动选优，并支持用户手动选择（默认自动匹配当前版本）。
5. 规则作者需要唯一事实源、可离线校验/模拟的零依赖工具、共享测试向量与可分发 Skill。D4=A 决定以 `docs/rules/` 为唯一源，仓库内提供 `skills/rstar-rule-author/`、零依赖 Python 工具与逐字节一致的打包 zip。
6. owner 已批准 r5 方案公共边界（2026-12-18，D1=A/D2=B+语义/D3=A/D4=A）；本 C0 卡片只落 ADR、规范正文/校验和、README、两个示例与文档索引，不改代码、测试、构建脚本、生成物或原生库，也不宣称功能已实现。读取方案不等于概览之外自动获准实施；C3/C4/C5 按 r5 卡片的 allowed_paths 与门禁执行。

## 决策

### 1. 规则包 v1 冻结与校验收紧（D3=A）

- **唯一冻结正文**：[rule-pack-v1.md](../rules/rule-pack-v1.md) 是规则作者、校验器、模拟器、Rust 运行时与共享测试向量的唯一规范来源；同目录 `rule-pack-v1.sha256` 记录该 Markdown 文件原始字节的 SHA-256（格式 `<64位小写hex>  rule-pack-v1.md`）。打包 Skill 时规范 Markdown 必须**逐字节原样**复制，禁止注入头注或重排，校验和文件同拷。
- **冻结后不改语义**：本 ADR 经 owner 批准后，`rule-pack-v1.md` 的字段/限额/校验顺序/运行语义/错误码/规范化与哈希向量冻结；后续实现（C3/C4/C5 及之后）只能按规范落地，不得自行解释或改变已冻结语义。发现规范缺陷需新增 ADR（必要时声明兼容策略或新 schema 版本），不能原地修改 v1 语义；C0 后的示例修订只能按 r5 写者矩阵回到 C0 处理。
- **校验收紧（一次完成，三端一致）**：
  - 每个对象先按输入文档顺序扫描未知键（首个未知键 → `unsupported_rule_feature`），再按固定字段顺序做类型/必填/长度/枚举短路校验，最后做跨字段关系；固定顺序写入规范，包括顶层 `schema→id→name→version→minEngine→apps→updateUrl→checkUpdateUrl→author→supportUri`。
  - 未列字段一律拒绝；移除 `apps[].modes`/`icon`、`rules[].modes`、`emit.item`/`channel` 与 `when.engine/pairs/direction/locale` 等旧形状；`apps[].rules` 非空；`rule.version` 不可为 `null`；`extract` 不可为 `null`；所有列表上限按规范拒绝，超长字符串拒绝而非截断；`extract.take`/`emit.type`/模板变量与括号空白严格校验；包内 `rule.id` 与 `scene.id` 唯一。
  - 规则场景必须由同一 App 在 `apps[].scenes[]` 显式声明（内置 scene id 也须声明，否则 `invalid_scene`）；未引用 scene 校验通过后丢弃（lint warning）；声明内置同名 scene 时展示仍取内置 l10n。
  - 严格 JSON 共享层冻结：探针顺序、pack ≤1 MiB（wrapper ≤2 MiB 且其内 pack 仍 ≤1 MiB）、gzip/zip 魔数 → `zip_unsupported`、严格 UTF-8（坏 → `invalid_utf8`，仅剥一个开头 BOM）、字符串感知 JSON5 语法探针 → `json5_unsupported`、严格 JSON（拒注释/单引号/无引号键/尾逗号/NaN/Infinity/重复键（按解码后键）/孤立代理/指数/尾垃圾）、对象/数组 ≤2000 项、解码字符串 UTF-8 字节 ≤4096、数字 token 文法 `-?(0|[1-9][0-9]*)(\.[0-9]+)?` 且 token ≤64 字节（`-0` 合法值为 0；拒 `+`、前导零 `01`/`-01`、`.5`、`1.`、指数；整数字段按数学值须为 i64 整数）、容器嵌套深度根容器为 1 且 >32 拒 `json_too_deep`、类型严格（bool≠int、`null` 不作缺省）。三端（Rust/Dart/Python）使用同一限额与迭代扫描，Dart/Python 禁止递归爆栈或 `json.loads` 默认漏洞。
  - 公共边界 `parse_pack_raw`/`parse_wrapper_bytes` 将内部 `json_too_deep`/`json_too_long`/`unsupported_number`/语法错统一归 `invalid_json`；内部诊断保留 `detail` 子码，不新增对外稳定码。`parseCheckUpdatePayload` 响应 ≤64 KiB，同一严格 UTF-8/严格 JSON 扫描；顶层必须为对象且**恰有** `id`（1..128、非空、无控制字符）与 `version`（非负 i64 整数）；任何不合法、重复键、指数、超限或未知键返回 null，上层回退全量检查。
  - 更新协议写入规范正文：链接订阅 `sourceUrl` 为更新基准；文件订阅首次 `updateUrl` 确认并固化 `updateBaseUrl` 锚点；`checkUpdateUrl` 只允许相对同 host 的 `https`，非法/跨 host/协议相对跳过检查回退全量；`id` 不变且 `version` 严格前进；失败保留旧包旧锚点；v4 明文备份含 URL 隐私提醒（无 token）。
  - `v1export` 修正为严格 v1 结构样例：`when` 只输出 `activityIds/excludeActivityIds/all/any/none/pageKind` 有值字段，移除 `when.scene/currency/engine/pairs/direction/locale`、顶层 `direction/locale`、`apps[].modes`/`rules[].modes`/`app.icon`/`emit.item`/`emit.channel`；省略空数组；输出字面量 `emit.type`、非空 `amount` 模板及与 `extract` 声明一致的变量；`scenes` 只声明该 app 规则实际引用且已声明的 scene（内置 id 同样显式声明）；`examples` 省略或合法。导出结果仅结构样例，不保证与内置求值等价；测试先 `compile_pack(export)` 成功再断言无未知键、无空数组、scene 均为已声明引用。
- 完整字段表、限额、规范化表、静态模板语法、校验顺序、运行语义与错误码表以冻结正文为准，本 ADR 只记录决定与公共边界。

### 2. D1=A：删除 GKD 探针与 `gkd_unsupported`

- 删除 `FormatProbe::GkdUnsupported`、GKD 结构特征跟踪/判定（`globalGroups/groups/matches/action`）、对应单测、Dart 解析器/模型/文案/映射与 Rust 订阅分支中的专有处理。
- 错误语义归并为两层：
  - **JSON5 语法**：字符串感知探针识别注释 `//`、`/*`、单引号字符串/键、无引号键、尾逗号 → `json5_unsupported`。合法字符串值内的 `https://`、`/*…*/` 等不误判。
  - **严格 JSON 形状/字段错**：严格 JSON 文档缺 `schema`/必填字段、含旧式键或未知键、类型/长度错误等 → 按规范返回 `invalid_json`、`unsupported_rule_feature` 等对应稳定码；不会因旧式键名被改判为 JSON5 语法错误，字符串值包含这些词也不误判。
- **GKD 字样残留口径**：用户文案/源码/测试/规范/示例/Skill/教程/其他文档零出现；仅 `docs/adr/ADR-0082*`、`docs/adr/ADR-0084*`、`docs/history/CHANGELOG.md`、`docs/maintenance/release.md` 的删除说明允许保留。验收 grep（排除白名单文件/图片/压缩包）必须为空。公开错误码表移除 `gkd_unsupported`，不提供替代专有码。

### 3. D2=B+语义：版本信息贯通、多版本规则组与运行时语义

- **版本输入贯通**：新增 `VersionInfo<'a> { name: Option<&'a str>, code: Option<i64> }`（含 `Default`）；`PageInput` 增 `version`；`OcrInput` 用 `version: VersionInfo<'a>` **替换** `version_name`；a11y/notice/ocr 解析与订阅求值均携带 `VersionInfo`；JNI 中 `version_code < 0` 或空/全 ASCII 空白 name → `None`，name ASCII trim。OCR 内置 `match_rule` 改读 `input.version.name`（保留空版本/忽略版本/前缀行为）。内置规则/`common.rs` 页面谓词行为不变；版本组与手动选择只作用于 v1 订阅规则。
- **JNI/Java 公共签名**（符号名不变，参数顺序=Java；三模式均传入 `versionName`+`versionCode`；C4 更新 Java、Rust 与双 ABI `.so`/`native-artifacts.lock`）：
  - `RstarAccessibilityService.java`（保持 package-private，文件 209 行不增）：`native int nativeOnEvent(String pkg, String activity, String versionName, long versionCode, long nowMs, int hour, String[] texts);`
  - `RstarNotificationListener.java`：`private native int nativeOnNotification(String pkg, String key, String title, String body, String versionName, long versionCode, long nowMs, int hour);`
  - `AutoOcr.java`（首参保持 `RstarAccessibilityService`）：`static native int nativeOnOcr(RstarAccessibilityService svc, String pkg, String versionName, long versionCode, long nowMs, int hour, String[] texts, int[] left, int[] top, int[] right, int[] bottom, int[] confPermille, int imageWidth, int imageHeight);`
  - Rust `auto_jni.rs` 对应 `extern "system"` 签名按同序参数展开（`JNIEnv`/`JObject`/`JClass`、`JString`、`jlong`、`jint`、`JObjectArray`、`JIntArray`）。
- **`AppVersion` 契约**（新 Java 类 `com.cxincx.rstar.AppVersion` 与纯 Java `AppVersionCache`）：`public final class AppVersion` 提供 `Version { versionName, versionCode }`、`unknown()` 返回 `("", -1)`、`lookup(Context, String pkg)`、`invalidateAll()`、`invalidatePackage(String pkg)`；`PackageManager.getPackageInfo(pkg,0)`，API≥28 用 `longVersionCode`，否则 `versionCode`；失败/不可见/异常一律 `unknown()`，不崩溃、不写敏感日志、不新增权限或 `<queries>`。缓存为纯 Java 单锁 + 锁外 probe + 全局 generation + 成功 TTL 5000ms / 失败 TTL 2000ms / LRU 64；`invalidateAll()` 与包广播失效使在途 probe 作废；`MainActivity.onResume` 调 `invalidateAll()`；动态注册 `ACTION_PACKAGE_REPLACED/REMOVED/ADDED` 失败仅降级为 onResume+TTL。查询点位于暂停/空文本检查之后、`isNoticeWatched` 之后、`ACTIVE_SEQ` 活跃校验之后、`nativeOn*` 之前，不阻塞主线程；接受最坏 5s 升级陈旧窗口并记录为已知限制。
- **多版本组定义与 canonical/哈希**：
  - 组 = 同一订阅 app 条目内规范化 `version` 约束完全相同的规则集合；每条规则恰属一组；组内保持规则声明顺序，`first_index` 为组内最早声明索引；无 `version` 规则同属 `none` 组；混合约束为单组保留全部字段。
  - canonical UTF-8 无 BOM/无空白/无尾换行，键序固定：`{"codesAny":[<int升序>],"codesMax":<int|null>,"codesMin":<int|null>,"excludeCodes":[<int升序>],"namesAny":[<UTF-8字节升序>],"prefix":<string|null>}`；数值十进制无前导零；缺失 `null`；字符串只用最小转义（仅 `"`→`\"`、`\`→`\\`，其余原样 UTF-8，控制字符已在规范禁止）；`prefix`/`namesAny` 用 ASCII trim 后存储值。`id = sha256(canonical).hex`（64 位小写）。
  - `kind` 统一优先级：`names_any` 非空 → `names`；否则 `prefix` 非空 → `prefix`；否则 codes/exclude 任一非空 → `codes`；否则 `none`（删除 `mixed`）。
  - 冻结固定向量（三端锁）：`none` canonical `{"codesAny":[],"codesMax":null,"codesMin":null,"excludeCodes":[],"namesAny":[],"prefix":null}` / `022bf45c5e27afde9ba2a15fe5261f234b55b746ab829e77e85fc314b26e4899`；`names.any=["8.0.50"]` / `6ba7eb454e251305216f447b233bae14fd07b2b6e7aea77b44c57620112057a0`；prefix-only `names.prefix="8.0."` / `af9ce7acf48c831c9bc6c1d3f88abe52b4f9a73f05c08bbe7130065543d52128`；mixed `{names:{prefix:"8.0."},codes:{min:100,max:200,any:[101,100]},excludeCodes:[150]}` canonical `{"codesAny":[100,101],"codesMax":200,"codesMin":100,"excludeCodes":[150],"namesAny":[],"prefix":"8.0."}` / `d0fd57e1b09ca55c7091856325de1cc9e8bba5bbfe3297dc73e45c84c7b39825`；非 BMP 排序 `names.any` 为 U+E000 与 U+1F600（UTF-8 字节序 U+E000 在前）canonical `{"codesAny":[],"codesMax":null,"codesMin":null,"excludeCodes":[],"namesAny":["<U+E000>","😀"],"prefix":null}`（实际 UTF-8 字符） / `d1df8475dbad84e395603ee9633e24f93cfff06597ea3b1aec19d8b59a981294`。
  - `rstar-autoparse` 直接依赖 workspace 既有 `sha2 = "0.10"`（仅依赖边变更，不新增 crate/版本，C4 更新 `crates/rstar-autoparse/Cargo.toml` 与必要时的根 `Cargo.lock`）；禁止手写哈希；Python 用 `hashlib.sha256` 对同一 canonical 字节。
- **自动选优与手动选择真值表**（详见冻结正文）：
  - 证据：name = `VersionInfo.name` ASCII trim 后非空；code = `Some(≥0)`。自动组匹配 = 所有已声明条件 AND：`names_any` 精确等于其一、`prefix` 大小写敏感 `starts_with`、`codes.min/max/any` 与 `excludeCodes` 范围/集合/排除；任一已声明条件缺证据 → 不匹配；`none` 总匹配。
  - 自动排序：当前模式候选组按 tier1 含 `names_any`（精确）→ tier2 含 `prefix`（前缀 Unicode 标量长度降序）→ tier3 含 codes/exclude（范围/集合）→ tier4 `none`（通用）；同 tier 按 `first_index` 升序；只对版本匹配组逐组尝试，组失败继续下一组，首个合法草稿即止。**精确 > 最长 prefix > codes 范围/集合 > 通用；同级按声明顺序（`first_index`）**。
  - 手动有效（存储 id 在本 app groups）：只跑该组当前模式规则并跳过版本校验；该组无规则或全失败 → 本 pack 无结果，**不回退自动组**；stale 视为无效并按自动评估但 DTO 保留 `selected=stale id`、`fallback=true`，存储保留到点「自动」或选新组；同 id 约束回归则恢复手动。
  - `ignore_version=true`（包级）优先级最高：忽略版本条件与分组，当前模式规则按 app 声明顺序逐条尝试；首个合法草稿→覆盖阻断（不回落）；无→下一 pack/内置；DTO 仍返回存储的 selected/fallback；忽略版本对 OCR 同样生效且不置 `version_unknown`。
  - 内置 app 的 `version_groups=[]`/`selected=None`/`fallback=false`，无手动选择 UI；其行为不变。场景/方式禁用只在草稿产出后判定：禁用→清草稿、`blocked`、立即返回，不回退。
  - 同包多订阅/多 App 条目：手动选择按 `app_key = sub:<pack_id>:<app_index>` 独立存储；pack 更新致 `app_index` 变化→新 key 无存储=自动，旧段保留为 orphan。
- **存储、写方与备份/降级**：`auto_overrides.ini` schema 仍 1，新增可选段 `[version:<app_key>]`（唯一 key `version_group = <64 位小写 hex>`，`<app_key>` 合法 `[A-Za-z0-9_.:-]{1,128}`；`auto` 等同缺省，新写方不出段）。旧 Rust 解析器遇该段头记 `unknown_section` 忽略；新解析器支持重复段/键 warning、非法段头/值隔离与精确 scoped 查询；`ignore_version`/scene 仍按 `[app:<pkg>]` 精确→最长 `.` 后缀。Dart 写方对目标 `[version:<appKey>]` 实现三态（`versionGroup==null` 逐字节保留、`"auto"` 删除全部目标段、64hex 替换并在受管段后追加规范段），非目标段/注释/orphan 保留，256 KiB 上限/原子替换/失败回滚不变。`.rstar` v3/v4 原样拷贝该文件：新备份带手选，旧备份无段=自动，v1/v2 恢复保持本机规则；**旧版 Dart 写方重建时丢弃未知段，降级旧版后手动选择可能丢失**（无发布版含该新格式，写入 release 说明与 ADR 知悉）。orphan 段占 256 KiB 预算并保留，超限 `overrides_too_large`。
- **`version_unknown` 收窄**：仅当 `!ignore_version`、手动无效（无或 stale）、自动最终命中 `none` 组，且本 app **当前模式规则**中存在至少一个约束组因缺证据（需 name 无 name，或需 code 无 code）未参与自动匹配时为 true；跨模式约束组不计；仅用于 OCR 诊断 notes，不改变产出/UI/阻断。
- **冻结的运行时语义（规范 = 实现 = 向量）**：v1 专用 ASCII trim 集 `{0x09,0x0A,0x0B,0x0C,0x0D,0x20}`（不 trim U+3000/Unicode）；label/pair 算法（整行相等 `sameLine` 终止、余串优先、`nextLine==nextText`、OCR 按 `(top,left)` 稳定排序）；`extract` 所有声明非 optional 字段先求值任一失败整条不产出、optional 失败→None、`string` 原样非空（全空白也成功）、`int` `parse_i64_ascii`、`decimal` `parse_v1_amount` 格式化两位、`epochMs` 严格时间；`parse_v1_amount`（ASCII trim、可选 ASCII `+/-`、`.` 后 0+ 位、K/逗号/内部空白/货币/科学计数/Unicode 符号拒、第三位 ≥5 绝对值进 1 分、checked i64、最终 `emit.amount` >0）；时间（整体 i64 直接毫秒，否则严格 19 字符 `YYYY-MM-DD HH:MM:SS`，年 0000..9999、proleptic Gregorian 闰年含 `0000-02-29`、固定 UTC+8、checked）；模板运行（`{var}` 缺失→模板 None、`{var?}` 缺失→空串、`{now}` 当前毫秒、**模板结果为空串一律视为解析失败/缺失**）；emit 回退表逐项写死（amount 失败整条不产出；time 失败/空/`"now"`→`now_ms`；merchant/note/accountFrom/accountTo 回退 chain；currency 仅 OCR 读取、缺失或模板结果空串→`CNY`；orderId 链 + `sanitize_v1_order_id` 不在非法后回退其它模板；categoryHint 仅 emit）；a11y 空/全空白文本不产出且订阅循环前 `is_own_ui || is_ignored_page` 闸门；notice 空/全空白不产出、允许空标题+非空正文、订阅内容闸门 `subscription_notification_content_allowed`；OCR 全行空/不支持包/列表页闸门、币种 `emit.currency` 缺失或模板结果空串→`CNY`，否则 trim+大写，trim 后空或非 ISO-4217→Rust `OCR_STORAGE_ERROR(8)`/`invalid parsed currency`（向量 `ocr_invalid_currency`），合法 ISO 但 ≠ 账本主币→Rust `OCR_CURRENCY_MISMATCH(10)`/`FX_ERR:ocr_currency_mismatch`（向量 `ocr_currency_mismatch`），相等才产出草稿；a11y/notice 忽略 `emit.currency`。`V1EvalResult.order_id: Option<String>` 与 `ParseOutcome.order_id` 新字段同时填充 OCR 路径；`auto_jni` 三入口优先用 `outcome.order_id`，None 时用既有 `find_strong_order_id`/`ocr_order_id`；存库键/格式不变。

### 4. D4=A：Skill、零依赖工具、共享向量与打包契约

- **唯一源**：`docs/rules/` 为规范 `rule-pack-v1.md`、校验和 `rule-pack-v1.sha256`、README、示例 `examples/*.json` 及共享测试向量 `test-vectors/{validation,simulate,override}-cases.json` 的唯一事实源；`skills/rstar-rule-author/` 不提交规范/示例/向量副本，只通过打包器逐字节引用规范与 sha 文件。
- **Skill 结构（C5 创建）**：`skills/rstar-rule-author/{SKILL.md, VERSION, references/{authoring-tutorial,evidence-collection,publishing-and-updates,troubleshooting}.md, templates/*.json, scripts/{validate_rule_pack.py,simulate_rule_pack.py,self_test.py}}`；`SKILL.md` front matter 仅 `name`+`description`、≤500 行、6 步工作流+导航、零 GKD，链接指向 `../../docs/rules/`。
- **零依赖 Python 工具**：Python 3.8+ 标准库、零第三方、无网络/子进程/`eval`/`exec`；输入 `stat` 限 pack ≤1 MiB、fixture/overrides ≤2 MiB；纯 Python 迭代严格 JSON 解析同冻结规范；自写公历/UTC+8/金额/trim/模板/orderId 算法与规范一致，不用 `datetime`/locale；不改输入文件；错误只输出 `{code,path,detail}` 不含绝对路径/原文。
  - `validate_rule_pack.py <path> [--json] [--lint]`：0 合法（`--lint` 返回 `{ok:true,warnings}`），1 内容非法（含 >1 MiB `file_too_large`、坏 UTF-8 `invalid_utf8`、JSON/schema/字段错；`--json` 输出 `{ok:false,errors:[...]}`），2 环境/用法错（缺参/未知参数/路径不存在/不可读/目录）。
  - `simulate_rule_pack.py --pack <file> --fixture <file> [--overrides <file>] [--json]`：`--pack` 单包按 `importedAtMs=0` 包装成单元素 packs（fixture 内 packs 忽略）；`--fixture` 为 simulate case 对象（读其 fixture/overrides，expect 忽略）；`--overrides` 为 JSON overrides 对象，提供时整体替代 fixture 的 overrides；退出码同 validate（内容非法含 pack >1 MiB/坏 UTF-8/坏 fixture/坏 overrides JSON→1；参数/IO/路径/目录/fixture 或 overrides >2 MiB→2）；0 含合法无命中（`draft:null`+`reason`）；`--json` 固定键序紧凑输出；错误不含绝对路径/原文。
  - `self_test.py --root <dir>`：`--root` 缺省按 cwd 探测 repo root（`docs/rules/rule-pack-v1.md`+`.sha256`）或 skill root（`references/rule-pack-v1.md`+`.sha256`）；断言规范字节 sha 匹配、信封/必需 id/用例下限、跑全部 validation+simulate 用例与 examples、校验 override 信封/必需 id/下限但不执行其语义；失败退出 1 只输出 id/码；成功打印 sha256 与各 suite 用例数。
- **共享测试向量**：三文件同构严格 JSON `{ "vectorSchema": 1, "suite": "validation"|"simulate"|"override", "spec": "rule-pack-v1", "cases": [...] }`；case 必含唯一 kebab-case `id`；Rust/Dart/Python 加载先断言 `vectorSchema/suite/spec`、`cases.length >=` 下限（validation ≥80、simulate ≥40、override ≥15）、id 唯一、必需 id 全在。validation case 统一 `{id,inputBase64,expect:{ok,code,field}}`（原始字节 base64，不设文本输入；需要锁首错字段/顺序的给 `field` 路径如 `author`/`rules[0].id`）；simulate case 含 `packs/fixture/overrides?/expect`（唯一 expect 形状、reason 枚举、OCR 币种分层、覆盖阻断、无 `currencyMismatch` 字段）；override 沿用 15 个必需 id。完整必需 id 集合、信封与 simulate/CLI 契约的摘录见冻结规范附录。
- **打包与门禁（C5）**：`scripts/package_rule_skill.py`（零依赖、不联网）在临时目录构造顶层 `rstar-rule-author/`，逐字节复制 `docs/rules/rule-pack-v1.md`→`references/rule-pack-v1.md`（无头注）与 `rule-pack-v1.sha256`→`references/rule-pack-v1.sha256`，复制 examples/test-vectors/脚本/templates，`SKILL.md` 链接改本地相对路径，生成 `SHA256SUMS` 覆盖 zip 内除自身外全部文件，输出 `dist/rstar-rule-author-skill-v1.zip`；打包器校验 `sha256(md 字节)==sha 文件`。`scripts/check-rule-skill.sh` 找 Python（`python3`/`python`/`py -3`，缺失失败），静态检查 `skills/**/*.md` 相对链接，打包到临时目录并解压后断言顶层目录、`cmp` 包内规范 md 与 `docs/rules/rule-pack-v1.md` 字节相同、sha 文件相同、`SHA256SUMS` 全匹配、包内链接存在、运行解压包内 `self_test.py --root <解压>/rstar-rule-author`，打印 sha/counts；`scripts/gate.sh` 增该步。分发只在 owner 明确请求后进行。
- **C0 范围**：本卡仅创建冻结规范/校验和/README/两个严格 JSON 示例与文档索引；`docs/rules/test-vectors/`、`docs/rules/CHANGELOG.md`、`skills/**`、`scripts/**` 留给 C3/C4/C5。`docs/rules/README.md` 现阶段只链已存在文件，`test-vectors/`、`CHANGELOG.md`、`skills/` 用代码路径文字提及不设链接。

### 5. 公共边界、兼容与稳定错误码

- **本 ADR 变更/冻结的公共边界**：
  - v1 规则包格式与校验语义：顶层/App/Scene/Rule/Version/When/Extract/Emit/Examples 字段表、严格 JSON 共享层限额与深度 32、公共错误映射、校验顺序、运行语义、规范化与 canonical/哈希向量、`json5_unsupported`/`invalid_json` 语义；规范冻结后不再改校验语义（除非新 ADR）。
  - 错误码：移除 `gkd_unsupported`；保留并冻结下方稳定码表；结果码数值不变（a11y/notice 阻断 `RESULT_DISABLED(4)`，OCR 阻断 `OCR_NOT_RECOGNIZED(0)` + `scene_disabled`/`mode_disabled`，OCR 币种非法 `OCR_STORAGE_ERROR(8)` 与不匹配 `OCR_CURRENCY_MISMATCH(10)` 分层不变）。
  - JNI/Java/FRB/DTO：三路 JNI 签名新增 `versionName`/`versionCode`（上一节完整签名）；`AppVersion`/`AppVersionCache` 新 Java 公共类与查询/失效语义；`VersionInfo`、`PageInput.version`、`OcrInput.version`（替换 `version_name`）、`ParseOutcome.order_id`；`RuleVersionGroupDto`（无 `"mixed"`）、`RuleAppDto` 新字段 `version_groups`/`selected_version_group`/`version_group_fallback`、`RuleAppDto` 既有字段语义与 `RuleVersionDto.kind` 统一优先级；`RuleCatalogDto.schema_version` 仍 1（仅进程内）。
  - 文件/存储格式：`auto_overrides.ini` schema 1 新增 `[version:<app_key>]` 段与精确 scoped 查询；`checkUpdatePayload` 严格解析 64 KiB；`.rstar` v3/v4、`subscriptions/` wrapper `storageVersion=1`、订阅包 limit 与 `.rstar` 容器格式不改；`v1` 包未发布，预发布旧 wrapper 按损坏订阅保留原字节可重导。
  - 依赖边：`rstar-autoparse` 增 workspace 既有 `sha2 = "0.10"` 直接依赖（不新增第三方 crate/版本）。
  - 工具/分发：规则规范唯一源与校验和、Skill 目录布局、零依赖 Python CLI 契约（退出码 0/1/2、`--json`、`--lint`）、共享向量信封/下限/必需 id、打包 zip 字节原样与 `SHA256SUMS` 契约。
- **稳定错误码表（冻结）**：
  - 校验/导入：`invalid_json`、`json5_unsupported`、`zip_unsupported`、`file_too_large`、`invalid_utf8`、`unsupported_schema`、`min_engine_too_new`、`unsupported_rule_feature`、`invalid_scene`、`too_many_rules`。
  - 订阅/存储：`too_many_subscriptions`、`rules_storage_limit`、`storage_error`、`storage_conflict`、`duplicate_subscription_id`、`version_not_advanced`、`id_mismatch`、`invalid_display_name`、`invalid_url`、`invalid_update_url`（仅内部诊断/测试稳定码）、`not_found`、`network_error`、`timeout`、`recovery_active`、`rollback_incomplete`。
  - 运行时/覆盖：`overrides_too_large`、`installed_apps_failed`、`icons_unavailable`/`icons_invalid_request`（新通道，C2）。
  - 覆盖 warning：`unknown_section`、`unknown_key`、`duplicate_section`、`duplicate_key`、`invalid_schema`、`invalid_value`、`mixed_app_override`。
  - 内部诊断子码：`json_too_deep`、`json_too_long`、`unsupported_number` 与语法错只在内部/测试/lint 出现，公共边界统一映射 `invalid_json`；不新增对外稳定码。
- **冻结声明**：本 ADR 经 owner 批准（2026-12-18）后，v1 校验/运行语义与 canonical 哈希向量冻结；后续实现与工具若发现与本 ADR/冻结规范不一致，必须修正实现或提出新 ADR，不得改冻结语义或修改已冻结示例。规范正文由其 sha256 文件锁定。

### 6. 明确不做项与未验证项

- **明确不做（r5 §9）**：GKD 兼容/转换；第三方规则格式；新危险权限/`QUERY_ALL_PACKAGES`/新 `<queries>`；DB schema/金额展示规则/CSV 列/`.rstar` 容器版本/包名/既有结果码改动；改 `auto_rules.ini` 既有语义或 `common.rs` 内置解析；内置 App 的版本组 UI/手选；App 内规则编辑器；后台订阅轮询/自动重试；新 Rust/pub/Python 第三方依赖（`sha2` 仅 workspace 既有 `0.10` 直接依赖边）；Python 内置规则模拟（内置回归仅 Rust 测试）；向外分发 Skill/zip 未经 owner 明确请求。
- **未验证（实施卡设备走查）**：各 ROM AdaptiveIcon 视觉与包可见性导致的版本未知提示；`AppVersion` 在无障碍/通知/OCR 线程的耗时与失败率（需实测记录每事件耗时与失败率）；Android 广播动态注册在各 ROM 的投递与 `RECEIVER_EXPORTED` 行为（最坏 5s 陈旧窗口）；Python 在开发机/门禁环境的可执行路径（`python3`/`python`/`py -3`）；外部作者首次安装 Skill/打包演练；预发布旧包的真实依赖情况（发布说明给出按冻结规范重导路径）；C0 仅文档/示例，尚未经真实实现校验器交叉验证（由 C3/C4/C5 与向量/self_test 锁定）。

## 影响（迁移、兼容、测试）

- **v1 未发布，预发布旧包兼容策略**：v1 规则包尚未随任何正式版发布。预发布旧 wrapper（含已删字段/未知键/截断/`version:null`/未声明内置 scene 等）由 `scan_subscriptions` 归 `CorruptSubscription{error_code}`，**原文件不删不改**、不进 catalog、不参与 `active_packs`；更新/重导合法包原子替换；删除照旧。`.rstar` v3/v4 恢复含旧 wrapper 时恢复本身成功、损坏订阅不崩溃、可删除。`docs/maintenance/release.md` 与 `docs/history/CHANGELOG.md` 在 C3/C4 追加说明「预发布 v1 包须按冻结规范重导；正式版未发布旧格式包」。v1export 产物只是结构样例，不是可消费订阅包。
- **迁移/默认兼容**：无 `auto_overrides.ini` 或旧文件无 `[version:]` 段 → 自动匹配当前版本、全场景启用、忽略版本关，与既有默认等价；内置解析/OCR 前缀/忽略版本/空版本语义与 `common.rs` 不变。旧版 Rust 解析器忽略 `[version:]`（`unknown_section` warning），旧版 Dart 写方重建时丢弃未知段 → 降级旧版后手选可能丢失（无发布版含该新格式）；`.rstar` v3/v4 新备份携带手选、旧备份无段=自动、v1/v2 恢复保留本机规则。旧格式预发布包变损坏订阅但可重导。
- **安全/隐私**：规则/订阅视为不可信输入；严格 JSON 限额/深度/集合/字符串上限、无正则/脚本 eval、无网络、校验顺序与错误脱敏；示例/向量/测试全部合成数据，不含真实商户、账单、截图、凭据、PII；v4 明文备份提醒 URL 隐私且无 token；工具不输出绝对路径/原文。
- **测试与门禁（实施卡按 r5 矩阵）**：C3 落 `validation-cases.json`（信封+≥80+必需 id）与 Rust/Dart 同码、旧 wrapper/恢复、GKD 测试逐条映射替换且 Rust 测试总数 ≥1115；C4 落 `simulate/override-cases.json`（≥40/≥15+必需 id）、真值表/固定 canonical 5 向量/手选/stale/fallback/多订阅/overrides 三态与回滚/恢复/DTO、`AppVersionCacheTest` 纯 Java `javac/java` 输出、双 ABI `.so`+`native-artifacts.lock`+`check-native`、Android 编译与 release APK 装机（合成多版本包/三模式截图/`adb shell sqlite3` 对账/logcat 无 JNI 错/AppVersion 耗时失败率）；C5 落 Skill/Python/教程/打包/`scripts/check-rule-skill.sh` 接入 `gate.sh`，self_test 双根+CLI 负例（退出 0/1/2）；C0 仅验收 `bash scripts/check-docs.sh`、sha 与 md 字节一致、示例可被 Python `json.tool` 解析、README 不链未创建文件、GKD grep 白名单清空，不重编 APK、不改代码/不宣称已实现。
- **冻结产物**：`docs/rules/rule-pack-v1.md` 的示例/字段以 r5 为准；C3/C4/C5 发现示例非法必须回 C0 修订（不得在 C3/C4/C5 改示例），C0 对示例做 JSON 语法验证；规范校验和随规范字节同步维护。

## 备选与否决理由

- **发布后逐步收紧 v1 校验**：否决。v1 尚未随正式版发布，现在一次性冻结并收紧成本最低；发布后再收紧会让已分发规则包失效且无法回滚语义。
- **保留 GKD 结构探针或私有结构兼容层**：否决（D1=A）。公开面零 GKD、统一 JSON5 语法错误与严格 JSON 结构错误，减少专有维护面与绕过风险。
- **只带 `versionName` 或仅 OCR 支持版本**：否决（D2=B+语义）。三模式统一 `versionName`+`versionCode` 才能支撑同 App 多版本组、自动选优、手选与未知版本的一致语义；只扩展部分模式会产生跨模式行为不一致。
- **版本组靠多个订阅包或拆分 App 条目表达**：否决。同包内规则组 + canonical 组 id + 单段 scoped 手选可以保持排序/回退/备份语义可解释，避免用户管理多包与冲突。
- **手动选择语义用合并/回退**：否决。手选组无规则或失败必须结束本 pack 不回落自动组；ignore_version 优先级最高；stale 自动评估但保留存值便于恢复，避免隐式串组执行。
- **把规范/示例/向量副本提交进 Skill 目录**：否决（D4=A）。副本会漂移；以 `docs/rules/` 唯一源逐字节打包并校验 sha/`SHA256SUMS`，`self_test` 双根验证。
- **Python 工具依赖第三方 CLI 或 `json.loads` 默认行为**：否决。要求零第三方、纯标准库、迭代严格解析与同限额，避免安全差异与假绿；不联网/不 eval。
- **引入新依赖或手写哈希**：否决。`sha2` 仅复用 workspace 既有 `0.10` 直接依赖边，禁止手写哈希；其余不新增第三方 crate/依赖。

## 风险、未决与未验证项

- 冻结后任何语义修正都需新 ADR；若实现卡发现规范歧义必须按 r5 流程停下回 C0/新增 ADR，禁止实现私改。
- `AppVersion` 动态广播/缓存与各 ROM 包可见性、线程耗时仍有设备实测风险（见未验证项）；5s 陈旧窗口作为已知限制记录，不静默扩大权限。
- 旧版 Dart 写方降级会丢 `[version:]` 段；旧预发布包变损坏订阅需用户重导，发布说明须明确（无正式版包含该格式）。
- Python 工具在 Windows/门禁环境路径（`python3`/`python`/`py -3`）与打包自测需 C5 门禁实测；外部作者首次体验未验证。
- C0 仅 docs-only：不重编 APK、不改生成物/原生库/源码，不宣称 C3/C4/C5 功能已实现；`docs/rules/test-vectors/`、`docs/rules/CHANGELOG.md`、`skills/**`、`scripts/**` 由后续卡片按 allowed_paths 落地。
