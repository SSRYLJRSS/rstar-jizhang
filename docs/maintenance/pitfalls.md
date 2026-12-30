# 维护手册：环境、构建、装机排错

> 本文件是 `AGENTS.md` 的**按需展开**，不常驻上下文。只有动手构建/装机/排障时才读对应小节。
> 最后校准：2026-12-23（Rstar / R星记账）。

## 1. 环境

| 变量 | 值 |
|---|---|
| `ANDROID_HOME` | `%LOCALAPPDATA%\Android\Sdk` |
| `NDK_HOME` | `<SDK>\ndk\28.2.13676358` |
| `JAVA_HOME` | `%USERPROFILE%\Tools\jdk-21` |
| Flutter | `<FLUTTER_ROOT>/bin`（3.50.x） |
| 国内镜像 | `PUB_HOSTED_URL=https://pub.flutter-io.cn`、`FLUTTER_STORAGE_BASE_URL=https://storage.flutter-io.cn` |

`xtask` 会自动探测 SDK/JDK；Flutter 命令需自己带 PATH 与镜像变量。

## 2. 构建与发布

```bash
cd <repo-root>

# Rust 检查（宿主侧）
cargo fmt --all
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace                 # 以全绿为准；有既有 ignored 用例属正常

# Flutter 检查
cd app && flutter analyze && flutter test

# 发布 APK（唯一发布路径）
cd app
flutter build apk --release
# 产物：app/build/app/outputs/flutter-apk/app-release.apk
```

`cargo run -p xtask -- dist` 是**旧 egui 版**的流水线（产物 `dist/rstar-rs.apk`），
与 Flutter 发布无关，不要拿它当发布依据。

### 通知自定义 RemoteViews（MIUI AT_MOST）

- MIUI 用 `AT_MOST` 测量自定义 RemoteViews，`match_parent` / `layout_weight`
  撑不满，整块内容会被居中、右侧留白。`ServiceKeepAlive.quickViews()` 在
  API 31+ 用 `setViewLayoutWidth(id, widthDp, TypedValue.COMPLEX_UNIT_DIP)`
  显式设置根布局宽度（屏宽 − 32dp）；**第三个参数是单位，不是 MeasureSpec**，
  传错会导致通知被系统拒绝并杀进程。
- 该 API 只在 API 31+ 存在，低版本不要调用；布局头注释与 ADR-0066 决策第 7 条
  必须与实现同步（ADR-0069 后为图标 28dp、`marginEnd` 22dp）。
- AOSP SystemUI 会把自定义内容再放进标准通知的内容列（左侧约 48dp），只减卡片
  左右各 16dp 仍会把右侧「+」裁掉；`ServiceKeepAlive` 在非 MIUI 上额外减 48dp。
  MIUI/HyperOS 不保留该列，按整卡宽度设置。换 ROM 后要重新截图核对三个热区。
- AOSP 把 `IMPORTANCE_MIN` 通知收进「静音」区，折叠行右侧叠的是系统展开箭头，
  会盖住自定义布局最右侧的第三列；非 MIUI 改用独立的
  `notification_quick_collapsed_aosp.xml`（`paddingEnd` 70dp，比 MIUI 版多 48dp）
  把「+」左移，MIUI 仍用 `notification_quick_collapsed.xml`、加号贴右。非 MIUI
  折叠态宽度仍按内容列再减 48dp；320dp 屏标题只剩约 78dp，暂停文案用短版
  「已暂停」/「Paused」，完整句子放展开态说明行，运行态长标题在该宽度会省略。
  注意 RemoteViews 不允许 `android.widget.Space`，运行时 `setViewVisibility`
  也不保证占位生效，因此用两套布局而不是动态占位。
- 通知的 `android.title` 取的是 `setContentTitle`，不是 RemoteViews 里的
  TextView。改卡片文案时两处必须同步，否则 `dumpsys notification` 与 TalkBack
  读到的还是旧标题。

## 3. 改过 `crates/rstar-bridge/**` 之后（最高频事故）

Rust 侧改动必须同时刷新三样东西，否则 APK 里是旧符号，启动即崩：

```bash
# ① 重新生成 Dart 绑定（版本严格 2.13.0）
flutter_rust_bridge_codegen generate

# ② 重编双 ABI .so
cargo ndk -t arm64-v8a -t x86_64 build -p rstar-bridge --release

# ③ 覆盖到 Flutter 的 jniLibs
cp target/aarch64-linux-android/release/librstar_bridge.so \
   app/android/app/src/main/jniLibs/arm64-v8a/
cp target/x86_64-linux-android/release/librstar_bridge.so \
   app/android/app/src/main/jniLibs/x86_64/
```

> **2026-12-07 实测**：`flutter build apk` / Gradle 不会调用 `cargo ndk`，也不会把
> `target/**` 自动同步到 `jniLibs`。只改 Java/Manifest 时 2 分钟就能出包；只改 Rust
> 却跳过上面 ②③ 时，APK 里仍是旧 `.so`，表现为“Java 行为变了、解析规则没变”。
> 改完 Rust 必须显式执行 ②③，再 `flutter build apk --release`。
> 验证可看文件诊断 `rstar_diag.log` 的 `rules extra=N categories=M`，或
> `llvm-nm -D ... | grep nativeRulesInfo`。

> **原生库与 `native-artifacts.lock` 同步（2026-12-18 校准）**：按上面 ②③ 重建并
> 复制双 ABI（arm64-v8a + x86_64）`librstar_bridge.so` 后，必须在仓库根更新
> `scripts/native-artifacts.lock` 的两条 sha256（`sha256sum` 生成，禁止手改生成物），
> 并用 `sha256sum -c scripts/native-artifacts.lock` 确认全部 `OK`；`.so` 与 lock
> 必须同提交，`bash scripts/gate.sh` 的 `check-native` 会核对。即使公共 DTO/FRB
> 签名不变，只要改了 bridge 侧 Rust 实现就要重编双 ABI（参见
> [`release-checklist.md`](release-checklist.md) §1.1）。

> **V2-7 起原生门禁不再是软检查**：`bash scripts/check-native.sh` 缺少 NDK 即失败（不再打印 SKIP），并核对每个 ABI 的 `llvm-nm -D` 中 15 个 `Java_com_cxincx_*` 名称集合恰好等于基线、`crates/rstar-bridge/src/auto_jni.rs` 15 个 `pub extern "system" fn` 声明块规范化摘要等于 `ef127e0deff976ab71e36036601d981c08a1761262410aa2ce6bb211cf7747c1`、逐 ABI 实际 LOAD 段数量且每段 Align 为 `0x4000`、`RstarAccessibilityService.java` 不超过 209 行。改了 JNI 参数/返回签名需先走 ADR/owner 确认流程再同步基线摘要；`GATE_SKIP_ANDROID=1` 只可写明理由临时使用，发布与验收不允许跳过。

> **多卡并发改 bridge 的生成物顺序（2026-12-22 校准，73C 与 79-B2）**：两个分支
> 分别改了 `api.rs`、`frb_generated.*`、`.so` 与 `native-artifacts.lock` 时，
> rebase/合并冲突**不要手改生成文件或二进制**。先把冲突解决到合并后的 Rust 源码并
> 核对双方公开签名/内置测试都在，再按上面 ①②③ 重跑 `flutter_rust_bridge_codegen`
> 2.13.0、`cargo ndk` 双 ABI 与 `sha256sum` 刷新 lock，最后 `bash scripts/check-native.sh`；
> 并在生成物里确认双方新符号同时存在（如 `auto_confirm_draft` 的 `occurredAtMs` 与
> `photo_import_probe`）。`scripts/check-write-gates.py` 与 `scripts/check-photo-package`
> 已接入 `scripts/gate.sh`，改 storage/bridge 写入口或图文包后直接跑完整
> `bash scripts/gate.sh`，不要只跑 cargo。

> **`StorageError` 的 Display 前缀会污染公开错误码（79-B2 经验）**：storage 返回
> `StorageError::Invalid("PHOTO_PKG_ERR:...")` 时，Display 会变成
> `非法数据: PHOTO_PKG_ERR:...`；bridge 若直接上抛，公开 API 的错误就不再以稳定码
> `PHOTO_PKG_ERR:` 开头。photo 公开入口在 bridge 重建错误消息（无稳定码的 IO 映射
> `PHOTO_PKG_ERR:photo_storage_error`，其他异常映射 `PHOTO_PKG_ERR:internal_error`），
> 保留 `CSV_ERR:/XLSX_ERR:duplicate:` 自身前缀；测试用 `starts_with` 断言，不要改
> storage 的 Display 或让前端靠字符串包含猜错误。

> **显示层守护（ADR-0083）**：改金额展示/输入控件或新增页面后，除旧
> `currency_ui_guard_test.dart` 外还要跑
> `app/test/currency_display_guard_test.dart`；新增白名单必须同步
> [`currency-display-allowlist.md`](currency-display-allowlist.md) 与源码行内注释，
> 不得整文件豁免普通业务页。

> **2026-12-07 R8 坑（开启 minify 后才成立）**：当前 release 块**没有**
> `isMinifyEnabled`，`git log -S'isMinifyEnabled'` 查不到任何历史，所以 R8 实际未跑；
> `app/android/app/proguard-rules.pro` 只是通过 `proguardFile(...)` 备好的配置，
> 当前不生效。**开启 `isMinifyEnabled` 之后** R8 才会混淆/裁剪：Rust 通过 JNI 按
> **字符串**回调 Java 方法（`showPanel`、`notifyAdded`），这些方法必须用该文件 keep 住，
> 否则 release 下报 `NoSuchMethodError: ...showPanel(J)V`，未捕获 `Error` 会直接杀掉
> 无障碍服务进程。新增任何“native 按名字找”的 Java 方法，都要同步加 keep 规则。
> 校验：`build/app/outputs/mapping/release/seeds.txt` 中能看到该方法，`usage.txt` 反查被裁项。
> **开启 minify 是本仓库的一次行为变更，要有单独的 ADR 与真机验证（JNI 回调仍可用、
> 无障碍服务不崩），不要顺手带上。**

> **2026-12-08 manifest 相对名坑**：`<service android:name=".Foo">` 里的 `.` 按
> **AGP namespace**（这里是 `com.cxincx.rstar_flutter`）展开，不是 Java 源码目录
> 的包名。通知监听器实际在 `com.cxincx.rstar`，写成 `.RstarNotificationListener`
> 会指向不存在的类：系统永远绑定不上，R8 也会整类裁掉（`usage.txt` 可见）。
> 必须写完全限定名 `com.cxincx.rstar.RstarNotificationListener`。
> 该类有两个包级可见回调（`showPanel`/`notifyAdded`），keep 规则里**不能写
> `public`**（成员规则带访问修饰符时精确匹配）；用
> `void showPanel(long);` + `native <methods>;` 并显式 keep 类名与 `<init>()`。
> 校验：`merged_manifest` 的服务名、`usage.txt` 无该类、`seeds.txt` 有上述方法。

校验（两条都要过）：

```bash
# 16KB 页对齐：LOAD 段 Align 必须是 0x4000
"$NDK_HOME/toolchains/llvm/prebuilt/windows-x86_64/bin/llvm-readelf.exe" -l \
  app/android/app/src/main/jniLibs/arm64-v8a/librstar_bridge.so | grep LOAD

# JNI 符号名必须是 Java_com_cxincx_rstar_*
"$NDK_HOME/toolchains/llvm/prebuilt/windows-x86_64/bin/llvm-nm.exe" -D \
  app/android/app/src/main/jniLibs/arm64-v8a/librstar_bridge.so | grep Java_com_cxincx
```

## 4. 装机验收（adb）

- **`install -r` 覆盖安装会让 HyperOS 移出无障碍授权**：覆盖安装（`adb install -r`）
  或应用升级后，HyperOS 可能把本应用从无障碍服务列表移除，卡片完全不出现、
  自动记账也不工作；这是系统行为，不是应用崩溃。先查
  `adb shell settings get secure enabled_accessibility_services`，若缺少
  `com.cxincx.rstar_flutter/com.google.android.accessibility.selecttospeak.SelectToSpeakService`，
  用 `settings put secure enabled_accessibility_services` 写回（保留已有组件，
  以 `:` 分隔）并 `settings put secure accessibility_enabled 1`。升级说明与发版
  检查必须包含这一条。
- **包名**：`com.cxincx.rstar_flutter`（applicationId 与 namespace 同名）。
  启动：`adb shell monkey -p com.cxincx.rstar_flutter -c android.intent.category.LAUNCHER 1`。
  `am start -n com.cxincx.rstar_flutter/.MainActivity` 同样可用（Manifest 已声明 `.MainActivity`）。
- **首帧**：release 在模拟器约 10s。先轮询 `dumpsys window | grep mCurrentFocus` 命中包名，
  再 `sleep 6~8` 截图；否则截到闪屏。
- **点击坐标**：不要目测截图缩放后的坐标。先 `adb shell wm size` 取真实像素（1080×2340 @440dpi → 2.75 px/dp），
  或直接 `uiautomator dump` 拿 bounds 中心点。
  键盘类规则网格：内边距 16dp、键宽 `(屏宽 − 2×16dp − 3×4dp)/4`、行高 56dp。
- **深色模式**：`adb shell cmd uimode night yes|no`，然后 force-stop 重启才生效。
- **查库（硬证据）**：`adb root` 后
  `adb shell sqlite3 -header -column /data/data/com.cxincx.rstar_flutter/files/ledger.db "<SQL>"`。
  金额看 `amount_cents`（分）、时间看 `time_ms`、软删看 `deleted`。界面数字与库内数字要同时核。

## 5. 常见故障速查

| 现象 | 先查 |
|---|---|
| 启动闪屏后桌面 / 卡 logo | jniLibs 没刷或 FRB 版本不一致（§3）；`adb logcat \| grep -i flutt` |
| 数字与操作对不上 | 先怀疑口径：软删过滤、账单月起算日、转账/借贷是否计入。查 `month_summary`/`recalc_balance`/页面聚合是否同一 SQL |
| 无障碍服务被杀（ANR） | 服务只应遍历 `AUTO_APPS` 白名单包；自家包/输入法/systemui 必须直接忽略（ADR-0021）。看 `/data/anr` |
| 备份/恢复报锁 | `VACUUM INTO` 先写库目录临时文件再 `fs::copy`；恢复前必须释放全局连接（ADR-0019） |
| 阿里云盘 403/参数错 | `getDriveInfo` 用 POST；`check_name_mode` 只认 ignore/auto_rename/refuse/check_name_and_hash；OSS 预签名 PUT 不能带 Content-Type（ADR-0023） |
| 表单被输入法盖住 | 含 TextField 的 Sheet 必须 `ConstrainedBox(maxHeight: 屏高×0.9)` + `SingleChildScrollView`；参照 `accounts_page.dart` |
| 行内控件被推出屏幕 | 禁止在 `Row` 里嵌 `right_to_left`（egui 时代踩过，Flutter 语义也不同） |

## 6. 编译缓存

- `target/` 与 `app/build/` **不要手动删**。
- `scripts/prune-build-cache.sh`（hook 每 10 次 Bash 调用节流执行）把 cargo 缓存压在 25GiB 以内。
- 预览：`bash scripts/prune-build-cache.sh --dry-run`。

## 7. 规则作者 Skill 工具（C5）

- 要求 Python 3.8+，只用标准库（零第三方、不联网、无子进程、不改输入文件）；不依赖 `datetime`/locale。
- 门禁 `scripts/check-rule-skill.sh`（已接入 `scripts/gate.sh`）自动依次探测可执行的 `python3`、`python`、
  `py -3`（会实际运行并检查版本 ≥3.8），全部不可用则失败；Windows 上若 `python3` 是应用商店别名或不存在，
  直接用 `python` 或 `py -3`。
- 常用命令（仓库根执行；解压后的 Skill 根用 `python3 scripts/...`，Windows 可把 `python3` 换成 `python` / `py -3`）：

```bash
python3 skills/rstar-rule-author/scripts/validate_rule_pack.py work/pack.v2.json --all-errors --lint --human
python3 skills/rstar-rule-author/scripts/simulate_rule_pack.py \
  --pack work/pack.v2.json --batch work/fixtures/ --summary
python3 skills/rstar-rule-author/scripts/self_test.py --root .
bash scripts/check-rule-skill.sh
```

- 打包默认输出 `dist/rstar-rule-author-skill-<version>.zip`（版本取自 `VERSION`，零依赖、不联网；`dist/` 被忽略，不提交；打包布局与发布兼容检查见第 8 节）；解压后可运行
  `python <解压>/rstar-rule-author/scripts/self_test.py --root <解压>/rstar-rule-author` 复核。对外分发前先获
  owner 明确请求。
- 根 `.gitattributes` 已固定 `docs/rules/** -text` 与 `skills/** -text`，冻结规范、sha 与 Skill 源在 Windows
  工作树也保持 LF（禁用 autocrlf 行尾转换）。`self_test.py`/打包器/门禁只接受原始字节
  `sha256(rule-pack-v2.md) == rule-pack-v2.sha256` 记录值，不做 CRLF→LF 规范化；冻结规范与 sha 必须为 LF，
  工作树被改成 CRLF 时必须失败。可在 `docs/rules/v2/` 运行 `sha256sum -c rule-pack-v2.sha256` 复核。不要为此改
  规范 md 或校验和。维护者流程（打包、门禁、SkillHub 兼容检查、独立仓库同步与 `scripts/rule_v1_legacy/`）见
  `docs/maintenance/rule-skill-dev.md`。
- 工具错误（退出码 1/2）只打印稳定错误码、字段路径与简短 detail，不输出绝对路径、输入原文、完整 URL 或
  token；`--json` 为固定键序紧凑输出。测试只用合成数据与测试设备，取证后按
  `skills/rstar-rule-author/references/device-sampling-optional.md` 清理 `/sdcard/window.xml` 与本地临时文件。

## 8. Skill 打包与 SemVer（item 78；SkillHub 变体仅作历史兼容检查）

> owner 2026-12-27 已停用 SkillHub；`package_skillhub.py` 生成的变体仅供仓库兼容检查与独立 GitHub 仓库物化，不再作为上传、绑定或回链步骤。

- 版本唯一源：`skills/rstar-rule-author/VERSION` 与 `skills/rstar-ledger-converter/VERSION`（SemVer
  `X.Y.Z`，单行 + LF）。升版本时同步改 `scripts/skill-distribution.json` 的 `version` 与 `file`。
  现行版本为转换 Skill `2.0.0`、规则作者 `2.0.0`；两者均未发布，不建 tag/Release（item 79-A 时点的
  `1.1.0` / `1.0.0` 为历史时点值）。
- 变体 frontmatter（沿用 SkillHub 格式：`slug`/`version`/`displayName`/`summary`/`license`/`homepage`/`tags`）只在
  `scripts/package_skillhub.py` 生成的副本里注入；仓库源文件是 `skills/**/SKILL.source.md`，
  打包/独立仓库根写为 `SKILL.md`，**不要写回仓库源 `skills/**/SKILL.source.md`**，也不要在包内留下
  `SKILL.source.md` 或指向它的链接。
  `python3 scripts/package_skillhub.py --check` 会校验两个 Skill 的元数据、`VERSION` 一致、源 frontmatter
  不含平台字段，并在系统临时目录实际构建两个变体后调用唯一共享检查器 `validate_skillhub_tree`
  （42 个 SkillHub 禁用扩展名含 `.DS_Store` 大小写不敏感 + `.keystore`、junk/禁止名、无链接/越界路径、
  严格 UTF-8/无 NUL/无零字节文件、≤200 文件、≤10,485,760 B、根 `SKILL.md` 与 frontmatter 等）；
  `check-rule-skill.sh`/`check-import-skill.sh`/`sync_skill_repos.py` 共用同一检查；源树复制跳过
  `.pyc`/`__pycache__`，产物/staging 出现即拒绝。
- 快速上手页唯一源是 `docs/skills/quick-start.md`；两个打包器把它复制为包内 `QUICKSTART.md`，并只改写
  相对链接（本 Skill 文件改为包内路径，另一个 Skill 或仓库其他文档改为 GitHub 地址）。新增/修改快速上手
  里的相对链接时，要确认 `package_skillhub.adapt_quickstart` 能处理；未适配的相对链接会让打包与门禁失败。
  `check-docs.sh` 校验仓库内链接，包内链接由打包校验兜底。
- 常用命令（仓库根；Python 3.8+ 标准库、零联网；Windows 上 `python3` 不可用换 `python` 或 `py -3`）：

  ```sh
  python3 scripts/package_rule_skill.py     # dist/rstar-rule-author-skill-<version>.zip
  python3 scripts/package_import_skill.py   # dist/rstar-ledger-converter-skill-<version>.zip
  python3 scripts/package_skillhub.py --check
  python3 scripts/sync_skill_repos.py --check
  ```

  `dist/` 被忽略，不提交；`package_skillhub.py --check` 在系统临时目录构建并校验两个变体，仍作为仓库兼容检查
  （不向 SkillHub 发布；手动 `--skill` 生成的 `dist/skillhub/<slug>/` 与 ZIP 仅属历史操作）。独立 GitHub 仓库
  同步由 `sync_skill_repos.py --push` 执行，推送须 owner 授权。三个打包器
  共用按路径排序、固定时间戳/权限的 ZIP 写入器；源目录按名称排序递归复制，嵌套目录会进包，符号链接或
  特殊文件直接报错。Windows junction 通过 `os.lstat` 的 `FILE_ATTRIBUTE_REPARSE_POINT` 识别（Python 3.8+
  可用，不依赖 3.12+ 才有的 `os.path.isjunction`），符号链接/junction/其他 reparse point 一律拒绝。
  规则包改写 Markdown 里指向 `docs/rules/` 的链接时，按每个文件在包内的实际目录（如 `references/sub/deep`）
  计算相对路径，深层教程链接不会错层。
- 解包后验证（在包根执行）：`sha256sum -c SHA256SUMS` 与 `python3 scripts/self_test.py --root .`；Windows 上
  `sha256sum` 用 Git Bash 自带命令。转换 Skill 解压后首次按教程使用 `examples/...` 命令前，先执行
  `python3 scripts/materialize_examples.py --out examples` 物化 9 个合成二进制示例（`--out` 是 examples 根，
  同目录文本复制 no-op、只解码并校验 SHA-256、幂等；不同目录会复制文本示例并解码，目标已有不同字节报错）；
  仓库内运行请指向仓库外或 `target/` 临时目录（生成路径已 `.gitignore`，不得提交生成二进制）。规则作者
  Skill 2.0 只含纯 v2 文档与工具，不携带 Android lab、keystore 或取证脚本；可选真机只读采样见
  `skills/rstar-rule-author/references/device-sampling-optional.md`。冻结文件（`docs/rules/**`、`docs/import/**`、
  `skills/rstar-ledger-converter/references/standard-ledger-v1.*`）不得改动；门禁固定在 check 脚本里的
  不可变摘要清单先断言基线（`docs/rules/**` 全量 + `standard-ledger-v1.md/.sha256`），再做 `cmp`/全量
  源包字节比较，不能只信同工作树可改的 `.sha256`。链接检查处理内联、尖括号带空格、引用式定义和 URL
  编码路径；包内链接校验会跳过外部 URL 协议（`http`/`https`/`mailto`/`tel`/`data`）与纯锚点，仍拒绝绝对
  本地路径、越界路径和缺失文件。
- **SkillHub 实装过滤与版本兜底（历史记录，owner 2026-12-27 实测；SkillHub 随后已停用）**：owner 当时用
  `skillhub install` 安装后实测，服务端按扩展名白名单静默跳过无扩展名文件（`LICENSE`、`VERSION`、`SHA256SUMS`）
  与全部 `.sha256` 文件（转换 Skill 缺 7 个：上述 3 个加 `references/standard-ledger-v1.sha256`、
  `standard-ledger-v2.sha256`、`photo-package-v1.sha256`、`photo-package-v2.sha256`；规则作者缺 5 个：
  上述 3 个加 `references/rule-pack-v1.sha256`、`v2/rule-pack-v2.sha256`），并注入 `_meta.json`（忽略）。
  仓库与发布包仍保留这些文件；仍生效的技术事实是：脚本内置冻结摘要（转换 Skill `ledger_common.py` 的
  `BUILTIN_SPEC_SHA256`：standard-ledger-v1/v2 与 photo-package-v1/v2；规则作者 `rule_common.py` 的
  `BUILTIN_SPEC_SHA256` 仅 `rule-pack-v2.md`）在 `.sha256` 缺失时继续严格校验规范 md 字节，仍拒绝 CRLF、
  损坏 md 与错误摘要；转换 Skill 的 `read_skill_version()` 在 `VERSION` 缺失时读取 `SKILL.md` frontmatter 的
  `version:`（兼容 CRLF/引号），再回退内置版本 `2.0.0`，receipt `tool_version` 返回 `2.0.0` 而非 `0.0.0`。
  仓库根/发布包根仍保持严格校验；`check-import-skill.sh` 与 `check-rule-skill.sh` 会把构建的兼容变体按上述
  缺失清单过滤后重跑 `self_test.py`（并验证损坏 md/错误摘要负例）防回归。`LICENSE` 仍保存在 GitHub 仓库并在
  `SKILL.md` frontmatter 声明 `license: LicenseRef-MITNC-1.0`。当时 SkillHub 页面/CLI 版本默认取上传表单
  `1.0.0`、owner 导入/重传时手动改版本的要求已随停用 SkillHub 作废，不再执行；当前转换 Skill 为 `2.0.0`、
  规则作者为 `2.0.0`。以上清单是 SkillHub 实测时的历史记录；规则作者 Skill 2.0.0 起包内不再保留
  `rule-pack-v1`、v1 文档/模板或 Android lab，只保留纯 v2（`v2/rule-pack-v2.md`/`.sha256`、5 篇
  references 与 4 个 v2 模板）。

## 9. 带图片账单包 photo-package-v1 工具（item 79-A）

- 规范唯一源是 `docs/import/photo-package-v1.md`（导入 + 导出同一契约），`photo-package-v1.sha256` 记录原始 LF 字节摘要；`skills/rstar-ledger-converter/references/` 下的两份副本必须逐字节一致。`check-import-skill.sh` 先断言 `standard-ledger-v1` 固定基线，再对两份规范做副本 `cmp`、SHA-256 验证（含 CRLF 负例）与包内复核；`gate.sh` 另有 `check-photo-package` 步骤，在 `target/` 下受控临时目录物化示例后校验示例包，不向 `skills/*/examples` 写入生成物。
- Skill 内三个工具（Python 3.8+ 标准库、零联网、只读输入、写输出 ZIP）：

  ```sh
  # 导入制作（3 列映射：数据行号,图片路径,顺序；必填严格 --ledger-context；可选 --strip-metadata）
  python3 skills/rstar-ledger-converter/scripts/build_photo_package.py \
    --ledger <标准18列.csv|.xlsx> --mapping <mapping.csv> --photos-dir <dir> \
    --ledger-context <book-context.v1.json> \
    --out <photo-package.zip> [--strip-metadata]

  # 导出制作（固定 ledger.csv + photos.csv + photos/r<行>/<序>_<sha>.<ext> + export-manifest.json）
  python3 skills/rstar-ledger-converter/scripts/export_photo_package.py \
    --ledger <标准18列.csv|.xlsx> --photos-dir <dir> --mapping <mapping.csv> \
    --ledger-context <book-context.v1.json> \
    --out <export-package.zip> [--exported-at-ms <i64>]

  # 统一离线校验（导入包/导出包；必填严格 --ledger-context；成功输出
  # {"ok":true,"mode":"strict_context","deliverable":true,"errors":[]}，缺 context 退出 2 + context_required）
  python3 skills/rstar-ledger-converter/scripts/validate_photo_package.py <package.zip> \
    --ledger-context <book-context.v1.json>
  ```

- 常见坑：
  - **0 行不产包**：账单必须有至少 1 条数据行；脚本报「没有可转换的账目」并退出非 0，不留 ZIP/空包。
  - **单张 >8 MiB 不是整包失败**：导出时跳过并记入 `unsupported_photos`（`photo_too_large`），继续导出其余图片；只有跳过也解决不了的行/图数/字节/ZIP/manifest/5,000 条限额才报 `export_limit_exceeded`。
  - **manifest 两侧同限**：`missing_photos+unsupported_photos+invalid_refs` 合计 ≤5,000、最终严格 JSON ≤1 MiB；导出超限报 `export_limit_exceeded`，任何导入/校验超限或字段/类型/位置错误一律 `PHOTO_PKG_ERR:invalid_export_manifest`。整行 `img_json` 损坏固定 1 条 `invalid_refs`（`key=""`、两个位置 `null`、`reason="invalid_img_json"`）。
  - **`photos/` 零图两形态**：零图包 `photos.csv` 仅表头；`photos/` 目录缺省或存在且为空都合法，不得有文件。
  - **压缩比只查 `photos/**`**：解压 >64 KiB 要求 ≤100:1；合法 `ledger.xlsx` 的 XML 条目压缩比 >100:1 必须通过（自测有夹具）。
  - **去 EXIF/GPS 只是副本**：`--strip-metadata` 不改原图，移除 JPEG APP1 EXIF/XMP、PNG `eXIf`、WebP EXIF/XMP 后按新字节重算 SHA-256；无法安全解析则拒绝。去元数据不等于画面脱敏。
  - **示例包可复现（纯文本源）**：`photo-package-sample.zip` 等 9 个二进制示例不提交到仓库，原始字节/摘要内嵌在 `skills/rstar-ledger-converter/scripts/materialize_examples.py`；`self_test.py` 在临时目录物化后逐字节验证示例包可由 `examples/sample-ledger.csv` + `examples/photo-mapping-sample.csv` + `examples/photos-sample/` 确定性重建。改动任一示例输入后要重算并更新内嵌 base64/SHA-256 与测试期望，但不得把生成二进制提交回仓库或打进包。
  - **不要使用真实截图做测试/示例**；云端 AI 读图需用户明确同意，脚本本身零联网。

## 10. 统一记账面板、时间滚轮与草稿改时间（Item 73 / 89）

- **共享滚轮与退场门**：记账页、悬浮面板、草稿编辑都用同一个 `showDateTimeWheelPicker`；
  调用方必须在推 route 前创建 `DateTimeWheelExitController`（面板用当前 `sessionId`，
  记账页/草稿本地用 0）并作为必填参数传入。遮罩与系统 BACK 由 route 层 will-pop 门
  拦截，首次不 pop，转交同一 controller 的 `requestExit`；只有 controller 接受退场才
  同步打开放行门并执行唯一一次 `maybePop()`，`onClosing` 恰一次先于 pop，`picked`/
  `cancelled` 等反向动画 `route.completed` 后才回传。反向动画中重复点遮罩/BACK/旋转
  不再增信号或 pop；`!isCurrent`、门已置位或旧 session 直接忽略，不误 pop 底层页。
  浮层旋转只取消时间 route 并返回 `null`，面板会话与其他字段保留、时间保持旧值，
  不改 `date_time_wheel_picker.dart`。
- **面板宿主与首帧顺序**：自动与快速共用 Flutter 入口 `recordPanelMain`、
  `RecordPanelApp` 与原生 `RecordPanelHost`；状态转换全部委托纯 Java
  `RecordPanelState`，宿主只执行它返回的副作用。窗口为单一
  `TYPE_ACCESSIBILITY_OVERLAY`，根节点是原生 scrim + 透明
  `FlutterView(FlutterTextureView)` + 原生 loading/error 壳。首次使用按需创建专用
  `FlutterEngine`、跨会话复用，一次只显示一个面板，空闲 trim/服务销毁时释放。
  首帧顺序固定：`nativePanelData` 返回 → 主线程 `addView`（scrim + loading 壳）→
  壳首帧可见（记 `loadingVisible`）→ 再创建/复用 engine（冷启动用
  `ensureInitializationCompleteAsync` 或排在壳首帧后）→ 发 `open` → 首张真实面板
  raster 完成（`waitUntilFirstFrameRasterized`/`rasterFinish`，不依赖跨会话
  `isFlutterUiDisplayed`）才上报 `interactive`。`open` 到 `interactive` 超时 3 秒，
  engine 启动超时 3 秒，加载取消延迟 1.5 秒，关闭 ACK 0.5 秒，BACK ACK 1.5 秒，
  命令接受 1 秒，照片结果 120 秒；阈值以 `RecordPanelState` 常量为唯一来源。
- **释放与错误壳**：`gracefulClose`、`releaseUiPartial`、`hardRelease` 可重入且按级别
  只释放一次。`releaseUiPartial` 用于错误壳路径：移走 FlutterView/loading 壳，保留
  scrim、原生错误壳 root 与会话上下文，可重试或关闭；`hardRelease` 用于服务销毁/
  替换/最终清理，立即移除根视图且不再回调。`ENGINE_LOST` 与 `SUBMITTING/CLOSING`
  组合由状态机显式处理；保存结果未知只允许关闭并显示“可能已保存，请先查账，不要
  重试”，不自动重试；快速保存始终不自动重发。错误壳文案在
  `app/android/app/src/main/res/values{,-en}/strings.xml` 的 `panel_*` 键。
- **通道与数据合同**：面板走 `rstar/record_panel` 版本化通道（`open/back/abort/close/
  commandResult/photoResult/appearanceChanged/overlayReady/interactive/command/
  backHandled/closeAck/insets`，回包带 `sessionId`/`requestId`，`abort` 单向不 ACK）。
  `nativePanelData` v2 内部 JSON 提供 `protocolVersion`、`schemaVersion`、
  `panelOpenMs`、`suggestedCategoryId`、账户 `kind/balanceCents`、
  `commonCategoryCount`、`commonCategories`、`recentRemarks` 与 `appearance`；常用分类
  与最近备注按首页规则（`common_sort`/设置），旧面板偏好已废弃并在服务连接时清理；
  不再输出旧面板 `labels` 块。分类建议只供展示，用户未触碰时回传 0 由 Rust 在保存
  事务内按原规则解析，显式点选/新建才回传正数；分类改名/删除/重名竞态由宿主与
  Rust 侧解析兜底。Dart 不查库、不算账、不写照片；面板内时间直接复用上述 Navigator
  route，不建第二个 FlutterView。
- **IME / insets / 剪贴板（SPIKE-1 结论）**：API ≥ 30 窗口用
  `SOFT_INPUT_ADJUST_NOTHING`，IME 只走 FlutterView metrics 单路，宿主不得在
  `FlutterView` 上再挂 insets listener（API 30+ `TextInputPlugin` 自装
  `ImeSyncDeferringInsetsCallback`）。API < 30 用 `SOFT_INPUT_ADJUST_RESIZE`，宿主读
  root 的 `getWindowVisibleDisplayFrame`（根底减 `vframe.bottom`）经
  `insets{sessionId, imeBottomPx}` 单路下发，Dart 取
  `max(viewInsets, hostInset/dpr)` 抬升，避免双扣。overlay 获焦时补发
  `lifecycleChannel.appIsResumed()/aWindowIsFocused()` 并
  `restoreSurfaceProducers()`，否则 Dart 帧不刷新；BACK 第一次收 IME、第二次交给
  面板/路由。无 `PlatformPlugin` 时注册最小 `flutter/platform` 剪贴板通道
  （`Clipboard.setData/getData/hasStrings/clear`，`ClipboardManager`，仅面板会话
  作用域），否则复制/粘贴挂起且选择工具栏无 Paste。API 24–27/29/35+、真机、分屏与
  非轮询 vframe 通知由 Item 89-7 按验收矩阵补证据，未验证前不得写成已通过。
- **照片 detour、无障碍与诊断**：相册/相机走透明 `PanelPhotoActivity` detour，离开
  overlay 时按停/恢复引擎并回挂 root，失败走错误壳与超时恢复；`PanelPhotoStore`
  负责会话 staging 与过期清理。无障碍以 Flutter 语义树为准：根 route
  `scopesRoute/namesRoute/label`、chips/账户行 `selected`、错误 banner `liveRegion`、
  48dp 按钮与关闭后焦点回触发控件、时间滚轮可调语义保持；LOADING/INTERACTIVE/
  PHOTO_DETOUR/ERROR 四态按表设置 `importantForAccessibility`，错误态隐藏/移除
  FlutterView 语义避免双树。诊断只记固定阶段、耗时、错误码与匿名会话，不含金额、
  备注、账户/分类名或照片路径。
- **`RstarAccessibilityService.java` 行数上限**：整文件只减不增，上限 209 行（门禁
  `check-native.sh` 硬检查）。新增/修改逻辑放到 `RecordPanelHost.kt`、
  `RecordPanelState.java` 或纯 Java 状态/格式化类；`onDestroy` 末尾调用
  `RecordPanelHost.release(this)`，不要在服务里再堆窗口/协议逻辑。
- **分钟整点与历史原值边界**：`panelOpenMs = now - floorMod(now, 60000)`，永远是最新
  打开时的分钟整点；面板已有草稿 `time_ms > 0` 保留原毫秒（含秒/毫秒），`<=0` 回退
  `panelOpenMs`，快速面板初值同 `panelOpenMs`。滚轮确认的新值按
  `DateTime(y,m,d,h,min)` 写分钟整点，**会清零原秒/毫秒（已接受的分钟精度后果）**；
  未打开/未修改/取消/遮罩/返回/普通存草稿保留原毫秒。Rust/JNI 契约只校验 `ms > 0`，
  不能把 `% 60000 == 0` 当拒绝条件（否则保留历史原毫秒会失败）；bridge 层
  `occurredAtMs <= 0` 映射 `None`（草稿保留或回退 `now_ms`），快速 JNI `<=0` 返回
  PARAM。保存与汇率 `localDate` 用同一时区快照。

## 11. 图文包互导、往返与发布前检查（item 79-D）

- **App ↔ Skill 双向互导要分别验校验器**：`crates/rstar-storage/tests/photo_package_interop.rs` 用 App `photo_export_package` 导出后调用 Skill `validate_photo_package.py`，再把 Skill `export_photo_package.py` 生成的合成分发夹具交给 App `inspect_photo_package`/`stage_photo_package`/`apply_staged_photo_package`。只测同一侧会漏掉 `photos.csv` 重编号、可空 `source_order`/`source_index` 或 manifest 字段类型差异。测试会启动本地 Python 时设置 `PYTHONIOENCODING=utf-8` 与 `PYTHONUTF8=1`；Windows 默认代码页会把「没有可转换的账目」等中文错误输出变成乱码，导致文本断言误报。
- **3 图缺 1 与整行损坏固定向量**：原顺序 1 缺图、2/3 存在时，App 与 Skill 的 `photos.csv` 都必须按实际入包图片重编为 `1,2`，缺图记录保留 `source_order=1`；整行 `img_json` 语法损坏固定 1 条 `invalid_refs`（`source_order=null`、`source_index=null`、`key=""`、`reason="invalid_img_json"`）。第一次导出列出的缺图/超限/损坏引用不会被重新导入到新明细（只挂实际入包的图片），所以再次导出应没有这些原始跳过项且不产生伪图；不要误把「第二次导出跳过为 0」当成丢清单。
- **两类 ZIP 夹具的生成与校验要分清**：Skill 的合成二进制示例（含 `skills/rstar-ledger-converter/examples/photo-package-export-sample.zip`）不提交、不打包，由 `skills/rstar-ledger-converter/scripts/materialize_examples.py` 的 `BINARY_EXAMPLES` 内嵌 base64 精确还原，并逐文件校验大小与 SHA-256；该 ZIP 必须由示例账单/映射/图片和固定 `--exported-at-ms 1766300000000` 确定性重建，改示例、映射、图片、脚本或 ZIP 写入参数后，重建并同步更新 `materialize_examples.py` 的内嵌 base64/大小/SHA-256 与 `self_test.py` 中受影响的期望（物化后的 `self_test.py` 会校验其可由文本源确定性重建），不要提交生成 ZIP。`crates/rstar-storage/tests/fixtures/photo-package-skill-export-v1.zip` 仍跟踪：由 `self_test.py` 的合成 3 图缺 1 + 整行损坏输入生成，在仓库模式下逐字节比对，并由 `photo_package_interop.rs` 作为 App 互导夹具使用；改生成输入/脚本/写入参数后须重建并提交该 ZIP，不要手改 ZIP 内容、时间戳或权限。`check-import-skill.sh` 的仓库根 `self_test.py` 会检查这份 crates 夹具的一致性，不需要另改门禁脚本。
- **5,000 / 1 MiB 在导出与导入两侧同限**：`missing_photos+unsupported_photos+invalid_refs` 合计恰好 5,000、`export-manifest.json` 最终严格 JSON ≤1 MiB 才通过；5,001 条或 manifest 超 1 MiB 时 App `photo_export_probe`/导出 worker 与 Skill 导出脚本都必须报 `export_limit_exceeded`、不留下 ZIP/`.part`/临时文件。同一超限 manifest 放进包后，App `inspect_photo_package` 与 Skill 校验器都必须报 `invalid_export_manifest`，不能一边放宽。混合缺图/不可打包的 5,000/5,001 也要测，不能只测单一类别。
- **损坏位置整句不能在 UI 拼接错**：`photoExportSkipLineText` 对整行损坏用 `位置未知（图片记录损坏）`/`Position unknown (photo record damaged)` 整段替换「第 K 张」，最终中文为「导出的第 N 条流水 · 位置未知（图片记录损坏） · 文件名 · 原因」；测试同时断言不出现「第 位置未知… 张」，正常项仍按 `source_order` 优先、否则 `source_index+1`。主界面不显示原始 `key`/`reason` 码/内部 ID，原因码转成本地化短句。
- **补图冲突 200/201 不要造假 DTO**：probe 的 `conflict_items` 最多 200 条，主文案 N 取 `conflict_rows` 总数（201 行时是 201/200，不是列表长度）；只有 `conflict_rows > 200` 才显示「仅列前 200 行」，恰好 200 不显示。混合行 `{"s":["有效键","/绝对路径"]}` 会让 `conflict_rows` 与 `invalid_img_rows` 各 +1；`{"s":[]}`、空串、`NULL` 不计数。界面只给 M 总数，不出现异常行号或异常明细；begin 竞争命中冲突用 `photoSupplementConflictFallback`，不伪造 N/M。
- **发布前检查顺序**：先 `bash scripts/gate.sh`、`bash scripts/check-import-skill.sh`、`bash scripts/check-rule-skill.sh`、`python scripts/package_skillhub.py --check`、`python scripts/sync_skill_repos.py --check` 全绿，再检查 `VERSION`/`skill-distribution.json`（规则 `2.0.0`、转换 `2.0.0`）、两个 GitHub 打包器的两次字节一致性和包内 `self_test.py`。Windows 上 `flutter pub get` 可能按镜像重写 `app/pubspec.lock`，提交前恢复该锁文件；真实账单/截图/导出包禁止进入夹具或发布包。Skill 发布采用 GitHub-only 口径：App 只保留两个独立 GitHub 仓库链接，`package_skillhub.py --check` 仍作为仓库兼容检查；独立仓推送须 owner 授权，不建 tag/Release，也不执行发布动作。

## 12. 官方规则源、审计与 77-A 门禁

- **生成物禁止手改**：`rules-feed/v1/**` 由 `python scripts/build-rules-feed.py` 从 `rules-source/official-v1.json` 确定性生成；改了源或脚本必须重生成并让 `bash scripts/check-rules-feed.sh` 通过（会临时重建逐字节 `cmp`、校验 `sha256sum`、`scripts/validate_rule_pack_v1.py --lint --json` 零 warning、Skill `self_test.py`、非 `v1export`、Dart/Rust 常量与 Release 资产清单）。APK 仅打包经 SHA 核验的官方 v2 种子副本（`app/assets/official-v2/official.{json,sha256}`，与 `rules-feed/v2/` 逐字节一致），不打包 `rules-feed/**` 原目录、`official.check.json`、`release-assets.sha256` 或其它规则 JSON；`.gitattributes` 用精确行 `app/assets/official-v2/** -text` 保护逐字节，`app/pubspec.yaml` 逐条声明这两份资产。
- **本地门禁不跑 `--remote`**：`check-rules-feed.sh --remote` 只在 Release 双通道发布后经 owner 授权执行（GET-only）；本地或 CI 离线环境执行会因网络失败。
- **常量一致性扫描细节**：`check-rules-feed.sh` 从 `auto_feed_defaults.dart` 源码提取 4 条 URL 字面量（当前要求 URL 以完整字面量列出，不能用别名变量），并扫描 `app/lib`、`crates`、`rules-feed`、`rules-source`、`scripts` 禁止未选镜像/域名 token（含 npm/npmmirror/Gitee/R2 等）出现；文档/测试不在该扫描范围。
- **审计第三类与 77-C 口径**：`rules-source/expressiveness-audit-result.json` 与 v1 审计报告是冻结历史证据，其中 `third_category=pending_owner_confirmation`、`v1Covered=0` 等字段只是 V2-4/V2-5 时点的历史标签，不改、不重生成（一次性历史口径见 ADR-0101）。owner 已拍板 Q77-2 方案 A（按审计删内置），并于 2026-12-27 确认 ADR-0101/测试下限例外并授权测试完成后合并 `main`、但不发布 Release；`audit-v1 --check` 继续核对冻结结果/报告（脚本经 repo-only v1 引擎执行、语义不变），现行契约证据由 38 条 v2 重放、191 golden 与 225/202 parity 承担。后续发布前仍需完成原 O4 项（v2 四镜像与 `rules-feed-v2` 五资产 Release、owner 授权 `--remote`、正式签名 release 升级/回滚与完整设备矩阵；当前按 owner 指示延后），不是冻结历史字段。
- **Windows 行号/编码/缓存**：门禁设 `PYTHONDONTWRITEBYTECODE=1`；本地手工运行脚本后若留下 `scripts/__pycache__` 或 `skills/**/__pycache__` 不要提交。`sha256sum` 由 Git Bash 提供；Windows PowerShell 直接跑 `.sh` 可能失败，使用 Git Bash。
- **状态文件边界**：`rules_update_state.json` 在 `<application support dir>`，不进 SQLite/configs、不进 `.rstar` 备份/恢复、不随云同步；损坏时尽量改名 `.corrupt` 并回落安全默认。测试请注入 `RulesUpdateStateStore` 路径或内存替身，不要触碰真实用户目录/网络；`useNetworkGateForTest` 默认开，关闭态测试用 `overrideForTest(enabled: false)` 并注册复位。
- **种子一次性标记**：`rules_update_state.json` 的 `official.seedBootstrapDone` 旧文件缺失时回落 `false`；仅在成功安装种子、发现合法官方订阅（adopt）或官方网络写入成功时置 `true`。冲突、种子缺失/损坏/SHA 或导入失败均不置位，下次启动/入口可重试。标记为 `true` 后用户删除/停用/撤回不会复活种子；清应用数据或删状态文件等同新装。77-A 旧态没有该标记，即使 `installed=true` 但磁盘 wrapper 已缺失，首次运行仍会安装一次种子并落标记。
- **随包种子与网络解耦**：种子是纯本地安装，不检查 `NetworkGate` 与同意状态（`consentVersion` 仍为 1，不重弹文案、不新增上传字段）；它只决定后续 v2 URL 检查/更新是否可联网。种子失败不伪造成功状态，也不阻止已同意且联网条件满足时走既有官方网络路径。
- **V2-7 起纯 v2 审计与边界扫描**：`scripts/audit-v2-expressiveness.py --check` 只把冻结 `case.expect` 与当前 Rust v2/Python v2 比较，临时 runner 用 `compat_rules: None` 且无 builtin；冻结 result/report 字节不得变，不运行 `--write`。`scripts/check-rule-source-boundary.py` 扫描 `crates/rstar-autoparse/src/**/*.rs` 与 `crates/rstar-bridge/src/**/*.rs`，拒绝旧内置模块、旧入口名与 `RuleCandidates`/`OcrCandidates` 的 `builtin` 字段回归；可用 `--paths` 对保留文件做 dry-run（应 0 命中）。
- **V2-7 测试下限一次性例外**：旧内置解析/OCR/目录专属测试删除或改写前已逐项生成“测试名 → golden case / 新 v2 测试”映射（`target/v2-7/logs/test-migration-map*.tsv`，不入库）；`scripts/test-floor.txt` 按实际存活数由 1225 调为 1126，只此一次，后续仍只增不减。bridge 的 JNI/OCR 用例数量不变，改用 official v2/合成 v2 包。
- **V2-7 冻结的审计与生成器**：`scripts/audit-v1-expressiveness.py` 禁止 `--write`，`--check` 仍随 `scripts/gate.sh` 执行并核对冻结 result/report；v1 校验/模拟实现固定在 repo-only `scripts/rule_v1_legacy/`，`scripts/validate_rule_pack_v1.py` 承接 v1 feed 校验（冻结产物零 diff）；`rules-source/**`、`docs/reports/v2-golden-coverage.md` 与冻结 golden 不改不重生成。`scripts/gen-official-feed-golden.sh` 是固定 `git archive b2586fc9` 到临时目录离线编译的历史生成器，当前树仍可执行（不依赖当前树内置入口）；默认输出会覆盖冻结 golden，发布流程禁止重生成，演练只能用 `--out <工作树外临时文件>` 并核对与冻结 golden 零 diff（Windows 工作树若为 CRLF，可配合 `--inputs` 传 `git show HEAD:<inputs>` 的 LF 副本，脚本按输入原始字节算 `inputsSha256`）。`rules-feed/v2/README.md` 旧“默认源尚未切到 v2”文案属冻结资产，按 ADR-0101 保留不改。
- **V2-7 无规则行为**：无可用规则时 A11y/通知返回未识别、不写草稿不报成功；OCR 严格保留 `NoText → UnsupportedPackage → ListPage → 规则求值/NoRule`；通知内容闸门优先写 `notification_gate`。Dart 以“存在可见且 `active_modes` 非空的订阅行”判断规则可用性，系统行只服务采集开关。排查“为什么没自动记账”先看是否已装官方种子/订阅以及场景/方式是否关闭，而不是找内置兜底。
