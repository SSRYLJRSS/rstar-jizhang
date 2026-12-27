# 发布手册：版本、构建、验签、上传与回滚

> 适用：Rstar / R星记账 Android release。发布是 owner 的动作；本文只写怎么做与怎么验。
> 环境、jniLibs、装机排错见 [`pitfalls.md`](pitfalls.md)。

## 1. 版本规则

一次发布要**同时**改两处，少一处都不算改：

| 位置 | 字段 | 本次值 |
|---|---|---|
| `app/pubspec.yaml` | `version:` | `1.1.0+4`（`+` 后是 build number） |
| `app/android/local.properties` | `rstar.versionCode` / `rstar.versionName` | `4` / `1.1.0` |

`local.properties` **优先**：`app/android/app/build.gradle.kts` 取
`rstar.versionCode/versionName`（本地属性或同名环境变量/`-P`），取不到才回落到
Flutter 从 `pubspec.yaml` 注入的值。且 release 构建强制要求显式的、大于 1 的
`versionCode`，缺失会直接 `GradleException`。所以：

- 只改 `pubspec.yaml`：在已配置 `local.properties` 的机器上被覆盖，APK 仍是旧版本；
  在没有 `local.properties` 的机器上 release 直接构建失败。
- `local.properties` 含签名与云盘密钥，**不读取、不打印、不提交**；CI 改用
  `-Prstar.versionCode=N -Prstar.versionName=X` 或环境变量注入。

`versionCode` 只增不减；同一版本号不得重复发布。

发布不变式（每次发布都必须同时成立）：

- `versionName` 只能前进（任一段递增均可，如 `1.1.0` → `1.1.1` 或 `1.2.1` → `1.50`），
  不得回退，也不得原地重发同名版本；
- Git tag 严格等于 `v<versionName>`（如 `v1.1.1`、`v1.50`），不写其它形式；
- `versionCode` 严格单调递增（通常每次 +1），不参与版本比较或对外展示。

应用内更新检查按 `versionName` 判断新旧，所以只加 `versionCode` 的同名重发会让
已装用户永远看到「已是最新」。

仓库纪律：仓库不可改名、不可转为私有。已安装版本的更新检查依赖固定地址
`https://github.com/SSRYLJRSS/rstar-jizhang/releases/latest`；改名或转私有会让
所有已装版本的检查永久失效（404 / 需登录），只能由用户手动安装新地址的包。

## 2. 构建（本机）

前置：`ANDROID_HOME`（含 `build-tools`/`ndk`）、`JAVA_HOME`、Rust 与 NDK 已按
`pitfalls.md` 配好。工作目录是 `app/`。

```bash
cd app
export FLUTTER_ROOT="<FLUTTER_ROOT>"
export PATH="<FLUTTER_ROOT>/bin/mingit/cmd:<FLUTTER_ROOT>/bin/cache/dart-sdk/bin:$PATH"
DART="$(cygpath -m <FLUTTER_ROOT>/bin/cache/dart-sdk/bin/dart.exe)"
SNAP="$(cygpath -m <FLUTTER_ROOT>/bin/cache/flutter_tools.snapshot)"
PKGS="$(cygpath -m <FLUTTER_ROOT>/packages/flutter_tools/.dart_tool/package_config.json)"
"$DART" --disable-dart-dev --packages="$PKGS" "$SNAP" build apk --release --no-pub \
  --target-platform android-arm64,android-x64
```

产物：`app/build/app/outputs/flutter-apk/app-release.apk`。

要点：

- `FLUTTER_ROOT` 必须写原生 `<FLUTTER_ROOT>`（Windows 盘符形式），不要写 MSYS 的 `/f/...`：后者会让
  `flutter build` 在 `Git.logSync` 报「目录名称无效」。
- 把 Flutter 自带的 mingit 放进 `PATH`，并直接调用 `flutter_tools.snapshot`：这台
  机器 `flutter` 包装脚本会因 PowerShell 的 `git.exe`/编码问题失败（原因见
  `scripts/gate.sh` 头部注释）。
- `--no-pub` 防止构建过程改写 `app/pubspec.lock`（仓库锁 `pub.dev`，本地镜像会改写）。
- 不用 `--split-per-abi`：发布包必须同时带 `arm64-v8a` 与 `x86_64`。
- 构建前先确认原生库未漂移：`sha256sum -c scripts/native-artifacts.lock`（仓库根执行）
  必须全 `OK`。不一致先停下报告，**不要顺手重编 `.so`**。
- 产物原地保留，不要删除/移动。

## 3. 校验

三条都跑，输出留证。

### 3.1 发布脚本

第二个参数是**上一发布版**的 `versionCode`（不是新版的）；脚本判 `<=` 即失败。
第三个参数可选，传本次 tag（`v<versionName>`）；传入时脚本断言 APK 的
`versionName` 与去掉前导 `v` 的 tag 完全相等，不等即 `exit 1`。

```bash
bash scripts/verify_release_apk.sh \
  app/build/app/outputs/flutter-apk/app-release.apk 3 v1.1.0
```

必须 `exit 0`，输出含 `versionCode=4 versionName=1.1.0` 与
`versionName 与 tag 一致（v1.1.0）`。

⚠ 脚本在找不到 Android SDK（`apksigner`/`aapt`）时会打印 `WARN` 并**静默跳过**
对应检查，仍然 `exit 0`。**传了 tag 时例外**：缺少 `aapt` 无法断言 versionName，
脚本直接失败。所以先断言 SDK 与工具存在，再看脚本结论：

```bash
: "${ANDROID_HOME:?ANDROID_HOME 未设置}"
ls "$ANDROID_HOME"/build-tools/*/apksigner* >/dev/null
ls "$ANDROID_HOME"/build-tools/*/aapt2*   >/dev/null
```

### 3.2 证书指纹

```bash
APK=app/build/app/outputs/flutter-apk/app-release.apk
APKSIGNER="$(ls -1 "$ANDROID_HOME"/build-tools/*/apksigner* | sort -V | tail -1)"
"$APKSIGNER" verify --print-certs "$APK"
```

`Signer #1 certificate SHA-256 digest` 必须等于
`720719034eb5de1aac177171ca9ea897a3881e5aea8adcdb5cd597a2cf55777e`。不等就**停下
报告**：换证书意味着老用户必须卸载重装，本地账本会丢。

### 3.3 APK 摘要

```bash
sha256sum "$APK"
```

把值记入发布交接与发布说明（README 不再维护 APK 摘要占位）。上传后以同一值核对
Release 资产（见下一节）。

### 3.4 随包官方 v2 种子资产段

`scripts/verify_release_apk.sh` 的完整 release 调用在签名/ABI/版本检查之外，追加官方
v2 种子资产段：从脚本自身路径定位仓库根，`unzip -Z1` 断言 APK 内恰有
`assets/flutter_assets/assets/official-v2/official.json` 与
`assets/flutter_assets/assets/official-v2/official.sha256` 两份，拒绝其它
`official*.json`/`*.sha256`/`rules-feed*`/`official.check.json` 与内嵌规则 JSON，
解包后与仓库 `rules-feed/v2/official.{json,sha256}` 逐字节 `cmp` 并核对 SHA-256。

未正式构建/签名 release APK 时，可用 debug APK 只跑资产段（不调用 `apksigner`/`aapt`，
debug 证书也能验证同一段代码）：

```bash
bash scripts/verify_release_apk.sh --seed-assets-only \
  app/build/app/outputs/flutter-apk/app-debug.apk
```

正式 release 段在未构建正式签名 APK 前标 **UNVERIFIED**；`--remote` 与正式发布仍待
owner 授权，不在本机门禁自动执行。

## 4. 发布步骤

确认工作树只含本次改动、`gate.sh` 全绿、上面的校验都通过后：

```bash
git tag -a v1.1.0 -m "v1.1.0"
# 远端默认分支是 main；本地分支可能叫 master，推到 main 而不是新建 master
git push origin HEAD:main
git push origin v1.1.0

# gh 不会重命名资产：先按发布名复制（dist/ 已被 .gitignore 忽略）
mkdir -p dist
cp app/build/app/outputs/flutter-apk/app-release.apk dist/rstar-v1.1.0.apk
gh release create v1.1.0 dist/rstar-v1.1.0.apk \
  --title "v1.1.0" --notes-file <发布说明.md>

# 回读资产名
gh release view v1.1.0 --json assets --jq '.assets[].name'

# 下载回来比 sha256
gh release download v1.1.0 --pattern rstar-v1.1.0.apk --dir /tmp/rstar-v1.1.0
sha256sum /tmp/rstar-v1.1.0/rstar-v1.1.0.apk
```

下载回来的摘要必须与 `dist/rstar-v1.1.0.apk`、README 中的值三者一致。发布说明至少
包含：版本号、证书 SHA-256、支持的 ABI、schema 升级不可回退与备份提醒、需手动授予
的权限。

## 5. 升级提示（schema v11 / 多币种）

v11 起数据库与备份格式不可降级（ADR-0077）：

- **升级前先备份**：在设置 → 备份页做一份本地备份（加密或明文）再升级。
- **旧版本不兼容**：升级后旧版本 App 拒收 v11 数据库与新备份；升级后创建/写入的
  新备份无法用旧版本打开。
- **回滚会丢新写入**：回滚到旧版本意味着恢复升级前的备份，升级后新增/修改的数据
  会丢失。
- 升级后首次启动会弹出一次性「数据升级提示」，关闭后写
  `configs.mc_v11_upgrade_notice=0` 不再弹出；备份页常驻同样的升级说明。

## 5.1 升级提示（schema v12 / 清理式迁移，ADR-0081）

v12 起是不可逆的清理式迁移，旧版 App 完全不能打开 v12 库或新备份：

- **升级前先备份**：设置 → 备份页做一份本地备份（加密或明文）再升级；系统会在真正写入前自动生成
  `<db 目录>/rstar-before-v12-<stamp>.db` 安全备份（先写 `.tmp`→校验后 rename 最终名）。该备份
  不出现在普通备份列表（`list_snapshots` 排除 `rstar-before-v12-*` 与 `rstar-before-restore-*`），
  保留策略按快照目录人工/后续归档处理；启动时清理陈旧 `.rstar-before-v12-*.tmp`。
- **升级清理公告**：只要本次迁移会删记录或清理用户数据（真实成员分摊、旧 BORROW/混合组合组拆单、
  标签/商家、旧预算隐藏范围、保存筛选/模板旧字段、自动映射等，按 `cleanup_items` 逐条列分类笔数
  与名称），启动即弹出根级阻塞公告，不限是否用过成员分摊；「暂不升级，退出」不写库不改 sidecar；
  确认后带 `confirm_token` 迁移并保留安全备份。无任何用户数据变化的旧库静默迁移，不弹公告、不写
  pending。用户应按提示截图/记录将被清理的记录（照片文件不自动删除但建议留存）。
- **旧版不兼容与回滚**：升级后旧版 App 拒收 v12 库与新备份；回滚只能用升级前备份（旧版 App 仅能
  打开其支持的旧版本备份），升级后新增/修改的数据会丢失。升级失败/`preview_changed` 会回滚原版本
  并删除本次新建的 `.tmp`/安全备份，不换库、不 bump epoch。
- **旧备份恢复**（`.db` / `.rstar` / 云配对暂存库）：旧版本备份必须先预检（沙箱副本只读预览，不修改
  原备份/暂存候选），有清理项时展示同一公告，确认后带 `confirm_token` 提交；确认后同事务执行
  v<11 前缀迁移与 v12 核心，校验/迁移失败回滚候选仍为原版本 v9/v10/v11、删除本次 safety、不换库、
  不自增 epoch；取消或 token 无效不改主库。`target_fingerprint` 升 `rstar-restore-target-v3`
  （按 `(detail_id, member_id)` 流式排序哈希，不再含 `shop_name`；v11 目标库仅分摊金额变化不改
  指纹，v12 后改借贷对方使旧票据失效）。
- **CSV/XLSX/导入**：导出 CSV v4 14 列（`类型,日期,大类,小类,金额,账户,账户2,报销,备注,图片,币种,
  基准金额,原币金额,汇率x1000`），XLSX 10 列（无商家/标签列）；导入旧 v1/v2 文件时三旧列（角色/
  标签/商家）全空按原列位兼容，任一非空整文件拒 `CSV_ERR:legacy_removed_columns:`；v3 不支持
  （`CSV_ERR:v3_unsupported:`），请用当前版本重新导出；ObjectBox/小星导入单默认全额保留、真实
  分摊跳过并在报告计数（`legacy_member_split`），标签/商家不导入并计数。
- **自动记账/JNI/照片**：旧库待升级（pending）期间自动记账/JNI/短连接被 storage 打开闸门拒绝
  （`MIGRATION_ERR:pending:`），零写入；`recover_pending_db_swap` 对旧版本/pending 返回 `Ok(false)`
  不做文件收敛。照片文件不随明细删除，孤儿回收沿用既有规则。
- **功能变化**：成员管理恢复入口但仅服务借贷对方（有 live 成员账本新建/清空/切换借贷必选对方，
  旧已删对方显示已删除可保留）；借贷编辑开放（`detailEditable` 0..3），改分类/类型重算
  `loan_role`；组合账户禁止借贷；标签/商家入口与页面删除。

## 5.2 备份与自动记账规则（`.rstar` v3/v4）

- **新格式**：有口令生成 v3（AES-256，全部条目含规则与订阅加密）；无口令需确认后生成 v4（明文，含规则覆盖、订阅及 `sourceUrl`/`updateBaseUrl` 等来源/更新地址）。不再生成 v1/v2 新包，旧版 App 无法打开 v3/v4；旧版 v1/v2 备份恢复时只换账本与照片，本机规则设置保持不变。
- **规则恢复语义**：v3/v4 恢复会把账本、照片、规则覆盖与订阅作为一个整体替换（不合并）；本机有而备份没有的受管订阅移除，停用订阅保持停用，恢复后重新加载并重建白名单快照。高级 `auto_rules.ini` 不随备份、不会被恢复改动；`watched_snapshot.txt` 为派生缓存不备份。系统 Android 备份/设备迁移继续排除 `rules/`。
- **自动备份口令门**：自动本地备份无已存口令时跳过本轮，不生成明文 v4、不写/覆盖 `.rstar`、不推进成功时间，并在备份页提示「自动备份需要设置备份口令（否则规则与订阅不会随备份保存）」。手动「立即备份」无口令仍可确认后生成 v4。
- **云端**：自动上传只挑加密包（新版即 v3），不自动上传明文 v4；云端 `.rstar` 恢复只显示一次规则感知确认，取消/失败清理临时副本。
- **发布说明建议**：提醒用户升级前备份、自动备份需先设置口令、新备份旧版不可打开。

## 5.3 单币种账本显示与升级提示（ADR-0083）

本版不升 schema、不改备份/CSV/DTO/FRB 签名/JNI 符号，仅收敛显示层与 UI 写入口径
（Rust 内部 0 位回收站/模板提取修正已按流程重建双 ABI 并更新 lock）：

- **显示**：全 App 只读金额只显示纯数字（保留 0/2 位小数、千分位、负号）；唯一
  展示币种文字处是首页「本月结余」Hero 右上角的账本币种胶囊。`currency_audit=1`
  的旧非 RMB 只读账本仍按 CNY/2 位只读显示并保留提示。
- **写入**：记一笔/编辑/模板/退款/组合/周期/账户/预算/筛选金额输入不再有币种轮盘、
  换算预览或单位后缀，保存按当前账本主币 identity（`currencyId: 0`）。
- **旧数据兼容**：旧外币明细只显示主币金额单行，编辑按主币回填、保存后原币快照
  归一清空（旧备份/历史 CSV 仍保留原字段）；旧外币模板不显示/不沿用原值、提示需
  重新保存（可删除、不可改名）；旧保存筛选的 `currencyId` 统一归一 `-1`。
- **一次性提示**：首次启动在 v11 升级提示之后串行弹出
  「虽然现在支持多个货币，但一个账本只能用一个货币」，关闭写
  `configs.mc_single_currency_notice=0`；与 `mc_v11_upgrade_notice` 独立。
- **已知限制**：恢复/备份/云恢复预览在候选库币种不可得时按当前 scope/2 位兜底；
  迁移清理预览跨 0/2 位混合账本共用单个币种小数位；0 位账本在原生悬浮窗与自动
  记账通知中仍按两位 `.00` 显示；跨账本混合币种对比不换算，仅提示口径不同；
  单币种是 UI 写入约定，不是数据库不变量（旧客户端/CSV v2/v4/复制路径仍可能保留
  外币行，旧模板 API 非零币种仍可读写）。
- **发布说明建议**：告知用户金额只显示数字、首页右上角显示当前账本币种、记账与
  模板不再选币种；旧外币模板需重新保存。

## 5.4 规则包 v1 严格校验（ADR-0084）

- **预发布包需重导**：此前开发/预发布版本导出的 v1 规则包可能带有旧字段、宽松 JSON5 或未声明场景等历史写法，必须按冻结规范 `docs/rules/rule-pack-v1.md` 重新导出后再导入；正式版未发布过旧格式规则包，因此不提供旧格式兼容迁移。
- **错误码**：JSON5 统一拒绝为 `json5_unsupported`，不再有 GKD 专用错误码或文案；严格 JSON 语法/结构/未知字段分别按规范报 `invalid_json` / `unsupported_rule_feature`。
- **旧 wrapper/旧备份**：本机旧格式订阅包只读保留，不删除、不改写、不进入有效规则；同 id 重新导入或更新会原子替换。含旧格式订阅的 `.rstar` v3/v4 备份仍可恢复，恢复后损坏项列为不可用并可单独删除。
- **发布说明建议**：告知使用过开发版规则包的用户按新规范重新导出后再导入；更新提示与导入错误文案以当前版本为准。

## 5.5 多版本规则组与手选版本（ADR-0084）

- **版本证据贯通**：无障碍/通知/OCR 解析与 JNI 入口统一传递已装应用 `versionName`/`versionCode`；Android 侧 `AppVersion` 缓存成功 5 秒、失败 2 秒，包变更广播与回前台时失效。最坏情况下升级/覆盖安装后最多约 5 秒仍使用旧版本证据，期间手动选择/自动分组可能按旧版本执行；失败探测期间按未知版本处理（仅匹配通用 `none` 组），不会阻断记账产出。
- **多版本规则组**：同一订阅应用内约束相同的规则归为一组，组 id 为规范化约束 JSON 的 SHA-256；自动选择按 `names.any` → `names.prefix`（长者优先）→ 版本码范围/列表/排除 → 无约束 的优先级尝试，同级按声明顺序。手动选择跳过版本校验且不再回退自动组；手选组当前模式无规则或无合法草稿时本包不产出（不回落其它组），继续尝试后续订阅包（V2-7 起已无内置规则兜底）。手选组已失效时保留磁盘存储并按自动匹配运行，UI 显示回退提示；未知版本只匹配无约束组。忽略版本开启时优先直接按声明顺序运行当前模式规则，忽略手选/自动分组。
- **手选存储与写方**：`auto_overrides.ini` 新增 `[version:<app_key>]` 段（`app_key` 为 `sub:<pack_id>:<app_index>`，值 64 位小写 sha256 或 `auto`）；各订阅应用条目独立。旧 Rust 解析器遇该段记 `unknown_section` 忽略；新解析器重复段后段覆盖、重复键后值覆盖、非法值忽略并告警。Dart 写方切换忽略版本/场景/方式时原样保留目标段（含重复段/注释/行尾）；切换自动删除目标段；选择有效组写规范段；非法 appKey/组 id 拒绝并保留旧文件。**降级风险**：旧版 Dart 写方重建覆盖文件时会丢弃无法识别的 `[version:]` 段（旧 Rust 解析器仅告警忽略），降级回旧版后手动选择可能丢失并回到自动选择；请升级前备份覆盖文件。
- **备份与兼容**：`.rstar` v3/v4 原样拷贝 `auto_overrides.ini`，新备份恢复后保留手选；旧备份无 `[version:]` 段时恢复后等同自动选择。v1/v2 备份恢复仍只替换账本与照片，保持本机规则设置。orphan `[version:]` 段与其他保留内容共同占用 256 KiB 覆盖文件上限并保留，超限时写方拒绝并报 `overrides_too_large`。
- **运行语义**：模板空结果回退顺序、金额/UTC+8 时间/订单号净化按冻结规范执行；OCR 币种区分非法 ISO 与非法币种不匹配；JNI 优先采用规则净化后的订单号，缺失时回退既有强订单号/OCR 订单号查找。

## 5.6 规则作者 Skill 与规则包工具（C5）

- **仓库内容**：`skills/rstar-rule-author/`（`SKILL.source.md`（打包入口写为 `SKILL.md`）、`VERSION`、`references/` 教程/证据采集/发布更新/排障、`templates/` 合法合成模板、`scripts/` 零依赖 Python 校验/模拟/自测与共享实现）；`scripts/package_rule_skill.py` 打包器与 `scripts/check-rule-skill.sh` 门禁步。规范/示例/测试向量的唯一源仍是 `docs/rules/`，仓库 Skill 源不提交副本；本节为 C5 时点的记录，SemVer/文件名与包内容约定见 5.7。
- **工具要求**：Python 3.8+ 标准库即可，零第三方、不联网、无子进程、无 `eval`/`exec`/`datetime`/locale，也不修改输入文件。校验/模拟/自测命令与 Windows `python` / `py -3` 替代见 `docs/maintenance/pitfalls.md` 第 7 节与 `skills/rstar-rule-author/SKILL.source.md`。
- **打包**：`python scripts/package_rule_skill.py` 默认输出 `dist/rstar-rule-author-skill-<version>.zip`（版本自 `VERSION`，`dist/` 忽略，不提交）。zip 顶层固定 `rstar-rule-author/`，`references/rule-pack-v1.md` 与 `.sha256` 从 `docs/rules/` 逐字节原样复制（无头注/不改写），`SKILL.md` 与教程只把指向 `docs/rules/` 的链接改为包内本地相对路径（每个 Markdown 按其所在包内目录用 `posixpath.relpath` 计算目标，嵌套教程同样正确）；`references/SOURCES.md` 记录来源路径与 sha 文件名，`SHA256SUMS` 覆盖包内除自身外全部文件（相对 `rstar-rule-author/` 根目录，可在包根 `sha256sum -c SHA256SUMS`）。冻结规范 md 与 sha 文件必须为 LF（根 `.gitattributes` 固定 `docs/rules/** -text` 与 `skills/** -text`）；打包前只接受原始字节 `sha256(rule-pack-v1.md)` 严格等于 sha 文件记录值，不做 CRLF 规范化，打包字节与磁盘文件一致。
- **门禁与自测**：`bash scripts/check-rule-skill.sh` 自动查找可执行 `python3`/`python`/`py -3`（找不到失败），静态检查 `skills/**/*.md` 相对链接，调用打包器到临时目录并解压，断言顶层、`cmp` 包内规范 md/sha 与 `docs/rules/` 字节一致、`SHA256SUMS` 全部匹配、包内 md 链接存在、模板可校验，并运行仓库根与解压包内 `self_test.py`（当前向量 validation 130 / simulate 55 / override 21、examples 2；override 只校验信封/必需 id/下限/形状，语义由 Rust/Dart 测试消费）。`scripts/gate.sh` 已含该步骤。
- **安装与分发**：解压 zip 后把 `rstar-rule-author/` 目录整体复制到 agent harness 的 skills 目录即可使用；也可直接使用仓库内 `skills/rstar-rule-author/` 源。**对外分发**（GitHub Release 资产、附件、群文件等）必须先获得 owner 明确请求；默认只在仓库内与本地验证，不自动发布、不把 zip 提交到仓库。
- **隐私与清理**：教程与证据采集只使用测试设备与合成数据（合成包名 `com.example.*`、保留域名 `*.example.invalid`），不接触真实账单、截图、订单号、商户、账户或令牌；取证后清理测试设备 `/sdcard/window.xml` 与本地临时 XML/截图/pack/fixture/overrides/解压目录（清单见 `skills/rstar-rule-author/references/evidence-collection.md`）。v4 明文备份包含规则覆盖、订阅及 `sourceUrl`/`updateBaseUrl` 等 URL，任何拿到文件的人可读；备份不携带 token，但仍需向用户明确提醒。工具错误只输出稳定错误码、字段路径与简短 detail，不含绝对路径、输入原文、完整 URL/token。
- **发布说明建议（面向普通用户可读）**：告知现在提供“规则作者技能包”，可用于编写/校验规则包；规则包继续采用严格 JSON 校验，旧开发版规则包需按最新规范重新导出；更新规则包需保持 id 不变并提高版本号，更新失败保留原规则包；测试与取证请只用测试设备和合成数据；使用明文备份（v4）时注意备份内包含规则、订阅与更新地址，请妥善保管。

## 5.7 两个 Skill 的版本、打包与发布流程（item 78；GitHub 先发 + owner SkillHub 同步/回链）

> 本节约定自 item 78-A 起生效；实际发布只在仓库 owner 明确请求后执行，worker 不建 tag/Release、不操作 SkillHub 账号。

- **版本源与版本关系**：`skills/rstar-rule-author/VERSION`、`skills/rstar-ledger-converter/VERSION` 是唯一版本源（SemVer `MAJOR.MINOR.PATCH`，单行 + LF）。`scripts/skill-distribution.json` 记录每个 Skill 的 `slug`、`displayName`、`version`、`license`、`homepage`、`tags`、`summary`、`skillDir`、`entry`、`file`；`version` 必须与 `VERSION` 逐字符相等，`file` 必须是 `<slug>-skill-<version>.zip`。规则作者 Skill 发布 `1.0.0`（`rule-pack-v2` 落地后再升 `1.1.0`）；转换 Skill 在 item 78-A 是未发布的基线 `1.0.0`（**不发布、不建 1.0.0 tag/Release**），item 79-A 曾升为 `1.1.0`（含 `photo-package-v1` 图文包导入+导出），截至 item 78-B 实际发布版本为 **`1.4.0`**（含 `standard-ledger-v2`、`photo-package-v2` 与 `rstar-account-init-v1`）；转换 Skill 当前源版本为 **`1.5.0`**（移除对外小星第三方来源），尚未发布、尚未创建 `1.5.0` tag/Release。门禁只断言 `VERSION`/JSON/frontmatter/ZIP 文件名彼此一致且为合法 SemVer，不硬编码具体发布版本；发布前由发布检查/发布清单确认规则 `1.0.0`、转换 `1.5.0`（未发布）的最终基线（历史 79-A/79-D 段记录的 `1.1.0` 为当时时点值，已由 5.10 发布记录替代）。
- **发布包内容**：两个打包器生成确定性 ZIP，顶层分别为 `rstar-rule-author/`、`rstar-ledger-converter/`；按名称排序递归复制全部源目录（嵌套目录纳入，符号链接/junction/其他 reparse point/特殊文件直接报错拒绝；Windows 上用 `lstat` 的 `FILE_ATTRIBUTE_REPARSE_POINT` 识别 junction，兼容 Python 3.8–3.11，`os.path.isjunction`/`islink` 仅作补充），包含 `SKILL.md`、`VERSION`、`LICENSE`（仓库 MITNC-1.0 原样复制）、`README.md`、`QUICKSTART.md`（由 `docs/skills/quick-start.md` 复制，仅把相对链接改写为包内路径或仓库地址）、`SHA256SUMS`（覆盖包内除自身外全部文件，格式 `<sha256>  <path>`）、`references/`、`scripts/`、`templates/`、`examples/`、`test-vectors/`；规则包另含 `references/rule-pack-v1.md`/`.sha256`（从 `docs/rules/` 逐字节复制）与 `references/SOURCES.md`；转换包含 `references/standard-ledger-v1.md`/`.sha256` 与 `references/photo-package-v1.md`/`.sha256`（均与 `docs/import/` 逐字节一致）、`references/photo-workflow.md`、图文包脚本（`build_photo_package.py`/`export_photo_package.py`/`validate_photo_package.py`）、映射模板/合成示例/`photo-cases.json` 与 `references/SOURCES.md`。冻结规范/向量逐字节不改：`docs/rules/**` 与 `docs/import/standard-ledger-v1.*` 的期望值固定在 `scripts/check-rule-skill.sh`/`scripts/check-import-skill.sh` 的不可变摘要清单中，先断言基线再做 `cmp`/全量源包比较，不能靠同工作树可改的 `.sha256` 自证；`photo-package-v1.sha256` 由校验器按原始 LF 字节验证且仓库/包内副本逐字节 `cmp`。
- **SkillHub 变体**：`python3 scripts/package_skillhub.py --skill rule-author|ledger-converter` 复用 `scripts/package_rule_skill.py`/`scripts/package_import_skill.py` 的构建，然后在生成副本根 `SKILL.md` 注入 SkillHub frontmatter（`slug`、`version`、`displayName`，保留 `name`/`description`，并带 `summary`/`license`/`homepage`/`tags`），保留 `LICENSE`/`QUICKSTART.md` 并重算 `SHA256SUMS`，运行包内自测与链接检查。默认同时输出临时目录 `dist/skillhub/<slug>/` 与确定性 ZIP `dist/skillhub/<slug>-skillhub-<version>.zip`（`dist/` 忽略，不提交）；可用 `--out <dir>` / `--zip <zip>` 覆盖（仅给 `--out` 时 ZIP 默认为 `<dir>.zip`）。三个打包器共用同一固定时间戳/权限、按路径排序的确定性 ZIP 写入器；仓库源 `SKILL.source.md` 写入包根 `SKILL.md`，平台专有字段不得写回仓库源 `skills/**/SKILL.source.md`；frontmatter 的 `version` 取自 `VERSION`（与 JSON 不一致直接失败）。
- **本机准备与验证（发布前交接物）**：仓库根先跑 `bash scripts/gate.sh` 全绿，再执行 `python3 scripts/package_rule_skill.py`、`python3 scripts/package_import_skill.py`、`python3 scripts/package_skillhub.py --skill rule-author`、`python3 scripts/package_skillhub.py --skill ledger-converter`。对 GitHub 发布 ZIP 解压后，在包根运行 `sha256sum -c SHA256SUMS` 与 `python3 scripts/self_test.py --root .`（Windows 可用 `python`/`py -3`，`sha256sum` 用 Git Bash 或 `certutil` 等价命令）。`scripts/gate.sh` 已含 `check-skill-metadata`、`check-rule-skill`、`check-import-skill` 与 `check-photo-package`：检查确定性（含 SkillHub ZIP 原始字节两次 `cmp` + 解压校验）、版本一致、冻结基线摘要、两套规范副本与校验和、全量源/包逐文件字节比较、无额外文件集合断言与篡改/多余文件/嵌套/符号链接/junction/reparse 负例、深层嵌套 Markdown 链接改写正负例、`QUICKSTART.md` 一致性与链接（含引用式/带空格/URL 编码解析）。

### 5.8 转换 Skill 1.1.0 图文包验证（item 79-A；不发布）

- 79-A 产出并验证（**不建 tag/Release、不发布 SkillHub**）：
  ```sh
  bash scripts/check-import-skill.sh
  python3 scripts/package_import_skill.py --out dist/rstar-ledger-converter-skill-1.1.0.zip
  # 解压后在包根：
  sha256sum -c SHA256SUMS
  python3 scripts/self_test.py --root .
  bash scripts/gate.sh
  ```
- 转换 Skill `VERSION` 与 `scripts/skill-distribution.json` 的 `ledger-converter` 均为 `1.1.0`，产物名 `rstar-ledger-converter-skill-1.1.0.zip`；打包器同时输出 `standard-ledger-v1.md` 与 `photo-package-v1.md` 的 SHA-256。
- 示例包 `skills/rstar-ledger-converter/examples/photo-package-sample.zip` 与 `examples/photo-mapping-sample.csv`、`examples/photos-sample/`、`examples/sample-ledger.csv` 全部为合成数据；`self_test.py` 断言示例包可由源输入确定性重建，并覆盖 3 图缺 1 重编往返、三类跳过、单张 >8 MiB、零图两形态、0 行不产包、5,000/5,001 与 manifest 1 MiB 边界、整行损坏固定向量、脱敏 `key`、补图解析、EXIF 去除、压缩比/加密/路径穿越等安全负例。
- 隐私与对外分发：真实账单/截图/导出包不得进入仓库、文档、对话或第三方服务；Skill 的 Python 脚本零联网。导出包去向文案使用两段式（App 不会自动上传；保存到网盘/同步文件夹时由对应服务设置决定）。对外分发仍须 owner 明确请求。
- **GitHub 先发（owner 明确请求/授权后执行；一次发布两个版本）**：
  1. 确认 item 79 已完成（转换 Skill `1.1.0` 含图文包导入+导出）；规则 Skill 固定 `1.0.0`。tag 与资产一一对应：规则 `rstar-rule-author-v1.0.0` → `rstar-rule-author-skill-1.0.0.zip`；转换 `rstar-ledger-converter-v1.1.0` → `rstar-ledger-converter-skill-1.1.0.zip`。不创建转换 `1.0.0` tag/Release，不使用 `latest`。
  2. 一次打两个 tag 并创建两个 GitHub Release，每个 Release 上传对应 ZIP 与记录该 ZIP 的 `SHA256SUMS`（在下载目录运行 `sha256sum -c` 校验 ZIP；ZIP 内另有记录包内容的 `SHA256SUMS`），可附 `LICENSE`/`README.md`/`QUICKSTART.md`。
  3. 实测两个 Release 资产 HEAD/GET 200 且 SHA-256 一致，记录最终资产 URL。
- **通知 owner 同步 SkillHub**：GitHub 发布核验后通知 owner，由 owner 在其已注册的 SkillHub 账号侧用当前可用方式（SkillHub 页面/同步入口/已授权 CLI）把上述 GitHub 包同步/发布到 SkillHub 并提交审核；不要求重新实名/刷脸，也不把网页上传当作唯一路径。CLI 凭据只能在 owner 侧从密钥管理器注入，禁止把 `skh_...` 写进命令行、脚本、仓库、文档或聊天；泄露立即到 `/dashboard/keys` 撤销重建。worker 不代操作账号、不接触 key。
- **owner 回传与核验**：owner 回传两个 SkillHub 页面与教程页链接（形如 `https://skillhub.cn/skills/<owner_handle>/<slug>`，不猜 handle）。worker 实测 HTTP 200、页面包含快速上手/教程内容、slug/版本/链接与 GitHub Release 一致；`pending_review`、被拒或不可达时保持 App 按钮隐藏并记录原因。
- **回填 App（item 78-B 执行）**：核验通过后把最终 SkillHub 页面 URL 与教程页 URL 写入 `app/lib/src/skill_links.dart` 常量，并完成入口/真机复验。未回链前对应按钮为 `null` 隐藏，不显示占位/假 URL；GitHub 仓库渲染页 `https://github.com/SSRYLJRSS/rstar-jizhang/blob/main/docs/skills/quick-start.md` 仅作教程源或已实测 200 的早期兜底，不指向 `tree/main/skills/...` 源码目录；GitHub Release ZIP 资产只在实测 200 后显示。

### 5.9 79-D 验收后的一次发布准备与交接（未执行）

> 本节只记录 79-D 完成后的发布准备与交接顺序，不代表已经发布。GitHub release/tag、SkillHub 账号操作和 App 常量回填都必须等 79-D 全绿、合入 main，并由 owner 明确要求后再执行。

- **发布版本固定**：规则作者 Skill `1.0.0`，转换 Skill `1.1.0`（含 `photo-package-v1` 导入制作、导出制作与统一校验）；不发布转换 Skill 的 `1.0.0` 基线，不创建 `rstar-ledger-converter-v1.0.0` tag/Release，也不使用 `latest` 代替版本 tag。版本唯一源仍是两个 `VERSION`，并与 `scripts/skill-distribution.json` 的 `version`/`file` 逐字符一致。
- **79-D 发布前检查**：仓库根运行以下命令，全部退出 0 后才算具备发布交接条件：

  ```sh
  bash scripts/gate.sh
  python3 scripts/package_rule_skill.py
  python3 scripts/package_import_skill.py
  python3 scripts/package_skillhub.py --skill rule-author
  python3 scripts/package_skillhub.py --skill ledger-converter
  python3 scripts/package_skillhub.py --check
  ```

  其中 `gate.sh` 已包含 `check-rule-skill`、`check-import-skill`、`check-skill-metadata`、`check-photo-package` 与 Android/Rust/Flutter 检查；再对两个 GitHub ZIP 与两个 SkillHub ZIP 分别解压，核对 `VERSION`、包内 `QUICKSTART.md`/`LICENSE`/`README.md`/`SHA256SUMS`，运行包根 `self_test.py --root .`。转换 Skill 的仓库自测应覆盖 `photo_vectors`（含固定 3 图缺 1、整行损坏、5,000/5,001 混合边界与导出夹具），并输出 `photo-package-v1.md sha256` 与 `standard-ledger-v1.md sha256`。
- **确定性证据**：`package_import_skill.py`、`package_rule_skill.py` 与 `package_skillhub.py` 都使用排序条目与固定 ZIP 时间戳/权限。发布前用 `check-import-skill.sh`/`check-rule-skill.sh` 的两次打包 `cmp` 证据或自行重复打包再 `sha256sum` 比对，留存 ZIP 的 SHA-256；两次产物字节不一致、或包内 `SHA256SUMS` 不匹配，停止交接。
- **GitHub 先发（owner 明确授权后）**：一次创建两个版本资产，文件名分别是 `rstar-rule-author-skill-1.0.0.zip` 与 `rstar-ledger-converter-skill-1.1.0.zip`，tag 分别是 `rstar-rule-author-v1.0.0` 与 `rstar-ledger-converter-v1.1.0`。每个 Release 上传对应 ZIP 与记录该 ZIP 摘要的 `SHA256SUMS`；下载回来后核对三者 SHA-256 一致，并实测资产 URL 返回 200，记录两个 Release 的最终资产 URL。
- **通知 owner 同步 SkillHub**：GitHub 资产实测 200 后通知 owner，由 owner 用其已注册的 SkillHub 账号/页面/同步入口或已授权 CLI 发布上述两个版本，并回传 SkillHub 页面与教程页链接。worker 不接触账号、不代填凭据，`skh_...` 不得出现在命令行、脚本、仓库、文档或对话中。
- **回链核验后才回填 App**：owner 回传链接后逐一实测 HTTP 200、页面可读且内容包含快速上手/教程、slug/版本/链接与 GitHub Release 一致。只有全部核验通过后，才把 SkillHub 页面/教程 URL 写入 `app/lib/src/skill_links.dart`，随后重新运行 `flutter test`、`flutter analyze` 与 `bash scripts/gate.sh`，并在 App 真机确认按钮打开的是已核验链接。
- **回链前的兜底与红线**：未收到链接、审核中、被拒、超时或实测非 200 时，对应入口保持 `null` 隐藏，不显示占位页、假按钮或「即将上线」。可先使用已实测 200 的 GitHub 文档/Release 页面作为兜底；只有同样实测 200 的链接才可展示。不得在页面、文档或发布说明中把 SkillHub 写成已上线或已实测 200，也不得把本卡工作中的本地打包结果当成已发布。
- **交接记录**：发布执行者留证 commit SHA、两个 tag/Release 资产 URL 与 ZIP SHA-256、包内自测/确定性检查结果、SkillHub 回传链接与 HTTP 状态、App 常量改动 commit 及复验结果。任何一步失败都停止后续步骤；本节为 79-D 时点的未发布清单，实际 GitHub 发布结果见 5.10。

### 5.10 GitHub 已发布记录与 SkillHub 待同步（item 78-B；2026-12-25）

> owner 已于 2026-12-25 明确授权发布两个 Skill 到 GitHub。两个 Release 均以 `--latest=false` 发布，已确认仓库 `releases/latest` 仍为 App `v1.91`。

- **目标 commit**：`103d40c5b507ebdb431e1cf7c53dbc784d0edd51`（`origin/main`）
- **发布版本**：规则作者 Skill `1.0.0`（`rule-pack-v2` 落地后再升 `1.1.0`）；账单转换 Skill `1.4.0`（取代 79-A 时点的旧 `1.1.0`；不发布转换 `1.0.0` 或 `1.1.0` tag/Release）。
- **门禁与健康检查**：`scripts/package_skillhub.py --check`、`check-rule-skill.sh`、`check-import-skill.sh`、`validate_photo_package.py` 全过；`SKILL.md` 体量预算（32768 B / 500 行）已由 `scripts/package_skillhub.py` 的 `assert_skill_md_budget` 强制覆盖（规则 `20358 B / 222 行`，转换 `32094 B / 184 行`）；两次独立打包字节确定。
- **GitHub Releases 与实测（均 HTTP 200；下载后与本地 `dist/` 逐字节一致）**：

| Skill | Tag | Release 页面 | ZIP 资产 | 大小 (B) | ZIP SHA-256 | 资产 `SHA256SUMS` SHA-256 |
|---|---|---|---|---:|---|---|
| 规则作者 `1.0.0` | `rstar-rule-author-v1.0.0` | `https://github.com/SSRYLJRSS/rstar-jizhang/releases/tag/rstar-rule-author-v1.0.0` | `https://github.com/SSRYLJRSS/rstar-jizhang/releases/download/rstar-rule-author-v1.0.0/rstar-rule-author-skill-1.0.0.zip` | 186228 | `222e2051d74e747f639158d6ef4bac727ea8ca9fa9d4ffdbf6396bf6a07c3c0e` | `b0576fe7b8b650874f060bf3dcb8e42d6eebde272160789f58d6305067f93ae3` |
| 账单转换 `1.4.0` | `rstar-ledger-converter-v1.4.0` | `https://github.com/SSRYLJRSS/rstar-jizhang/releases/tag/rstar-ledger-converter-v1.4.0` | `https://github.com/SSRYLJRSS/rstar-jizhang/releases/download/rstar-ledger-converter-v1.4.0/rstar-ledger-converter-skill-1.4.0.zip` | 478889 | `2f600414ec7679831e6e857f19ae792f4a48a7a3b3ceb2412ddf9b4702ea1d1a` | `0ff2c4e5e871c13ec26bbef056c07c9b4c1ae31de7acdea87f0cf9d40ebe0538` |

- **快速上手文档**：`https://github.com/SSRYLJRSS/rstar-jizhang/blob/main/docs/skills/quick-start.md`（实测 HTTP 200）。
- **App 接线口径**：`app/lib/src/skill_links.dart` 维持「只复制链接、不打开、不联网」设计；版本同步为 `1.1.0` / `1.5.0`（转换 Skill 1.5.0 尚未发布；`skill_links_test.dart` 直接校验 `skills/*/VERSION`）。`kRuleAuthorSkillGithubUrl` 与 `kLedgerConverterSkillGithubUrl` 指向 GitHub **Release 页面 URL**（页内含功能说明、校验值、快速上手链接与 ZIP / `SHA256SUMS` 资产）；转换 Skill 1.5.0 的 Release 尚未创建，发布前链接暂不可用。SkillHub 两个常量保持 `null`（按钮禁用「链接准备中」）。
- **SkillHub 同步状态（待 owner 操作）**：GitHub 已发布；SkillHub 尚未同步。本机已验证 `package_skillhub.py` 确定性变体：
  - `rstar-rule-author` `1.0.0`：`dist/skillhub/rstar-rule-author-skillhub-1.0.0.zip`（SHA-256 `6f6d39b617d3a9caa6a53ce5b504c642677eacf26ee323f1af65a1fee385e303`）
  - `rstar-ledger-converter` `1.4.0`：`dist/skillhub/rstar-ledger-converter-skillhub-1.4.0.zip`（SHA-256 `2f6e14a8c11f67cc2da923306a65c48ffcc62e58e2651ca182ff383d6a4a0264`）
  owner 在 SkillHub 同步上述两个版本并回传核验后的 SkillHub 页面链接后，再另行回填 `kRuleAuthorSkillSkillHubUrl` / `kLedgerConverterSkillSkillHubUrl`。

### 5.11 独立 Skill 仓库与后续更新（ADR-0105 文本物化口径）

> 本节记录通过独立 GitHub 仓库让 SkillHub 直接拉取更新的约定与当前状态。两个独立仓库已创建并推送首版（`b5c7e2a` / `c22e899`）；SkillHub 绑定、服务端拉取与自动更新尚未实测。2026-12-27 owner 批准（事项 78 `e2955`）按 ADR-0105 改为纯文本 Skill 源与确定性物化，取代旧约定中「9 个二进制示例与 keystore 必须留在仓库」及源文件名为 `SKILL.md` 的条款。

- **仓库与布局**：主仓源使用 `skills/rstar-rule-author/SKILL.source.md`、`skills/rstar-ledger-converter/SKILL.source.md`，打包/独立仓库根一律写为 `SKILL.md`；包内与独立仓库不得出现 `SKILL.source.md` 或指向它的链接。转换 Skill 不再提交 9 个合成二进制示例（4 个 XLSX、2 个 ZIP、3 张图片），原始字节的精确 base64、大小与 SHA-256 内嵌在 `skills/rstar-ledger-converter/scripts/materialize_examples.py`；解压后的包或独立仓库首次使用先运行 `python3 scripts/materialize_examples.py --out examples` 落盘到冻结教程使用的 `examples/...` 路径（`--out` 是 examples 根，不是 Skill 根；同目录文本复制为 no-op、只还原 9 个二进制并校验 SHA，连续执行两次幂等，目标已有不同字节报错）。规则作者 Skill 不再提交 `fixtures/android-rstar-skill-lab/lab-debug.keystore`，原始字节以 base64 内嵌在 `fixtures/android-rstar-skill-lab/build_apk.py`，构建时只解码到临时构建目录并清理，`self_test.py` 校验 SHA-256 与损坏常量。冻结的 `docs/import/**` 原文不改，物化后其中 `examples/...` 命令原样可执行；生成二进制只在本地临时目录出现，不入库、不进包。
- **仓库与布局（独立仓）**：两个 Skill 各自使用独立公开仓库 `SSRYLJRSS/rstar-rule-author`、`SSRYLJRSS/rstar-ledger-converter`，仓库根目录直接放 `SKILL.md`、`VERSION`、`README.md`、`QUICKSTART.md`、`LICENSE`、`SHA256SUMS`、`references/`、`scripts/`、`templates/`、`examples/`、`test-vectors/` 等全部文件（规则作者另含 `fixtures/` 与 `v2/`），不再多套一层顶层目录。仓库内容全部为 UTF-8 文本，来源仍是主仓 `skills/rstar-rule-author/`、`skills/rstar-ledger-converter/` 及 `docs/rules/`、`docs/import/`、`docs/skills/quick-start.md`、`LICENSE`，由 [`scripts/sync_skill_repos.py`](../../scripts/sync_skill_repos.py) 调用 `scripts/package_skillhub.py` 在临时目录生成 SkillHub 变体（`SKILL.source.md` 输出为 `SKILL.md`、注入 `slug`/`version`/`displayName` 等 frontmatter 并重算 `SHA256SUMS`）后落盘；不要手工编辑独立仓库内容。
- **本地生成与校验**：`python scripts/sync_skill_repos.py --check` 在临时目录生成并校验两个 staging 后清理，不触碰 Git；`python scripts/sync_skill_repos.py --stage-dir <主仓外目录>` 保留 `DIR/rstar-rule-author/` 与 `DIR/rstar-ledger-converter/` 供检查或首次推送。两者都使用 `scripts/package_skillhub.py` 的唯一共享合规检查器 `validate_skillhub_tree`：拒绝 42 个 SkillHub 禁用扩展名（含 `.DS_Store`，大小写不敏感）与 `.keystore`，拒绝 `_meta.json`/`Thumbs.db`/`._*`/`.DS_Store`/`__MACOSX`、`.git`、`.env`/`.env.*`、`.npmrc`、`.netrc`、`__pycache__`、`*.pyc` 等 junk/禁止项（大小写不敏感），拒绝符号链接/junction/reparse point、`..`/反斜杠路径、非法 UTF-8、NUL、任意零字节文件（含空 `SKILL.md`），限制 ≤200 文件与 ≤10,485,760 字节，要求根 `SKILL.md` 非空、无 `SKILL.source.md` 残留并校验 frontmatter 与 `SKILL.md` 能力清单、目录名、`VERSION`、`skill-distribution.json`、`SHA256SUMS`、Markdown 链接一致；源树复制跳过 `.pyc`/`__pycache__`，产物/staging 一律拒绝。`--stage-dir` 拒绝写入主仓内部，整目录替换旧的同名 staging，替换后校验失败会回滚旧目录且不遗留新目录；`--push` 在提交前先通过同一检查器。`package_skillhub.py --check` 在系统临时目录实际构建两个变体并调用共享检查器，不落仓库 `dist/`。
- **当前状态**：`SSRYLJRSS/rstar-jizhang` 主仓两个 Skill 源已改为 `SKILL.source.md`（主仓不再有名为 `SKILL.md` 的候选文件）；`SSRYLJRSS/rstar-rule-author`（1.1.0）与 `SSRYLJRSS/rstar-ledger-converter`（1.4.0）已创建并推送首版，对应首版提交 `b5c7e2a` / `c22e899`（owner/协调者侧完成），截至本次修改独立仓库仍为旧版内容；转换 Skill 主仓源版本现为 1.5.0（移除对外小星第三方来源），规则作者为 1.1.0，两者均未发布新 tag/Release，尚未同步本轮文本物化内容到独立仓库；SkillHub 侧尚未用仓库 URL 绑定或发布。合并后由协调者执行 `sync_skill_repos.py --check` 再 `--push SSRYLJRSS`，并通知 owner 操作 SkillHub 导入/更新（表单版本默认可能是 1.0.0，需手改为 converter 1.5.0、rule-author 1.1.0；成功与否只由 owner 页面结果确认）。
- **SkillHub 绑定与更新（owner 操作）**：owner 在 SkillHub 用仓库 URL（`https://github.com/SSRYLJRSS/rstar-rule-author`、`https://github.com/SSRYLJRSS/rstar-ledger-converter`）绑定这两个 Skill；以后不再手动上传 ZIP，SkillHub 改为从 GitHub 拉取仓库内容。主仓 Skill 变更后执行 `python scripts/sync_skill_repos.py --push SSRYLJRSS` 推送更新。
- **`--push` 传输方式**：默认走 SSH：`git@github.com:<owner>/<slug>.git`（若本机配置了 `url.ssh://git@ssh.github.com:443/.insteadOf git@github.com:`，会自动复用 SSH-over-443）；`--protocol https` 可改用 `https://github.com/<owner>/<slug>.git`，此时需本机 git 凭据可用（如 `gh auth login` 后执行 `gh auth setup-git`，或已有 credential helper）。
- **`--push` 空仓库首次推送**：`git clone --branch main` 失败时，用 `git ls-remote --heads` 区分情况：远端仓库缺失/无权限、仓库存在但无 `main` 分支都会明确报错；确认存在但没有任何分支（空仓库）时，在临时目录 `git init` 出 `main` 并 `remote add origin`，跳过远端移动比较，首次提交后普通 push 创建 `main`。若远端空仓库的默认分支不是 `main`，需 owner 在 GitHub 把默认分支改为 `main`。
- **`--push` 非空仓库更新**：要求目标仓库存在、当前为 `main`、工作树干净且本地 `main == origin/main`，用变体内容同步仓库根（保留 `.git`，删除不再属于内容的多余文件）；提交信息记录源主仓提交（`source-commit`/`source-main`）、源分支、Skill 版本与来源仓库（`source-repo`，支持 `https://`、SCP 与 `ssh://git@ssh.github.com:443/...` 形式的 origin）；提交后再次 fetch 并确认远端 `main` 未移动、推送为 fast-forward 才执行普通 `git push`，不做 force push；工作树不干净、远端移动或非 fast-forward 都会明确报错并停止。脚本不读取、写入或打印任何 token/凭据，认证沿用本机 git/ssh 配置。
- **部分失败语义**：两个仓库都完成预检、staging 校验、提交与远端未移动确认后才依次 push；若第一个推送成功而第二个在推送瞬间失败（如远端刚移动），会出现一个仓库已更新、另一个未更新的部分状态，脚本以非 0 退出并指出失败项，重跑同一命令即可收敛（普通 push，无 force）。
- **验证范围与已知边界**：本卡未对真实独立 Skill 仓库执行 `--push`，也未访问 SkillHub；`--push` 逻辑仅在本地临时 bare 仓库验证（空仓库首次推送、已有仓库增量与幂等、远端移动拒绝、缺失/无 `main` 拒绝、SSH/HTTPS URL 解析）。真实仓库首版由 owner/协调者侧推送（`b5c7e2a` / `c22e899`），脚本对真实远端的认证与输出未实测。当前本地 staging 实测规则作者 54 文件、转换 Skill 93 文件（均为纯 UTF-8 文本、无 eW 二进制/keystore，体积与计数以 `sync_skill_repos.py --stage-dir` 实测为准）；SkillHub 服务端实际接收/更新行为与上游失败根因仍未经 GitHub 导入实测，只声称「无 eW/二进制、共享合规检查通过」，实际 prepare 由 owner 上传后确认；若仍报错记录具体错误码再查，不把推断写成已证实结论。旧的「二进制必须保留在仓库」约定已被 ADR-0105 取代。
- **SkillHub 实装兼容兜底（owner 实测，2026-12-27）**：owner 用独立 GitHub 仓库完成 SkillHub 导入并用 `skillhub install` 安装后实测：SkillHub 服务端按扩展名白名单静默跳过无扩展名文件（`LICENSE`、`VERSION`、`SHA256SUMS`）与全部 `.sha256` 文件，转换 Skill 共缺 7 个（上述 3 个 + `references/standard-ledger-v1.sha256`、`standard-ledger-v2.sha256`、`photo-package-v1.sha256`、`photo-package-v2.sha256`），规则作者共缺 5 个（上述 3 个 + `references/rule-pack-v1.sha256`、`v2/rule-pack-v2.sha256`），另有平台注入的 `_meta.json`（忽略）；旧脚本在真实安装副本上 `self_test.py` 分别失败（转换 `FileNotFoundError` exit 1，规则作者无法识别根 exit 2），确认不是“无影响”。本轮不改仓库/发布包/独立仓库/冻结文件布局：脚本内置冻结摘要（`ledger_common.BUILTIN_SPEC_SHA256` 与 `rule_common.BUILTIN_SPEC_SHA256`），缺失 `*.sha256` 的安装副本用内置摘要继续严格校验规范 md 字节（CRLF、损坏 md、错误摘要仍拒绝）；转换 Skill `read_skill_version()` 在 `VERSION` 缺失时读取 `SKILL.md` frontmatter 的 `version:`（兼容 CRLF/引号），再回退内置 `1.5.0`，receipt `tool_version` 返回 `1.5.0` 而非 `0.0.0`；仓库根/发布包根仍保持严格校验，`docs/import/**`、`docs/rules/**`、`VERSION` 与包内文件布局不变。`check-import-skill.sh`/`check-rule-skill.sh` 新增从构建的 SkillHub 包按上述缺失清单过滤后重跑 `self_test.py` 的回归（必须 PASS：转换 `scripts=15` 全行，规则作者 validation 130/simulate 55/override 21/examples 2；损坏 md/错误摘要必须失败），确认安装副本功能与自测通过。SkillHub 页面/CLI 显示版本为 `1.0.0` 是上传表单默认值，需 owner 重传时手动改为规则作者 `1.1.0`、转换 `1.5.0`，代码侧无需也不能改 SkillHub；`LICENSE` 仍由 GitHub 仓库保存并在 `SKILL.md` frontmatter 声明 `license: LicenseRef-MITNC-1.0`。

- **App Skill 入口只保留 GitHub（owner 2026-12-27 决定）**：owner 明确停用 SkillHub、取消原事项 78 的 SkillHub 部分，今后 Skill 只从 GitHub 获取。App `app/lib/src/skill_links.dart` 的每个 Skill 只保留一个 GitHub 链接复制按钮，分别指向持续维护的独立仓库 `https://github.com/SSRYLJRSS/rstar-rule-author` 与 `https://github.com/SSRYLJRSS/rstar-ledger-converter`；展示版本仍取 `skills/*/VERSION`（1.1.0 / 1.5.0），只复制链接、不在 App 内打开或联网，不再保留 SkillHub 按钮或常量。本轮未建 tag/Release、未操作 SkillHub 账号。

### 5.12 随包官方 v2 种子与首次启动/升级路径（V2-6S）

- **种子资产**：`app/assets/official-v2/official.json` 与 `official.sha256` 是
  `rules-feed/v2/` 对应文件的逐字节副本（`official.json` 304,862 B、`official.sha256`
  80 B），由 `app/pubspec.yaml` 逐条声明并受 `.gitattributes`
  `app/assets/official-v2/** -text` 逐字节保护；APK 内路径为
  `assets/flutter_assets/assets/official-v2/official.{json,sha256}`。
- **首次启动/升级**：启动提示后先尝试本地安装种子（不检查 `NetworkGate`、不要求同意），
  再按原顺序进入 gate/consent/到期检查。无有效官方订阅且种子合法时安装 v3
  （`sourceKind=link`、`sourceUrl` 为 v2 canonical），并同步
  `official.installed/importedVersion/lastSuccessMs` 与一条 `imported` 历史；不伪造镜像
  host，不改全局/每订阅自动更新开关与退避字段。已有合法官方订阅（含更低/同版/更高、
  启用或停用）只 adopt 并补标记，不覆盖、不改版本、不重新启用、不写历史/`lastSuccessMs`。
  v1.91 升级与 77-A 已有本地 v2 包按同一规则处理。
- **离线/在线/同意/拒绝/撤回**：种子是本地安装，离线、未同意、拒绝、撤回都能完成；
  同意只决定后续 v2 URL 检查/更新。离线+已同意且 `NetworkGate` 开时，到 due/退避到点或
  新 `acceptConsent(triggerImport:true)` 仍会按 4 镜像顺序尝试并失败（保留本地种子或原包，
  记录失败/退避）；未到期/被退避/自动更新关闭时 0 请求。`acceptConsent` 的即时检查不吃
  `autoUpdate`/due/backoff，但仍受总开关与同意约束。
- **P1 冲突**：`rstar.official` 被非官方来源（文件或非白名单链接，如 v1 官方 URL）占用时，
  不覆盖、不删除、不置 `seedBootstrapDone`，保留规则页旧来源警示；用户删除占用订阅后，
  下次启动/规则页入口重试安装种子。
- **一次性标记与 77-A 旧态边界**：仅成功安装种子或发现合法官方订阅时置
  `official.seedBootstrapDone=true`；冲突、种子缺失/损坏/SHA/导入/保存失败均不置位。
  此后用户删除/停用/撤回不复活种子；清应用数据/删状态文件等同新装。77-A 旧
  `rules_update_state.json` 无该字段按 `false` 处理：若旧态 `installed=true` 但磁盘 wrapper
  已缺失，V2-6S 首次运行仍安装一次种子并落标记（旧态无法可靠区分“从未 bootstrap”）。
- **种子失败**：资产缺失、SHA 不符、Dart 封套/交付常量（id/version/schema/minEngine/10 App/
  29 场景/38 规则）不符或 Rust `importRuleSubscription` 拒绝时，种子自身零 wrapper 写入、
  不置 marker/installed、不写成功历史；已同意+在线+条件满足时既有官方网络路径仍可另行导入
  远端包。导入/重载/校验/保存任一步失败按官方 wrapper 文件键快照回滚：快照非空恢复逐字节
  旧字节且不新增合法官方，快照为空删除并 reload；两路均无 marker/成功历史。
- **回滚**：种子不删用户已有官方包；运行期回退仍走发布更高 v2 修复包或 v2 归档恢复
  （仅 `OfficialArchiveGateway`，与种子互不覆盖）。

### 5.13 删除内置规则后的升级与回滚口径（V2-7 / ADR-0101）

- **无内置兜底**：2.0 起无障碍、通知与 OCR 只按已装规则包生成草稿；无可用规则时不写草稿、不报成功。OCR 优先级固定 `NoText → UnsupportedPackage → ListPage → 规则求值/NoRule`；通知内容闸门优先于无规则诊断。首启/升级仍先本地安装随包官方 v2 种子（离线、未同意、拒绝、撤回均可用），已有合法官方订阅只 adopt 不覆盖，`rstar.official` 被非官方来源占用时保留冲突提示；种子失败不置 marker/installed/成功历史，也不阻止已同意且联网条件满足时走官方网络路径。
- **v1 与 v2 都保留**：`rules-feed/v1/**`、`rules-feed/v2/**` 与 `rules-feed/v2/README.md` 均为冻结发布资产，不清理、不重生成；第三方 v1 订阅仍有效，官方源/官方归档保持 v2。`scripts/gen-official-feed-golden.sh` 是固定归档 `b2586fc9` 的历史生成器（`git archive` 到临时目录、用归档源码离线编译，当前树仍可执行，不依赖当前树内置入口）；默认输出会覆盖冻结 golden，发布流程禁止重生成，演练只能用 `--out <工作树外临时文件>` 并核对与冻结 golden 零 diff（Windows 工作树若为 CRLF，可配合 `--inputs` 传 `git show HEAD:<inputs>` 的 LF 副本，脚本按输入原始字节算 `inputsSha256`）；冻结 golden 与 `docs/reports/v2-golden-coverage.md` 只作历史证据。
- **行为回滚**：发布更高 `version` 的 v2 修复包，或由用户从 v2 归档恢复上一版；坏包/导入/保存失败必须保留当前 wrapper/last-good，不污染 marker 与归档。v1 归档仍不列出、直接恢复报 `unsupported_schema`；不承诺普通用户降级安装 APK，上一 APK 仅作同签名实验室回滚与更高 `versionCode` 重发旧行为的预案。
- **验证状态（`SSRYLJRSS/v2-7`，Owner 2026-12-27 已授权合并、不发布 Release）**：本地完整 `gate.sh`、golden 191/191、v1/v2 审计与 parity、`check-native.sh`、双 ABI 重编与 NDK check 已通过（明细见 `docs/reports/upgrade-path-matrix.md` V2-7 C 段）；协调者 api34 已完成重点路径实测（见矩阵 V2-7 协调者实测段，标 `debug-sim`）。完整升级/回滚组合矩阵、正式签名 release、`rules-feed-v2` 五资产发布与 `--remote` 均为 **UNVERIFIED/延后**（owner 指示测试合并后不发布 Release），不宣称 2.0 已发布。

## 6. 回滚

分支保护用 classic API 设置，只开了禁 force-push 与禁删除，直推仍允许。删除保护：

```bash
gh api -X DELETE repos/SSRYLJRSS/rstar-jizhang/branches/main/protection
```

撤销 release 与 tag：

```bash
gh release delete v1.1.0 --yes --cleanup-tag
# 若远端 tag 仍在：
git push origin :refs/tags/v1.1.0
git tag -d v1.1.0
```

- 热修 = **patch +1 且 `versionCode` +1**，重新打 `v<新 versionName>` 的 tag 发布。
  已发布的 APK 不要原地替换，也不允许沿用同名版本只加 `versionCode` 重发：更新
  检查按 `versionName` 比较，同名版本会被判为「已是最新」。
- 用户装过 v1.1.0 后不能回退到能打开数据库的旧版（schema 7→9 不可逆）；回滚只撤
  分发，不等于用户可降级。

## 7. 为什么 CI 不构建 release

`.github/workflows/gate.yml` 只跑门禁与生成物一致性检查，不构建、不签名：

- 仓库没有配置任何 Actions secret，workflow 里也没有 `secrets.*` 引用。
- keystore 不入库（`.gitignore` 屏蔽 `*.jks`/`*.keystore`），而
  `build.gradle.kts` 在 release 构建里强制要求 4 项签名参数，缺一项就失败。
- 要让 CI 出签名包，得先把 keystore base64 与 `storePassword`/`keyAlias`/
  `keyPassword` 加进仓库 secrets，再加固解密与发布权限——这是供应链层面的决定，
  不在本次发布范围内。

## 8. 官方规则订阅源发布与双发布校验（77-A / ADR-0102）

- V2-6 客户端默认规则源已切到 `rules-source/official-v2.json` 对应的 `rules-feed/v2/**`：Dart 与 Rust 四个常量均为同序 4 条 v2 URL，canonical `officialUrl` 为 GitHub raw 第 3 条，同意版本保持 `1`。生成物只能由 `python scripts/build-rules-feed.py --feed v2` 生成（`official.json`、`official.sha256`、`official.check.json`、`CHANGELOG.md`、`README.md`、`release-assets.sha256`），禁止手改；修改源/生成器后先重生成，再跑 `bash scripts/check-rules-feed.sh` 与完整门禁。`rules-feed/v1/**` 与 `rules-feed/v2/**` 均保留（旧计划“V2-7 清理 v1 feed”作废：v1 客户端仍可能拉取），`scripts/check-rules-feed.sh` 继续保留 v1/v2 的本地重建、摘要、lint 与覆盖断言。
- 正式发布 v2 规则源时需**双通道**发布并保持逐字节一致：① 提交 `rules-feed/v2/**` 到 `SSRYLJRSS/rstar-jizhang` 默认分支 `main`；② 将 5 个 Release 资产（`official.json`、`official.sha256`、`official.check.json`、`CHANGELOG.md`、`README.md`）上传到固定 tag `rules-feed-v2` 的 Release。`release-assets.sha256` 是本地/CI 资产清单，不上传 Release。APK 仅打包经 SHA 核验的种子副本（`app/assets/official-v2/official.{json,sha256}`，与 `rules-feed/v2/` 逐字节一致），不打包 `rules-feed/**` 原目录、`official.check.json`、`release-assets.sha256` 或其它规则 JSON；App 同时内置 4 条 v2 白名单 URL 常量与固定 UA/Accept。
- 种子是纯本地安装：不联网、不检查总开关/同意、不新增上传字段或状态字段（只多一个本地一次性标记 `official.seedBootstrapDone`）；后续联网检查/更新仍沿用既有 4 URL `GET` 与固定 UA/Accept，隐私边界与 `rulesConsentSummary` 不变。
- App 按 jsDelivr → `cdn.jsdmirror.com` → GitHub raw canonical `officialUrl` → `gh-proxy` 顺序只发 GET（显式请求头仅固定 `User-Agent: Rstar-Android (SSRYLJRSS/rstar-jizhang)` 与 `Accept: application/json`）；镜像为第三方传输、可能缓存最长约 12h、非签名；不隐藏镜像，不改写/降级/分叉覆盖（详见 ADR-0099）。
- 发布前 Owner 决定（2026-12-27）：全权授权测试完成后合并 `main`，但测试合并后**不发布 Release**；`rules-feed-v2` 五资产 Release 上传、`check-rules-feed.sh --remote`、正式签名 release 与完整设备升级/回滚矩阵均延后。当前 `rules-feed/v2/**` 已随 `main` 公开（jsDelivr/GitHub raw 可读取），但 `rules-feed-v2` GitHub Release 不存在，`--remote` 未执行；`rules-feed/v2/README.md:27` 的“默认源尚未切到 v2”是冻结发布资产中的历史文案残留，按 ADR-0101 保留不改，现行口径以本手册与 ADR-0101 为准（v1/v2 都不再清理或重建 README）。`scripts/gen-official-feed-golden.sh` 固定 `git archive b2586fc9` 并在临时目录离线编译历史源码，当前树仍可执行；默认输出会覆盖冻结 golden，发布流程禁止重生成，演练只能用 `--out <工作树外临时文件>` 并核对零 diff。`scripts/audit-v1-expressiveness.py` 冻结脚本不改、禁止 `--write`，`--check` 仍随 `bash scripts/gate.sh` 执行。国内可达性证据只代表测试环境，不承诺全国运营商长期可用。
- 回滚：规则源内容出错时发布更高 `version` 修复并双通道重发布；已安装端保留 last-good，不静默降级远程版本，也可恢复到仅接受 `schema == 2` / `minEngine == 2` 的 v2 历史归档。V2-6 只切换客户端默认源；V2-7 已删除内置规则实现并保留 v1/v2 引擎与兼容层，经复核修复后由 Owner 2026-12-27 授权合并 `main`（见 ADR-0101）。`rules-feed-v2` Release 五资产与 `--remote`、正式签名 release 升级/回滚和完整设备矩阵尚未执行（owner 指示暂不发布 Release）；后续发布前必须先完成这些门，不把合并当作已发布。
- 体积与校验：种子两份资产解压共 304,862 + 80 = 304,942 B；APK 内压缩/解压字节与实测差值随本次 debug APK 实测记录在 `docs/reports/upgrade-path-matrix.md`。正式 release APK 的资产段与签名/版本段当前标 **UNVERIFIED**（未正式构建/签名）；`--remote` 与正式发布仍待 owner。

## 9. 相关

- 真机自测：[`release-checklist.md`](release-checklist.md)
- 环境与构建排错：[`pitfalls.md`](pitfalls.md)
- 决策记录：[`../adr/README.md`](../adr/README.md)
