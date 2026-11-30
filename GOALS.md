# GOALS — 小星记账 Rust 重写项目

> 一句话：把「小星记账」(com.cxincx.xxjz v4.0.8，Java) 用 Rust **从零重写**成一个功能独立、完全本地的安卓记账 App。
> 所有 agent（包括子代理）在动代码之前必须先读完本文和 `AGENTS.md`。

## 1. 产品目标

重写版 App（代号 `xxjz-rs`）必须做到：

1. **数据可迁移**：能从原 App 的 ObjectBox 存储（`data.mdb`）导入用户已有的全部账单/账户/分类数据。
2. **核心闭环**：手动记账（支出/收入/转账）→ 明细浏览（日/月/年）→ 统计图表 → 账户余额管理 → 分类管理 → 数据导出（CSV）。
3. **自动记账**：AccessibilityService 读取微信/支付宝/云闪付页面文本，按规则引擎自动生成账单（规则引擎与 UI 无关，纯 Rust、可单测）。
4. **完全本地**：无账号、无云端同步、无统计上报、无广告。断网全功能可用。
5. **不碰原 App**：重写版与原 App 数据互不影响；不修改原 APK（那是另一个工作线的事）。

明确**不做**的：会员/激活系统、支付、云同步、友盟/Bugly 上报、微信/QQ 登录、广告 SDK、桌面小程序之外的第三方生态。

## 2. 里程碑（M0 → M6）

| 里程碑 | 内容 | 验收标准 |
|---|---|---|
| **M0 地基** | 工作空间、约束文件、工具链、Cargo workspace 骨架 | `cargo check && cargo test` 全绿；AGENTS.md 等约束文件就位 |
| **M1 walking skeleton** | 一个能装进模拟器的 APK：NativeActivity + eframe 显示「Hello」，内置一个空的 AccessibilityService 桩 | `xtask dist` 产出 APK，`adb install` 成功，模拟器上能看到界面 |
| **M2 数据层** | SQLite schema、实体/Repository、CSV 导出、**ObjectBox 导入器** | 导入器在 PC 上把真实 `data.mdb` 的账单全部读出并与原 App 数量一致；单测覆盖 |
| **M3 核心记账 UI** | 记一笔页（金额键盘/分类/账户/时间/备注）、明细列表（月视图）、账户管理 | 手动记一笔→在明细里看到→余额正确 |
| **M4 统计图表** | 月度收支汇总、分类占比（饼/条）、趋势线 | 数字与手工 SQL 对账一致 |
| **M5 自动记账** | 规则引擎（纯 Rust）、JNI 无障碍桥、去重、通知 | 模拟器/真机上对合成页面文本正确生成账单；规则表单元测全绿 |
| **M6 完整度** | 剩余 P1 功能：预算、周期账单、回收站、多账本、主题、小组件 | 按 P1 清单逐项验收 |
| **M7 Flutter UI（ADR-16）** | Flutter Material 3 全部 11 页重写 + FRB 桥接；后端零重写 | 模拟器走查对照原 App 功能逐页过；WP-11~15 |

当前进度与下一步永远更新在本文末尾的「进度看板」。

## 3. 工作包拆分（给 Flash-coder 的任务单元）

每个工作包一个文件，放在 `docs/workpackages/`。包内含：目标、输入资料、要创建/修改的文件、接口签名约定、验收命令。**Flash-coder 只按工作包干活，不自行扩大范围。**

- WP-00 `cargo workspace 骨架`（主模型已完成/验收）
- WP-01 数据模型与存储层（schema + repository + 单测）
- WP-02 ObjectBox 导入器（PC 端 CLI）
- WP-03 规则引擎骨架（synthetic 测试向量全绿）
- WP-04 Android 骨架：NativeActivity + eframe + 打包流水线
- WP-05 记一笔页 UI
- WP-06 明细列表 UI
- WP-07 账户/分类管理 UI
- WP-08 图表
- WP-09 无障碍服务 JNI 桥 + 自动记账服务接线
- WP-10 设置/导出/杂项

## 4. 架构总览（定稿，勿推翻）

```
rust-rewrite/
├── crates/
│   ├── xxjz-core/        # 领域模型：Bill/Account/Category/规则引擎接口。零平台依赖，纯 Rust。
│   ├── xxjz-storage/     # rusqlite 实现 repository；CSV 导入导出；ObjectBox 导入器(host-only feature)。
│   ├── xxjz-autoparse/   # 自动记账规则引擎：页面识别 + 字段抽取。纯函数，输入文本列表 → 输出草稿账单。
│   ├── xxjz-android/     # 安卓壳：eframe UI + JNI 桥（java 桩调 rust）；产出 libxxjz.so
│   └── xtask/            # 构建流水线：cargo ndk → aapt2 → d8 → zipalign → apksigner 一条命令
├── java/                 # 极小 Java 桩（AccessibilityService 等，<200 行）
├── assets-android/       # 字体、图标、规则 JSON
└── docs/                 # 调研报告、工作包、决策记录
```

依赖方向：`android → core/storage/autoparse`；`storage → core`；`autoparse → core`。**core 不依赖任何 IO。**

## 5. 技术决策记录（ADR，已定）

| # | 决策 | 理由 |
|---|---|---|
| ADR-1 | UI 用 **eframe/egui + android-activity(NativeActivity)** | 纯 Rust、纯立即模式 API，LLM 语料最多最好写；无 Gradle 也能打包。IME 中文输入是最大风险，M1 必须验证 |
| ADR-2 | 数据库 **rusqlite (bundled)**，单个 `ledger.db` | 账务查询需要 SQL；bundled 免系统依赖；LMDB/ObjectBox 只做导入源不做主存储 |
| ADR-3 | 备选 UI：Slint（若 IME 验证失败再切换） | — |
| ADR-4 | minSdk **24**，targetSdk **34**，arm64-v8a + x86_64 两个 ABI | 真机 arm64；模拟器 x86_64 |
| ADR-5 | NDK **r28.2**（16KB page 默认对齐）+ **cargo-ndk 4.x** | Google Play/Android 15+ 要求；cargo-ndk 免手工 linker 配置 |
| ADR-6 | 打包**不使用 Gradle**：aapt2 compile/link + d8 + zipalign + apksigner，由 xtask 串起来 | 本机无 Gradle 发行版、无管理员权限；流水线完全可控 |
| ADR-7 | 无障碍：Java 桩类 `<200 行`（d8 编译进 dex），事件文本转 `Vec<String>` 经 JNI 传 Rust | AccessibilityService 必须是 JVM 类（Manifest 按类名实例化） |
| ADR-8 | 金额一律 **i64 最小货币单位（分）**，时间一律 **i64 毫秒 UTC**，渲染时本地化 | 浮点记账不可接受 |
| ADR-16 | UI 层迁 **Flutter(Material 3) + flutter_rust_bridge**，Rust 后端零重写；构建走 Flutter Gradle wrapper（免管理员） | 用户拍板（2026-11-28，观感对齐 FlClash）；取代 ADR-1/6，见 docs/adr/ADR-0016 |

改动任何 ADR 需要在 `docs/adr/` 新增决策记录并更新本表，不允许静默偏离。

## 6. 进度看板

> **每次收工前必须更新本节。** 格式：日期 | 事项 | 状态。

- 2026-11-28 | 工作空间创建、参考资料快照（3076 文件） | ✅
- 2026-11-28 | 工具链：rustup android targets ×2 ✅，NDK r28.2 ✅，cargo-ndk 4.1.2 ✅ | ✅
- 2026-11-28 | 约束文件：AGENTS.md/GOALS.md/cargo 配置/25GB 清理脚本/hook | ✅
- 2026-11-28 | WP-00 workspace 骨架：fmt/clippy(-D)/test 全绿（7 tests） | ✅
- 2026-11-28 | 交叉编译验证：arm64+x86_64 .so 产出，16KB 页对齐 readelf 实测通过 | ✅
- 2026-11-28 | 调研报告 4 篇 + objectbox-schema.json（46 实体解码表） | ✅
- 2026-11-28 | 工作包 WP-01~04 详案 + 索引 | ✅
- 2026-11-28 | WP-01 存储层实现：v1 schema/迁移框架/12 repo/seed（默认分类 168 项移植 c3/h.java） | ✅（flash-coder）
- 2026-11-28 | **WP-01 验收通过**：验收方独立复跑 fmt/clippy(-D)/test 全绿（34 tests），抽查 0 f64 金额/unwrap 仅测试/余额 SQL 四向正确 | ✅
- 2026-11-28 | **M1 walking skeleton（WP-04）完成**：xtask 全流水线（ndk→aapt2→javac→d8→pack→zipalign→apksigner）出包 dist/xxjz-rs.apk；模拟器装机验证渲染/中文/触控/文本输入/软键盘全过；无障碍服务注册可见；ADR-0012/0013 落档，证据 docs/evidence/ | ✅
- 2026-11-28 | **WP-02 ObjectBox 导入器完成（flash-coder）**： heed（feature host-import）只读遍历默认 DBI + 自研 FlatBuffers 槽位解码（ADR-0011 实测：数据/关系 key 格式、槽=pid−1、字符串相对偏移、iconRes 是 int 等）；46 实体 → WP-01 20 表映射（ToMany 重建 rel1/rel5、金额掩码修复、FK 修复层、软删保留）；xtask import（副本复制校验→脱敏汇总→金额合计对账→抽检）。真实副本全量导入：2558 条源记录、明细 1791 全部导入、金额合计源/库一致（5,534,222 分）、抽检 10/10 一致；脱敏报告 docs/research/import-report-2026-11-28.md；ADR-0010/0011 落档；三件套全绿（95 tests） | ✅
- 2026-11-28 | **WP-02 验收通过（主导复验）**：workspace 三门独立复跑全绿（95 tests/0 fail）；亲自复跑 `xtask import` 副本→新库，输出与报告完全一致（1791 条、对账一致、抽检 10/10）；红线核查：原库零写入（文件级复制）、报告脱敏合规、host-import feature 不进 APK | ✅
- 2026-11-28 | **WP-03 核心完成（主导亲自实现）**：规则引擎 alipay/wechat 全入口规则 + utils/e 约 100 条分类映射表 + 公共设施（金额正则/指纹去重/自我保护/忽略页）+ 端到端引擎接线；61 tests 全绿。剩余：其它 App（云闪付/京东/淘宝/美团/抖音/拼多多/数币）深度解析体 → WP-03b | ✅
- 2026-11-28 | **WP-03b 其它 App 解析体完成（flash-coder）**：others.rs 移植 a4/f.java——入口规则 A~L/H/J/K/x/y/z（拼多多/数币/云闪付/美团系/京东系/抖音系前缀/淘宝天猫）+ 解析体 f.N/O/P/Q/M-case3/M-default/S（含 f.T 淘宝预存金额、f.u/v/w、q2.d.i 数字提取）；lib.rs parse() 接入 9 类包名分发（抖音系 com.ss.android.ugc.* 前缀匹配），ParseOutcome 增加 target_account_name。jadx 五处乱码段经 smali 只读核对（f.i 抖音噪声覆写/美团 P 尾部/京东支付金额「，共优惠¥」门控/云闪付详情分支序/数币 Q 分支序）；数币 Q 详情与美团支付页语义按 smali 常量序重建（报告中注明推断）。三门全绿（workspace clippy -D + test：autoparse 79 tests，全 workspace 通过） | ✅
- 2026-11-28 | **WP-03b 验收通过（主导复验）**：三门独立复跑（autoparse/core/storage）114 tests 全绿；抽查 others.rs（2912 行）结构完整：8 包名常量 + is_other_package 门 + classify→parse 两段式 + 全部解析体；测试覆盖核验：每 App ≥2 正 1 负（数币 4+1/抖音 6+1/京东 4+1/美团 5+1/拼多多 3+/淘宝天猫 4+/云闪付 5+1）+ 分发/门控/工具共 43 test；红线核查：smali 只读参考。偏差留档：a4/h 红包解析器→WP-03c；时间字段以调用方时间兜底（与 alipay/wechat 一致） | ✅
- 2026-11-28 | **WP-05 记一笔 UI 完成（flash-coder）**：ui/ 模块树（首页/记账页/临时列表/自绘导航栈）+ 自绘金额键盘（amount.rs 纯逻辑单测）+ 二级分类/账户/时间编辑/备注 + DetailRepo 入库(from=0)+余额重算；i18n.rs 中英文案表入 xxjz-core；OFL 中文字体打包 assets（ADR-0014）+ 安卓 insets/locale/时区 JNI；宿主预览 bin（host-preview feature）；ADR-0014 落档 | ✅
- 2026-11-28 | **WP-05 验收通过（主导复验）**：模拟器 e2e——New Entry→键盘输 88→Save→首页 Today/Month Expense 88.00；重启 App 后数据持久化，再记 88 → 累计 176.00；明细列表显示 `11-28 19:23 Expense 早餐 现金 -88.00`。验收中发现并修复两缺陷：① insets 启动时取样恒为 0（窗口未挂载）→ 改每帧经 AndroidApp 句柄刷新（ui/mod.rs + android_entry.rs），状态栏/导航条不再遮挡；② 金额键盘 4 行 Grid 嵌 bottom_up 布局后 3 行被推出屏幕（0-6 无法点按）→ 改 egui::Panel::bottom 停靠常驻（create.rs）。证据 docs/evidence/m3-e2e-*.png、m3-final-home.png | ✅
- 2026-11-28 | 编译废料管理：prune 脚本 dry-run 实测正常（当前 4.3GB / 25GB 上限）；发现 hook 配置错放在上级目录 → 已补至 `rust-rewrite/.zcode/config.json`（下会话生效），过渡期由主导在大型构建后手动执行 | ✅
- 2026-11-28 | WP-06/07 规格精化（基于 WP-05 落地现状）、WP-09 精化（ADR-0015 编号修正 + 两档验收）；WP-08/10 沿用既有规格 | ✅
- 2026-11-28 | **WP-06 明细列表（月视图）完成（flash-coder）**：list.rs 重写为月视图（‹ YYYY-MM › 月导航，账单月起算日 month_start 经 timeutil 换算窗口；月合计卡；按本地日分组 + 组头周几/日合计；行级编辑 + 两击确认软删）；CreatePage::prefill + editing_id 走 update + 旧/新账户余额并集重算（先读旧 detail 再改）；聚合在 Rust 内完成（list_by_range 整月 → DayGroup），无新增 SQL；i18n.rs 追加双语键（删除/确认删除/周一~周日/删除失败）；借贷/系统行不进编辑流防改坏语义。三门全绿（fmt/clippy -D/test：22 tests）；另补 host-preview feature 门（clippy+test 21 tests）——ui 模块被 cfg 门控，默认 target 不编译 UI，验证 UI 代码必须带 `--features host-preview` | ✅
- 2026-11-28 | **WP-06 验收通过（主导复验）**：三门独立复跑全绿（host-preview 27 tests）；模拟器 e2e 全链路——月视图渲染（周几 Sat 正确）→ 点行回填（88元/早餐/现金/原时间 19:29）→ 编辑 88→12.34 保存 → 列表与月合计 100.34 → 两击删除 -88.00 行 → 月合计 12.34 → 月导航 ‹ ›（2026-10 空态）。验收中发现并修复 1 缺陷：行内 right_to_left 子布局把游标推进到屏幕右缘，删除按钮被推出屏幕不可达 → list.rs 行布局重排（金额改左到右，按钮留行尾）。证据 docs/evidence/m6-list-month/m6-edited-list/m6-list-fixed/m6-deleted-list.png | ✅
- 2026-11-28 | **WP-07 账户/分类/账本管理 UI 完成（flash-coder）**：Screen 增 Accounts/Categories/Books + 首页三入口；accounts.rs（8 类账户列表/净值合计按 include_in_net 列累计/新建·编辑内嵌表单/信用卡额度字段/两击确认软删；编辑不改余额不重算，软删同原 App 语义）；categories.rs（支出·收入·转账·借贷·系统 5 Tab → 一级组点击展开二级/新建·改名/组级联软删/上移下移=整段 sort 重编号+二级 common_sort 同步）；books.rs（列表·点行切换当前账本（四元组更新+全页 reload）/新建后自动切换/编辑 month_start·改名/当前账本禁删；币种区=CurrencyRepo 列表+rate_x1000 手填，人民币基准不可改）；i18n.rs 追加 36 双语键（另加 Msg::EnterName）；布局全部左到右单行防 WP-06 right_to_left 缺陷复发；三门全绿（fmt/clippy -D/test：host-preview 36 tests；默认 target check 亦过） | ✅
- 2026-11-28 | **WP-09 无障碍接线完成（flash-coder）**：jni_bridge::nativeOnEvent 全链路（预检→parse→短连接 open(files_dir/ledger.db) 用完即关+锁冲突重试 1 次→from=AUTO 入库+余额重算→JNI 回调 notifyAdded）；新增 auto.rs 纯逻辑层（static Mutex<AutoState> 同页指纹去重 60s 窗口 + 近 60s from=AUTO ±200 分查库去重 + 草稿→Detail 映射：分类/账户按名解析，账户缺失兜底默认账户+备注「自动记账：请确认账户」，转账目标缺失跳过+通知）+ 14 tests（own_ui/忽略页引擎端到端/同页窗口内外/窗口去重/映射/端到端 store）；Java 桩 115 行（nativeOnEvent 去 static 改实例方法、notifyAdded 建 NotificationChannel API26+）；xxjz-autoparse 改无条件依赖（宿主单测需要）；三门全绿（fmt/clippy -D/test 130 tests）+ xtask dist 双 ABI 过；模拟器验收：服务启用绑定无崩溃、设置页/自家 UI 遍历 logcat 无 JNI 异常、明细零入库。偏差留档：① i18n 缺「该账单已添加」键且禁碰 i18n.rs → 通知文案暂以 auto.rs 常量承载；② autoparse 未导出 is_ignored_page → 忽略页拦截由引擎 parse() 内建（行为等价）；③ API 33+ 无 POST_NOTIFICATIONS 权限（manifest 禁改）通知静默不显不崩溃；④ 真机真实支付验收待用户配合 | ✅
- 2026-11-28 | **WP-08 统计图表完成（flash-coder）**：ui/charts.rs——月（账单月窗口，与明细列表同口径）/年（自然年）两档 + ‹ › 前后跳转；总览卡（支出/收入/转账）；支出分类占比 Top8+其它水平横条（Painter::rect_filled，条长=金额/最大值，右侧百分比文本）；按日（月视图）/按月（年视图）支出折线（Painter polyline，无第三方图表库）；聚合纯函数 4 个输入 &[Detail] 全整型（summary/by_group/by_day/by_month；list_by_range 区间全量 → Rust 聚合，禁改 storage；not_include 一票剔除、转账只进转出、借贷/系统不进，口径与 month_summary SQL 一致）；浮点仅渲染层条长/占比/坐标换算（allow float_arithmetic 注明，沿 env.rs 先例）；单测 6 个（空集/转账+not_include 剔除/分类降序+未分类桶/日·月桶位/Top8 截断/刻度文案）；nav.rs Screen 增 Charts + mod.rs 挂页（on_enter reload 模式 + 首页 manage_entries 图表入口，不碰 home.rs）+ i18n.rs 追加 7 双语键；三门全绿（fmt/clippy -D/test：host-preview core 6 + android 49+2 tests） | ✅
- 2026-11-28 | **WP-07/08/09 验收通过 + 联合 e2e（主导复验）**：三门独立复跑全绿（host-preview 57 tests）；模拟器三包联合装机走查——首页五入口齐活；Accounts（净值 -12.34 与明细一致/Edit/Delete）、Categories（5 Tab + 10 组全带 +/Edit/Up/Down/Delete）、Books（当前账本高亮 + CNY·Month starts on 1 + 禁删提示）、Charts（月年 Tab + ‹2026-11› + 餐饮 100.0% 横条 + 28 日尖峰折线，与数据吻合）；无障碍服务重装后重新启用绑定正常（Crashed services 空；注：install -r 会重置授权）。遗留迁移项：auto.rs 通知文案 4 常量 → i18n.rs（已列入 WP-10a 首项）。证据 docs/evidence/m7-*.png | ✅
- 2026-11-28 | **WP-10a 完整度批次第一波完成（flash-coder）**：① i18n 迁移——auto.rs 4 常量（通知标题/已添加/转账跳过/确认账户备注）迁入 i18n.rs 双语键，store_draft/map_draft 加 lang 参数（含 En 用例），jni_bridge 新 service_lang（服务回调线程 JNI 查 thiz.getResources().getConfiguration().locale.getLanguage()，失败兜底中文）；② 回收站——storage 四类 repo 加 list_deleted/restore/purge（明细恢复后重算关联账户余额；purge 物理 DELETE：账户/分类先置 NULL 引用明细，账本级联删全部子数据于事务内；单测 6 个），ui/recycle.rs 四 Tab（明细/账户/分类/账本，分类分一级/二级段），行级恢复 + 彻底删除两击确认（confirm 模式同 list.rs），首页 ♻ 入口；③ CSV——storage/csvio.rs 14 列对齐原 App import.csv 模板（reference 只读核对），导出 UTF-8 BOM + \r\n，导入 from=IMPORT(4)（币种列按名匹配 rate 换算、异常行整行跳过计数、入库后涉及账户余额重算），单测覆盖往返一致/BOM 表头/异常行跳过/外币报销/缺表头拒绝（StorageError 增 Io 变体；storage 加 log 依赖 → ADR-0015 落档）；④ 主题——UiEnv.dark + jni_bridge system_night_mode（uiMode 判 night，失败兜底浅色）+ ThemePref（跟随系统/浅色/深色）入口放账本页 + egui set_theme 仅变化时应用 + 安卓每帧刷新；i18n.rs 追加 14 双语键。三门全绿（fmt/clippy -D/test：host-preview 203 tests、默认 target 181 tests） | ✅
- 2026-11-28 | **WP-10b 完整度批次第二波完成（flash-coder）**：① 预算——ui/budgets.rs（Screen::Budgets + 首页入口）：budgets 表当月列表（行名=绑定对象名：总预算/一级/二级分类；budgets 表无名称列，行名不单独存），当期已花/剩余对比（list_by_range 整月 → 纯函数 spent_cents 聚合，口径同 charts.rs：not_include 剔除、只计支出、转账/借贷/系统不进），超支红字（仅提示不拦截）；新建/编辑=绑定档位+金额元文本（parse_yuan_cents → i64 分）；软删→回收站 Budgets Tab（预算组/预算两段按存在性区分 restore/purge；purge 组先 NULL budget_items.group_id，单测）；② 周期账单——ui/cycles.rs（Screen::Cycles：名称/金额/周期/下次执行/启用开关 + 新建/编辑/软删）；模板存 data_json 自有 JSON v1（CycleTemplate 名称/周期单位/分类/备注，手写 JSON 编解码+严格解析，对齐原 App「周期单位存 data 无独立列」语义）；导入历史行（原 App 混淆 JSON + amount_cents=0，WP-02 偏差）解析失败 → 补跑跳过 + UI 标注「导入历史，需重建」且禁编辑；到期判定 due(now,&Cycle) + advance_next 纯函数（reference 只读对齐原 CycleEntity g()/i()/l()：月/季/年推进日越界夹月末、end_mode 0 永不/1 到期日/2 按期数）；run_due_cycles 事务补跑（XxjzApp::new 启动 + reload_home 进首页各一次：from=CYCLE=3 → DetailRepo.insert → 推进 next_create_ms，同一 next_time 幂等不重生成——幂等不变量单测；MAX_CATCHUP 120 期/周期防历史大跨度无界）；AlarmManager/DateChanged 广播不做（WP 明示 P2，storage/ui 注释留档差异）；③ recycle.rs 加 Budgets/Cycles 两 Tab（purge 周期先 NULL details.cycle_id，已生成历史账单保留）。测试：storage budget 4 + cycle 6 + UI budgets 2 + cycles 4；四门全绿（fmt/clippy -D/test：host-preview 220 tests；xtask dist 双 ABI 出包） | ✅
- 2026-11-28 | **WP-10c 完整度批次第三波完成（flash-coder，M6 P1 收尾）**：① 借贷——记账页第 4 档 EntryKind::Loan（不扩 core BillKind：借贷方向由二级分类名决定非单一方向语义，且 autoparse kind_as_u8 三方向编码冻结）；分类缓存按 detail_type=3 加载「借贷」组（借入/借出/还款/收款），缺二级分类拦截（Msg::SelectCategory）；入库 detail_type=BORROW、金额恒正，余额方向复用 recalc_balance 分类名映射（借入/收款 +、借出/还款 −），列表行符号 list::borrow_sign 同口径（映射表注释+单测）；借贷行不进编辑流（editable_type 白名单不变）；不进收支/转三卡与图表（month_summary/charts 现口径已排除）；顶栏拆两行（4 档后单行放不下，Tab 行横滚 ScrollArea）；② 报销——bx_state 状态机 0无/1待/2已 循环切换（reimburse::next_bx_state 单测）；明细行「报销/已报销/取消报销」按钮仅支出行（ListRow.bx_state Option）；新 ui/reimburse.rs 页（detail.rs 新增 list_wait_reimburse 查询：仅支出+未删+bx_state=1；页含待报销合计+行级切换）；切换即 update 全量回写**不改余额**（余额 SQL 不含 bx_state）；首页 🧾 报销入口；is_reimburse 列（是否报销单）语义独立不动；③ 币种——记账页金额旁币种 chips（CurrencyRepo，默认当前账本币种、被删失效回落、切 Tab 不丢选择）；非基准币按 rate_x1000 换算基准币入库（create.rs 纯函数 to_base_cents/currency_amount_fields：i128 中间量防溢出、除法截断误差 <1 分注释、溢出报「金额超出上限」，单测覆盖恒等/换算/防御/溢出）；**基准币=人民币口径与 csvio 导入/汇率表全局一致**（账本币种仅决定 chips 默认选中，对人民币账本与 WP 字面无差异，偏差留档 WP-10c 报告）；编辑回填原币金额+选中该币种（保存按当前汇率重算，已删币种回落基准币）；明细行金额后原币小字 `($1.80)`（明细列表+报销页）；余额一律基准币；i18n 追加 5 双语键 + Msg::SelectCategory；四门全绿（fmt/clippy -D/test：host-preview 228 tests、默认 target 193 tests；xtask dist 双 ABI 出包）。图标库/桌面小组件 P2 不做（WP-10 清单标注） | ✅

## 7. 完成审计（2026-11-28，对照 /goal「按照约束完成整个项目的rust的移植」）

### 7.1 里程碑定级

| 里程碑 | 定级 | 依据 |
|---|---|---|
| M0 地基 | ✅ | workspace/约束文件/工具链全就位（看板 2026-11-28 前六行） |
| M1 walking skeleton | ✅ | xtask 全流水线出包；模拟器渲染/中文/触控/软键盘全过；无障碍服务注册可见 |
| M2 数据层 | ✅ | WP-01 schema+12 repo+种子；WP-02 真实副本全量导入 2558 源记录/1791 明细、金额合计源库一致、抽检 10/10；csvio 往返单测 |
| M3 核心记账 UI | ✅ | 记一笔（含键盘/分类/账户/时间）→ 明细月视图 → 编辑/软删 → 余额重算 → 首页汇总，全链路模拟器 e2e（88→176 持久化复验）；账户/分类/账本管理页 |
| M4 统计图表 | ✅ | 月/年总览 + 分类占比横条 + 趋势折线；聚合口径与 SQL 一致；模拟器与手工数据吻合 |
| M5 自动记账 | ✅（模拟器档） | 规则引擎 9 类 App 79 tests（合成页面文本即验收标的）；JNI 全链路接线；模拟器服务启用绑定、无关页零误入库；**真机真实支付两项验收留用户**（WP-09 §6） |
| M6 完整度 | ✅（P1 清单） | 预算✅ 周期账单✅ 回收站✅ 多账本✅(WP-07 切换) 主题✅ CSV✅ 借贷✅ 报销✅ 币种应用✅；桌面小组件/图标库按清单标 **P2 未做** |

### 7.2 约束遵守核查

- ADR-1~8 全程无静默偏离；新增 ADR-0009~0015 全部落档。
- 金额一律 i64 分、时间 i64 毫秒（唯一浮点在渲染层换算，均带 allow+注释）。
- 非测试代码禁 unwrap 全程执行；用户文案全部集中 i18n.rs 双语表（WP-10a 迁移后无散落）。
- reference/ 与 ../apk/ 只读红线全程遵守（smali/jadx 仅只读核对；data.mdb 只在副本上打开）。
- 编译废料上限 25GB：实测峰值 4.6GB，prune 脚本 dry-run 验证可用。

### 7.3 质量快照

- 测试：workspace 全量 **228 tests 全绿**（host-preview 档）/ 默认 target 193；fmt + clippy -D warnings 零违规。
- 构建：`cargo run -p xtask -- dist` 双 ABI（arm64-v8a + x86_64）出包 dist/xxjz-rs.apk，16KB 页对齐。
- 验收方法学：每包「独立复跑四门 + 代码抽查 + 模拟器 e2e」；验收中发现并修复缺陷 6 个（insets 每帧刷新、键盘停靠、right_to_left 布局裁切、mut 闭包安卓目标编译、edit_target 接线时序确认、状态栏触控拦截）。

### 7.4 留给用户的手测清单

1. **CJK 组合输入**（ADR-0013 唯一遗留）：真机中文输入法在备注框敲拼音候选——模拟器无 CJK IME 无法自动验证。
2. **真机自动记账实付**：小米真机开启无障碍 → 支付宝/微信各一笔真实支付 → 核对自动入库金额/分类/账户；MIUI 后台存活设置记录到验收文档（WP-09 §6）。
3. **通知权限**：API 33+ 首次启动需授权 POST_NOTIFICATIONS（当前 manifest 未声明，通知静默不崩）。
4. **设备端 CSV 导出入口**：csvio 模块与测试已就绪（PC 侧可对 ledger.db 直接导出），设备端文件分享（SAF）入口未做，如需可后续小包补齐。
- 2026-11-28 | 用户审阅截图定调 UI 粗糙 → 三方案调研（Flutter/Slint M3/egui 美化）→ 拍板 **方案 A：Flutter + FRB**；ADR-0016 落档（取代 ADR-1/6）；Flutter SDK 后台安装中；WP-11~15 拆包（M7 启动） | ⏳
- 2026-11-29 | **WP-11 Flutter 脚手架 + FRB 最小闭环完成（flash-coder）**：app/ 工程（flutter 3.50.1，org com.cxincx / xxjz_flutter，仅 android）+ crates/xxjz-bridge 挂 workspace（open_db 幂等种子 / home_summary 今日+账单月双窗 / list_recent / create_expense 四函数薄封装复用 storage 现有 repo，DTO 全 i64/String，借贷符号对齐 borrow_sign，6 单测）+ FRB **2.13.0** 三方锁版（codegen/rust/Dart）+ cdylib cargo-ndk 双 ABI 16KB 对齐（readelf 0x4000）入 jniLibs；main.dart Material 3 深浅色跟随系统 + 首页真实 ledger.db 数据（模拟器装机走查：日常账本 + 本月支出 12.34 + 明细「借入 +¥100.00 / 早餐 -¥12.34」——旧 App DB 经 root 复制迁移，**今日卡 0.00 为模拟器跨天如实口径**）；flutter analyze 0 issue、flutter test 3 过；旧四门全绿（host-preview 234 tests 含 bridge 6）+ xtask dist 出包；截图 docs/evidence/flutter-wp11-home-{light,dark}.png；偏差留档：① 任务书 API 面实列 4 函数（协调者说 5——第 5 项为 timeutil 时间约定，utc_offset_ms 并入 home_summary 入参、账单月窗口经 HomeSummary.month_start_ms/month_end_ms 回传 Dart）；② FRB 生成代码 crate 级豁免 float_arithmetic（编解码浮点通道，与金额无关）；③ Flutter 3.50 弃用 flutter/material.dart → 组件入口迁 material_ui 包 | ✅
- 2026-11-29 | **WP-12 Flutter 主界面组完成（首页/记一笔/明细）**：bridge 扩至 14 个 pub fn（新增 get_detail / update_detail / soft_delete_detail / list_groups / list_categories_by_group / list_accounts / day_groups + create_income/transfer/loan，15 单测）；Dart 侧 amount 状态机 + l10n 中英表 + 三个页面（首页汇总卡/入口行/最近明细、记一笔四档+自绘键盘+分类两级 chips+账户+备注、明细月导航+日分组+两击删除+点行进编辑）；release APK 装机 e2e 逐分核对：新建 88 → 今日/本月 100.34、编辑改 66 → 78.34、两击删除 → 12.34，日小计与分组同步；**验收中发现并修复真实缺陷：首页入口返回不刷新（删账后汇总仍显旧值）→ 改为 await pushNamed 后 reload**；flutter analyze 0 issue；截图 docs/evidence/flutter-wp12-{home,create,list}-light.png + {home,create}-dark.png；限制留档：时间行日期/时间选择器后置 WP-15 | ✅
- 2026-11-29 | **WP-13 Flutter 管理页组完成（账户/分类/账本/图表）**：bridge 扩至 36 个 pub fn（+22：账户 CRUD、分类树/增改/上下移/软删、账本 CRUD/切换、币种与汇率、chart_summary），+7 DTO，15 新单测，全部 `with_conn` 薄封装零新增 SQL；四页 483/451/455/420 行 + fl_chart 1.3.2（唯一新增 pub 依赖）；独立复跑 258 tests 全绿、analyze 0、双 ABI .so 符号校验；装机走查：新建储蓄卡 1000.00 → 净资产 84.50→**1084.50** 逐分吻合、分类 5 档展开 16 个二级、账本 CNY·月起算日 1·当前禁删、图表餐饮 100% 横条 + 折线第 29 日峰值 15.50 与明细一致；**验收中修复真实缺陷：新建账户 BottomSheet 在 IME 下不可滚动（金额键盘被裁、保存按钮被盖）→ 加 ConstrainedBox 限高使内容可滚**；流程缺口留档：xtask dist 只建旧 xxjz-android、不刷 Flutter jniLibs，建议补 dist-flutter 子命令 | ✅
- 2026-11-29 | **WP-14 Flutter 功能页组完成（回收站/预算/周期/报销/借贷/币种 + 无障碍接入）**：bridge 扩至 **55 个 pub fn**（回收站 list/restore/purge、预算 CRUD、周期 CRUD/启停/补跑、报销状态机、币种换算）；新增 auto.rs / auto_jni.rs（自动记账逻辑迁入 bridge）；四页 + 无障碍服务 Java 接线；独立复跑 **285 tests** 全绿、analyze 0、双 ABI 符号 + 16KB 对齐校验；装机走查：回收站 6 页签、预算 10.00 限额下超支 -5.50 红色、周期每日 2.00 幂等补跑（本月 15.50→17.50，重进不重复）；无障碍服务绑定 `dumpsys accessibility` 确认、遍历系统页零误入库；**验收中修复真实缺陷：周期模板只存分类不存组 → 生成明细 group_id 为空 → 编辑回填落到「餐饮/早餐」（孝敬 -2.00 被显示成餐饮）**，三层修复（bridge 按分类反查补组 + 组分类矛盾拒绝 / 周期页选分类即选组 / 编辑页按分类反查组）+ 新增回归测试 | ✅
- 2026-11-29 | **UI 复盘 → 原版拆解 → M8 重做启动**：用户判定「前端是毛坯房、操作逻辑差、功能有缺失」。真机（818ebed9 / Android 16 / 1080×2400@440dpi）逐页走查原版 4.0.8，采集 **53 个屏幕**（截图 + uiautomator 层级，存 build-cache/orig-ui/，已 gitignore），对齐 `reference/decoded/res/layout` 407 个 layout 与 jadx 源码。确认三处根因：① 信息架构自造（原版=底部 3 Tab+抽屉+FAB，我们=单首页+10 图标格）；② 视觉未按原版校准（无分类圆标/封面卡/日分组卡层次）；③ 推进方式「后端有什么配一个页」，从未拆解约 150 个功能页 → 标签/角色/商家/模板/草稿/搜索/设置/自动记账 UI 整块缺失。产出 `docs/ui-spec/`（应用地图 + 设计语言 + 首页/记一笔/明细搜索/账户报表/设置管理 五份规格 + 三列差距表 + screens.json）与 **ADR-0017**（UI 语言：原版信息架构 1:1 + 极简/苹果式分组/M3 Expressive（FlClash 路线）+ 设计系统先行 + 对照原版验收）| ⏳

## 8. M8：UI 重做（2026-11-29 起）

目标：按 `docs/ui-spec/` 把前端做成「结构同原版、观感更现代」的成品；后端与 bridge 保持不动，缺的能力按差距表逐步补。

| WP | 内容 | 依赖 | 优先级 |
|---|---|---|---|
| WP-16 | 设计系统：`app/lib/src/design/`（tokens/theme/components），深浅两套 + 组件目录页 | ADR-0017 | P0 |
| WP-17 | 外壳 + 首页 1:1（三 Tab/抽屉/FAB/封面卡/今日卡/流水/预算卡/快捷入口） | WP-16 | P0 |
| WP-18 | 记一笔重做（四档 + 分类/账户选择器 + 备注弹层 + 计算器 + 属性 chips） | WP-16/17 | P0 |
| WP-19 | 明细列表（日分组/行标记/批量）+ 明细编辑联动 | WP-17/18 | P0 |
| WP-20 | 账户 Tab（净资产卡/分组/眼睛）+ 报表 Tab（6 维环形 + 逐月折线） | WP-16 | P0 |
| WP-21 | 设置 8 页 + 账本/分类管理 + 预算详情/转移 + 周期 + 报销 + 回收站 | WP-16 | P0/P1 |
| WP-22 | bridge 补齐：标签/角色/商家/备注历史/configs/搜索 SQL | — | P1 |
| WP-23a | 自动记账：开关门控 + 设置页 + 应用开关 + 已保存明细 | WP-09/21 | P0 |
| WP-23a2 | 自动记账悬浮窗（原生 overlay）+ 草稿确认流 | WP-23a / ADR-0020 | P0 |
| WP-23b | 本地备份/恢复 + 自动备份 + CSV 导入导出（设备端 SAF） | WP-23a | P1 |
| WP-23c | 阿里云盘备份（PKCE oob + openFile API，Dart dart:io） | WP-23b | P1 |
| WP-24 | P2：小组件/URL Scheme/应用锁/通知提醒/日历视图/图片/分期 | — | P2 |

验收：每页「浅色 + 深色 + 交互后」三张截图，与 `build-cache/orig-ui/` 原版并排对照；数字核对到分。
- 2026-11-29 | **WP-16 设计系统完成（M8 第一包）**：`app/lib/src/design/` 17 文件 3167 行（tokens 365 / theme 338 / 14 组件 1924 / 陈列页 569）；实测校准 token（卡片 r16、chip 32dp、FAB 56dp、导航 56dp、行高 56dp），浅色 elevation1 / 深色零阴影靠 surface 分层，连续圆角用 3.50 `RoundedSuperellipseBorder`；主题已接入 MaterialApp（替换内联 ThemeData）；`initialRoute` 增 `XXJZ_START_ROUTE` 便于证据采集；analyze 0 issue、装机深浅截图 `docs/evidence/design-gallery-{light,dark}.png`；**验收中修复 `_Mark` 标记撑满整行缺陷**（Container.alignment 在 Wrap 中吃满宽度 → 改 Row(min)）；事故留档：与 WP-22 并行时 codegen 已更新而 jniLibs 未更新 → FRB content hash 不匹配卡闪屏（AGENTS §2 已记） | ✅
- 2026-11-29 | **WP-22 bridge 补齐完成**：+21 个 pub fn（标签 7 / 角色 6 / 商家 4 / configs 2 / 备注历史 1 / 搜索 1）、`DetailDto` +10 字段、新 DTO 6 个、新增 storage `search.rs`（431 行，SQL 全参数化 + LIKE 转义 + 金额表达式）；294 tests 独立复跑全绿、fmt/clippy 零告警；codegen 与 jniLibs 成对更新，content hash 双边 `-1013905642` 一致、双 ABI `p_align=0x4000`、release APK 装机启动无 content hash/FATAL；留档限制：tags.color / shops.address / details.preferential|fee|address 无列只接收不落库，待 schema v2 + ADR；FRB 不导出 pub const 到 Dart；DetailDto 存在 N+1（50 条上限内可接受） | ✅
- 2026-11-29 | **WP-17 外壳 + 首页 1:1 完成（M8 第二包）**：`shell/app_shell.dart` 616 行（320dp 抽屉 9 项含分组与回收站徽标、三种顶栏、IndexedStack 三 Tab 保活、56dp FAB）+ 首页重写 787 行（封面卡/条件提示/今日/日分组流水/预算卡/快捷入口）；资金口径不变（i64 分）；装机对照原版 `02-home-empty`/`52-home-dark`/`03-drawer`/`23-tab-account`/`24-tab-chart`；**验收中修复 3 处真实缺陷**：① 今天同时渲染今日卡与日分组卡（重复 11-29 日期头）→ `_hasTodayGroup` 去重；② FAB 带两行文字变高压住流水 → 改回 56dp 图标型；③ 账户 Tab 顶栏仍是账本名+搜索/备份 → 改「账户▾+⊕+◔」并移除页内重复新建按钮；已知限制：账户/报表内容仍旧实现（WP-20）、封面「.00」分字号（WP-16 补件） | ✅
- 2026-11-29 | **WP-18 记一笔重做完成（M8 第三包）**：`create_page.dart` 1502 行 + `pages/create/` 7 子文件 1364 行（四档页签/分类行+4×3 常用格/账户行四套/备注弹层/两行 chips/自绘键盘/计算器 2×2/编辑回填）；装机逐项实点而非看截图：四档独立金额与分类（支出 6 → 转账 0.00 → 回支出仍 6.00）、借贷档「未选择 → 现金」+ 还款日 chip、88→66 编辑后首页 `-89.50` 与日小计同步、DB `amount_cents=6600 group_id=2 category_id=17 deleted=0`（原地 UPDATE 不产生回收站条目）、计算器 `2×3=6.00`、深浅两套；**验收中修复 6 处真实缺陷**：① 计算器按键 `FilledButton.tonal` 满盘主色 → 中性键，主色只留 `=`/填入；② `theme._buttonStyle` 用 `WidgetStatePropertyAll` 写死底色导致全局禁用态无降级 → `resolveWith` + 新增 `alphaDisabledContainer`；③ 保存键禁用仍满块主色 → 中性底；④ 顶栏 ♡ 指代模板语义错 → 文字「模板」；⑤ 四档金额/分类串值 → 每档独立 `AmountInput` + 分类记忆；⑥ 借贷默认「自己」而非「未选择」→ 借贷不预选成员（保存校验真正生效）；有意偏差：转账目标默认取另一账户（原版默认同为现金，同账户转账非法）；已知限制：模板/优惠/手续费/还款日仅本地占位待 schema v2 | ✅
- 2026-11-29 | **M8 第四~六包（WP-19/20/21）完成**：明细列表+搜索 2445 行（日分组/排序/长按批量/软删两段确认/300ms 防抖搜索/高级筛选八择项行）、账户+报表 1893 行（分组卡/净资产/眼睛、环形+12 桶折线+收入卡）、设置与管理 5.4k 行（8 入口逐字对齐原版、账本/分类/预算/周期/报销/回收站重做、主题设置 10 项）；**设置不再有假开关**：收支配色（`AmountPalette` ThemeExtension→全应用换色）、字体大小（MaterialApp.builder textScaler，键盘与金额大字显式 noScaling）、明细样式（卡片/紧凑同一行组件）、导航顺序/底部导航（按逻辑 Tab 换算，不串页）均已接线，动态主题/金额字体/隐藏系统明细/自定义首页明示「暂未接入」；**验收中修 2 个真实缺陷**：① `SearchRepo::search` 漏 `d.deleted = 0` → 搜索把回收站行一起返回（「>50」曾 4 笔 320.00，实为 2 笔 166.00），修 SQL + 回归测试 `soft_deleted_rows_are_excluded`（295 tests）；② 报表排行重复渲染（图例 + 排行榜各列一遍）→ 合并为图例带占比整行可点；**证据链纠错**：`21-more-details`/`20-tab-chart` 实为第三方应用隐私弹窗、`25-more-details` 实为预算详情，采集脚本加前台包名校验（不匹配产出 `*.INVALID`），明细列表与图表空态以上无有效原版采集已标注；新增 `scripts/ui_probe.py` 按 uiautomator bounds 定位点按（不再靠看图猜坐标） | ✅
- 2026-11-29 | **WP-23 拆包规划（自动记账 UI / 备份 / 阿里云盘）**：WP-23a（配置门控+设置页+已保存明细）/ WP-23b（本地快照备份+自动备份+CSV 设备端 SAF）/ WP-23c（阿里云盘 PKCE oob 授权+openFile 上传/下载）三包落盘，ADR-0019（备份格式、目录、SAF 通道、Dart 侧 HTTP、凭据存储、自动备份时机、INTERNET 权限）；调研确认原版即阿里云盘开放平台客户端（`redirect_uri=oob` + PKCE S256、scope=user:base,file:all:read,file:all:write、`/adrive/v1.0/openFile/*`），移植有据可依 | ⏳
- 2026-11-29 | **WP-23a 自动记账设置页完成（主导实现）**：Rust 侧配置门控（总开关/应用开关 10 项/默认账本/默认账户/通知，`configs` 键）、`DetailRepo::list_by_source/count_by_source_range`、bridge `auto_settings/set_auto_settings/auto_apps/set_auto_app_enabled/list_auto_details`（含今日/本月/累计统计）；`auto.rs` 新增 9 个单测（开关关闭/应用禁用不落库、通知关闭空文案、默认账户覆盖、包名前缀族映射）；Flutter 自动记账页（总开关+无障碍状态+统计+10 应用开关+目标账本/默认账户/通知+已保存明细）；平台通道（无障碍设置跳转/状态、浏览器、SAF 选文件/另存）；`INTERNET` 权限。三门全绿（bridge 70 tests） | ✅
- 2026-11-29 | **WP-23a2 悬浮窗 + 草稿确认流（主导实现）**：按用户拍板（原生悬浮窗 + 默认进草稿）——草稿存 `configs` KV（`auto_draft:<id>`，10 段编码）、`store_once` 草稿模式返回 `Drafted`、`confirm_draft_on`（分类按 id/名称回查、账户/转账校验、余额重算、通知）、`panel_json`（账本/金额/四档分类/账户/文案）；Java 服务新增 `showPanel`/`showPanelForDraft`/JNI 三方法；新增 `AutoPanel.kt`（TYPE_ACCESSIBILITY_OVERLAY 原生面板：金额/三档/分类 12 格/账户/转账目标/备注/取消·草稿·保存）；bridge `auto_drafts/auto_confirm_draft/auto_discard_draft/auto_preview_panel`；Flutter 草稿箱+落库策略开关+预览按钮；ADR-0020 落档。Rust 单测 + Android clippy 全绿 | ✅
- 2026-11-29 | **WP-23b 本地备份/恢复 + CSV 导出导入（主导实现）**：`xxjz-storage/src/backup.rs`（VACUUM INTO 快照 + JSON 清单、列表/校验/安全副本/目录穿越防护/删除，3 单测）；`csvio` 增区间导出（`export_book_range_to_path`，1 单测）；bridge `create_backup/list_backups/restore_backup/delete_backup/export_csv/import_csv`（恢复：安全副本→释放连接→覆盖→重开迁移）；Flutter 备份页（目录/立即备份/自动备份频率与保留份数/列表恢复·另存·删除）+ 导入导出页（本月/今年/全部 CSV + SAF + 导入报告）+ AppShell 启动/回前台自动备份 | ✅
- 2026-11-29 | **WP-23c 阿里云盘备份（主导实现）**：Dart `cloud/alipan.dart`（oob+PKCE S256 原创 SHA-256、token 交换/刷新轮换、getDriveInfo、目录 get_by_path/create、create→PUT→complete 上传、list/download/delete/prune，configs 存凭据，ADR-0019 D4/D5）；云盘页（client_id/secret、授权页+粘贴授权码、上传/自动上传/保留份数/云端列表/下载恢复/断开）；备份成功后自动上传挂接。`flutter analyze` 0 issue；**云盘真实链路待用户 client_id 实测** | ✅（待实测）
- 2026-11-29 | **WP-23b 装机验收 + 三处修正**：模拟器实测「立即备份」生成 `xxjz-20261129-135708.db`（188 KB，5 笔未删明细）+ JSON 清单；插入一笔测试明细后「恢复」→ 生成 `xxjz-before-restore-*.db` 安全副本、覆盖主库并回退到 5 笔（`已恢复，数据已刷新`）；CSV「全部」导出 6 笔 → SAF 存到 Download（14 列 + BOM，金额/时间/账户/分类逐列核对）；再导入同一文件新增 6 行（`from_src=4`）。**验收中修复 3 处**：① 安卓侧 `VACUUM INTO` 直写外置存储改为先写库目录临时文件再 `fs::copy`（附 `file_db_snapshot_copies_from_scratch` 单测，规避 FUSE/锁差异）；② 借贷行无「账户2」时导入被整行跳过（库内 `target_account_id` 可为空）→ 仅转账强制对方账户（附 `import_borrow_without_target_account` 单测）；③ 恢复旧快照后「上次备份」回落为「从未备份」→ 无 `backup_last_ms` 时取列表最新 `createdMs`；另统一 `errorText()` 展示 bridge 错误消息（原先显示 `Instance of 'BridgeError'`）。备份目录名 `小星记账备份`；`flutter analyze` 0 issue、`cargo test --workspace` 全绿；截图 `docs/evidence/wp23-backup-local.png`、`wp23-csv-export.png` | ✅ |
- 2026-11-29 | **WP-23a2 悬浮窗装机验收**：无障碍服务开启后「预览悬浮窗」弹出原生面板（`panel data len=6438`，header 账本名/金额 5.85/支出·收入·转账/12 个分类 chip/账户/备注/取消·存入草稿·保存）；实点验证三条路径——选「早餐」后保存 → `details` 新增 `detail_type=0 amount_cents=585 category_id=1 account_id=1 from_src=2 remark=自动记账悬浮窗预览` 且草稿键删除；取消 → 草稿删除、明细不变；存入草稿 → 草稿保留、面板关闭。**验收中修复 2 处**：① body 曾因 `ScrollView` 在固定高度容器内 `weight` 失效而空白 → 直接以屏高 55% 挂载并在布局后按内容收缩；② 面板内「金额无效/保存失败/已存入草稿」Toast 文案移入 `i18n.rs`（`panel_json` 下发 labels，Kotlin 不再硬编码中文）；面板最终形态见 `docs/evidence/wp23-auto-overlay.png`，云盘页 `wp23-cloud-page.png` | ✅ |
- 2026-11-29 | **WP-23c 授权流程修正（按用户反馈：不能要求用户复制授权码）**：对齐原版 `BackupLoginActivity/YPAuthActivity`——① 先 `GET /oauth/authorize`（client_id/bundle_id/scope/redirect_uri=oob/PKCE/source）取响应 `redirectUri`；② 已装阿里云盘 App（`com.alicloud.databox`）直接 `smartdrive://` 一键授权，未装则改写 `applink` 地址并 `&source=app_link&deep_link=true` 走浏览器网页登录；③ 授权完成由 `ypauth<client_id>://` 拉起新增的 `AlipanAuthActivity`，经 MethodChannel `alipanAuthCode` 自动回传 `code` 换 token（进程被杀则 SharedPreferences 落地、下次进入云盘页补换）。manifest scheme 由 `android/local.properties` 的 `alipan.auth.scheme`（`manifestPlaceholders`）注入，换 client_id 不改代码；云盘页移除「粘贴授权码」弹窗，改为「连接阿里云盘」+ 等待授权提示/超时文案（i18n）。`flutter analyze` 0 issue；深链与落库链路待用户 client_id 实测 | ✅（待实测） |
- 2026-11-29 | **无障碍服务 ANR 修复（云盘授权联调时发现）**：`XxjzAccessibilityService` 原先对所有应用事件递归整棵无障碍树（深度 40/200 文本）并回调 Rust，在本应用 Flutter 页面输入时阻塞主线程 >5s，系统判 ANR 杀进程（`/data/anr` 栈确认）。按 ADR-0021 修复：① 本应用/输入法/systemui 直接忽略；② 新增 JNI `nativeIsWatchedPackage`（复用 Rust `AUTO_APPS`）只遍历支付/购物应用；③ 仅处理 WINDOW_STATE_CHANGED / WINDOW_CONTENT_CHANGED，内容变化同包 300ms 节流（状态变化不节流，避免漏识别）；④ 遍历上限 80 条/12 层；Java 桩压回 198 行（≤200，AGENTS §7）。Rust fmt/clippy/test + Android clippy 全绿；装机复查：无障碍开启时云盘页输入 client_id 不再 ANR（`/data/anr` 无新文件），授权接口实测可达（假 client_id 返回 `app not exists (AppNotExists)` 并原样提示） | ✅ |
- 2026-11-29 | **WP-23c 授权落地方式按用户实际应用类型调整（应用内 WebView）**：用户开放平台应用为 Web 类型、未绑定移动端 bundleId/签名——实测 `GET oauth/authorize` 带 `bundle_id` 返回 `invalid bundleId`，去掉后 `redirect_uri=oob` 返回 302 到 `www.alipan.com/o/oauth/authorize`（网页登录）。据此把 `AlipanAuthActivity` 改为**应用内 WebView 授权页**：`shouldOverrideUrlLoading` 捕获跳转 URL 的 `?code=`，并仅当结果页出现「授权码」文案时用 JS 从正文/输入框兜底提取，自动回传换 token（`client_secret` 随 token/refresh 发送）；不再走外部浏览器 + 复制码，`ypauth<client_id>` 深链保留给将来的移动应用注册。`flutter analyze` 0 issue；网页授权页渲染与登录后回传待用户实测 | ⏳ |
- 2026-11-30 | **品牌改名 R星记账 / Rstar（ADR-0022）**：按用户要求与原版「小星记账」区分——显示名中文 `R星记账`、英文 `Rstar`（strings.xml + values-en + l10n）；Android `applicationId/namespace` → `com.cxincx.rstar_flutter`，无障碍服务 → `com.cxincx.rstar.RstarAccessibilityService`（JNI 符号与 Java 包同步），原生库 → `librstar_bridge.so`（FRB stem `rstar_bridge`）；Rust crate → `rstar-core/storage/autoparse/bridge/android`，Dart 包 → `rstar_flutter`，MethodChannel → `com.cxincx.rstar_flutter/platform`。新数据隔离：备份前缀 `rstar-`、本地/云端目录 `R星记账备份`、CSV 默认名 `R星记账-*.csv`、安全副本 `rstar-before-restore-*`。历史兼容（只读）：列表识别旧前缀 `xxjz-*.db`、备份页并入旧目录 `小星记账备份`、云盘并入旧目录（file_id 去重）、自动记账自家通知同时识别 `R星记账/Rstar/小星记账`；schema 与 CSV 列不变。旧包数据不自动迁移（用备份/CSV 恢复）。验证：`cargo test --workspace` 279 全绿、`flutter analyze` 0、FRB codegen 重生成、双 ABI `.so` 重编 `p_align=0x4000` 且 JNI 符号为 `Java_com_cxincx_rstar_*` | ✅ |
- 2026-11-30 | **阿里云盘真实链路打通 + 悬浮窗分类「更多」（R星记账）**：① 授权：应用内 WebView 打开 `oauth/authorize?redirect_uri=oob`，用户登录/允许后自动捕获 `openapi.alipan.com/oauth/authorize/callback?code=...`（32 位）并关页回传；② 换 token：内置凭据为 **Web/机密客户端**，改用 `client_secret` 标准授权码流程（不带 PKCE）后成功——此前带 PKCE 被服务端以 `invalid s256 code_verifier (InvalidCode)` 拒绝（ADR-0023）；③ 真机链路逐项修复：`getDriveInfo` 必须 POST（GET 报 HttpRequestMethodNotSupported）、文件 create 的 `check_name_mode` 只认 ignore/auto_rename/refuse/check_name_and_hash（overwrite 报 InvalidParameter）、OSS 预签名 PUT **不能带 Content-Type**（带则 403）；④ 实测：上传 `rstar-20261130-*.db`（188.0 KB）出现在「R星记账备份」云端目录 → 「从云端恢复」下载→生成 `rstar-before-restore-*` 安全副本→覆盖并重开，`pragma integrity_check=ok`；旧目录「小星记账备份」存在时只读并入（仅 .db，实测原版遗留文件被过滤）；⑤ 悬浮窗新增「更多」全部分类弹层（搜索框实时过滤、按一级组分区、选中即回填并记入常用），常用 12 个 chips 按最近使用排序并替换（SharedPreferences `auto_panel/common_<kind>`，ADR-0024）；实测输入 `zzz` 列表清空、选中分类后 chips 重排且回填标题；⑥ 凭据全部内置、云盘页零输入框（ADR-0023）。证据：`docs/evidence/rstar-overlay-more.png`、`rstar-overlay-all-categories.png`、`rstar-cloud-connected.png`、`rstar-cloud-uploaded.png` | ✅ |
