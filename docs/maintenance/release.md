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

- **仓库内容**：`skills/rstar-rule-author/`（`SKILL.source.md`（打包入口写为 `SKILL.md`）、`VERSION`、`references/` 5 篇纯 v2 作者指南/字段速查/排障/发布更新/可选真机采样、`templates/` 4 个 v2 合法合成模板、`scripts/` 零依赖 Python 校验/模拟/自测与共享实现）；`scripts/package_rule_skill.py` 打包器与 `scripts/check-rule-skill.sh` 门禁步。规范/示例/测试向量的唯一源仍是 `docs/rules/v2/`，仓库 Skill 源不提交副本；维护者流程见 `docs/maintenance/rule-skill-dev.md`，SemVer/文件名与包内容约定见 5.7。
- **工具要求**：Python 3.8+ 标准库即可，零第三方、不联网、无子进程、无 `eval`/`exec`/`datetime`/locale，也不修改输入文件。校验/模拟/自测命令与 Windows `python` / `py -3` 替代见 `docs/maintenance/pitfalls.md` 第 7 节与 `skills/rstar-rule-author/SKILL.source.md`。
- **打包**：`python scripts/package_rule_skill.py` 默认输出 `dist/rstar-rule-author-skill-<version>.zip`（版本自 `VERSION`，`dist/` 忽略，不提交）。zip 顶层固定 `rstar-rule-author/`，`v2/rule-pack-v2.md` 与 `.sha256` 从 `docs/rules/v2/` 逐字节原样复制（无头注/不改写），`SKILL.md` 与教程只把指向 `docs/rules/` 的链接改为包内本地相对路径（每个 Markdown 按其所在包内目录用 `posixpath.relpath` 计算目标，嵌套教程同样正确）；`references/SOURCES.md` 记录来源路径与 sha 文件名，`SHA256SUMS` 覆盖包内除自身外全部文件（相对 `rstar-rule-author/` 根目录，可在包根 `sha256sum -c SHA256SUMS`）。冻结规范 md 与 sha 文件必须为 LF（根 `.gitattributes` 固定 `docs/rules/** -text` 与 `skills/** -text`）；打包前只接受原始字节 `sha256(rule-pack-v2.md)` 严格等于 sha 文件记录值，不做 CRLF 规范化，打包字节与磁盘文件一致。
- **门禁与自测**：`bash scripts/check-rule-skill.sh` 自动查找可执行 `python3`/`python`/`py -3`（找不到失败），静态检查 `skills/**/*.md` 相对链接，调用打包器到临时目录并解压，断言顶层、`cmp` 包内规范 md/sha 与 `docs/rules/v2/` 字节一致、`SHA256SUMS` 全部匹配、包内 md 链接存在、4 个 v2 模板可校验，断言零 v1 残留与 `SKILL.source.md` ≤220 行，并运行仓库根与解压包内 `self_test.py`（纯 v2 全量向量零跳过，输出 `PASS`；`--v2` 为静默 no-op 别名）。`scripts/gate.sh` 已含该步骤。
- **安装与分发**：解压 zip 后把 `rstar-rule-author/` 目录整体复制到 agent harness 的 skills 目录即可使用；也可直接使用仓库内 `skills/rstar-rule-author/` 源。**对外分发**（GitHub Release 资产、附件、群文件等）必须先获得 owner 明确请求；默认只在仓库内与本地验证，不自动发布、不把 zip 提交到仓库。
- **隐私与清理**：规则作者的真机采集只在本机通过 R星 App 开发者通道只读进行（不修改手机或账本、不上传不收集），正文与引导句不含 adb 字样：只有用户把「开发者选项」页显示的连接命令贴给 Agent 或明确同意后才执行一次按页面实际端口的一次性只读 `adb forward`，其余 adb 命令一律禁止；采完立即关闭通道、移除转发并清理本地临时物（清单见 `skills/rstar-rule-author/references/device-sampling-optional.md`）；写入规则、示例与仓库测试的 fixture 只用脱敏后的占位值（合成包名 `com.example.*`、保留域名 `*.example.invalid`），不含真实金额、商户、订单号、账户或令牌。v4 明文备份包含规则覆盖、订阅及 `sourceUrl`/`updateBaseUrl` 等 URL，任何拿到文件的人可读；备份不携带 token，但仍需向用户明确提醒。工具错误只输出稳定错误码、字段路径与简短 detail，不含绝对路径、输入原文、完整 URL/token。
- **发布说明建议（面向普通用户可读）**：告知现在提供“规则作者技能包”，可用于编写/校验规则包；规则包继续采用严格 JSON 校验，旧开发版规则包需按最新规范重新导出；更新规则包需保持 id 不变并提高版本号，更新失败保留原规则包；规则作者通过 R星 App 开发者通道只读采集（仅在用户明确同意后执行一次本机只读 adb 端口转发）、不上传不收集，规则与示例脱敏不含个人隐私；使用明文备份（v4）时注意备份内包含规则、订阅与更新地址，请妥善保管。

## 5.7 两个 Skill 的版本、打包与发布流程（item 78；历史记录：SkillHub 已停用）

> 本节记录 item 78-A 时点的版本、打包与发布约定；`package_skillhub.py` 生成的 SkillHub 变体与相关检查仍作为仓库工具/ADR-0105 兼容校验保留，但 owner 2026-12-27 已停用 SkillHub，SkillHub 同步/绑定/上传/回链不再是发布步骤，App 只保留两个独立 GitHub 仓库链接（现行口径见 §5.11）。规则作者 Skill 2.0.0 起已切纯 v2（包内不再含 `rule-pack-v1`），现行布局见 §5.11 与 `docs/maintenance/rule-skill-dev.md`；实际发布只在仓库 owner 明确请求后执行，worker 不建 tag/Release。

- **版本源与版本关系**：`skills/rstar-rule-author/VERSION`、`skills/rstar-ledger-converter/VERSION` 是唯一版本源（SemVer `MAJOR.MINOR.PATCH`，单行 + LF）。`scripts/skill-distribution.json` 记录每个 Skill 的 `slug`、`displayName`、`version`、`license`、`homepage`、`tags`、`summary`、`skillDir`、`entry`、`file`；`version` 必须与 `VERSION` 逐字符相等，`file` 必须是 `<slug>-skill-<version>.zip`。当前规则作者为 `2.2.1`、转换 Skill 为 `3.0.1`；两个独立仓库已有 GitHub Release：历史 `v2.0.0`（规则作者）/ `v3.0.0`（转换）与本轮 `v2.1.0` / `v3.0.1`。门禁断言 `VERSION`/JSON/frontmatter/ZIP 文件名彼此一致且为合法 SemVer，不硬编码具体发布版本；历史发布记录保留在 §5.9/§5.10 与 `docs/history/CHANGELOG.md`。
- **发布包内容**：两个打包器生成确定性 ZIP，顶层分别为 `rstar-rule-author/`、`rstar-ledger-converter/`。规则作者 2.2.1 为纯 v2 包：`references/` 含 5 篇纯 v2 文档与 `SOURCES.md`，`templates/` 4 个 `v2-*.json`，另含 `fixtures/v2/`、纯 v2 `scripts/`、`v2/rule-pack-v2.md`/`.sha256`、`v2/examples/`、`v2/test-vectors/`、`v2/references/`；不再含根级 `examples/`/`test-vectors/`、`rule-pack-v1`、Android lab 或取证脚本。转换 Skill 源只含 `VERSION`、`SKILL.source.md`、`references/format-spec.md` 三个文本文件；发布 ZIP 固定含 `VERSION`、`SKILL.md`、`LICENSE`、`QUICKSTART.md`、`README.md`、`references/format-spec.md`、`references/SOURCES.md`、`SHA256SUMS` 共 8 个文件，不含 `scripts/`、`examples/`、`templates/`、`test-vectors/`、二进制或旧规范镜像。两者都包含 `SKILL.md`、`VERSION`、`LICENSE`（MITNC-1.0 原样）、`README.md`、`QUICKSTART.md`（从 `docs/skills/quick-start.md` 改写相对链接）与 `SHA256SUMS`（覆盖包内除自身外全部文件）。冻结规范/向量不改：`docs/rules/**` 与 `docs/import/**` 的固定摘要由 `check-rule-skill.sh`/`check-import-skill.sh` 先断言，`docs/import` 的 10 份冻结文件不会被镜像进转换 Skill。
- **SkillHub 变体**：`python3 scripts/package_skillhub.py --skill rule-author|ledger-converter` 复用 `scripts/package_rule_skill.py`/`scripts/package_import_skill.py` 的构建，再在生成副本根 `SKILL.md` 注入 SkillHub frontmatter（`slug`、`version`、`displayName`、`summary`、`license`、`homepage`、`tags`），保留 `LICENSE`/`QUICKSTART.md` 并重算 `SHA256SUMS`，检查链接与能力清单。转换 Skill 的 `run_self_test` 在没有 `scripts/self_test.py` 时返回 `n/a (doc-only)`；规则作者仍运行其包内自测。默认输出临时目录 `dist/skillhub/<slug>/` 与确定性 ZIP；可用 `--out`/`--zip` 覆盖。三个打包器共用固定时间戳/权限、按路径排序的 ZIP 写入器；仓库源 `SKILL.source.md` 写入包根 `SKILL.md`，平台字段不得写回源目录。
- **本机准备与验证（发布前交接物）**：仓库根先跑 `bash scripts/gate.sh`、`bash scripts/check-import-skill.sh`、`bash scripts/check-rule-skill.sh`、`python scripts/package_skillhub.py --check`、`python scripts/sync_skill_repos.py --check` 全绿。转换 Skill 解包后只运行 `sha256sum -c SHA256SUMS`，没有 `self_test.py` 或旧图文包脚本；规则作者解包后运行 `sha256sum -c SHA256SUMS` 与 `python scripts/self_test.py --root .`。`scripts/gate.sh` 已含 `check-skill-metadata`、`check-rule-skill`、`check-import-skill` 与 `check-write-gates`；`check-import-skill.sh` 检查确定性 ZIP、8 文件集、`SHA256SUMS`、纯文档源、行数预算与链接，`package_skillhub.py --check` 校验两个变体的 frontmatter/合规性。

### 5.8 转换 Skill 1.1.0 图文包验证（item 79-A 历史记录；不发布）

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
- **SkillHub 同步/回传/回填（历史，已作废）**：item 79-A/78-B 当时曾要求 GitHub 发布后通知 owner 同步 SkillHub、回传并核验页面链接，再回填 App 的 SkillHub 链接。owner 2026-12-27 明确停用 SkillHub 并取消原事项 78 的 SkillHub 部分，上述步骤不再执行；App 只保留两个独立 GitHub 仓库链接，不再回填或保留 SkillHub 常量。

### 5.9 79-D 验收后的一次发布准备与交接（历史规划，未执行；SkillHub 部分已取消）

> 本节只记录 79-D 时点的发布准备与交接顺序，不代表已经发布。其中 SkillHub 同步/回链与 App SkillHub 常量回填步骤已因 owner 2026-12-27 停用 SkillHub 而取消，不再执行；GitHub release/tag 等实际发布记录见 §5.10。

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

  其中 `gate.sh` 已包含 `check-rule-skill`、`check-import-skill`、`check-skill-metadata`、`check-photo-package` 与 Android/Rust/Flutter 检查；该时点还计划对两个 GitHub ZIP 与两个 SkillHub ZIP 分别解压、核对 `VERSION`、包内 `QUICKSTART.md`/`LICENSE`/`README.md`/`SHA256SUMS` 并运行包根 `self_test.py --root .`（SkillHub ZIP 部分随 owner 停用 SkillHub 取消，GitHub ZIP 检查仅作历史记录）。转换 Skill 的仓库自测应覆盖 `photo_vectors`（含固定 3 图缺 1、整行损坏、5,000/5,001 混合边界与导出夹具），并输出 `photo-package-v1.md sha256` 与 `standard-ledger-v1.md sha256`。
- **确定性证据**：`package_import_skill.py`、`package_rule_skill.py` 与 `package_skillhub.py` 都使用排序条目与固定 ZIP 时间戳/权限。发布前用 `check-import-skill.sh`/`check-rule-skill.sh` 的两次打包 `cmp` 证据或自行重复打包再 `sha256sum` 比对，留存 ZIP 的 SHA-256；两次产物字节不一致、或包内 `SHA256SUMS` 不匹配，停止交接。
- **GitHub 先发（owner 明确授权后）**：一次创建两个版本资产，文件名分别是 `rstar-rule-author-skill-1.0.0.zip` 与 `rstar-ledger-converter-skill-1.1.0.zip`，tag 分别是 `rstar-rule-author-v1.0.0` 与 `rstar-ledger-converter-v1.1.0`。每个 Release 上传对应 ZIP 与记录该 ZIP 摘要的 `SHA256SUMS`；下载回来后核对三者 SHA-256 一致，并实测资产 URL 返回 200，记录两个 Release 的最终资产 URL。
- **SkillHub 同步/回链/App 回填（历史，已作废）**：item 79-D 计划中的 owner SkillHub 同步、页面回传核验、SkillHub URL 回填 App 与真机按钮复验步骤均不再执行；owner 2026-12-27 已停用 SkillHub，App 只保留两个独立 GitHub 仓库链接。本节 GitHub 发布检查口径仅作历史记录，GitHub 实际发布结果见 §5.10。

### 5.10 GitHub 已发布记录（item 78-B；2026-12-25；SkillHub 同步部分已作废）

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
- **App 接线口径（现行，已取代 2026-12-25 时点记录）**：`app/lib/src/skill_links.dart` 维持「只复制链接、不打开、不联网」设计；owner 2026-12-27 停用 SkillHub 后，每个 Skill 只保留一个 GitHub 链接复制按钮，分别指向独立仓库 `https://github.com/SSRYLJRSS/rstar-rule-author` 与 `https://github.com/SSRYLJRSS/rstar-ledger-converter`。App 展示版本在 `skill_links.dart` 维护并与 `skills/*/VERSION` 保持一致（测试校验；当前规则作者 `2.2.1`、转换 Skill `3.0.1`）。上表 GitHub Release 页面与 ZIP 资产仅作发布历史记录，不再作为 App 常量口径；App 不再保留 SkillHub 按钮或常量。
- **SkillHub 同步（历史，已作废）**：item 78-B 时记录 GitHub 已发布、SkillHub 待 owner 同步，并留有 `package_skillhub.py` 确定性变体校验记录；owner 2026-12-27 已停用 SkillHub 并取消原事项 78 的 SkillHub 部分，不再同步、回传或回填 SkillHub 页面与常量。

### 5.11 独立 Skill 仓库与后续更新（ADR-0105 文本物化口径）

> 本节记录两个独立 GitHub Skill 仓库的布局、同步工具与兼容兜底；其中 SkillHub 绑定/拉取/更新流程仅作 ADR-0105 的历史背景。两个独立仓库已创建并推送首版（`b5c7e2a` / `c22e899`）。2026-12-27 owner 批准（事项 78 `e2955`）按 ADR-0105 改为纯文本 Skill 源与确定性物化，取代旧约定中「9 个二进制示例与 keystore 必须留在仓库」及源文件名为 `SKILL.md` 的条款；同日 owner 决定停用 SkillHub，此后不再向 SkillHub 上传、绑定或回链，App 只保留两个独立 GitHub 仓库链接（见本节末条）。

- **仓库与布局**：主仓源使用 `skills/rstar-rule-author/SKILL.source.md`、`skills/rstar-ledger-converter/SKILL.source.md`，打包/独立仓库根一律写为 `SKILL.md`；包内与独立仓库不得出现 `SKILL.source.md` 或指向它的链接。转换 Skill 3.0.0 起为纯格式文档：仓库源只有 `VERSION`、`SKILL.source.md`、`references/format-spec.md` 三个文件，发布 ZIP 固定为 `VERSION`、`SKILL.md`、`LICENSE`、`QUICKSTART.md`、`README.md`、`references/format-spec.md`、`references/SOURCES.md`、`SHA256SUMS` 共 8 个文本文件，不再携带 `scripts/`、`examples/`、`templates/`、`test-vectors/`、旧规范镜像或二进制；历史 `photo-package-v1/v2` 只在 App 兼容分支保留。规则作者 Skill 2.0.0 起不再携带 Android lab、keystore 或取证脚本，包内只含 5 篇纯 v2 文档、4 个 v2 模板与纯 v2 Python 工具；可选真机只读采样与清理见 `skills/rstar-rule-author/references/device-sampling-optional.md`。冻结的 `docs/import/**` 与 `docs/rules/**` 原文不改。
- **仓库与布局（独立仓）**：两个 Skill 各自使用独立公开仓库 `SSRYLJRSS/rstar-rule-author`、`SSRYLJRSS/rstar-ledger-converter`，仓库根目录直接放 `SKILL.md`、`VERSION`、`README.md`、`QUICKSTART.md`、`LICENSE`、`SHA256SUMS`、`references/` 等全部文件：规则作者另含 `scripts/`、`templates/`、`examples/`、`test-vectors/`、`fixtures/` 与 `v2/`，转换 Skill 只有 `SKILL.md`、`VERSION`、`README.md`、`QUICKSTART.md`、`LICENSE`、`SHA256SUMS`、`references/format-spec.md`、`references/SOURCES.md`，不再多套一层顶层目录。仓库内容全部为 UTF-8 文本，来源仍是主仓 `skills/rstar-rule-author/`、`skills/rstar-ledger-converter/` 及 `docs/rules/`、`docs/import/`、`docs/skills/quick-start.md`、`LICENSE`，由 [`scripts/sync_skill_repos.py`](../../scripts/sync_skill_repos.py) 调用 `scripts/package_skillhub.py` 在临时目录生成纯文本物化 staging（沿用 SkillHub 变体格式名称：`SKILL.source.md` 输出为 `SKILL.md`、注入 `slug`/`version`/`displayName` 等 frontmatter 并重算 `SHA256SUMS`）后落盘；该脚本只用于同步独立 GitHub 仓库与门禁兼容校验，不再向 SkillHub 发布或绑定，不要手工编辑独立仓库内容。
- **本地生成与校验**：`python scripts/sync_skill_repos.py --check` 在临时目录生成并校验两个 staging 后清理，不触碰 Git；`python scripts/sync_skill_repos.py --stage-dir <主仓外目录>` 保留 `DIR/rstar-rule-author/` 与 `DIR/rstar-ledger-converter/` 供检查或首次推送。两者都使用 `scripts/package_skillhub.py` 的唯一共享合规检查器 `validate_skillhub_tree`：拒绝 42 个 SkillHub 禁用扩展名（含 `.DS_Store`，大小写不敏感）与 `.keystore`，拒绝 `_meta.json`/`Thumbs.db`/`._*`/`.DS_Store`/`__MACOSX`、`.git`、`.env`/`.env.*`、`.npmrc`、`.netrc`、`__pycache__`、`*.pyc` 等 junk/禁止项（大小写不敏感），拒绝符号链接/junction/reparse point、`..`/反斜杠路径、非法 UTF-8、NUL、任意零字节文件（含空 `SKILL.md`），限制 ≤200 文件与 ≤10,485,760 字节，要求根 `SKILL.md` 非空、无 `SKILL.source.md` 残留并校验 frontmatter 与 `SKILL.md` 能力清单、目录名、`VERSION`、`skill-distribution.json`、`SHA256SUMS`、Markdown 链接一致；源树复制跳过 `.pyc`/`__pycache__`，产物/staging 一律拒绝。`--stage-dir` 拒绝写入主仓内部，整目录替换旧的同名 staging，替换后校验失败会回滚旧目录且不遗留新目录；`--push` 在提交前先通过同一检查器。`package_skillhub.py --check` 在系统临时目录实际构建两个变体并调用共享检查器，不落仓库 `dist/`。
- **状态与同步边界（历史状态记录）**：`SSRYLJRSS/rstar-jizhang` 主仓两个 Skill 源已改为 `SKILL.source.md`（主仓不再有名为 `SKILL.md` 的候选文件）；`SSRYLJRSS/rstar-rule-author`（1.1.0）与 `SSRYLJRSS/rstar-ledger-converter`（1.4.0）已创建并推送首版，对应首版提交 `b5c7e2a` / `c22e899`（owner/协调者侧完成）；该时点独立仓库仍为旧版内容，转换 Skill 主仓源版本为 1.5.0（移除对外小星第三方来源）、规则作者为 1.1.0，两者均未发布新 tag/Release。主仓 Skill 变更后由协调者执行 `python scripts/sync_skill_repos.py --check` 再 `--push SSRYLJRSS` 同步两个独立 GitHub 仓库；owner 2026-12-27 已停用 SkillHub，不再需要 SkillHub 绑定、导入/更新或 owner 页面操作，App 也不再保留 SkillHub 入口。
- **SkillHub 绑定与更新（历史，已停用）**：ADR-0105 时曾约定 owner 在 SkillHub 用仓库 URL（`https://github.com/SSRYLJRSS/rstar-rule-author`、`https://github.com/SSRYLJRSS/rstar-ledger-converter`）绑定这两个 Skill 并从 GitHub 拉取内容；owner 2026-12-27 已停用 SkillHub，此绑定、拉取、上传、回链与更新流程均不再执行，也不再作为发布或 App 接线步骤。App 直接使用上述两个独立 GitHub 仓库链接（现行口径见本节末条）。
- **`--push` 传输方式**：默认走 SSH：`git@github.com:<owner>/<slug>.git`（若本机配置了 `url.ssh://git@ssh.github.com:443/.insteadOf git@github.com:`，会自动复用 SSH-over-443）；`--protocol https` 可改用 `https://github.com/<owner>/<slug>.git`，此时需本机 git 凭据可用（如 `gh auth login` 后执行 `gh auth setup-git`，或已有 credential helper）。
- **`--push` 空仓库首次推送**：`git clone --branch main` 失败时，用 `git ls-remote --heads` 区分情况：远端仓库缺失/无权限、仓库存在但无 `main` 分支都会明确报错；确认存在但没有任何分支（空仓库）时，在临时目录 `git init` 出 `main` 并 `remote add origin`，跳过远端移动比较，首次提交后普通 push 创建 `main`。若远端空仓库的默认分支不是 `main`，需 owner 在 GitHub 把默认分支改为 `main`。
- **`--push` 非空仓库更新**：要求目标仓库存在、当前为 `main`、工作树干净且本地 `main == origin/main`，用变体内容同步仓库根（保留 `.git`，删除不再属于内容的多余文件）；提交信息记录源主仓提交（`source-commit`/`source-main`）、源分支、Skill 版本与来源仓库（`source-repo`，支持 `https://`、SCP 与 `ssh://git@ssh.github.com:443/...` 形式的 origin）；提交后再次 fetch 并确认远端 `main` 未移动、推送为 fast-forward 才执行普通 `git push`，不做 force push；工作树不干净、远端移动或非 fast-forward 都会明确报错并停止。脚本不读取、写入或打印任何 token/凭据，认证沿用本机 git/ssh 配置。
- **部分失败语义**：两个仓库都完成预检、staging 校验、提交与远端未移动确认后才依次 push；若第一个推送成功而第二个在推送瞬间失败（如远端刚移动），会出现一个仓库已更新、另一个未更新的部分状态，脚本以非 0 退出并指出失败项，重跑同一命令即可收敛（普通 push，无 force）。
- **验证范围与已知边界（历史记录）**：本卡当时未对真实独立 Skill 仓库执行 `--push`，也未访问 SkillHub；`--push` 逻辑仅在本地临时 bare 仓库验证（空仓库首次推送、已有仓库增量与幂等、远端移动拒绝、缺失/无 `main` 拒绝、SSH/HTTPS URL 解析）。真实仓库首版由 owner/协调者侧推送（`b5c7e2a` / `c22e899`），脚本对真实远端的认证与输出未实测。该时点本地 staging 实测规则作者 54 文件、转换 Skill 93 文件（均为纯 UTF-8 文本、无 eW 二进制/keystore）；SkillHub 服务端实际接收/更新行为与上游失败根因当时未经 GitHub 导入实测，随后 owner 2026-12-27 停用 SkillHub，该项不再验证、不再作为待办。旧的「二进制必须保留在仓库」约定已被 ADR-0105 取代。
- **SkillHub 实装兼容兜底（历史记录，owner 实测，2026-12-27；SkillHub 随后已停用）**：owner 当时用独立 GitHub 仓库完成 SkillHub 导入并用 `skillhub install` 安装后实测：SkillHub 服务端按扩展名白名单静默跳过无扩展名文件（`LICENSE`、`VERSION`、`SHA256SUMS`）与全部 `.sha256` 文件，转换 Skill 共缺 7 个（上述 3 个 + `references/standard-ledger-v1.sha256`、`standard-ledger-v2.sha256`、`photo-package-v1.sha256`、`photo-package-v2.sha256`），规则作者共缺 5 个（上述 3 个 + `references/rule-pack-v1.sha256`、`v2/rule-pack-v2.sha256`），另有平台注入的 `_meta.json`（忽略）；旧脚本在真实安装副本上 `self_test.py` 分别失败（转换 `FileNotFoundError` exit 1，规则作者无法识别根 exit 2），确认不是“无影响”。本轮不改仓库/发布包/独立仓库/冻结文件布局：脚本内置冻结摘要（`ledger_common.BUILTIN_SPEC_SHA256` 与 `rule_common.BUILTIN_SPEC_SHA256`），缺失 `*.sha256` 的安装副本用内置摘要继续严格校验规范 md 字节（CRLF、损坏 md、错误摘要仍拒绝）；转换 Skill `read_skill_version()` 在 `VERSION` 缺失时读取 `SKILL.md` frontmatter 的 `version:`（兼容 CRLF/引号），再回退内置 `1.5.0`，receipt `tool_version` 返回 `1.5.0` 而非 `0.0.0`；仓库根/发布包根仍保持严格校验，`docs/import/**`、`docs/rules/**`、`VERSION` 与包内文件布局不变。`check-import-skill.sh`/`check-rule-skill.sh` 新增从构建的 SkillHub 包按上述缺失清单过滤后重跑 `self_test.py` 的回归（必须 PASS：转换 `scripts=15` 全行，规则作者 validation 130/simulate 55/override 21/examples 2；损坏 md/错误摘要必须失败），确认安装副本功能与自测通过。SkillHub 页面/CLI 显示版本为 `1.0.0` 是当时上传表单默认值；owner 2026-12-27 已停用 SkillHub，此重传/显示版本操作已取消，不再作为待办，相关内置摘要/版本兜底与过滤布局回归仍保留在脚本与门禁中作为历史兼容校验；`LICENSE` 仍由 GitHub 仓库保存并在 `SKILL.md` frontmatter 声明 `license: LicenseRef-MITNC-1.0`。

- **App Skill 入口只保留 GitHub（历史记录，owner 2026-12-27 决定；现行版本见本节末条）**：owner 明确停用 SkillHub、取消原事项 78 的 SkillHub 部分，今后 Skill 只从 GitHub 获取。App `app/lib/src/skill_links.dart` 的每个 Skill 只保留一个 GitHub 链接复制按钮，分别指向持续维护的独立仓库 `https://github.com/SSRYLJRSS/rstar-rule-author` 与 `https://github.com/SSRYLJRSS/rstar-ledger-converter`；App 展示版本在 `app/lib/src/skill_links.dart` 维护并与 `skills/*/VERSION` 保持一致（测试校验；当时 `1.1.0` / `1.5.0`），只复制链接、不在 App 内打开或联网，不再保留 SkillHub 按钮或常量。本轮未建 tag/Release、未操作 SkillHub 账号。
- **现行版本与 GitHub-only 口径**：转换 Skill 当前 `3.0.1`、规则作者当前 `2.2.1`；两个独立仓库已有 GitHub Release（历史 `v3.0.0` / `v2.0.0` 与本轮 `v3.0.1` / `v2.1.0`）。App 只保留两个独立 GitHub 仓库链接（见上条）；主仓 Skill 变更后必须通过 `python scripts/sync_skill_repos.py --check`，独立仓库推送与 Release 由 owner 授权后执行，`package_skillhub.py --check` 继续作为仓库兼容检查。

### 5.12 随包官方 v2 种子与首次启动/升级路径（V2-6S）

- **种子资产**：`app/assets/official-v2/official.json` 与 `official.sha256` 是
  `rules-feed/v2/` 对应文件的逐字节副本（`official.json` 186,202 B、`official.sha256`
  80 B；ADR-0112 起为 v5 实测值），由 `app/pubspec.yaml` 逐条声明并受 `.gitattributes`
  `app/assets/official-v2/** -text` 逐字节保护；APK 内路径为
  `assets/flutter_assets/assets/official-v2/official.{json,sha256}`。
- **当前种子版本（ADR-0112，2027-01-01）**：随包官方种子为 `rstar.official` v5（`version=5` / `schema=2` / `minEngine=2` / 4 App（支付宝、微信、京东、美团与大众点评）/ 15 场景 / 41 规则 / `official.json` 186,202 B），`official.sha256` 80 B，两份资产共 186,282 B；由 `python scripts/build-rules-feed.py --feed v2` 实测生成并与 `rules-feed/v2/` 逐字节一致，以下 V2-6S 流程描述保留，规模与版本号以本条为准。
- **首次启动/升级**：启动提示后先尝试本地安装种子（不检查 `NetworkGate`、不要求同意），
  再按原顺序进入 gate/consent/到期检查。无有效官方订阅且种子合法时安装 v5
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
- **种子失败**：资产缺失、SHA 不符、Dart 封套/交付常量（id/version/schema/minEngine/4 App/
  15 场景/41 规则）不符或 Rust `importRuleSubscription` 拒绝时，种子自身零 wrapper 写入、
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
- 发布前 Owner 决定（2026-12-27）：全权授权测试完成后合并 `main`，但测试合并后**不发布 Release**；`rules-feed-v2` 五资产 Release 上传、`check-rules-feed.sh --remote`、正式签名 release 与完整设备升级/回滚矩阵均延后。当前 `rules-feed/v2/**` 已随 `main` 公开（jsDelivr/GitHub raw 可读取），但 `rules-feed-v2` GitHub Release 不存在，`--remote` 未执行；`rules-feed/v2/README.md:27` 的“默认源尚未切到 v2”是冻结发布资产中的历史文案残留，按 ADR-0101 保留不改，现行口径以本手册与 ADR-0101 为准（v1/v2 都不再清理或重建 README）。`scripts/gen-official-feed-golden.sh` 固定 `git archive b2586fc9` 并在临时目录离线编译历史源码，当前树仍可执行；默认输出会覆盖冻结 golden，发布流程禁止重生成，演练只能用 `--out <工作树外临时文件>` 并核对零 diff。`scripts/audit-v1-expressiveness.py` 禁止 `--write`，`--check` 仍随 `bash scripts/gate.sh` 执行；v1 校验/模拟实现固定在 repo-only `scripts/rule_v1_legacy/`（`scripts/validate_rule_pack_v1.py` 承接 v1 feed 校验），冻结产物零 diff。国内可达性证据只代表测试环境，不承诺全国运营商长期可用。
- 回滚：规则源内容出错时发布更高 `version` 修复并双通道重发布；已安装端保留 last-good，不静默降级远程版本，也可恢复到仅接受 `schema == 2` / `minEngine == 2` 的 v2 历史归档。V2-6 只切换客户端默认源；V2-7 已删除内置规则实现并保留 v1/v2 引擎与兼容层，经复核修复后由 Owner 2026-12-27 授权合并 `main`（见 ADR-0101）。`rules-feed-v2` Release 五资产与 `--remote`、正式签名 release 升级/回滚和完整设备矩阵尚未执行（owner 指示暂不发布 Release）；后续发布前必须先完成这些门，不把合并当作已发布。
- v5 发布口径（ADR-0112，2027-01-01）：`rules-source/official-v2.json` 为 `version: 5`（4 App / 15 场景 / 41 规则 / 186,202 B，`ocr.lines` 带 `sort:"ocrRows"` 65 处），`rules-feed/v2/` 由 `--feed v2` 重生成并含 `CHANGELOG.md` 的 v5 条目（`official.check.json` 为 `{id:"rstar.official",version:5}`）；`rules-feed/v2/**` 与 `app/assets/official-v2/**` 已随本卡更新，双通道发布（含首次创建 `rules-feed-v2` Release 与 `--remote`）仍待 owner 授权执行。
- 体积与校验：种子两份资产解压共 186,202 + 80 = 186,282 B；APK 内压缩/解压字节与实测差值随本次 debug APK 实测记录在 `docs/reports/upgrade-path-matrix.md`。正式 release APK 的资产段与签名/版本段当前标 **UNVERIFIED**（未正式构建/签名）；`--remote` 与正式发布仍待 owner。

## 9. 相关

- 真机自测：[`release-checklist.md`](release-checklist.md)
- 环境与构建排错：[`pitfalls.md`](pitfalls.md)
- 决策记录：[`../adr/README.md`](../adr/README.md)
