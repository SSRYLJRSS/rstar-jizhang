# 项目史（CHANGELOG）

> 从旧 GOALS.md 归档的完整开发记录（2026-11-28 起）。
> **这里只追加，不删除**；新的里程碑/修复不必写进来，日常变更走 git 历史。
> 当前文档导航见 `docs/README.md`，维护规则见 `AGENTS.md`。

## 开发进度记录（2026-11-28 ~ 11-30）

> 格式：日期 | 事项 | 状态。仅存档，不再维护。

- 2026-11-28 | 工作空间创建、参考资料快照（3076 文件） | ✅
- 2026-11-28 | 工具链：rustup android targets ×2 ✅，NDK r28.2 ✅，cargo-ndk 4.1.2 ✅ | ✅
- 2026-11-28 | 约束文件：AGENTS.md/GOALS.md/cargo 配置/25GB 清理脚本/hook | ✅
- 2026-11-28 | WP-00 workspace 骨架：fmt/clippy(-D)/test 全绿（7 tests） | ✅
- 2026-11-28 | 交叉编译验证：arm64+x86_64 .so 产出，16KB 页对齐 readelf 实测通过 | ✅
- 2026-11-28 | 调研报告 4 篇 + objectbox-schema.json（46 实体解码表） | ✅
- 2026-11-28 | 工作包 WP-01~04 详案 + 索引 | ✅
- 2026-11-28 | WP-01 存储层实现：v1 schema/迁移框架/12 repo/seed（默认分类 168 项移植 c3/h.java） | ✅（flash-coder）
- 2026-11-28 | **WP-01 验收通过**：验收方独立复跑 fmt/clippy(-D)/test 全绿（34 tests），抽查 0 f64 金额/unwrap 仅测试/余额 SQL 四向正确 | ✅
- 2026-11-28 | **M1 walking skeleton（WP-04）完成**：xtask 全流水线（ndk→aapt2→javac→d8→pack→zipalign→apksigner）出包 dist/xxjz-rs.apk；模拟器装机验证渲染/中文/触控/文本输入/软键盘全过；无障碍服务注册可见；ADR-0012/0013 落档，过程证据已清理 | ✅
- 2026-11-28 | **WP-02 ObjectBox 导入器完成（flash-coder）**： heed（feature host-import）只读遍历默认 DBI + 自研 FlatBuffers 槽位解码（ADR-0011 实测：数据/关系 key 格式、槽=pid−1、字符串相对偏移、iconRes 是 int 等）；46 实体 → WP-01 20 表映射（ToMany 重建 rel1/rel5、金额掩码修复、FK 修复层、软删保留）；xtask import（副本复制校验→脱敏汇总→金额合计对账→抽检）。副本全量导入：全量明细导入、金额合计源/库一致、抽检 10/10 一致；ADR-0010/0011 落档；三件套全绿（95 tests） | ✅
- 2026-11-28 | **WP-02 验收通过（主导复验）**：workspace 三门独立复跑全绿（95 tests/0 fail）；亲自复跑 `xtask import` 副本→新库，输出与报告完全一致（对账一致、抽检 10/10）；红线核查：原库零写入（文件级复制）、报告脱敏合规、host-import feature 不进 APK | ✅
- 2026-11-28 | **WP-03 核心完成（主导亲自实现）**：规则引擎 alipay/wechat 全入口规则 + utils/e 约 100 条分类映射表 + 公共设施（金额正则/指纹去重/自我保护/忽略页）+ 端到端引擎接线；61 tests 全绿。剩余：其它 App（云闪付/京东/淘宝/美团/抖音/拼多多/数币）深度解析体 → WP-03b | ✅
- 2026-11-28 | **WP-03b 其它 App 解析体完成（flash-coder）**：others.rs 移植 a4/f.java——入口规则 A~L/H/J/K/x/y/z（拼多多/数币/云闪付/美团系/京东系/抖音系前缀/淘宝天猫）+ 解析体 f.N/O/P/Q/M-case3/M-default/S（含 f.T 淘宝预存金额、f.u/v/w、q2.d.i 数字提取）；lib.rs parse() 接入 9 类包名分发（抖音系 com.ss.android.ugc.* 前缀匹配），ParseOutcome 增加 target_account_name。反编译产物五处乱码段只读核对（f.i 抖音噪声覆写/美团 P 尾部/京东支付金额「，共优惠¥」门控/云闪付详情分支序/数币 Q 分支序）；数币 Q 详情与美团支付页语义按反编译产物常量序重建（报告中注明推断）。三门全绿（workspace clippy -D + test：autoparse 79 tests，全 workspace 通过） | ✅
- 2026-11-28 | **WP-03b 验收通过（主导复验）**：三门独立复跑（autoparse/core/storage）114 tests 全绿；抽查 others.rs（2912 行）结构完整：8 包名常量 + is_other_package 门 + classify→parse 两段式 + 全部解析体；测试覆盖核验：每 App ≥2 正 1 负（数币 4+1/抖音 6+1/京东 4+1/美团 5+1/拼多多 3+/淘宝天猫 4+/云闪付 5+1）+ 分发/门控/工具共 43 test；红线核查：反编译产物只读参考。偏差留档：a4/h 红包解析器→WP-03c；时间字段以调用方时间兜底（与 alipay/wechat 一致） | ✅
- 2026-11-28 | **WP-05 记一笔 UI 完成（flash-coder）**：ui/ 模块树（首页/记账页/临时列表/自绘导航栈）+ 自绘金额键盘（amount.rs 纯逻辑单测）+ 二级分类/账户/时间编辑/备注 + DetailRepo 入库(from=0)+余额重算；i18n.rs 中英文案表入 xxjz-core；OFL 中文字体打包 assets（ADR-0014）+ 安卓 insets/locale/时区 JNI；宿主预览 bin（host-preview feature）；ADR-0014 落档 | ✅
- 2026-11-28 | **WP-05 验收通过（主导复验）**：模拟器 e2e——New Entry→键盘输 88→Save→首页 Today/Month Expense 88.00；重启 App 后数据持久化，再记 88 → 累计 176.00；明细列表显示 `11-28 19:23 Expense 早餐 现金 -88.00`。验收中发现并修复两缺陷：① insets 启动时取样恒为 0（窗口未挂载）→ 改每帧经 AndroidApp 句柄刷新（ui/mod.rs + android_entry.rs），状态栏/导航条不再遮挡；② 金额键盘 4 行 Grid 嵌 bottom_up 布局后 3 行被推出屏幕（0-6 无法点按）→ 改 egui::Panel::bottom 停靠常驻（create.rs）。过程证据已清理 | ✅
- 2026-11-28 | 编译废料管理：prune 脚本 dry-run 实测正常（当前 4.3GB / 25GB 上限）；发现 hook 配置错放在上级目录 → 已补至 `rust-rewrite/.zcode/config.json`（下会话生效），过渡期由主导在大型构建后手动执行 | ✅
- 2026-11-28 | WP-06/07 规格精化（基于 WP-05 落地现状）、WP-09 精化（ADR-0015 编号修正 + 两档验收）；WP-08/10 沿用既有规格 | ✅
- 2026-11-28 | **WP-06 明细列表（月视图）完成（flash-coder）**：list.rs 重写为月视图（‹ YYYY-MM › 月导航，账单月起算日 month_start 经 timeutil 换算窗口；月合计卡；按本地日分组 + 组头周几/日合计；行级编辑 + 两击确认软删）；CreatePage::prefill + editing_id 走 update + 旧/新账户余额并集重算（先读旧 detail 再改）；聚合在 Rust 内完成（list_by_range 整月 → DayGroup），无新增 SQL；i18n.rs 追加双语键（删除/确认删除/周一~周日/删除失败）；借贷/系统行不进编辑流防改坏语义。三门全绿（fmt/clippy -D/test：22 tests）；另补 host-preview feature 门（clippy+test 21 tests）——ui 模块被 cfg 门控，默认 target 不编译 UI，验证 UI 代码必须带 `--features host-preview` | ✅
- 2026-11-28 | **WP-06 验收通过（主导复验）**：三门独立复跑全绿（host-preview 27 tests）；模拟器 e2e 全链路——月视图渲染（周几 Sat 正确）→ 点行回填（88元/早餐/现金/原时间 19:29）→ 编辑 88→12.34 保存 → 列表与月合计 100.34 → 两击删除 -88.00 行 → 月合计 12.34 → 月导航 ‹ ›（2026-10 空态）。验收中发现并修复 1 缺陷：行内 right_to_left 子布局把游标推进到屏幕右缘，删除按钮被推出屏幕不可达 → list.rs 行布局重排（金额改左到右，按钮留行尾）。过程证据已清理 | ✅
- 2026-11-28 | **WP-07 账户/分类/账本管理 UI 完成（flash-coder）**：Screen 增 Accounts/Categories/Books + 首页三入口；accounts.rs（8 类账户列表/净值合计按 include_in_net 列累计/新建·编辑内嵌表单/信用卡额度字段/两击确认软删；编辑不改余额不重算，软删同原 App 语义）；categories.rs（支出·收入·转账·借贷·系统 5 Tab → 一级组点击展开二级/新建·改名/组级联软删/上移下移=整段 sort 重编号+二级 common_sort 同步）；books.rs（列表·点行切换当前账本（四元组更新+全页 reload）/新建后自动切换/编辑 month_start·改名/当前账本禁删；币种区=CurrencyRepo 列表+rate_x1000 手填，人民币基准不可改）；i18n.rs 追加 36 双语键（另加 Msg::EnterName）；布局全部左到右单行防 WP-06 right_to_left 缺陷复发；三门全绿（fmt/clippy -D/test：host-preview 36 tests；默认 target check 亦过） | ✅
- 2026-11-28 | **WP-09 无障碍接线完成（flash-coder）**：jni_bridge::nativeOnEvent 全链路（预检→parse→短连接 open(files_dir/ledger.db) 用完即关+锁冲突重试 1 次→from=AUTO 入库+余额重算→JNI 回调 notifyAdded）；新增 auto.rs 纯逻辑层（static Mutex<AutoState> 同页指纹去重 60s 窗口 + 近 60s from=AUTO ±200 分查库去重 + 草稿→Detail 映射：分类/账户按名解析，账户缺失兜底默认账户+备注「自动记账：请确认账户」，转账目标缺失跳过+通知）+ 14 tests（own_ui/忽略页引擎端到端/同页窗口内外/窗口去重/映射/端到端 store）；Java 桩 115 行（nativeOnEvent 去 static 改实例方法、notifyAdded 建 NotificationChannel API26+）；xxjz-autoparse 改无条件依赖（宿主单测需要）；三门全绿（fmt/clippy -D/test 130 tests）+ xtask dist 双 ABI 过；模拟器验收：服务启用绑定无崩溃、设置页/自家 UI 遍历 logcat 无 JNI 异常、明细零入库。偏差留档：① i18n 缺「该账单已添加」键且禁碰 i18n.rs → 通知文案暂以 auto.rs 常量承载；② autoparse 未导出 is_ignored_page → 忽略页拦截由引擎 parse() 内建（行为等价）；③ API 33+ 无 POST_NOTIFICATIONS 权限（manifest 禁改）通知静默不显不崩溃；④ 真机真实支付验收待用户配合 | ✅
- 2026-11-28 | **WP-08 统计图表完成（flash-coder）**：ui/charts.rs——月（账单月窗口，与明细列表同口径）/年（自然年）两档 + ‹ › 前后跳转；总览卡（支出/收入/转账）；支出分类占比 Top8+其它水平横条（Painter::rect_filled，条长=金额/最大值，右侧百分比文本）；按日（月视图）/按月（年视图）支出折线（Painter polyline，无第三方图表库）；聚合纯函数 4 个输入 &[Detail] 全整型（summary/by_group/by_day/by_month；list_by_range 区间全量 → Rust 聚合，禁改 storage；not_include 一票剔除、转账只进转出、借贷/系统不进，口径与 month_summary SQL 一致）；浮点仅渲染层条长/占比/坐标换算（allow float_arithmetic 注明，沿 env.rs 先例）；单测 6 个（空集/转账+not_include 剔除/分类降序+未分类桶/日·月桶位/Top8 截断/刻度文案）；nav.rs Screen 增 Charts + mod.rs 挂页（on_enter reload 模式 + 首页 manage_entries 图表入口，不碰 home.rs）+ i18n.rs 追加 7 双语键；三门全绿（fmt/clippy -D/test：host-preview core 6 + android 49+2 tests） | ✅
- 2026-11-28 | **WP-07/08/09 验收通过 + 联合 e2e（主导复验）**：三门独立复跑全绿（host-preview 57 tests）；模拟器三包联合装机走查——首页五入口齐活；Accounts（净值 -12.34 与明细一致/Edit/Delete）、Categories（5 Tab + 10 组全带 +/Edit/Up/Down/Delete）、Books（当前账本高亮 + CNY·Month starts on 1 + 禁删提示）、Charts（月年 Tab + ‹2026-11› + 餐饮 100.0% 横条 + 28 日尖峰折线，与数据吻合）；无障碍服务重装后重新启用绑定正常（Crashed services 空；注：install -r 会重置授权）。遗留迁移项：auto.rs 通知文案 4 常量 → i18n.rs（已列入 WP-10a 首项）。过程证据已清理 | ✅
- 2026-11-28 | **WP-10a 完整度批次第一波完成（flash-coder）**：① i18n 迁移——auto.rs 4 常量（通知标题/已添加/转账跳过/确认账户备注）迁入 i18n.rs 双语键，store_draft/map_draft 加 lang 参数（含 En 用例），jni_bridge 新 service_lang（服务回调线程 JNI 查 thiz.getResources().getConfiguration().locale.getLanguage()，失败兜底中文）；② 回收站——storage 四类 repo 加 list_deleted/restore/purge（明细恢复后重算关联账户余额；purge 物理 DELETE：账户/分类先置 NULL 引用明细，账本级联删全部子数据于事务内；单测 6 个），ui/recycle.rs 四 Tab（明细/账户/分类/账本，分类分一级/二级段），行级恢复 + 彻底删除两击确认（confirm 模式同 list.rs），首页 ♻ 入口；③ CSV——storage/csvio.rs 14 列对齐原 App import.csv 模板（reference 只读核对），导出 UTF-8 BOM + \r\n，导入 from=IMPORT(4)（币种列按名匹配 rate 换算、异常行整行跳过计数、入库后涉及账户余额重算），单测覆盖往返一致/BOM 表头/异常行跳过/外币报销/缺表头拒绝（StorageError 增 Io 变体；storage 加 log 依赖 → ADR-0015 落档）；④ 主题——UiEnv.dark + jni_bridge system_night_mode（uiMode 判 night，失败兜底浅色）+ ThemePref（跟随系统/浅色/深色）入口放账本页 + egui set_theme 仅变化时应用 + 安卓每帧刷新；i18n.rs 追加 14 双语键。三门全绿（fmt/clippy -D/test：host-preview 203 tests、默认 target 181 tests） | ✅
- 2026-11-28 | **WP-10b 完整度批次第二波完成（flash-coder）**：① 预算——ui/budgets.rs（Screen::Budgets + 首页入口）：budgets 表当月列表（行名=绑定对象名：总预算/一级/二级分类；budgets 表无名称列，行名不单独存），当期已花/剩余对比（list_by_range 整月 → 纯函数 spent_cents 聚合，口径同 charts.rs：not_include 剔除、只计支出、转账/借贷/系统不进），超支红字（仅提示不拦截）；新建/编辑=绑定档位+金额元文本（parse_yuan_cents → i64 分）；软删→回收站 Budgets Tab（预算组/预算两段按存在性区分 restore/purge；purge 组先 NULL budget_items.group_id，单测）；② 周期账单——ui/cycles.rs（Screen::Cycles：名称/金额/周期/下次执行/启用开关 + 新建/编辑/软删）；模板存 data_json 自有 JSON v1（CycleTemplate 名称/周期单位/分类/备注，手写 JSON 编解码+严格解析，对齐原 App「周期单位存 data 无独立列」语义）；导入历史行（原 App 混淆 JSON + amount_cents=0，WP-02 偏差）解析失败 → 补跑跳过 + UI 标注「导入历史，需重建」且禁编辑；到期判定 due(now,&Cycle) + advance_next 纯函数（reference 只读对齐原 CycleEntity g()/i()/l()：月/季/年推进日越界夹月末、end_mode 0 永不/1 到期日/2 按期数）；run_due_cycles 事务补跑（XxjzApp::new 启动 + reload_home 进首页各一次：from=CYCLE=3 → DetailRepo.insert → 推进 next_create_ms，同一 next_time 幂等不重生成——幂等不变量单测；MAX_CATCHUP 120 期/周期防历史大跨度无界）；AlarmManager/DateChanged 广播不做（WP 明示 P2，storage/ui 注释留档差异）；③ recycle.rs 加 Budgets/Cycles 两 Tab（purge 周期先 NULL details.cycle_id，已生成历史账单保留）。测试：storage budget 4 + cycle 6 + UI budgets 2 + cycles 4；四门全绿（fmt/clippy -D/test：host-preview 220 tests；xtask dist 双 ABI 出包） | ✅
- 2026-11-28 | **WP-10c 完整度批次第三波完成（flash-coder，M6 P1 收尾）**：① 借贷——记账页第 4 档 EntryKind::Loan（不扩 core BillKind：借贷方向由二级分类名决定非单一方向语义，且 autoparse kind_as_u8 三方向编码冻结）；分类缓存按 detail_type=3 加载「借贷」组（借入/借出/还款/收款），缺二级分类拦截（Msg::SelectCategory）；入库 detail_type=BORROW、金额恒正，余额方向复用 recalc_balance 分类名映射（借入/收款 +、借出/还款 −），列表行符号 list::borrow_sign 同口径（映射表注释+单测）；借贷行不进编辑流（editable_type 白名单不变）；不进收支/转三卡与图表（month_summary/charts 现口径已排除）；顶栏拆两行（4 档后单行放不下，Tab 行横滚 ScrollArea）；② 报销——bx_state 状态机 0无/1待/2已 循环切换（reimburse::next_bx_state 单测）；明细行「报销/已报销/取消报销」按钮仅支出行（ListRow.bx_state Option）；新 ui/reimburse.rs 页（detail.rs 新增 list_wait_reimburse 查询：仅支出+未删+bx_state=1；页含待报销合计+行级切换）；切换即 update 全量回写**不改余额**（余额 SQL 不含 bx_state）；首页 🧾 报销入口；is_reimburse 列（是否报销单）语义独立不动；③ 币种——记账页金额旁币种 chips（CurrencyRepo，默认当前账本币种、被删失效回落、切 Tab 不丢选择）；非基准币按 rate_x1000 换算基准币入库（create.rs 纯函数 to_base_cents/currency_amount_fields：i128 中间量防溢出、除法截断误差 <1 分注释、溢出报「金额超出上限」，单测覆盖恒等/换算/防御/溢出）；**基准币=人民币口径与 csvio 导入/汇率表全局一致**（账本币种仅决定 chips 默认选中，对人民币账本与 WP 字面无差异，偏差留档 WP-10c 报告）；编辑回填原币金额+选中该币种（保存按当前汇率重算，已删币种回落基准币）；明细行金额后原币小字 `($1.80)`（明细列表+报销页）；余额一律基准币；i18n 追加 5 双语键 + Msg::SelectCategory；四门全绿（fmt/clippy -D/test：host-preview 228 tests、默认 target 193 tests；xtask dist 双 ABI 出包）。图标库/桌面小组件 P2 不做（WP-10 清单标注） | ✅

## M0–M6 完成审计（2026-11-28）

### 7.1 里程碑定级

| 里程碑 | 定级 | 依据 |
|---|---|---|
| M0 地基 | ✅ | workspace/约束文件/工具链全就位（看板 2026-11-28 前六行） |
| M1 walking skeleton | ✅ | xtask 全流水线出包；模拟器渲染/中文/触控/软键盘全过；无障碍服务注册可见 |
| M2 数据层 | ✅ | WP-01 schema+12 repo+种子；WP-02 副本全量导入验证、金额合计源库一致、抽检 10/10；csvio 往返单测 |
| M3 核心记账 UI | ✅ | 记一笔（含键盘/分类/账户/时间）→ 明细月视图 → 编辑/软删 → 余额重算 → 首页汇总，全链路模拟器 e2e（88→176 持久化复验）；账户/分类/账本管理页 |
| M4 统计图表 | ✅ | 月/年总览 + 分类占比横条 + 趋势折线；聚合口径与 SQL 一致；模拟器与手工数据吻合 |
| M5 自动记账 | ✅（模拟器档） | 规则引擎 9 类 App 79 tests（合成页面文本即验收标的）；JNI 全链路接线；模拟器服务启用绑定、无关页零误入库；**真机真实支付两项验收留用户**（WP-09 §6） |
| M6 完整度 | ✅（P1 清单） | 预算✅ 周期账单✅ 回收站✅ 多账本✅(WP-07 切换) 主题✅ CSV✅ 借贷✅ 报销✅ 币种应用✅；桌面小组件/图标库按清单标 **P2 未做** |

### 7.2 约束遵守核查

- ADR-1~8 全程无静默偏离；新增 ADR-0009~0015 全部落档。
- 金额一律 i64 分、时间 i64 毫秒（唯一浮点在渲染层换算，均带 allow+注释）。
- 非测试代码禁 unwrap 全程执行；用户文案全部集中 i18n.rs 双语表（WP-10a 迁移后无散落）。
- reference/ 与 ../apk/ 只读红线全程遵守（反编译产物仅只读核对；data.mdb 只在副本上打开）。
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
- 2026-11-29 | **WP-11 Flutter 脚手架 + FRB 最小闭环完成（flash-coder）**：app/ 工程（flutter 3.50.1，org com.cxincx / xxjz_flutter，仅 android）+ crates/xxjz-bridge 挂 workspace（open_db 幂等种子 / home_summary 今日+账单月双窗 / list_recent / create_expense 四函数薄封装复用 storage 现有 repo，DTO 全 i64/String，借贷符号对齐 borrow_sign，6 单测）+ FRB **2.13.0** 三方锁版（codegen/rust/Dart）+ cdylib cargo-ndk 双 ABI 16KB 对齐（readelf 0x4000）入 jniLibs；main.dart Material 3 深浅色跟随系统 + 首页真实 ledger.db 数据（模拟器装机走查：日常账本 + 本月支出 12.34 + 明细「借入 +¥100.00 / 早餐 -¥12.34」——旧 App DB 经 root 复制迁移，**今日卡 0.00 为模拟器跨天如实口径**）；flutter analyze 0 issue、flutter test 3 过；旧四门全绿（host-preview 234 tests 含 bridge 6）+ xtask dist 出包；过程截图已清理；偏差留档：① 任务书 API 面实列 4 函数（协调者说 5——第 5 项为 timeutil 时间约定，utc_offset_ms 并入 home_summary 入参、账单月窗口经 HomeSummary.month_start_ms/month_end_ms 回传 Dart）；② FRB 生成代码 crate 级豁免 float_arithmetic（编解码浮点通道，与金额无关）；③ Flutter 3.50 弃用 flutter/material.dart → 组件入口迁 material_ui 包 | ✅
- 2026-11-29 | **WP-12 Flutter 主界面组完成（首页/记一笔/明细）**：bridge 扩至 14 个 pub fn（新增 get_detail / update_detail / soft_delete_detail / list_groups / list_categories_by_group / list_accounts / day_groups + create_income/transfer/loan，15 单测）；Dart 侧 amount 状态机 + l10n 中英表 + 三个页面（首页汇总卡/入口行/最近明细、记一笔四档+自绘键盘+分类两级 chips+账户+备注、明细月导航+日分组+两击删除+点行进编辑）；release APK 装机 e2e 逐分核对：新建 88 → 今日/本月 100.34、编辑改 66 → 78.34、两击删除 → 12.34，日小计与分组同步；**验收中发现并修复真实缺陷：首页入口返回不刷新（删账后汇总仍显旧值）→ 改为 await pushNamed 后 reload**；flutter analyze 0 issue；过程截图已清理；限制留档：时间行日期/时间选择器后置 WP-15 | ✅
- 2026-11-29 | **WP-13 Flutter 管理页组完成（账户/分类/账本/图表）**：bridge 扩至 36 个 pub fn（+22：账户 CRUD、分类树/增改/上下移/软删、账本 CRUD/切换、币种与汇率、chart_summary），+7 DTO，15 新单测，全部 `with_conn` 薄封装零新增 SQL；四页 483/451/455/420 行 + fl_chart 1.3.2（唯一新增 pub 依赖）；独立复跑 258 tests 全绿、analyze 0、双 ABI .so 符号校验；装机走查：新建储蓄卡 1000.00 → 净资产 84.50→**1084.50** 逐分吻合、分类 5 档展开 16 个二级、账本 CNY·月起算日 1·当前禁删、图表餐饮 100% 横条 + 折线第 29 日峰值 15.50 与明细一致；**验收中修复真实缺陷：新建账户 BottomSheet 在 IME 下不可滚动（金额键盘被裁、保存按钮被盖）→ 加 ConstrainedBox 限高使内容可滚**；流程缺口留档：xtask dist 只建旧 xxjz-android、不刷 Flutter jniLibs，建议补 dist-flutter 子命令 | ✅
- 2026-11-29 | **WP-14 Flutter 功能页组完成（回收站/预算/周期/报销/借贷/币种 + 无障碍接入）**：bridge 扩至 **55 个 pub fn**（回收站 list/restore/purge、预算 CRUD、周期 CRUD/启停/补跑、报销状态机、币种换算）；新增 auto.rs / auto_jni.rs（自动记账逻辑迁入 bridge）；四页 + 无障碍服务 Java 接线；独立复跑 **285 tests** 全绿、analyze 0、双 ABI 符号 + 16KB 对齐校验；装机走查：回收站 6 页签、预算 10.00 限额下超支 -5.50 红色、周期每日 2.00 幂等补跑（本月 15.50→17.50，重进不重复）；无障碍服务绑定 `dumpsys accessibility` 确认、遍历系统页零误入库；**验收中修复真实缺陷：周期模板只存分类不存组 → 生成明细 group_id 为空 → 编辑回填落到「餐饮/早餐」（孝敬 -2.00 被显示成餐饮）**，三层修复（bridge 按分类反查补组 + 组分类矛盾拒绝 / 周期页选分类即选组 / 编辑页按分类反查组）+ 新增回归测试 | ✅
- 2026-11-29 | **UI 复盘 → 原版拆解 → M8 重做启动**：用户判定「前端是毛坯房、操作逻辑差、功能有缺失」。真机（`<DEVICE>` / Android 16 / 1080×2400@440dpi）逐页走查原版 4.0.8，采集 **53 个屏幕**（截图 + uiautomator 层级，仅存本地不入库），对齐原版 407 个 layout 与只读反编译源码。确认三处根因：① 信息架构自造（原版=底部 3 Tab+抽屉+FAB，我们=单首页+10 图标格）；② 视觉未按原版校准（无分类圆标/封面卡/日分组卡层次）；③ 推进方式「后端有什么配一个页」，从未拆解约 150 个功能页 → 标签/角色/商家/模板/草稿/搜索/设置/自动记账 UI 整块缺失。产出内部 UI 规格（应用地图 + 设计语言 + 首页/记一笔/明细搜索/账户报表/设置管理 五份规格 + 三列差距表 + screens.json）与 **ADR-0017**（UI 语言：原版信息架构 1:1 + 极简/苹果式分组/M3 Expressive（FlClash 路线）+ 设计系统先行 + 对照原版验收）| ⏳

## M8：UI 重做（2026-11-29 起）

目标：按内部 UI 规格把前端做成「结构同原版、观感更现代」的成品；后端与 bridge 保持不动，缺的能力按差距表逐步补。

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

验收：每页「浅色 + 深色 + 交互后」三张截图，与本地留档的原版界面截图并排对照；数字核对到分。
- 2026-11-29 | **WP-16 设计系统完成（M8 第一包）**：`app/lib/src/design/` 17 文件 3167 行（tokens 365 / theme 338 / 14 组件 1924 / 陈列页 569）；实测校准 token（卡片 r16、chip 32dp、FAB 56dp、导航 56dp、行高 56dp），浅色 elevation1 / 深色零阴影靠 surface 分层，连续圆角用 3.50 `RoundedSuperellipseBorder`；主题已接入 MaterialApp（替换内联 ThemeData）；`initialRoute` 增 `XXJZ_START_ROUTE` 便于证据采集；analyze 0 issue、装机深浅截图已清理；**验收中修复 `_Mark` 标记撑满整行缺陷**（Container.alignment 在 Wrap 中吃满宽度 → 改 Row(min)）；事故留档：与 WP-22 并行时 codegen 已更新而 jniLibs 未更新 → FRB content hash 不匹配卡闪屏（AGENTS §2 已记） | ✅
- 2026-11-29 | **WP-22 bridge 补齐完成**：+21 个 pub fn（标签 7 / 角色 6 / 商家 4 / configs 2 / 备注历史 1 / 搜索 1）、`DetailDto` +10 字段、新 DTO 6 个、新增 storage `search.rs`（431 行，SQL 全参数化 + LIKE 转义 + 金额表达式）；294 tests 独立复跑全绿、fmt/clippy 零告警；codegen 与 jniLibs 成对更新，content hash 双边 `-1013905642` 一致、双 ABI `p_align=0x4000`、release APK 装机启动无 content hash/FATAL；留档限制：tags.color / shops.address / details.preferential|fee|address 无列只接收不落库，待 schema v2 + ADR；FRB 不导出 pub const 到 Dart；DetailDto 存在 N+1（50 条上限内可接受） | ✅
- 2026-11-29 | **WP-17 外壳 + 首页 1:1 完成（M8 第二包）**：`shell/app_shell.dart` 616 行（320dp 抽屉 9 项含分组与回收站徽标、三种顶栏、IndexedStack 三 Tab 保活、56dp FAB）+ 首页重写 787 行（封面卡/条件提示/今日/日分组流水/预算卡/快捷入口）；资金口径不变（i64 分）；装机对照原版 `02-home-empty`/`52-home-dark`/`03-drawer`/`23-tab-account`/`24-tab-chart`；**验收中修复 3 处真实缺陷**：① 今天同时渲染今日卡与日分组卡（重复 11-29 日期头）→ `_hasTodayGroup` 去重；② FAB 带两行文字变高压住流水 → 改回 56dp 图标型；③ 账户 Tab 顶栏仍是账本名+搜索/备份 → 改「账户▾+⊕+◔」并移除页内重复新建按钮；已知限制：账户/报表内容仍旧实现（WP-20）、封面「.00」分字号（WP-16 补件） | ✅
- 2026-11-29 | **WP-18 记一笔重做完成（M8 第三包）**：`create_page.dart` 1502 行 + `pages/create/` 7 子文件 1364 行（四档页签/分类行+4×3 常用格/账户行四套/备注弹层/两行 chips/自绘键盘/计算器 2×2/编辑回填）；装机逐项实点而非看截图：四档独立金额与分类（支出 6 → 转账 0.00 → 回支出仍 6.00）、借贷档「未选择 → 现金」+ 还款日 chip、88→66 编辑后首页 `-89.50` 与日小计同步、DB `amount_cents=6600 group_id=2 category_id=17 deleted=0`（原地 UPDATE 不产生回收站条目）、计算器 `2×3=6.00`、深浅两套；**验收中修复 6 处真实缺陷**：① 计算器按键 `FilledButton.tonal` 满盘主色 → 中性键，主色只留 `=`/填入；② `theme._buttonStyle` 用 `WidgetStatePropertyAll` 写死底色导致全局禁用态无降级 → `resolveWith` + 新增 `alphaDisabledContainer`；③ 保存键禁用仍满块主色 → 中性底；④ 顶栏 ♡ 指代模板语义错 → 文字「模板」；⑤ 四档金额/分类串值 → 每档独立 `AmountInput` + 分类记忆；⑥ 借贷默认「自己」而非「未选择」→ 借贷不预选成员（保存校验真正生效）；有意偏差：转账目标默认取另一账户（原版默认同为现金，同账户转账非法）；已知限制：模板/优惠/手续费/还款日仅本地占位待 schema v2 | ✅
- 2026-11-29 | **M8 第四~六包（WP-19/20/21）完成**：明细列表+搜索 2445 行（日分组/排序/长按批量/软删两段确认/300ms 防抖搜索/高级筛选八择项行）、账户+报表 1893 行（分组卡/净资产/眼睛、环形+12 桶折线+收入卡）、设置与管理 5.4k 行（8 入口逐字对齐原版、账本/分类/预算/周期/报销/回收站重做、主题设置 10 项）；**设置不再有假开关**：收支配色（`AmountPalette` ThemeExtension→全应用换色）、字体大小（MaterialApp.builder textScaler，键盘与金额大字显式 noScaling）、明细样式（卡片/紧凑同一行组件）、导航顺序/底部导航（按逻辑 Tab 换算，不串页）均已接线，动态主题/金额字体/隐藏系统明细/自定义首页明示「暂未接入」；**验收中修 2 个真实缺陷**：① `SearchRepo::search` 漏 `d.deleted = 0` → 搜索把回收站行一起返回（「>50」曾 4 笔 320.00，实为 2 笔 166.00），修 SQL + 回归测试 `soft_deleted_rows_are_excluded`（295 tests）；② 报表排行重复渲染（图例 + 排行榜各列一遍）→ 合并为图例带占比整行可点；**证据链纠错**：`21-more-details`/`20-tab-chart` 实为第三方应用隐私弹窗、`25-more-details` 实为预算详情，采集脚本加前台包名校验（不匹配产出 `*.INVALID`），明细列表与图表空态以上无有效原版采集已标注；新增 `scripts/ui_probe.py` 按 uiautomator bounds 定位点按（不再靠看图猜坐标） | ✅
- 2026-11-29 | **WP-23 拆包规划（自动记账 UI / 备份 / 阿里云盘）**：WP-23a（配置门控+设置页+已保存明细）/ WP-23b（本地快照备份+自动备份+CSV 设备端 SAF）/ WP-23c（阿里云盘 PKCE oob 授权+openFile 上传/下载）三包落盘，ADR-0019（备份格式、目录、SAF 通道、Dart 侧 HTTP、凭据存储、自动备份时机、INTERNET 权限）；调研确认原版即阿里云盘开放平台客户端（`redirect_uri=oob` + PKCE S256、scope=user:base,file:all:read,file:all:write、`/adrive/v1.0/openFile/*`），移植有据可依 | ⏳
- 2026-11-29 | **WP-23a 自动记账设置页完成（主导实现）**：Rust 侧配置门控（总开关/应用开关 10 项/默认账本/默认账户/通知，`configs` 键）、`DetailRepo::list_by_source/count_by_source_range`、bridge `auto_settings/set_auto_settings/auto_apps/set_auto_app_enabled/list_auto_details`（含今日/本月/累计统计）；`auto.rs` 新增 9 个单测（开关关闭/应用禁用不落库、通知关闭空文案、默认账户覆盖、包名前缀族映射）；Flutter 自动记账页（总开关+无障碍状态+统计+10 应用开关+目标账本/默认账户/通知+已保存明细）；平台通道（无障碍设置跳转/状态、浏览器、SAF 选文件/另存）；`INTERNET` 权限。三门全绿（bridge 70 tests） | ✅
- 2026-11-29 | **WP-23a2 悬浮窗 + 草稿确认流（主导实现）**：按用户拍板（原生悬浮窗 + 默认进草稿）——草稿存 `configs` KV（`auto_draft:<id>`，10 段编码）、`store_once` 草稿模式返回 `Drafted`、`confirm_draft_on`（分类按 id/名称回查、账户/转账校验、余额重算、通知）、`panel_json`（账本/金额/四档分类/账户/文案）；Java 服务新增 `showPanel`/`showPanelForDraft`/JNI 三方法；新增 `AutoPanel.kt`（TYPE_ACCESSIBILITY_OVERLAY 原生面板：金额/三档/分类 12 格/账户/转账目标/备注/取消·草稿·保存）；bridge `auto_drafts/auto_confirm_draft/auto_discard_draft/auto_preview_panel`；Flutter 草稿箱+落库策略开关+预览按钮；ADR-0020 落档。Rust 单测 + Android clippy 全绿 | ✅
- 2026-11-29 | **WP-23b 本地备份/恢复 + CSV 导出导入（主导实现）**：`xxjz-storage/src/backup.rs`（VACUUM INTO 快照 + JSON 清单、列表/校验/安全副本/目录穿越防护/删除，3 单测）；`csvio` 增区间导出（`export_book_range_to_path`，1 单测）；bridge `create_backup/list_backups/restore_backup/delete_backup/export_csv/import_csv`（恢复：安全副本→释放连接→覆盖→重开迁移）；Flutter 备份页（目录/立即备份/自动备份频率与保留份数/列表恢复·另存·删除）+ 导入导出页（本月/今年/全部 CSV + SAF + 导入报告）+ AppShell 启动/回前台自动备份 | ✅
- 2026-11-29 | **WP-23c 阿里云盘备份（主导实现）**：Dart `cloud/alipan.dart`（oob+PKCE S256 原创 SHA-256、token 交换/刷新轮换、getDriveInfo、目录 get_by_path/create、create→PUT→complete 上传、list/download/delete/prune，configs 存凭据，ADR-0019 D4/D5）；云盘页（client_id/secret、授权页+粘贴授权码、上传/自动上传/保留份数/云端列表/下载恢复/断开）；备份成功后自动上传挂接。`flutter analyze` 0 issue；**云盘真实链路待用户 client_id 实测** | ✅（待实测）
- 2026-11-29 | **WP-23b 装机验收 + 三处修正**：模拟器实测「立即备份」生成 `xxjz-20261129-135708.db`（188 KB，5 笔未删明细）+ JSON 清单；插入一笔测试明细后「恢复」→ 生成 `xxjz-before-restore-*.db` 安全副本、覆盖主库并回退到 5 笔（`已恢复，数据已刷新`）；CSV「全部」导出 6 笔 → SAF 存到 Download（14 列 + BOM，金额/时间/账户/分类逐列核对）；再导入同一文件新增 6 行（`from_src=4`）。**验收中修复 3 处**：① 安卓侧 `VACUUM INTO` 直写外置存储改为先写库目录临时文件再 `fs::copy`（附 `file_db_snapshot_copies_from_scratch` 单测，规避 FUSE/锁差异）；② 借贷行无「账户2」时导入被整行跳过（库内 `target_account_id` 可为空）→ 仅转账强制对方账户（附 `import_borrow_without_target_account` 单测）；③ 恢复旧快照后「上次备份」回落为「从未备份」→ 无 `backup_last_ms` 时取列表最新 `createdMs`；另统一 `errorText()` 展示 bridge 错误消息（原先显示 `Instance of 'BridgeError'`）。备份目录名 `小星记账备份`；`flutter analyze` 0 issue、`cargo test --workspace` 全绿；过程截图已清理 | ✅ |
- 2026-11-29 | **WP-23a2 悬浮窗装机验收**：无障碍服务开启后「预览悬浮窗」弹出原生面板（`panel data len=6438`，header 账本名/金额 5.85/支出·收入·转账/12 个分类 chip/账户/备注/取消·存入草稿·保存）；实点验证三条路径——选「早餐」后保存 → `details` 新增 `detail_type=0 amount_cents=585 category_id=1 account_id=1 from_src=2 remark=自动记账悬浮窗预览` 且草稿键删除；取消 → 草稿删除、明细不变；存入草稿 → 草稿保留、面板关闭。**验收中修复 2 处**：① body 曾因 `ScrollView` 在固定高度容器内 `weight` 失效而空白 → 直接以屏高 55% 挂载并在布局后按内容收缩；② 面板内「金额无效/保存失败/已存入草稿」Toast 文案移入 `i18n.rs`（`panel_json` 下发 labels，Kotlin 不再硬编码中文）；面板与云盘页过程截图已清理 | ✅ |
- 2026-11-29 | **WP-23c 授权流程修正（按用户反馈：不能要求用户复制授权码）**：对齐原版 `BackupLoginActivity/YPAuthActivity`——① 先 `GET /oauth/authorize`（client_id/bundle_id/scope/redirect_uri=oob/PKCE/source）取响应 `redirectUri`；② 已装阿里云盘 App（`com.alicloud.databox`）直接 `smartdrive://` 一键授权，未装则改写 `applink` 地址并 `&source=app_link&deep_link=true` 走浏览器网页登录；③ 授权完成由 `ypauth<client_id>://` 拉起新增的 `AlipanAuthActivity`，经 MethodChannel `alipanAuthCode` 自动回传 `code` 换 token（进程被杀则 SharedPreferences 落地、下次进入云盘页补换）。manifest scheme 由 `android/local.properties` 的 `alipan.auth.scheme`（`manifestPlaceholders`）注入，换 client_id 不改代码；云盘页移除「粘贴授权码」弹窗，改为「连接阿里云盘」+ 等待授权提示/超时文案（i18n）。`flutter analyze` 0 issue；深链与落库链路待用户 client_id 实测 | ✅（待实测） |
- 2026-11-29 | **无障碍服务 ANR 修复（云盘授权联调时发现）**：`XxjzAccessibilityService` 原先对所有应用事件递归整棵无障碍树（深度 40/200 文本）并回调 Rust，在本应用 Flutter 页面输入时阻塞主线程 >5s，系统判 ANR 杀进程（`/data/anr` 栈确认）。按 ADR-0021 修复：① 本应用/输入法/systemui 直接忽略；② 新增 JNI `nativeIsWatchedPackage`（复用 Rust `AUTO_APPS`）只遍历支付/购物应用；③ 仅处理 WINDOW_STATE_CHANGED / WINDOW_CONTENT_CHANGED，内容变化同包 300ms 节流（状态变化不节流，避免漏识别）；④ 遍历上限 80 条/12 层；Java 桩压回 198 行（≤200，AGENTS §7）。Rust fmt/clippy/test + Android clippy 全绿；装机复查：无障碍开启时云盘页输入 client_id 不再 ANR（`/data/anr` 无新文件），授权接口实测可达（假 client_id 返回 `app not exists (AppNotExists)` 并原样提示） | ✅ |
- 2026-11-29 | **WP-23c 授权落地方式按用户实际应用类型调整（应用内 WebView）**：用户开放平台应用为 Web 类型、未绑定移动端 bundleId/签名——实测 `GET oauth/authorize` 带 `bundle_id` 返回 `invalid bundleId`，去掉后 `redirect_uri=oob` 返回 302 到 `www.alipan.com/o/oauth/authorize`（网页登录）。据此把 `AlipanAuthActivity` 改为**应用内 WebView 授权页**：`shouldOverrideUrlLoading` 捕获跳转 URL 的 `?code=`，并仅当结果页出现「授权码」文案时用 JS 从正文/输入框兜底提取，自动回传换 token（`client_secret` 随 token/refresh 发送）；不再走外部浏览器 + 复制码，`ypauth<client_id>` 深链保留给将来的移动应用注册。`flutter analyze` 0 issue；网页授权页渲染与登录后回传待用户实测 | ⏳ |
- 2026-11-30 | **品牌改名 R星记账 / Rstar（ADR-0022）**：按用户要求与原版「小星记账」区分——显示名中文 `R星记账`、英文 `Rstar`（strings.xml + values-en + l10n）；Android `applicationId/namespace` → `com.cxincx.rstar_flutter`，无障碍服务 → `com.cxincx.rstar.RstarAccessibilityService`（JNI 符号与 Java 包同步），原生库 → `librstar_bridge.so`（FRB stem `rstar_bridge`）；Rust crate → `rstar-core/storage/autoparse/bridge/android`，Dart 包 → `rstar_flutter`，MethodChannel → `com.cxincx.rstar_flutter/platform`。新数据隔离：备份前缀 `rstar-`、本地/云端目录 `R星记账备份`、CSV 默认名 `R星记账-*.csv`、安全副本 `rstar-before-restore-*`。历史兼容（只读）：列表识别旧前缀 `xxjz-*.db`、备份页并入旧目录 `小星记账备份`、云盘并入旧目录（file_id 去重）、自动记账自家通知同时识别 `R星记账/Rstar/小星记账`；schema 与 CSV 列不变。旧包数据不自动迁移（用备份/CSV 恢复）。验证：`cargo test --workspace` 279 全绿、`flutter analyze` 0、FRB codegen 重生成、双 ABI `.so` 重编 `p_align=0x4000` 且 JNI 符号为 `Java_com_cxincx_rstar_*` | ✅ |
- 2026-11-30 | **阿里云盘真实链路打通 + 悬浮窗分类「更多」（R星记账）**：① 授权：应用内 WebView 打开 `oauth/authorize?redirect_uri=oob`，用户登录/允许后自动捕获 `openapi.alipan.com/oauth/authorize/callback?code=...`（32 位）并关页回传；② 换 token：内置凭据为 **Web/机密客户端**，改用 `client_secret` 标准授权码流程（不带 PKCE）后成功——此前带 PKCE 被服务端以 `invalid s256 code_verifier (InvalidCode)` 拒绝（ADR-0023）；③ 真机链路逐项修复：`getDriveInfo` 必须 POST（GET 报 HttpRequestMethodNotSupported）、文件 create 的 `check_name_mode` 只认 ignore/auto_rename/refuse/check_name_and_hash（overwrite 报 InvalidParameter）、OSS 预签名 PUT **不能带 Content-Type**（带则 403）；④ 实测：上传 `rstar-20261130-*.db`（188.0 KB）出现在「R星记账备份」云端目录 → 「从云端恢复」下载→生成 `rstar-before-restore-*` 安全副本→覆盖并重开，`pragma integrity_check=ok`；旧目录「小星记账备份」存在时只读并入（仅 .db，实测原版遗留文件被过滤）；⑤ 悬浮窗新增「更多」全部分类弹层（搜索框实时过滤、按一级组分区、选中即回填并记入常用），常用 12 个 chips 按最近使用排序并替换（SharedPreferences `auto_panel/common_<kind>`，ADR-0024）；实测输入 `zzz` 列表清空、选中分类后 chips 重排且回填标题；⑥ 凭据全部内置、云盘页零输入框（ADR-0023）。过程证据已清理 | ✅ |
- 2026-12-10 | **自动记账支持面收敛到五家**：`AUTO_APPS` 只保留支付宝/微信/京东/淘宝天猫/美团。云闪付/数字人民币/网商银行是安全窗口（`uiautomator dump` null root，无障碍读不到），抖音是自绘 SurfaceView（节点极少，重启后可能停在启动页），四家下线；拼多多此前已下线。旧配置残留的 `pdd/douyin/unionpay/dcep/mybank` 在保存设置时静默丢弃（不报错、不落库），引擎规则保留。 | ✅ |
- 2026-12-12 | **通知栏记账/自动记账拆开关 + 常驻卡片状态（ADR-0069）**：设置页拆成「通知栏总开关」（`auto_prefs.entry_enabled`，缺失按开）与「自动记账」（Rust `configs.auto_bookkeeping` 原值不动），并新增通知权限/渠道警告、自动记账状态行（运行中/已暂停/已关闭 + 暂停/恢复）；关入口时 `stopForeground(STOP_FOREGROUND_REMOVE)` 让卡片真正消失但不 `stopSelf`，自动记账与「+」手工记账不受影响。卡片收敛为 `HIDDEN/SYNCING/AUTO_OFF/RUNNING/PAUSED` 五态，`auto_enabled` 三态镜像（-1 未知）由 App 启动/回前台/设置页/恢复返回同步，Rust 仍是唯一门控真值；暂停持久化，无障碍入口用本地哨兵 `DISPATCH_PAUSED` 早退（不触发支付宝重试）并清 pending，通知监听同样门控，暂停不影响草稿确认。三热区：左图标打开 App、中间标题暂停/恢复（接收器 Toast）、右加号快速面板；新增快捷设置磁贴（入口/开关，不承诺保活）、Android 13+ 首次使用即申请通知权限（`notif_asked` 防重复）、`auto_prefs` 排除系统备份（`fullBackupContent` + `data_extraction_rules`）；图标 28dp、`marginEnd` 22dp（固定占位 114dp 不变），同步更新 ADR-0066 决策第 7 条/改版记录 4、布局头注释与 pitfalls。`RstarAccessibilityService.java` 仍 209 行。AOSP 折叠态的系统展开箭头会遮挡第三列加号，非 MIUI 改用末端多 48dp 的独立折叠布局把加号左移、暂停标题降级「已暂停/Paused」，MIUI 保持原布局与贴右不变；展开态维持非 MIUI 的 48dp 内容列修正。 | ✅ |
- 2026-12-12 | **取消快捷设置磁贴、关总开关改为提示省电白名单**：`TileService` 只在通知栏下拉时被系统临时绑定，不能保活；磁贴实际只是通知栏总开关的重复入口，点亮等于把卡片开回来。删除 `RstarQuickTileService`、Manifest 的 `BIND_QUICK_SETTINGS_TILE` 服务声明、`ic_tile_rstar`、`tile_*` 文案与 `requestAddTile` 平台通道/Dart 入口；`auto_prefs` 无磁贴专用键。手动关闭通知栏总开关时弹窗提示把本应用加入系统省电/后台白名单（中英 l10n），升级默认开与状态同步不弹。三热区、五态卡片、暂停语义、Rust 门控与 `.so` 均未动；`RstarAccessibilityService.java` 仍 209 行。 | ✅ |
- 2026-12-12 | **微信红包自动记账（收/发）**：`wechat.rs::classify_red_packet` 在通用 activity/账单判定前处理 `LuckyMoneyNewDetailUI`——收红包（`已存入零钱(通)`+独立小数）记收入、账户微信零钱(通)、分类红包；发出红包（合并句 `N个红包共X元`）记支出、分类礼金红包、账户回退 `auto_default_account`，其余不记；旧 w3「含的红包即收入」删除，避免发送方详情页误记收入。收发都走现有 `auto_mode`（默认草稿）。红包事件用 `auto_rp:v1` 5 分钟键绕过通用 7 天事件键并补清理。Java 仅对 `com.tencent.mm` + `luckymoney` 页面从活动窗口根按 24 层采集，不改全局 `MAX_DEPTH`。真机 0.01 收发详情样本转成合成回归（群红包/退回页仍标未验） | ✅ |
- 2026-12-12 | **微信红包页与通用收入分支互斥（修复每笔红包多一条「未分类/图片」草稿）**：真机草稿箱里每笔红包都多一条同额收入、备注固定为封面图 contentDescription「图片」。原因是活动缓存滞后：详情页的内容事件带着上一个 `luckymoney` activity（如 `LuckyMoneyNewReceiveUI`）派发，`classify_red_packet` 只认详情页名单而返回 None，随后 `activity_kind` 把任意 `LuckyMoney` activity 兜底成 `ReceiveSuccess`，通用金额/商户抽取把「图片」当备注。修复：`wechat.rs::is_lucky_money_activity` 以 `com.tencent.mm.plugin.luckymoney.` 前缀识别红包页，`parse_wechat` 对红包页只允许 `classify_red_packet` 产出（证据不足即 Unknown），删除 `activity_kind` 的 LuckyMoney 兜底；诊断行补 `src=<draft.source>`。新增 `red_packet_page_has_single_red_packet_outcome`、`red_packet_page_without_markers_produces_no_draft`、`red_packet_produces_exactly_one_draft`（详情 + 滞后 activity 两次事件只落 1 条草稿），并把 `wechat_lucky_money_income` fixture 改成真实详情页文本 | ✅
- 2026-12-14 | **分类拖动排序与面板新建分类底层（ADR-0072/0073）**：新增 bridge `reorder_categories` / `reorder_groups`（同父全量覆盖、整批校验/拒绝、同事务重编号 0..N；二级同步写 `sort`+`common_sort`）；新建/改名在 `book_id + detail_type` 内 `trim` 查重，导入 find-or-create 直走仓储不受影响；修 `insert_category_on` 的 `common_sort` 默认 0 隐患（新建恒在队尾）；`QuickEntry` 新增两个 JNI（返回新 id 或空名/重名/父级/存储错误码），复用 `insert_group_on` / `insert_category_on`；重生成 FRB、重编双 ABI `.so` 并刷新 lock | ✅
- 2026-12-14 | **Dart 侧 UI 返工：键盘统一、分类手势、账户列表、删除确认、面板「+」接线**：记账页键盘主按钮文案改「确认」；账户 / 预算 / 周期表单紧凑键盘右列改「退格 + 确认」两格（确认只收起键盘，不提交）。分类管理左列普通滑动滚动、长按 300ms 拖动、双击改名；二级列单击无动作、长按 300ms 拖动，⋮ 只留「属性 / 删除」，去掉上移 / 下移。拖动落库改用整批 `reorderGroups` / `reorderCategories`（一次调用、一个事务，乐观更新失败回滚）。账户行去掉拖动把手，单击进属性、长按 300ms 拖动；筛选态长按仍开动作菜单。悬浮面板分类选择器搜索行右侧框外新增「+」，可新建一级 / 二级分类，成功后加进内存列表并选中，失败面板内红字提示。 | ✅
- 2026-12-14 | **更新检查改为本地检查点 + 漏检补查 + 根级自动提示（ADR-0074）**：自动门控从「距上次成功检查满 24h」换成每天 09:00/16:00 两个本地检查点，仍以 `last_check_ms` 为唯一真值（不新增 slot 字段）；一天两个点都错过只补最近一个，午夜后按前一天 16:00 判定。失败只写 `last_attempt_ms` 不推进检查点，保留 10 分钟退避；探针确认新 tag、详情 API 失败时返回 `UpdateAvailable`（大小/说明为空）而不是降级为 Unknown。冷启动/回前台/前台定时器/系统时间变化四个触发点统一走同一个判定；自动发现新版本写入本地 `pending_prompt_version`，由新增根级 `UpdatePromptHost` 在前台、无恢复、无子页/模态时弹共享弹窗，被挡住则保持待投递重试。三按钮改为「忽略此版本 / 下次提醒 / 打开下载页」，正文说明不会自动安装；「下次提醒」即下一个检查点，无 snooze 字段；忽略后不提供恢复入口，但手动检查显示「已忽略 vX.Y.Z」不再误报已最新。关于页新增默认开启的「自动检查更新」开关与「只在应用打开时检查」边界说明，隐私文案同步为启动/回前台/检查点查询版本号。只改 Dart/UI 与文档，不动 bridge/schema/备份/包名/JNI，不新增依赖；新增检查点纯函数与 widget 回归。 | ✅
- 2026-12-14 | **悬浮面板分类选择器对齐 Flutter 视觉 + 二级分类图标**：修两个缺陷——① 选中一级分类后文字整体右移（主色竖条只在选中行插入）→ 竖条改为 3×24dp 常占位、未选中透明，文字左起点恒定；② 点一级后列表自己跳到首行 → 删除 `leftPane.scrollTo`，选中只改样式不移动列表。左列行间 1px 发丝线（左右内缩 16dp）、选中 `fill` 8dp 圆角；右列保留「N 个分类」组头，分类行 48dp + 40dp 圆标（分类色 16% 底、Material 图标 60%，字体取 Flutter assets 的 MaterialIcons，缺失回退首字符）+ 行间发丝线 + 选中 `accentSoft` 8dp + 20dp 对勾。`panel_json` 分类项增量下发库内 `icon`/`color` 原文，Kotlin 照搬 Flutter `category_style.dart` 的图标/调色板解析与回退。重编双 ABI `.so` 并刷新 `native-artifacts.lock`；`cargo test -p rstar-bridge`、clippy、`flutter build apk --release` 通过；真机悬浮窗观感未验。 | ✅
- 2026-12-15 | **跨账本转移 v2（ADR-0075，Rust 侧）**：缺失账户/分类/标签/关联组在同一事务内自动创建（含 `target_account_id`、信用卡信用元数据与 live `credit_fees`；分类/标签排序落目标队尾）；商家保持快照语义；组合账户整组随迁（悬空/单成员按普通行、缺组根仍 ≥2 整组、非首片根字段显式清零）；新增只读 `expand_transfer_combos` 预览整组；补拒退款子单/差额行、`is_pre`、合并结果来源、legacy `member_amount_json`、系统行；`PhotoCopier` 复制照片并保持顺序，源文件缺失跳过、legacy 存在则复制重写、路径非法/`CURRENT` 缺失有引用时拒绝、目标文件名安全清洗并哈希复用/后缀改名、失败清理本次新建文件；公开边界统一 `TRANSFER_ERR:<code>:` 前缀并补稳定错误码；同步修正 `BridgeError` 与转移接口 doc；新增 storage/bridge 回归与目标照片 ZIP 导出测试。 | ✅ |

## 2026-12-15 item 56：原生面板备注与照片（ADR-0078）

owner 反馈快速/自动草稿面板缺少备注与照片、与 Flutter 记账页体验不一致；决定两端都做
（拍照 + 相册、最多 9 张），快速面板恢复内联备注（撤销 ADR-0066 改版记录第 5 条）。
公共边界按 owner 批准改为两个确认 JNI 末尾带 `photosJson` staging 清单，并新增透明
`PanelPhotoActivity` + Manifest 查询（不新增权限）。照片选图时只压缩暂存，保存时由
Rust 在确认 JNI 内集中确保严格 `gen-<millis>` 当前代、按确定性 key
`book_<id>/panel_<token>_<seq>.jpg` 落盘并与明细同事务写 `img_json`（重试/重复订单
合并去重；失败只清本次新建文件）；进程被杀留下的未引用最终文件按 10 分钟阈值在打开
面板/确认/备份前回收。存草稿不保留面板新填备注/照片，有改动先同悬浮窗确认告知。
已知取舍：原生保存后云同步/自动备份延迟到下次启动/回前台/Flutter 保存；面板照片统一
JPEG 85 白底、不承诺与记账页逐字节一致；崩溃瞬间孤儿按阈值回收不声称即时零差异。

- 2026-12-17 | **自动记账规则库与 `.rstar` v3/v4 规则备份（ADR-0082）**：自动记账页新增规则库两页签「应用」「订阅」（应用在左默认）；应用页展示内置/订阅生效规则，已装应用匹配依赖 Manifest `<queries>` 的 MAIN/LAUNCHER，未装或未检测不伪造状态；用户覆盖文件 `auto_overrides.ini` 支持场景开关/允许方式/忽略版本，带行号错误提示且不改写原文件；订阅支持文件与 HTTPS 链接导入、更新、启停、改名、删除，三路规则运行时生效，动态白名单快照按内容变化升版并受恢复门保护（`rescue_blocked` 或待救援标记时保持失效、不扫残 live 规则）。`.rstar` 新增 v3 加密（含规则与订阅）与 v4 明文（需手动确认并明确警示规则/订阅及来源 URL 明文可读），恢复按备份时点整体替换账本、照片、规则覆盖与订阅（不合并，高级 `auto_rules.ini` 不动）；恢复日志升 v2，新增规则交换、回滚、`RulesRestoreOutcome`、`.rollback-incomplete` 待救援标记与 `rescue_blocked`；旧 v1/v2 恢复保留本机规则设置，旧版 App 安全拒绝 v3/v4；自动备份无已存口令时跳过本轮并在备份页提示，不生成明文 v4。不改 DB schema、包名、CSV 列、既有 JNI 签名与结果码。 | ✅ |

## 2026-12-18 单币种账本显示

一个账本只用一种货币：界面上的金额只显示数字，首页「本月结余」卡片右上角标出当前账本的币种，其余页面不再出现币种符号、币种代码、单位后缀或币种胶囊。

- 记账、编辑、模板、退款、组合分账和各金额输入框不再出现币种选择轮盘、换算预览和单位后缀；新记的账直接落在当前账本的主币上。新建账本时仍可选币种，币种管理和汇率设置保持可用。
- 以前记下的外币明细只按账本主币金额显示一行数字；点开编辑时按主币金额回填，保存后按当前账本主币记录（原先的原币快照会被清掉，旧备份和旧 CSV 仍保留原字段）。
- 以前的外币模板无法安全换算：模板列表提示「旧外币模板，需重新保存」，不显示也不沿用旧数值；点用后按当前账本重新填写金额，可删除但暂时不能改名。
- 升级后首次打开会提示一次「虽然现在支持多个货币，但一个账本只能用一个货币」，点「知道了」后不再弹出。
- 跨账本对比只显示账本名和数字，不再拼币种代码；所选账本实际显示口径不同时提示「所选账本口径不同，数字不可直接比较」，不做换算。跨账本搜索按目标账本的金额位数显示。
- 0 位小数币种（如日元）在回收站、图表和迁移预览里不再显示 `.00`，回收站和金额输入按四舍五入到整数主单位显示。

已知限制（如实说明）：

- 原生悬浮窗和自动记账通知在 0 位小数账本上仍可能显示 `.00`，自动通知固定两位。
- 恢复/备份/云恢复的升级预览在拿不到候选库币种时，按当前已打开账本的币种位数（或两位）显示；跨 0/2 位混合账本的清理项共用同一个位数。
- 单币种是界面写入约定，不是数据库强制约束：旧版本客户端、CSV 导入、旧备份或复制/模板接口仍可能留下外币记录或外币模板；旧外币模板接口仍可读写。
- `currency_audit=1` 的旧非人民币只读账本仍按人民币（CNY）两位只读显示并保留提示。

决策与控制：ADR-0083（修订 ADR-0077 显示/轮盘口径，ADR-0081 注记）；显示守护见 `docs/maintenance/currency-display-allowlist.md` 与 `app/test/currency_display_guard_test.dart`，旧守护 `app/test/currency_ui_guard_test.dart` 保留。Rust 内部修正（回收站按显示小数位格式化、旧外币明细提取模板固定主币）已重建双 ABI 并刷新 `scripts/native-artifacts.lock`，公共 schema/DTO/FRB 签名/备份格式不变。

- 2026-12-18 | **自动记账规则包 v1 严格校验与去 GKD（ADR-0084，C3）**：规则包解析改为共享严格 JSON 扫描层（Rust/Dart 同序同限：1 MiB、gzip/zip 魔数、严格 UTF-8/单个开头 BOM、字符串感知 JSON5 探针、深度 32、字符串 4096 字节、集合 2000、数字文法/64 字节、重复键、孤立代理与尾垃圾），v1 校验按冻结规范固定字段顺序/未知键优先 `unsupported_rule_feature`/短路由首错；删除 GKD 专用结构、错误码与文案，JSON5 统一 `json5_unsupported`；`v1export` 只输出白名单字段并可被严格校验编译；`parseCheckUpdatePayload` 收紧到恰含 `id`/`version`；旧 wrapper 损坏时保持原字节、不进有效规则，同 id 重导/更新原子替换，含旧 wrapper 的 `.rstar` v3/v4 恢复不崩溃且可删除；新增 Rust/Dart 共读的 `docs/rules/test-vectors/validation-cases.json`（121 例，含 86 个必需 id）。重建双 ABI `.so` 并刷新 `scripts/native-artifacts.lock`；规范与示例未改。 | ✅ |

- 2026-12-19 | **多版本规则组与手选版本（ADR-0084，C4）**：版本证据 `VersionInfo` 贯通无障碍/通知/OCR/JNI/FRB DTO，Android 新增 `AppVersion`/`AppVersionCache`（成功 5 秒/失败 2 秒 TTL、64 项 LRU、包广播与回前台失效）；订阅应用按规范化版本约束分组输出 `RuleVersionGroupDto`，自动按 names→prefix→codes→none 优先级匹配，手动选择存 `[version:<app_key>]` 并跳过版本校验、失效回退自动、未知版本只匹配 none 组，忽略版本优先；详情页新增版本规则卡（选组/自动/回退/忽略提示/未知版本提示，三态写方保留/删除/规范写）；补齐 `docs/rules/test-vectors/{simulate,override}-cases.json`（55/19 例）与 Rust/Dart 消费测试，统一模板回退、金额/UTC+8 时间/订单号净化及 OCR 币种分层语义；重建双 ABI `.so` 并更新 lock。冻结规范与示例未改。 | ✅ |

- 2026-12-19 | **规则作者 Skill 与零依赖 Python 工具（ADR-0084，C5）**：新增仓库 Skill 源 `skills/rstar-rule-author/`（`SKILL.md` 6 步工作流与导航、`VERSION=1`、教程/证据采集/发布更新/排障、合法合成模板）及仓库内唯一 Python 实现（`validate_rule_pack.py`、`simulate_rule_pack.py`、`self_test.py` + 共享 `rule_common.py`/`rule_validate.py`/`rule_sim.py`）；严格 JSON/校验/模拟语义与冻结规范、Rust/Dart 一致，全部 130 条 validation、55 条 simulate 向量与 2 个示例通过，override 仅校验信封/必需 id/下限/形状。新增 `scripts/package_rule_skill.py`（临时目录顶层 `rstar-rule-author/`，规范 md 与 sha 文件逐字节原样复制无头注，改写 SKILL.md/教程中 `docs/rules/` 链接为包内相对路径，生成 `references/SOURCES.md` 与 `SHA256SUMS`，校验规范 sha，默认输出 `dist/rstar-rule-author-skill-v1.zip` 且不提交）与 `scripts/check-rule-skill.sh`（探测 `python3`/`python`/`py -3`、静态检查 `skills/**/*.md` 链接、解压后 `cmp` 规范 md/sha、校验 `SHA256SUMS`/包内链接、运行仓库根与解包内自测）并接入 `scripts/gate.sh`；同步 `docs/rules/README.md`、`docs/rules/CHANGELOG.md`、`docs/maintenance/{release,pitfalls}.md`。仅文档/工具改动，不改 Rust/Dart/原生库与 `.so`、不改 C0 规范/示例/sha 与 C3/C4 向量、不重编 APK。

- 2026-12-19 | **币种选择弹框全宽化 + 记账页时间/优惠/手续费成行（事项 65、67）**：币种轮盘改为与屏幕等宽的专属底部 sheet（`showModalBottomSheet` + Tokens：拖拽把手、顶 28dp 圆角、`Tokens.scrim` 遮罩；不复用/不改 `PickerSheet` API），删除锚定窄卡片与 `anchorRect/avoidBottom/anchorKey` 死参数，保留滚轮预览+确定与唯一标题/关闭入口，取消/遮罩/系统返回均返回 null 保持原币种；ADR-0077 §7 第 10 条按 owner 2026-12-19 决策正式修订。记账页时间由胶囊改为可点「时间」行（合并显示今天/日期+星期+补零时间），点开日期/时间二选一菜单分别调用现有 `showDatePicker`/`showTimePicker`；优惠/手续费有值各自独立成行（单 Text 完整串），未设置隐藏并由底部「更多」行展开、整页保存/再记后折叠；布尔/枚举胶囊保留并按支出/收入/转账/借贷可见矩阵守卫；新行入口统一 `_withSheet` 隐藏自绘键盘（含还款日行）。不新增 l10n 键、不改保存/回填/落库语义与 Rust/bridge/生成物。 | ✅ |

## 2026-12-19 分类复制与文案修复

- 跨账本复制分类时按名称（忽略首尾空格）在全部同类型分类中查重，目标账本已有的同名分类和来源里跨组重复的分类只保留一份，空白名称的组或分类会跳过并在完成提示里显示跳过数量。
- 复制分类默认会补齐转账档，不再只复制支出、收入和借贷分类。
- 复制失败时提示目标账本名称，并说明已写入部分会保留、可以重试，不再直接显示底层错误原文。

## 2026-12-19 联网汇率默认开启与首次隐私同意

联网汇率改为「同意后默认开启」，但在你明确同意前不会联网。首次启动时会依次看到升级提示、单币种提示，最后出现一次隐私同意对话框，说明只会向汇率源发送所选币种代码，不含账本、金额或个人信息。

- 新装用户和以前没动过联网汇率开关的老用户：首次启动会看到一次隐私同意，点「同意并开启」后联网汇率就是开启状态，无需再去设置里手动打开。
- 以前手动关掉过联网汇率的用户：保持关闭，不会弹窗打扰。
- 选择「取消」：记住你的决定，下次启动不再弹窗，也保持不联网；之后想用时可以到 设置 → 账本管理 里手动打开开关，会再次询问同意，同意后即可正常开启并保留你原来的自托管地址与汇率源顺序。
- 隐私同意对话框不能通过系统返回键或点击外部遮罩关闭，必须明确选择同意或取消。
- 同意说明中补充了之后可在 设置 → 账本管理 里关闭或重新开启；只发送所选币种代码、不上传账本、金额或个人信息的承诺不变。

## 2026-12-21 分类检查与重复清理

分类管理右上角菜单新增「检查分类」，用来主动查看并清理旧数据里可能存在的重复或异常分类。默认自带的分类保持原样；不同账单类型之间同名的分类是正常的，不会被当成重复。

- 无论是否选中分类组，都可以从右上角菜单打开「检查分类」；未选中分类组时，「重命名大类」和「删除」不可用。
- 检查范围是当前账本的全部类型，可以按类型筛选；结果只列出有问题的分类：同类型重名、空白或只含不可见字符的名称、找不到所属组或所属组已删除的分类，以及所属账本/类型与所属组不一致的分类。
- 每个有问题的分类只显示一行，同时列出它命中的全部问题；重复项按名称分组展示，孤儿和空白名称只放在异常项里。
- 可以逐项勾选，也可以「全选当前筛选」或「清空」；切换筛选会保留已选内容。跨账本归属异常的分类只展示、不可勾选，提示需手工或专项迁移修复。
- 存储账本只读或已删除时，检查结果只供查看，页面会显示只读提示，所有勾选和删除按钮都不可用，也不会提交删除。
- 删除前会弹出确认，说明将删除的一级组和二级分类数量（含连带删除的子分类），并提醒：一级组会连带软删名下分类，历史明细保留但分类不再可选，同账本回收站中组和其子分类需要分别恢复；孤儿分类恢复后若所属组仍未恢复，可能仍不可见并再次被检查出。
- 确认后整批生效或全部不改；如果期间数据发生变化会提示重新检查，并保留当前选择；成功后留在结果页刷新并提示已删除多少分类、还剩多少问题。
- 旧库已有重复不会被自动清理；复制分类仍会跳过已存在的同名项，不会清理目标库已有重复，也不会再新增重复。

## 2026-12-21 两个 Skill 的发布准备（item 78-A；不发布）

- 新增面向普通用户的 5 步快速上手页 [`docs/skills/quick-start.md`](../skills/quick-start.md)：区分能执行本地脚本的 Agent 与纯聊天云端助手、两类加载方式、两段可复制首条提示词与纯聊天限制、准备文件与合成示例试用、会/不会做什么、本地与云端隐私对比；同步加入 `docs/README.md` 索引，并作为 `QUICKSTART.md` 打进两个 Skill 包。
- 两个 Skill 的 `VERSION` 改为 SemVer（规则 `1.0.0`；转换 `1.0.0` 为基线、**不发布**，item 79-A 随图文包升 `1.1.0`）；新增 `scripts/skill-distribution.json` 记录 `slug`/`displayName`/`version`/`license`/`homepage`/`tags`/`summary`/`skillDir`/`entry`/`file`（`version` 必须与 `VERSION` 逐字符相等）。
- `scripts/package_rule_skill.py`/`scripts/package_import_skill.py` 输出 SemVer 文件名（如 `rstar-rule-author-skill-1.0.0.zip`），包内新增 `LICENSE`、`README.md`、`QUICKSTART.md`（链接适配），按名称排序递归复制全部源目录（嵌套目录纳入、拒绝符号链接/junction/其他 reparse point/特殊文件；Windows 上用 `os.lstat` 的 `FILE_ATTRIBUTE_REPARSE_POINT` 识别 junction，兼容 Python 3.8–3.11），保持确定性 ZIP、冻结规范/向量逐字节复制与 `SHA256SUMS`；规则包按每个 Markdown 在包内的实际目录用 `posixpath.relpath` 改写指向 `docs/rules/` 的链接，嵌套教程不会错层；`scripts/package_skillhub.py` 复用两打包器生成 SkillHub 变体（只改生成副本的 frontmatter，不写回源 `SKILL.md`），重算 `SHA256SUMS`、跑自测与链接检查，输出 `dist/skillhub/<slug>/` 与确定性 ZIP `dist/skillhub/<slug>-skillhub-<version>.zip`（三个打包器共用同一固定时间戳/权限、按路径排序的 ZIP 写入器）。
- `scripts/check-rule-skill.sh`/`scripts/check-import-skill.sh` 增加固定不可变冻结基线摘要（`docs/rules/**` 全量清单与 `docs/import/standard-ledger-v1.*`，先断言基线再 cmp）、版本/元数据一致、`LICENSE`/`QUICKSTART.md` 一致、全量源/包逐字节比较（Markdown 仅允许已知链接改写）、不允许额外文件/内容篡改/嵌套文件/符号链接/junction/reparse 负例（junction 负例模拟移除 `os.path.isjunction` 以覆盖 Python 3.8–3.11，并强制走 `lstat` 属性分支，不因主机限制 skip 漏过）、深层嵌套 Markdown 链接改写正负例、引用式/带空格/URL 编码链接解析，以及 SkillHub 目录与 ZIP 原始字节两次 `cmp`、解压后 frontmatter/SHA256SUMS/包内链接/self_test 校验；`scripts/gate.sh` 新增 `check-skill-metadata` 步骤。`docs/maintenance/release.md` 写明 GitHub 先发 + owner SkillHub 同步/回链流程（未执行任何发布动作），`docs/maintenance/pitfalls.md` 补充打包/版本/链接适配排错，规则作者 Skill 文档同步新文件名与包内容。仅 Skill/脚本/文档改动，不改 App/Rust/原生代码、不发布。

## 2026-12-21 统一联网总开关

设置里新增「联网控制」，用一个总开关统一管理应用会访问网络的功能。关闭后，之后不再发起新的网络请求；已经开始的请求或已经打开的授权页面可能继续到结束。

- 更新检查、汇率更新、节假日在线数据、阿里云盘、云备份、照片同步和规则订阅都会遵守总开关；相关页面会立即显示关闭原因，并可从关闭提示直接进入联网控制。
- 本地记账、本地备份与恢复、导入导出、本地订阅文件导入、缓存中的节假日数据仍可正常使用；各功能原来的子开关不会被总开关改写。
- 从备份或旧数据库恢复时，如果本机原本关闭联网，恢复后仍会保持关闭并给出提示；无法确认设置时也会先保持关闭，不会静默重新联网。
- 关闭前已经发出的请求不会被强行中断；重新开启后也不会立即补跑，只会等待该功能下一次正常检查或操作。

## 2026-12-21 带图片账单包 photo-package-v1 与转换 Skill 1.1.0（item 79-A；不发布）

- 新增 [ADR-0092](../adr/ADR-0092-standard-photo-ledger-package.md)（已批准/生效，79-A 公共 bridge API/DTO 评审通过）：冻结 `photo-package-v1` 导入 + 导出文件格式、`photos.csv` 4 列与导出按实际随包图片每行重编 `1..M`、`photos/` 零图缺省/空目录同义、`export-manifest.json` 固定字段/三类跳过/`invalid_refs` 固定整行损坏向量/跳过合计 ≤5,000 与严格 JSON ≤1 MiB、导出范围 `deleted=0 AND detail_type IN (0,1,2,3) AND from_src<>5 ORDER BY time_ms ASC,id ASC`、单张 >8 MiB 跳过 `photo_too_large`、空账本 0 行不产包、`required_export_bytes = ledger_csv_bytes + included_photo_bytes + 8 MiB`（含重复条目）、全部导入/导出 DTO 与 Bridge API 精确签名、会话状态机/取消/编号/回收/panic、写门与 `CURRENT` 锁顺序、`import_batches.source=photo_csv|photo_xlsx`、补图冲突 `conflict_rows`/`conflict_items`/`invalid_img_rows`（无 `invalid_img_items`、N 取 `conflict_rows`、两计数可重叠）与撤销/审计 schema、错误码与 §0.1 冻结 l10n 文案；`docs/adr/README.md` 新增 0092 行并把 ADR-0088 状态订正为已落地（不改 0088 正文）。
- 新增唯一规范 [`docs/import/photo-package-v1.md`](../import/photo-package-v1.md) 与 `.sha256`（UTF-8 无 BOM + LF，导入+导出同一契约），`skills/rstar-ledger-converter/references/` 逐字节副本与校验和；新增小白流程 `references/photo-workflow.md`、固定 3 列映射模板 `templates/photo-mapping-template.csv`、合成示例 `examples/photo-mapping-sample.csv`、`examples/photos-sample/`（极小 PNG/JPEG/WebP）与可确定性重建的 `examples/photo-package-sample.zip`。
- 转换 Skill 升 `1.1.0`（`VERSION` 与 `scripts/skill-distribution.json` 同步）：新增 `scripts/build_photo_package.py`（导入制作：0 行拒绝、3 列映射/行号/顺序/路径/魔数/限额校验、重名冲突拒绝、`--strip-metadata` 去 JPEG EXIF/XMP、PNG `eXIf`、WebP EXIF/XMP 后重算 SHA-256）、`scripts/export_photo_package.py`（导出制作：固定 `ledger.csv` BOM+CRLF、`photos/r<行>/<序>_<sha>.<ext>`、三类跳过与重编、严格 manifest 字节预检、超限 `export_limit_exceeded` 无半成品、空账本不产包）、`scripts/validate_photo_package.py`（导入/导出统一离线校验：结构/限额/路径/魔数/哈希/行号/顺序/孤儿/ledger 兼容性、零图两形态、严格 manifest ≤1 MiB/固定字段/位置类型/脱敏 `key`/整行损坏固定向量、5,001 条报 `PHOTO_PKG_ERR:invalid_export_manifest`）；`scripts/ledger_common.py` 增加共享常量/路径/魔数/严格 JSON/img_json 分类/元数据去除/确定性 ZIP 写入与映射读取；`test-vectors/photo-cases.json` + `self_test.py` 覆盖 73 条图文包向量（含 3 图缺 1 重编往返、整行损坏固定 1 条、5,000 通过/5,001 与 manifest >1 MiB 导出/导入双侧拒绝、单张 >8 MiB 跳过、零图缺省/空目录、全部跳过、0 行、脱敏 `key`、补图 `{"s":[]}`/混合有效+非法/损坏值、EXIF 去除、合法高压缩比 XLSX、压缩比炸弹/加密/重复路径/穿越/HASH 错/孤儿等负例）与冻结导出整句「导出的第 N 条流水 · 位置未知（图片记录损坏） · 文件名 · 原因」模板。
- 门禁/打包：`scripts/package_import_skill.py` 同时逐字节验证并打包两份规范（SOURCES 记录两个 sha），`scripts/check-import-skill.sh` 保持 `standard-ledger-v1` 固定基线常量不变，新增 photo 规范副本 `cmp`/SHA-256/LF 负例、必需文件与示例校验；`scripts/gate.sh` 新增 `check-photo-package` 步骤（示例包离线校验）；`docs/skills/quick-start.md` 增补图文包合成示例命令与链接，`docs/README.md`、`docs/maintenance/{pitfalls,release}.md` 同步 1.1.0 工具/验证/不发布说明。仅文档、Skill 脚本/示例/向量与门禁改动，不改 App/Rust/bridge/生成物/依赖，不改 `standard-ledger-v1.md`/`.sha256` 与冻结副本；不建 tag/Release、不发布 SkillHub。

## 2026-12-22 Storage 图文包导入引擎（item 79-B1）

- 新增 storage 导入引擎 `photo_package.rs`：严格校验 `photo-package-v1` 的 ZIP 路径/白名单/限额/加密与符号链接/压缩比、`ledger.csv|xlsx`、`photos.csv`、可选 `export-manifest.json`（字段、类型、与实际包统计的一致性及整行损坏固定向量）、图片魔数与 SHA-256；锁外流式 staging 到 `.import-staging/<session_id>/`，最终短临界区复检指纹/补图目标/`CURRENT` 代数，按内容寻址名 `import_<64hex>.<ext>` 原子落位并在同一短事务提交；失败回滚并清理本次落位新文件与 staging，复用文件不删。
- 补齐补图（`SupplementExisting`）与审计撤销：探测冲突摘要分别统计 `conflict_rows`（含至少一个有效图片引用的行，`conflict_items` 最多前 200 条）与 `invalid_img_rows`（含非法/损坏引用或结构、可重叠，只给总数），`NULL`/空串/`{"s":[]}` 不计数；补图只更新既有明细的 `img_json` 并记录 `photo_supplement_ops`/`photo_supplement_items`，撤销只移本次新增键、保留人工与其他补图键、保护性拒绝人工改动，并在提交后删除仍无引用的本次新增文件；`list_photo_supplements` 返回含已撤销记录的审计列表；新增幂等审计表迁移与 `prune_import_orphans` 当前书当前代孤儿回收（1 小时阈值、保护软删引用与活跃会话）。
- `tabular_import.rs` 拆出 `prepare_commit`/`apply_prepared_commit`（旧 `commit_rows` 保持签名与行为），导入复用同一次预校验避免映射/指纹 TOCTOU；`photo_sync.rs` 复用 `CURRENT_PUBLISH_LOCK` 提供当前代写锁、staging 原子落位与孤儿清理 helper；全部为合成数据回归（含 200/201 冲突边界、混合有效+非法引用、纯损坏值、`{"s":[]}`、manifest 5,001 条、补图撤销与并发 `CURRENT` 发布）。仅改 storage 层与项目史，不改 bridge/DTO/FRB/Dart 生成物/`.so` 或旧 CSV/XLSX 导入导出语义。

## 2026-12-22 Bridge 图文包导入 API（item 79-B2；不发布）

- `crates/rstar-bridge/src/api.rs` 按 ADR-0092 冻结 DTO/API：`PhotoImportModeDto`/`PhotoImportStateDto`/`PhotoImportReportDto`/`PhotoImportConflictRowDto`/`PhotoImportProbeDto`/`PhotoImportSessionDto`/`PhotoSupplementDto`/`PhotoImportProgressDto`/`PhotoImportUndoReportDto` 与 `photo_import_probe`/`photo_import_begin`/`photo_import_poll`/`photo_import_cancel`/`cleanup_photo_import_orphans`/`undo_photo_supplement`/`list_photo_supplements`，不新增 `invalid_img_items`，不改既有 `ImportReportDto`/CSV/XLSX API。
- `api_impl/photo.rs` 实现导入会话表（`session_id` 从 1 单调递增不复用、终态保留 10 分钟、同类型单会话 `import_busy`）、非阻塞 poll/cancel（仅 `Running→Canceling`，`Finalizing`/终态忽略取消、未知/过期 `session_not_found`）、锁外 worker 解析/staging 与 `catch_unwind` panic→`Failed`+`internal_error`；worker 进入最终临界区前切 `Finalizing`，只调用一次 `with_writable_book_resolved_gate` 完成复检/落位/短事务（`current_live_book_for_write` 无未删账本返回 `no_current_book`）。`cleanup_photo_import_orphans`/`undo_photo_supplement` 各自单次写门，`list_photo_supplements` 仅只读 `with_conn`；`photo_import_report_dto` 映射 storage 报告与 `CsvRowIssueDto`。
- `photo_import_begin` 调用线程只做 `preinspect_photo_package` 短预检（流式唯一 ledger 的 kind/SHA-256、中央目录 `photos/**` 计数/解压字节与可判定的安全/限额，不解压/哈希图片、不写 staging/DB）、`available_bytes >= total_uncompressed_bytes + 8 MiB + 32 MiB` 边界、并发上限与只读 `with_conn` 查询：`New+allow_duplicate=false` 命中活跃批次指纹沿用 `CSV_ERR/XLSX_ERR:duplicate:` 拒绝，`allowDuplicate=true` 仅作为新批次再导入、不当补图；`SupplementExisting` 无匹配 `supplement_batch_not_found`、`conflict_rows>0 || invalid_img_rows>0` 直接 `supplement_target_has_photos` 且不 spawn/不写 staging；`source_file_name` 清洗与补图审计写入沿用 79-B1 storage 规则。
- storage 新增纯增量适配 `preinspect_photo_package`/`probe_preinspection_summary`（不改 `inspect_photo_package`/导入行为），`scripts/check-write-gates.py` 增加 79-B2 冻结名/只读名/worker 最终闭包单次写门与 panic 清理静态断言、废弃旧名 `import_ledger_photo_package` 检查及脚本自测；FRB 生成物（`frb_generated.rs`、Dart 四文件）、双 ABI `jniLibs/*/librstar_bridge.so` 与 `scripts/native-artifacts.lock` 按规范重生成；bridge 合成回归覆盖冲突计数/200 截断、begin 竞争拒绝、取消/过期/并发/panic、空间精确边界、补图审计撤销、`source_file_name` 清洗截断、重复指纹、行级错误零写入与无当前书/切书/跨账本语义。

## 2026-12-22 图文包导入复核闭合（item 79-B2 修订；不发布）

- Bridge 公开 photo 入口统一错误归一化：`photo_import_probe/begin/poll/cancel/cleanup_photo_import_orphans/undo_photo_supplement/list_photo_supplements` 的消息从 storage 的 `非法数据: PHOTO_PKG_ERR:<code>` 重建为以 `PHOTO_PKG_ERR:<code>` 开头；无稳定码的 `文件 IO 错误` 映射 `PHOTO_PKG_ERR:photo_storage_error`，其他异常映射 `PHOTO_PKG_ERR:internal_error`；`CSV_ERR:/XLSX_ERR:duplicate:` 账本重复错误保留并归一到自身前缀。新增 `normalize_photo_bridge_error_maps_storage_prefixes`、`public_photo_errors_start_with_stable_code`、`xlsx_ledger_duplicate_reports_xlsx_err` 回归，已有 probe/begin/cleanup/undo/list 断言改为 `starts_with`。
- Storage 最终落位改为 RAII `PlacedFilesGuard`：仅 `tx.commit()` 成功后 disarm，正常失败或落位后提交前 panic 时由 `Drop` 删除本次新落位的 `import_<64hex>.<ext>` 文件（staging 仍由 `StagedPhotoPackage::Drop` 清理、事务由 rusqlite 守卫回滚）；新增 `panic_after_first_place_cleans_final_files_staging_and_db` 断言 DB/staging/最终文件零残留。
- 孤儿清理在写门内、与 `begin` 新会话登记共享 `IMPORT_SESSION_REGISTRATION_LOCK` 后重新取活跃会话集合，消除清理快照与新建会话的竞态；新增 `cleanup_protects_session_started_before_gate_entry` 并发回归。另补 `undo_delete_failure_reports_photo_storage_error`（提交后删文件失败返回以 `PHOTO_PKG_ERR:photo_storage_error` 开头的错误，审计保留 `undone_at_ms`，残留由 cleanup 回收）；未改 `scripts/gate.sh` 的既有写门审计接线缺口。

## 2026-12-22 记账时间改用两行滚轮选择（Item 73A）

记账页点时间后不再先弹「日期 / 时间」二选一菜单，而是直接打开两行五列的滚轮：上排拨年、月、日，下排拨时、分（24 小时制）。打开滚轮时自绘金额键盘先收起，取消或关闭后恢复；取消、点遮罩或按系统返回都保留原来的时间，只有按确认才把新时间写成所选分钟的整点（秒和毫秒清零）。英文界面列头为 Year / Month / Day / Hour / Minute，不显示 AM/PM 或上午/下午。

- 记账页、悬浮窗与草稿编辑页共用同一套 `showDateTimeWheelPicker`；调用方在打开前必须创建并传入 `DateTimeWheelExitController`，遮罩、系统返回、取消、旋转和确认都经同一道退场门，只发一次关闭信号、最多 pop 一次，不误关底层页面。
- 滚轮按调用时外层安全区计算布局，窄屏/大字体下五列和按钮可达；确认产生的新值按本地日历归零到分钟整点。

## 2026-12-22 自动记账悬浮窗可在面板里直接改时间（Item 73B）

自动记账悬浮窗（无障碍服务里的记账面板与快速记账入口）现在可以直接点时间行改时间：弹出的是和记账页同一套 Flutter 滚轮，确认退场后面板里的时间才更新；取消、点遮罩或系统返回不改变时间，也不会关掉面板。新打开的面板默认取当前分钟整点（`panelOpenMs`），已有草稿里带秒/毫秒的历史时间默认原样保留；面板「存草稿」不写回新选时间，确认保存时才按最终时间入账。

- 不新增窗口、Activity、权限、资源或依赖：在既有无障碍悬浮窗内放一个透明 Flutter 视图（`FlutterTextureView` 设透明），原生侧只保留一层 32% 遮罩且从打开到清理全程不撤，Dart 侧只画透明触摸拦截层，不叠加第二层暗色。
- 悬浮窗面板状态交给纯 Java 的 `DateTimeOverlayState`：首次按需启动 Flutter 引擎，收到 `overlayReady` 后只执行一次次入口；暖会话复用引擎，坏引擎下次销毁重建；`open` 发出后收到 `interactive` 即取消 5 秒启动超时，关闭从 `closing` 起算 3 秒超时，超时与终态先到先清一次。宿主直接清理（加载层点击/超时/release/dismiss/detach）仅在已发过 `open` 时先发 `abort` 再移除视图，冷启动未发 `open` 不碰 Dart 通道。
- 系统 BACK 分三段收口：路由未推入时在 Dart 侧失效会话并直接取消；路由已推入但滚轮未首帧/就绪时只排队；可交互后经同一个 `DateTimeWheelExitController` 只发一次关闭信号并最多 pop 一次，关闭阶段重复 BACK 立即返回、不转发也不重复 pop。旋转只在启动/可交互阶段且真实尺寸或方向变化时按取消关闭，关闭中/空闲中旋转不影响终态，重开时按新方向重算安全区（`root.rootWindowInsets` 按 API 30+ / 28–29 / 24–27 分支）。
- 时间写入统一走 `confirm_draft_on_at` / `quick_entry_on_at` 时间契约：草稿原有正数时间逐毫秒保留，没有有效时间才回退正数当前时间；快速记账拒绝非正数时间并校验本地日期，明细时间、汇率日期与审计更新时间的口径相互分离。设计与公开边界记录在 [ADR-0093](../adr/ADR-0093-flutter-overlay-time-picker.md)。改完桥接层后重新生成 FRB 绑定、重编双 ABI `librstar_bridge.so` 并刷新 `scripts/native-artifacts.lock`。

## 2026-12-22 草稿箱编辑弹层可直接改时间（Item 73C）

在自动记账页草稿箱点「编辑并确认」后，弹层新增「时间」一行，点开是同一套日期时间滚轮。确认改时间并保存后，明细时间写成所选分钟整点（原秒/毫秒清零）；没有打开滚轮、只改金额/备注、取消、点遮罩、按系统返回或普通确认，都保留草稿原时间、逐毫秒不变；普通「存草稿」仍不写回新选时间。

- `auto_confirm_draft` 公开调用新增 `occurredAtMs`：正值作为新发生时间交给底层 `confirm_draft_on_at(..., Some(ms))`，`<=0` 交给 Rust 保留草稿原时间或回退当前时间；未修改的历史原值（含秒/毫秒）走原毫秒路径，不按分钟归零。
- 先更新 ADR 记录新契约与「确认新时间会清零历史秒/毫秒、精度到分钟」的已接受后果，再重新生成 Rust/Dart FRB 绑定、重编双 ABI `.so`/刷新 lock；与其它桥接改动并发合并时，以合并后的源码重新生成全部生成物，不手改生成文件。

## 2026-12-22 Storage + Bridge 图文包导出（item 79-E；不发布）

- 新增 `crates/rstar-storage/src/photo_export_package.rs`：按 ADR-0092 只读 `photo_export_probe(book_id, utc_offset_ms, exported_at_ms)` 与导出快照/扫描/流式写入引擎。复用 `tabular_import.rs` 标准导出查询口径（`book_id`/`deleted=0`/`detail_type IN (0,1,2,3)`/`from_src<>5`/`ORDER BY time_ms ASC, id ASC`）与 18 列 CSV 格式化；`img_json` 纯 Rust 严格解析区分合法相对键、非法元素与整行语法损坏，脱敏为固定 `invalid_refs`（整行损坏固定 1 条 `key=""`/`None`/`None`/`invalid_img_json`）；单张 >8 MiB 跳过 `photo_too_large`、缺图/读取失败按 `missing`/`read_error` 跳过，缺图/不可打包/坏引用三类合计 ≤5,000 且 `photos.csv` 按实际随包图片每行连续重编 `1..M`；同图多行/多顺序各写一条（`photo_bytes` 含重复条目）；manifest 与 probe 共用最终严格 JSON 序列化，≤1 MiB；限额（行 50,000/图 2,000/解压图 128 MiB/ZIP 64 MiB/条目 2,500）超限 `export_limit_exceeded`，空账本 probe 全 0 回显 `exported_at_ms`、begin `no_ledger_rows` 不建 `.part`；`referenced_photos>0` 且当前照片代非法/缺失 `invalid_current_generation`，0 引用不要求照片代；不存在/已删账本 `book_not_found`。
- 导出流式写 `out_path.part`：`ledger.csv`（UTF-8 BOM+CRLF 标准 18 列）、`photos/r<数据行号>/<图片顺序>_<sha256>.<ext>`（魔数判 jpg/png/webp、内容寻址、固定时间戳/权限、图片 Stored 文本 Deflated、零图不建 `photos/` 目录条目）、`photos.csv` 4 列、`export-manifest.json`；写入前复核字节数与内容哈希以应对快照后并发删除/替换，进入 `Finalizing` 前可取消，之后禁止取消；flush/sync 后 `rename` 原子落位并 Done，失败/取消/panic 清理 `.part`，不改/不删既有照片或 DB。
- Bridge：`api.rs` 按冻结契约新增 `PhotoExportStateDto`/`PhotoExportProbeDto`/`PhotoExportSkippedPhotoDto`/`PhotoExportReportDto`/`PhotoExportSessionDto`/`PhotoExportProgressDto` 与 `photo_export_probe`/`photo_export_begin`/`photo_export_poll`/`photo_export_cancel`；`api_impl/photo.rs` 实现独立导出会话表（独立单调 `session_id`、同类型并发 1 `export_busy`、终态保留 10 分钟回收、未知/过期 `session_not_found`）、非阻塞 poll/cancel（仅 `Running→Canceling` 返回 true，`Finalizing`/终态/重复 false）、调用线程仅短 `with_conn` 取快照后释放锁、导出路径限制在 App 临时/缓存目录且不落照片目录、精确空间边界（`available_bytes < required_export_bytes` 才 `insufficient_space`）、锁外 worker `catch_unwind` panic→`Failed`+`PHOTO_EXPORT_ERR:internal_error` 并清理 `.part`；公开入口错误统一归一化为 `PHOTO_EXPORT_ERR:<code>` 前缀（去 StorageError 前缀，无稳定码 IO→`export_write_error`、其余→`internal_error`）。
- 写门审计：`scripts/check-write-gates.py` 将 `photo_export_probe/begin/poll/cancel` 登记为只读无写门函数，断言探针/begin 走 `with_conn` 快照、begin 走 `scan_photo_export_snapshot` 与锁外 worker、worker 具备 `catch_unwind`/清理路径且均无 DML/`with_writable_book_resolved_gate`，并补正负自测；保持既有 61/61 矩阵与 79-B2 审计通过。
- 生成物与验证：FRB 重生成 `frb_generated.rs` 与 Dart 四文件；重建 arm64-v8a、x86_64 `librstar_bridge.so` 并刷新 `scripts/native-artifacts.lock`；storage/bridge 合成回归覆盖多行多图/同内容复用/缺图/单张超上限跳过/`not_include`/转账借贷/系统/退款/软删排除、3 图缺 1 重编有序、整行损坏固定向量、非法元素、零图包/全缺图包、空账本、probe/begin manifest 字节一致、各限额边界、空间精确边界、`book_not_found`/`invalid_current_generation`、并发/取消/Finalizing/过期/panic/清理与 `rename`、输出确定性、现有 `inspect_photo_package`/导入往返；`bash scripts/gate.sh` 全绿（含 Rust workspace、Flutter analyze/test、check-native、check-write-gates、check-docs 与技能/图文包自测），Android debug 目标构建通过。仅改 storage/bridge/生成物/`.so`/写门审计与本记录，不改导入契约、UI/l10n 与旧 `export_csv`/`export_xlsx`/`export_photos_zip`。

## 2026-12-22 App 图文包导入/导出界面、进度取消与补图审计（Item 79-C）

- 导入页新增「导入带图片的账单包（ZIP）」：系统文件选择器取 `PickedFile.name` 作为 `source_file_name`，只读 probe 后确认页展示图片/解压量、空间与匹配批次（文件名/导入时间/行数）；probe 加载可取消且迟到结果不弹确认页、不调 begin。补图冲突先显示冻结 `photoSupplementConflict`（N=`conflict_rows`、M=`invalid_img_rows`，含「（无法读取图片记录）」/"(photo records could not be read)"），补图主操作禁用；有效冲突行最多列 200 条且仅 `conflict_rows > 200` 标「仅列前 200 行」；begin 竞争命中用 `photoSupplementConflictFallback` 不造 N/M。`New+allowDuplicate=false` 重复命中展示既有批次并可进入补图或显式作为新账单导入；`supplement_batch_not_found` 说明补图要求原账单文件字节完全一致。导入前按 `total_uncompressed_bytes + 8 MiB + 32 MiB` 与 `storageFreeBytes` 校验照片卷（跨卷另查缓存卷），空间不足或查询失败在 begin 前拒绝。
- 导入/导出会话按 `Running/Canceling/Finalizing/Done/Failed/Canceled` 统一映射：200ms 轮询显示图片/流水进度，`Running` 可取消，`Canceling`/`Finalizing` 禁用并显示对应文案；`cancel()==false` 后立即 poll 按即时状态显示，仅 `Canceled` 报取消成功；页面退出调用 cancel，导入缓存副本在终态后清理。导入结果展示成功/部分/0 行/issue（沿用 `CSV_ERR:/XLSX_ERR:` 映射）与补图目标/撤销入口；批次列表可打开补图审计（含已撤销记录的时间/行数/源文件名/状态）并再次确认撤销，确认框使用冻结后果文案，结果展示 affected_rows/removed_keys/removed_files；提供「清理导入残留图片」入口。
- 导出页保留旧「导出图片 ZIP」入口并注明「仅图片打包，含 manifest.csv；不含账单表/行映射」，新增「导出带图片的账单包（ZIP）」：`photoExportProbe` 保存回显 `exported_at_ms` 并在 begin 前校验一致；0 行提示「无业务流水可导出」，不确认/不调 begin/不写文件；超限只显示 `export_limit_exceeded` 固定上限文案；确认页展示范围/行数/图片/三类跳过/空间与冻结隐私文案，`storageFreeBytes(tempDir)` 严格小于 `required_export_bytes` 拒绝、等于通过。SAF 保存区分成功/用户取消/保存失败，取消保存不等于导出取消，临时包保留供再选位置/重新导出并在成功、离开页面、重新导出或取消/失败时清理（含 `.part`）。结果先列缺图/不可打包/记录损坏三类明细再显示成功状态，K 优先 `source_order` 再取 `source_index + 1`，整行 `img_json` 损坏整体显示「位置未知（图片记录损坏）」，不显示原始 key/内部字段/reason 码；主文案区分零图、全跳过、正常/部分包含，部分成功不显示纯成功勾。
- `l10n.dart` 枚举全部 `PHOTO_PKG_ERR:<code>`/`PHOTO_EXPORT_ERR:<code>` 中英文日常短句与脱敏未知兜底，主界面不显示稳定码/内部字段/原始 key/reason 码，诊断区仅显示脱敏码；owner 冻结英文文案保留在 `RstarStringsEn` 内并纳入术语守卫扫描，`app/test/l10n_test.dart` 只对完整冻结句做精确白名单豁免，其他 ledger/record 扫描照旧；同时补齐 §0.1 规则联网 5 个冻结 key（`rulesConsentSummary`/`rulesStopSemantics`/`rulesWithdrawInFlight`/`rulesReagreeKeepSwitches`/`rulesNetworkPaused`）中英文逐字基线。`PlatformChannel.storageFreeBytes` 与 `MainActivity` 的 `StatFs` 最小胶水不新增权限。测试新增 `app/test/photo_package_test.dart` 并扩展 `import_export_page_test.dart`/`platform_channel_test.dart`，覆盖 l10n、导入 probe/确认/冲突 200 与 201/纯损坏冲突/重复/竞争/空间/取消即时映射/撤销审计、导出 probe/0 行/超限/时间戳（含 begin 实参不一致）/空间边界/三类跳过/整行损坏/SAF 三态/导出中退出清理与临时文件清理；仅改 App UI/l10n/平台通道胶水/测试与文档，不改 Rust/bridge/FRB/生成物/`.so`/无障碍/Manifest/权限/Gradle/依赖。
- 验收状态：定向测试（含 `l10n_test`）与 `flutter analyze` 通过；完整 `bash scripts/gate.sh` 通过（`GATE_EXIT=0`）；Android debug APK 构建成功（`flutter build apk --debug --no-pub` → `√ Built build\app\outputs\flutter-apk\app-debug.apk`）。未发布；未做 release 同签名真机导入/导出/补图撤销冒烟（遵守不覆盖用户数据：设备可连但未安装、未清数据、未改库），该项待 owner 明确确认后在专用测试数据环境补验。

## 2026-12-22 带图片账单包导入、导出、补图与撤销（item 79；Skill 1.1.0 准备，未发布）

现在可以把带图片的账单打成一个 ZIP 包，换设备或留备份时一起带走，也可以从这样的包把账目和图片重新导入 R星记账。

- 导入时先只读检查手机空间和包内图片，再让你确认；符合条件的标准账单可以导入为新账单，之前导入过的同一份账单还可以补上图片。补图后可在成功卡片或导入批次里看到并撤销这次补图：只移除这次补上的图片引用，没有其他记录使用的图片文件会从手机里删掉，人工改过的记录不会被悄悄覆盖，撤销记录会保留。
- 导出时会把当前账本的全部业务流水和能打包的图片放进同一个 ZIP；已删除、系统对账和退款系统行不会导出。缺图、格式不支持（含大于 8 MiB 的单张图片）或图片记录损坏的条目不会拖垮整包，而是逐条列明原因，再次导入时不会凭空生成图片。
- 图片在包内按实际放入的顺序重新编号，原位置和缺图等信息保留在导出清单里。缺图、不可打包和记录损坏三类合计最多 5,000 条，清单最多 1 MiB；导入和导出用同一套上限。没有业务流水时不会生成空包（手机会提示「无业务流水可导出」）。
- 保存和隐私：导出包只保存在你选择的位置，App 不会自动上传；如果保存到网盘或同步文件夹，是否上传由该服务设置决定。导入后原图保存在本机，若已开启云盘照片同步会按现有设置上传。图片里的 EXIF/GPS 信息不会自动清除，分享前请留意。
- 转换 Skill 1.1.0 已准备好在本机制作、导出和校验带图片账单包，并通过与 App 的双向互导和往返自测；规则作者 Skill 保持 1.0.0。**两个版本目前都还没有发布到 GitHub 或 SkillHub**，等验收完成后由仓库 owner 按发布流程统一发布并核验下载链接。

## 2026-12-22 导入导出页精简与 Skill 下载链接预留（Item 90）

- 导入段：来源卡保留标准账单与带图片账单包入口（副标题限一行），旧账单转换提示压成卡内短说明；18 列字段清单与不随标准表往返说明收进「标准表列（18 列）」可展开详情，默认不铺开。
- 导出段：分组标题改为「导出内容」，CSV/XLSX/图片 ZIP/图文包入口副标题限一行并缩短；保留旧图片 ZIP 与图文包入口及冻结说明，不改导入导出流程、确认页、进度取消、SAF 或错误码展示。
- 新增 `app/lib/src/skill_links.dart` 集中常量与 `SkillLinksCard`：规则 Skill 1.0.0 与账单转换 Skill 1.1.0 各预留 GitHub、SkillHub 两个复制按钮，URL 可空且仅接受绝对 HTTPS；GitHub 与 SkillHub 链接都等 owner 发布并核验后回填，未填前保持 null、按钮禁用并显示「链接准备中」，不复制占位或假链接；复制只写剪贴板并轻提示成功或失败，不打开链接、不联网、不新增权限。
- 冻结文案（冲突补图及兜底、导出上限、整行损坏位置、SAF 隐私两段、撤销后果、取消两态、0 行/三类跳过/成功主文案、错误码短句）保持不变；`photo_package_test`、`import_export_page_test`、`l10n_test` 与新增 `skill_links_test` 覆盖中英文及空/填 URL 状态。

## 2026-12-22 悬浮记账面板统一为 Flutter 的 ADR 与旧 ADR 关系（Item 89-0）

- 新增 [ADR-0094](../adr/ADR-0094-unify-record-panel-ui.md)：owner 2026-12-22 在 Orca item 89 批准按最终方案开工，记录无障碍 `TYPE_ACCESSIBILITY_OVERLAY` 单窗口与首帧顺序、自动/快速共用共享 Flutter 面板与独立操作栏、`RecordPanelHost`/`RecordPanelState`/`SaveOperation` 与三释放路径、`rstar/record_panel` 通道与 `nativePanelData` 内部 JSON 升版、分类预解析与首页常用规则、SPIKE-1 阻塞门、不做静默原生回退以及回滚/数据前向与后向冒烟；本卡只改文档，不改业务代码、不重编。
- 在 ADR-0020/0024/0037/0066/0073/0077/0078/0079/0083/0093 的状态行补充 ADR-0094 取代/保留条款并更新 ADR 索引：界面与原生面板 UI、旧 `auto_panel/common_*` 偏好及自动面板时间 overlay 传输的对应部分由 ADR-0094 取代，窗口类型/锁屏/业务/JNI/Rust 落盘/单账本主币与共享滚轮等合同保留。

## 2026-12-22 转换 Skill 严格账本上下文与冻结 photo-package-v1 文档勘误（Item 94-C2）

- 转换 Skill 的 `validate_ledger_table.py`、`build_photo_package.py`、`export_photo_package.py`、`validate_photo_package.py` 统一强制必填严格 `rstar-book-context.v1` 的 `--ledger-context`；缺 context 退出 2 并输出 `context_required`，成功输出带 `mode:"strict_context"` 与 `deliverable:true` 的紧凑 JSON；`csv_xlsx_convert.py` 删除 `--allow-nonstandard-header` 并改为原子写。
- 冻结规范 `docs/import/photo-package-v1.md` 仅作文档勘误：§11/§13 CLI 示例补 `--ledger-context`、§11.4 输出说明改为严格 JSON 形状；格式、字段与值域未改。同步重算 `docs/import/photo-package-v1.sha256` 与 Skill 副本及其 `.sha256`，`standard-ledger-v1.md/.sha256` 保持不动。

## 2026-12-22 导入完整性四份 ADR 获 owner 批准入库（Item 93）

- 新增 [ADR-0095](../adr/ADR-0095-standard-ledger-v2-and-export-preflight.md)（标准账本 v2 与导出前预检）、[ADR-0096](../adr/ADR-0096-import-row-skip-and-batch-undo.md)（导入预检确认后的坏行跳过与批次撤销修订）、[ADR-0097](../adr/ADR-0097-account-init-package.md)（账户初始化包）、[ADR-0098](../adr/ADR-0098-import-missing-items-confirm-and-create.md)（缺失项确认后自动新建）：owner 2026-12-22 已拍板 Q2/Q3/Q4/Q5 并批准四份 ADR 正式入库，状态均为 Accepted，基线当前 main `ce80198`。
- 更新 `docs/adr/README.md` 登记 0095–0098；保留四份 ADR 的决策、契约、影响文件面、测试验收、备选与否决理由及回滚，跨 ADR 引用与文件命名统一为正式 ADR。本卡只改文档，不改业务代码、规范字节或其他草案，不重编。

## 2026-12-23 悬浮记账面板统一切到 Flutter 并退掉旧原生界面（Item 89-5）

- 自动记账与通知栏「+」快速记账的悬浮面板现在共用一套 Flutter 面板：旧的原生面板、分类选择器、照片来源/确认弹窗、独立时间浮层及旧测试已删除；旧面板的偏好不再使用，服务连接时清理。
- 面板有可见的加载壳、错误壳与重试/关闭按钮；加载/打开失败、面板失联、保存失败或保存结果未知都有明确提示，不再黑屏或静默失败。结果未知时只提示先查账、不能误重试；快速记账不会自动重发。
- 自动模式点头部 ✕、遮罩或返回只关闭并保留草稿，只有操作栏「取消」会删草稿；常用分类与最近备注跟首页设置一致。时间滚轮仍共享同一套组件，旋转时只关闭时间选择、面板输入与时间旧值保留。
- 输入法遮挡按系统版本区分处理（Android 11+ 走 Flutter 自己的键盘 inset，Android 10 及以下由宿主补发键盘高度），面板支持系统复制粘贴与返回键先收键盘；原生的加载/错误壳与通知文案保留中英文成对资源。
- Rust 侧删掉旧面板标签字段与死文案键并重编双 ABI `.so`、刷新原生产物锁与 FRB 绑定；维护文档、旧 ADR 状态注记与自动记账验收矩阵同步更新。

## 2026-12-23 标准账本 v2 与导出前预检（Storage，Item 93-P2-2）

- 新增 `crates/rstar-storage/src/tabular_v2.rs`：识别 `#rstar-standard-ledger-v2` 版本标记与精确 29 列表头，未知 `#rstar-standard-ledger-` 版本返回 `standard_ledger_version_unsupported` 且零写入；v2 普通行复用 v1 校验并落库新字段，退款子单/差额行按父行键重建父子关系、重算父单 `refund_amount_cents`、组合组以首行新 id 为锚点，同批写入 `from_src=4` 普通行与 `from_src=5` 退款行并统一归属 `import_batch_id`，结构/业务重复错误整单稳定拒绝，行级错误走报告零写入。
- 新增 `crates/rstar-storage/src/export_preflight.rs`：只读预检 `export_preflight(book_id, start_ms, end_ms, scope)` 统一服务 CSV/XLSX/图文包，实现五类阻塞矩阵（`export_ref_deleted`、`export_currency_unusable`、`export_currency_snapshot_missing`、`export_group_missing`、`export_loan_role_unresolved`、`export_refund_inconsistent`、`export_refund_combo_overlap`）、warning 聚合与九类 v2 触发原因码；blocking 以 `EXPORT_ERR:<code>` 稳定顺序返回且写文件前零文件。
- `csvio.rs` / `xlsx_import.rs` / `xlsx_export.rs` 接入 v1/v2 版本识别与自动整文件导出（默认仍 v1，触发时 v2），既有导出签名保持兼容并新增含预检元数据的 outcome；`photo_export_package.rs` 在写包前复用同一预检，v2 触发内容以 `export_photo_package_v2_required` 拒绝。
- 新增 `crates/rstar-storage/tests/standard_ledger_v2.rs`（12 个回归）覆盖默认 v1、退款组往返与批次撤销/重导、`is_reimburse`/残留 `bx_state` 触发矩阵、组合/借贷方向/对方金额/还款日/手续费/导入键、导入键重复冲突、版本与结构拒绝、预检五类矩阵零文件、范围裁剪 warning、时区与 XLSX 往返；同步修正既有合成夹具（VND 汇率非正、退款父单累计、缺引用/`bx_state` 不一致）以符合 ADR-0095 预检，并更新 `scripts/test-floor.txt`。
- 注：ADR-0095 §7 将 `currency_rate_x1000 <= 0` 判为 `export_currency_snapshot_missing`，与旧 v1 夹具的 VND rate=0 往返冲突；按 ADR 收紧预检并改用正汇率合成夹具，旧 v1 规范文件与字节未改。

## 2026-12-23 带图片账单包 photo-package-v2 与转换 Skill 1.3.0（Item 93-P2-9）

- 新增 `docs/import/photo-package-v2.md` 与 `.sha256`（冻结 v1 规范与字节不改）；`photo-package-v2` 沿用 v1 包结构/限额/安全边界/补图与确定性 ZIP，内嵌 `standard-ledger-v2`、manifest `format:"photo-package-v2"`，`photos.csv`/跳过项使用完整 v2 数据行号，只有 `普通` 行可挂图，指向 `退款子单`/`退款差额` 返回 `PHOTO_PKG_ERR:photo_row_not_allowed`，manifest `format` 与账本版本不一致返回 `invalid_export_manifest`，未知版本返回 `standard_ledger_version_unsupported`。
- Storage：`photo_package.rs` / `photo_export_package.rs` / `tabular_v2.rs` / `export_preflight.rs` / `csvio.rs` 支持 v1/v2 图文包只读校验、导入、补图与导出；v2 导出按版本输出 BOM + `#rstar-standard-ledger-v2` + CRLF + 29 列与动态 manifest，退款行不挂图且忽略其 `img_json`，补图按普通行映射 v2 数据行号并校验 `h1:` 键；`ExportScope::PhotoPackage` 不再以 `export_photo_package_v2_required` 拦截正常 v2 触发内容（保留码不再产出），v1 路径与字节不变；新增 `crates/rstar-storage/tests/photo_package_v2.rs` 回归并同步 `standard_ledger_v2.rs` 图文包导出用例。
- Skill：`ledger_common.py`、`build_photo_package.py`、`export_photo_package.py`、`validate_photo_package.py` 支持 v1/v2 规范校验和构建/导出/离线校验（v2 退款行拒绝、manifest 版本一致性、未知版本透传稳定码、错误脱敏）；`test-vectors/photo-cases.json` 新增 v2 向量（共 106 条），`self_test.py` 同步 v2 合成账本、变异、规范校验和与 PASS 锁定；`VERSION` 升至 `1.3.0`，同步 `SKILL.md`/references/`docs/skills/quick-start.md`、`skill-distribution.json`、`skill-capabilities.json`、`package_skillhub.py` 渲染描述与能力清单、`package_import_skill.py` 与 `scripts/check-import-skill.sh` 四份规范复制/校验/CRLF/打包断言。

## 2026-12-23 Bridge 导入预检/跳过确认与导出响应加法字段（Item 93-P2-4）

- 新增 Bridge 公共 API `import_preflight(path, now_ms, utc_offset_ms) -> ImportPreflightDto`（只读当前账本，不取写门/不写库/不建批次或指纹）与 `import_commit_skipping(...) -> ImportReportDto`（写门内重读源文件、校验源 SHA 与行号选择、复用 Storage 跳过/批次/撤销引擎）；新增 `ImportPreflightDto`/`ImportRowGroupDto`，落 Q4-only 基线（`needs_mapping_rows = 0`、缺项旧码计 `invalid_rows` 且不可跳过）、计数守恒、`issues_truncated = invalid_rows > 200`、`groups` 行组关系与 `skip_group_member`；接口文档写死 Q2 合流后 `needs_mapping_rows > 0` 调 `import_commit_skipping` 整单拒 `missing_item_unresolved` 零写入并改走 `import_commit_with_plan`（Q2 本身未实现）。
- 既有 `export_csv`/`export_xlsx` 接入 Storage 只读导出预检：函数名/参数不变，仅在 `CsvExportDto`/`ExportFileDto` 追加 `format_version`/`needs_v2`/`v2_reasons`/`reimportable`/`issues`/`issues_truncated` 与 `ExportIssueDto`；blocking 零文件并返回以 `EXPORT_ERR:<code>` 开头的 `BridgeError`（含 `export_currency_snapshot_missing`/`export_refund_combo_overlap`），不新增 `export_preflight` 函数或独立预检 DTO。
- 登记 `EXPORT_ERR:` 到 [ADR-0089](../adr/ADR-0089-bridge-contract-cleanup-and-batch-apis.md) §4 前缀表；Dart `format.dart` 增加 `exportErrorText` 分派与中英 l10n 短句（`l10n.dart`）及映射/未知码兜底/中文配对测试；同步 `docs/import/import-preflight-and-skip.md`（Bridge 接口章节）与 `docs/import/import-missing-items.md`（Q2 仍未实现）；重生成 FRB 绑定、重编双 ABI `librstar_bridge.so` 并刷新 `scripts/native-artifacts.lock`。Q2 缺项建项、导入预检/跳过 UI 页面仍归后续卡。

## 2026-12-24 Bridge 导入缺项清单、确认计划提交与跳过入口 Q2 边界（Item 93-P2-6）

- Bridge `import_preflight` 改用 Storage 93-P2-5 `import_preflight_plan_path`，`ImportPreflightDto` 加法追加 `missing_items: Vec<ImportMissingItemDto>`、`missing_items_truncated`；新增 `ImportMissingItemDto`/`ImportEntityOptionDto` 映射 `ImportMissingItem`/`ImportEntityOption` 全字段（含 `ambiguous`/`candidates`/`name_conflict`/`conflicting_parent_groups`）。纯缺项行计 `needs_mapping_rows` 不进 `issues`/`invalid_rows`；混合行与必跳整组全部成员归 Q4、不进 `missing_items`、不要求 resolution；币种项仅可 `map_existing`。
- 新增 Bridge `import_commit_with_plan(path, now_ms, utc_offset_ms, allow_duplicate, expected_source_sha256, item_resolutions, skipped_lines) -> ImportPlanCommitDto` 及 `ImportItemResolutionDto`/`ImportPlanCommitDto`（`report` 复用 `ImportReportDto` + `created_accounts/groups/categories/members`），接 Storage `import_commit_with_plan_path` 同事务建项/映射与导入并透传 `allow_duplicate`；错误保留容器前缀并脱敏。
- `import_commit_skipping` 签名/参数/`ImportReportDto` 响应不变，切到 Storage `import_commit_skipping_q2_path`：重校验 `needs_mapping_rows > 0`（含混合/全缺项文件）整单拒 `missing_item_unresolved` 零写入、不建批次/指纹、不落 `no_valid_rows`，提示改走 `import_commit_with_plan`；成功路径恒 `needs_mapping_rows == 0` 且 `imported = total - skipped`。旧 `import_csv`/`import_xlsx` 与图文包行为不变。
- 更新 `item93_p2_4_tests.rs` 缺项基线断言到 Q2 语义；新增 `crates/rstar-bridge/src/api/tests/item93_p2_6_tests.rs`（5 个桥接回归：全缺项完整 resolution 建项/映射/重导复用、混合行 Q4 优先级与必跳整组仅缺项成员、`no_valid_rows` ①②③、跨父组同名小类冲突/现有跨父组同名/币种只映射、歧义候选与错误脱敏、>200 截断 `too_many_missing_items`、`preflight_stale`）。
- Dart `format.dart` 在 `CSV_ERR:`/`XLSX_ERR:` 解析下映射 13 个导入预检/计划/跳过稳定码到中英 l10n 短句（`l10n.dart` 新 key，避免术语守卫词；Item 90 冻结 key/断言不变），`app/test/l10n_test.dart` 补映射、成对、未知码回退与既有码不回归测试。
- 同步 `docs/import/import-missing-items.md`（Bridge DTO/API、稳定码、Q2/Q4 优先级、币种只映射、跨父组冲突、同事务回滚、隐私与 UI 归 93-P2-10/11）与 `docs/import/import-preflight-and-skip.md`（`import_commit_skipping` Q2 边界、缺项字段、`no_valid_rows` 与互引）；重生成 FRB 绑定、重编双 ABI `librstar_bridge.so` 并刷新 `scripts/native-artifacts.lock`；`scripts/test-floor.txt` 只升。Q2 确认页 UI 仍归 93-P2-10/11。

## 2026-12-24 账户初始化包 Storage + Bridge API/DTO/FRB（Item 93-P2-7）

- 新增 `crates/rstar-storage/src/account_init.rs`（`lib.rs` 导出）：严格 RFC 4180 CSV 解析（允许 UTF-8 BOM、≤64 MiB/≤2,000 非空数据行、精确 `#rstar-account-init-v1` 标记与 9 列表头、未知 `#rstar-account-init-` 版本返回 `CSV_ERR:account_init_version_unsupported`），支持 8 种中文类型 token、主币 ISO/名称校验（其他非空/已有非主币账户 `FX_ERR:currency_invalid`）、主币小数位 0/2 严格定点期初/额度（不叠期初、负号、|cents|≤1e13）、信用卡期限归一、行级稳定问题与脱敏原因、文件内重名 `account_dup_in_file`、账本重名 `account_ambiguous`、非信用卡额度/日期 `account_field_not_allowed` 等；只读预检与写门内单事务重读/SHA 绑定（`preflight_stale`）、`update_existing_names` 严格校验（`update_selection_invalid`）、已有账户默认保持不动且期初/余额/卡号等永不改、显式点名只改允许属性、幂等重跑、SQLite 失败整包回滚；导出 `account_init_csv` 按 `sort,id` 生成同格式 CSV（不含余额/id/卡号等），同账本 `trim(name)` 存活重名阻断字面 `account_export_duplicate_name`，软删/跨账本隔离。
- 新增 Bridge DTO/API：`AccountInitActionDto`、`AccountInitPlanItemDto`、`AccountInitPreflightDto`、`AccountInitReportDto`、`AccountInitExportDto`；`account_init_preflight(path)` 只读当前账本、`account_init_commit(path, expected_source_sha256, update_existing_names)` 走写门单事务提交、`account_init_export(dir, book_id)` 先只读同名阻断后写不覆盖新 CSV（失败清理零残留）；条目/错误脱敏并按规范锁定字段枚举签名。
- 新增存储回归 `crates/rstar-storage/tests/account_init.rs`（8 用例：8 类型字段/只读预检、已有保持/显式更新/幂等、行级负例零写入、文件/SHA/更新名单错误、insert/update trigger 回滚、导出往返/隐私/同名阻断、软删与跨账本、零位小数币种）与 Bridge 回归 `crates/rstar-bridge/src/api/tests/item93_p2_7_tests.rs`（5 用例：当前账本预检/提交/幂等、行错报告零写入与文件错误前缀、导出/同名字面错误零文件/往返/隐私、先初始化再流水及先 Q2 建账户再初始化、当前账本切换与旧外币只读写门拒绝）。
- 新增 `docs/import/rstar-account-init-v1.md`（格式/列规则/错误码/幂等/不叠期初/多币种不支持/导出同名阻断/API+DTO/合成示例/隐私与顺序衔接），同步 `docs/import/import-missing-items.md`、`docs/import/import-preflight-and-skip.md` 与 `docs/adr/README.md`；重生成 FRB 绑定、重编双 ABI `librstar_bridge.so` 并刷新 `scripts/native-artifacts.lock`、`scripts/test-floor.txt` 只升。不改冻结规范/Skill/UI/schema/导入语义；账户初始化页面与其余 l10n 归 93-P2-11，Skill 模板/校验/教程归 93-P2-8。

## 2026-12-25 标准表导入预检与确认页（Item 93-P2-10）

- 现在从「导入标准账单（CSV / XLSX）」选完文件后，先看到只读预检页：明确写出「将导入到：当前账本名」，需要勾选「我已确认导入到这个账本」才能提交；同时显示文件名、v1/v2 格式、总行数/可直接导入/待确认缺项/问题行四个精确计数，以及可复制的脱敏报告。重复文件会提示已有批次号，必须额外勾选「仍要再导入一次」才会放行；取消或确认前不会写入任何数据。
- 坏行按行号从前往后列出本地化的错误原因，可展开看脱敏说明，普通坏行默认不勾选；v2 退款组/组合组只要组内有坏行，就只给整组一个勾选框，勾上会把组内所有成员（包括仅缺项的行）一起跳过，并提示哪些行随整组跳过，不会出现每行单独的跳过框。只有全部坏行/整组都被勾选后才允许确认，否则会提示「请取消导入或确认跳过全部坏行/整组」。待审阅/待跳过行数超过 200 时，显示「待审阅/待跳过行数超过 200，请修复源文件、拆分文件或整张拒绝导入」并禁用确认/跳过（即使只列出一条坏行，例如 201 行成员组里只有 1 行坏），只能取消；缺失项超过 200 时提示「需要处理的缺失项超过 200，请先处理或整张拒绝导入」并禁用提交。
- 遇到当前账本缺少的账户、大类、小类、成员或币种时，会逐项列出名称、类型与归属大类，必须明确选择「映射到现有」或「按默认属性新建」，默认都不选。映射时只显示候选名称/类型等可读信息（不暴露内部编号），没有候选时禁用映射；重名歧义不能新建，必须选一个现有候选；币种只能映射并说明可先去币种管理补建。新建名可修改且默认沿用原名称（不能为空），账户可选 0..7 类型（默认 0）和可选图标并说明默认期初 0/主币种/排末尾；小类与其它大类下小类同名时突出显示冲突涉及的大类，必须换一个不同的名字（或改为映射），同一批里两个新建小类重名也会内联提示；每条可重置重选。
- 提交时按文件情况自动走「带缺项计划提交」或「跳过提交」，把勾选的跳过行（整组会展开为全部成员行，升序去重）与逐项处理结果一起交给原生层；成功后显示总行数、成功导入、已跳过、批次号与本次新建的账户/大类/小类/成员数量，刷新最近批次列表并轻提示，预检区域收起；结果可复制为不含路径、指纹或敏感原文的纯文本。提交被拒绝或出错时显示本地化短句与「未写入任何数据」，不弹成功提示，可关闭、重新预检或复制错误；临时缓存副本会按需清理，用户自己选的原文件不会被删。
- 补充中文/英文成对文案、行级错误码本地化与回归测试（`app/test/import_preflight_ui_test.dart` 合成数据 16 例，含成功/拒绝/异常/提交中防重/复制脱敏/缓存副本/小屏滚动），并更新导入预检与缺失项合同文档、设置管理 UI 规格与本记录；不改 Rust/Storage/Bridge/FRB/生成物/冻结规范/Skill，账户初始化包审阅页与 v2 导出提示等其余页面仍归 93-P2-11。

## 2026-12-25 账户初始化清单审阅/导出与导出提示（Item 93-P2-11）

- 现在在「导入 / 导出」里可以导入账户初始化清单：选好文件后先看到只读审阅页，明确写出「将应用到：当前账本名」，需要勾选确认；同时显示文件名、总账户数/新建/保持不动/可更新/问题行五项计数，以及全部账户的可滚动清单（行号、名称、类型、图标、币种、期初、额度、账单日/还款日、是否计入净资产和将如何处理）。已有账户会醒目标出「已有账户：期初不修改」，只有可更新的账户才出现默认不勾选的「更新此账户属性」，勾选后按清单顺序去重提交更新名单；清单有错误或没有账户时不能确认，错误按行号显示脱敏原因且不提供跳过；页面上会提醒先导入账户清单再导入流水，不会和流水合并在一起，也没有一键撤销账户初始化的入口。
- 确认后应用账户清单：成功显示「新建 X，更新 Y，保持不动 Z」和清单总数并轻提示，收起审阅页；不会生成导入批次，不刷新批次列表，也不提供撤销。提交失败（含「文件已变化，请重新预检后再确认」「更新选择已无效」等）和返回的问题行报告都按失败显示本地化说明、不提示成功，可关闭或重新预检；遇到需要新版 Rstar 的文件显示「此文件需要新版 Rstar，请升级后再导入」，不显示内部错误码或路径。
- 新增「导出账户初始化清单」入口：按当前账本导出 `rstar-account-init-v1.csv`，成功后提示已导出账户数；取消保存会提示已取消并清理临时文件；若存在同名存活账户则不出文件、不调用保存，并提示先到账户管理改名或合并。
- 导出标准 CSV/XLSX 成功后，若文件需要新版格式会持久显示「此文件需新版 Rstar」及原因，同时显示导出提示事项（含影响行/组数）、是否还有更多提示以及是否可能无法完整重导；提示可复制/关闭，无提示时仍只显示原来的简洁成功轻提示。导出前预检阻断（`EXPORT_ERR:`）会显示本地化原因，不保存文件、不留下临时文件；标准导入遇到不支持的格式版本时也会显示升级提示。
- 补充中英文成对文案与回归测试（`app/test/account_init_ui_test.dart`、`app/test/export_notice_ui_test.dart`、`app/test/l10n_test.dart`），并同步导入相关文档、设置管理 UI 规格与本记录；不改 Rust/Storage/Bridge/FRB/生成物/冻结规范/schema/依赖。本次无连接设备/模拟器，未做实机截图验收。

## 2026-12-25 Neon R1 缺陷修复（Item 99）

- 账户初始化导出遇到非账本主币的存活账户时不再静默按主币导出：直接提示「有非账本主币的存活账户，请先到账户管理删除或停用后再导出」、不生成文件；优先于同名阻断，软删外币账户、`currency_audit` 标记与跨账本账户不误拦。审阅清单的期初/额度按当前币种小数位格式化，JPY/KRW 等 0 位币种显示整数主单位。
- 旧版 v12 不可逆删除确认里的成员分摊金额改为按币种小数位显示（如 `自己:50.00, 朋友:50.00`）；级联退款子单（`detail_type=4`）显示「退款 / Refund」而非「支出」。
- 抖音包名前缀统一为 `com.ss.android.ugc.`，覆盖/订阅匹配与 `com.ss.android.ugcx` 边界一致，不再因缺尾点失效。
- 迁移确认或数据库救援完成后重新读取主题/语言/字号并等其生效再进入主界面；启动时 DB 未就绪导致的主题读取失败可在 DB 就绪后重试，成功/读取中仍不重复读配置。
- Android 关闭 Auto Backup（`allowBackup="false"`），并在 `backup_rules.xml` / `data_extraction_rules.xml` 显式排除 `ledger.db` 及 SQLite 伴生文件、`rstar-photos/`、`quarantine/`（保留 `auto_prefs.xml` 与 `rules/`），避免系统云备份/换机带走明文云盘凭据与私密照片。
- `scripts/check-source.sh` 的 CJK 字面量检查改用 Python（兼容 Windows Git Bash，不再依赖会报错的 GNU `grep -P` Unicode 范围），解释器缺失或执行失败会显式失败；自测覆盖正负例与 `i18n.rs`/`l10n.dart` 豁免。
- 更新导入导出页头注释为当前实际支持的 v1/v2 标准账单、图文包与账户初始化包；修复 320×640 英文账本页年费弹层测试的年费类型点击前先滚动到可见位置。

## 2026-12-25 官方规则源、镜像链、版本化同意与自动更新（Item 77-A）

- 新增单一官方规则源 `rules-source/official-v1.json`（`rstar.official` v1，`minEngine=1`，仅覆盖审计 `v1Covered` 的两项 a11y 支付成功场景），由 `scripts/build-rules-feed.py` 确定性生成 `rules-feed/v1/{official.json,official.sha256,official.check.json,CHANGELOG.md,README.md,release-assets.sha256}`；`scripts/check-rules-feed.sh` 接入 `scripts/gate.sh`，校验重建逐字节一致、SHA、严格 v1 lint 零 warning、Skill 自测、非 `v1export`、APK 不打包 feed、Dart/Rust 四白名单 URL 顺序与 canonical `officialUrl`、未选镜像/域名拒绝、Release 资产清单哈希与审计覆盖匹配；`--remote` 仅保留给发布后经 owner 授权的 GET-only 校验。
- 新增 v1 表达能力审计流水线：`rules-source/expressiveness-cases.json`（10 App / 29 场景 / 38 条内置规则条目的合成样本与期望）、`scripts/audit-v1-expressiveness.py`（复用 v1 校验/模拟器，输出三类并校验覆盖）、`rules-source/expressiveness-audit-result.json` 与 `docs/reports/v1-expressiveness-audit.md`。结果：2 项组合可行（a11y 支付成功两场景）写入官方包，36 项无法表达列入排除/最小引擎清单；第三类 `third-77-A-001` 记录 A1/A2/A3 代价与建议并处于 **pending_owner_confirmation**，同时记录 Q77-2 已于 2026-12-21 拍板 A（按审计删内置、不保留整版内置兜底）；确认前暂停 77-C，不自动降级。
- Dart 新增 `auto_feed_defaults.dart`（4 条有序 URL、白名单身份、固定 UA/Accept、同意版本）、`rules_update_state.dart`（设备本机状态文件 schema 1、同意/拒绝/撤回/代次、迁移、损坏 `.corrupt` 回落、原子写、历史最多 20 条与日常语言错误映射）、`rules_feed_scheduler.dart`（纯错峰/到期/退避函数、多镜像顺序拉取与同版本 SHA 分叉校验、取最高合法版本、同官方源幂等自愈/冲突、last-good、旧版 `up_to_date` 与旧镜像非错误提示、全局/每订阅自动更新、单次最多 3 个且间隔 ≥3s、启动/恢复触发、在途撤回/总开关翻转丢弃响应与回滚 wrapper、撤回代次、关闭态零请求零状态推进）。
- `auto_rules_fetch.dart` 仅发 GET，显式请求头固定为 `User-Agent: Rstar-Android (SSRYLJRSS/rstar-jizhang)` 与 `Accept: application/json`，无版本/设备/账户/凭据/条件头；订阅页新增官方规则卡（安装版本/最近成功/日常短句失败 + 重试、撤回/重新同意与旁注、全局与每订阅自动更新开关、更新记录、可展开来源/隐私/诊断细节、损坏提示），官方订阅不在普通列表重复显示 host；启动/恢复在启动提示后检查版本化同意并接调度，弹窗日常语言首页 + 可展开细节，总开关关闭优先显示暂停横幅与真实「去联网控制」导航；不显示假按钮/占位，不提示内置兜底。
- 新增中英文 l10n 键（§0.1 冻结键保持原文），`app/test/{auto_feed_defaults_test,rules_update_state_test,rules_feed_scheduler_test,auto_subscription_page_test}.dart` 与 `app_shell_test.dart` 覆盖请求头、同意/拒绝/撤回/重同意、状态迁移损坏、镜像链全部失败/回退/分叉/旧版、幂等/冲突、在途回滚、退避/错峰/上限/开关、总开关组合态与真实联网控制导航；同步 `docs/adr/ADR-0099-official-rule-mirror-fallback.md`、`docs/adr/README.md`、历史设置管理页规格（内部规格已清理）、`docs/maintenance/{release,pitfalls}.md` 与 `docs/rules/README.md` 链接。不改 Rust/bridge/FRB/`.so`/`pubspec.lock`/冻结规范；本期不执行 77-C，77-B/77-C0 仍归后续卡。

## 2026-12-25 规则来源优先覆盖层、多来源选择与官方迁移/归档恢复（Item 77-B）

- 新增覆盖层 ADR [`ADR-0100`](../adr/ADR-0100-rule-source-priority-overlay.md)（方案二，不改冻结 v1 规范/向量/示例/Skill 字节，不改 schema/备份格式/依赖）：来源优先为设备本地 `<rules_dir>/source_priority.json`（schema 1、≤64 KiB、精确+最长 `.` 前缀大小写敏感、原子写读回校验、损坏/超限/非法 key·pack id 整体忽略并返回稳定 warning），不进入 `.rstar` 备份与订阅 wrapper；运行时把命中且覆盖当前包名的首选 pack 移到候选首位，其余保持既有自动顺序，无匹配/版本不匹配自然回退，命中后场景/方式禁用仍按 v1 阻断不切换来源；`auto_jni` 三个入口读取偏好，`lib.rs`/`ocr.rs` 按排序候选循环；新增独立测试向量 `crates/rstar-autoparse/tests/fixtures/source-priority-cases.json`。
- Bridge 新增 `get_rule_source_preferences`/`set_rule_source_preference`、`migrate_official_subscription_source`、`list_official_subscription_archives`/`restore_official_subscription_archive` 与 `RuleSourcePreferenceItemDto`/`RuleSourcePreferenceDto`/`RuleSubscriptionArchiveDto`；Rust 内置四条 `OFFICIAL_FEED_URLS`/`KNOWN_OFFICIAL_SOURCE_URLS` 并识别四镜像同一官方身份，`check-rules-feed.sh` 强制断言与 Dart 常量/顺序一致；重复导入固定为 file→file 同源确认后严格前进更新、第三方跨来源 `duplicate_subscription_id`、官方 id 非白名单 `official_id_source_conflict`；迁移仅允许官方 id 且旧/新 URL 均在白名单内（错误码 `official_source_migration_not_allowed`）；官方更新/覆盖前归档当前 canonical pack 到 `subscriptions/archive/<sha256(id)>/<version>.json` 最多保留 3 份，恢复允许降级、校验损坏/不存在（`official_archive_not_allowed`/`archive_not_found`/`archive_corrupt`）并保留元数据与覆盖/版本偏好。
- Dart 规则详情新增「规则来源」卡与独立 `RuleSourcePreferenceGateway` 适配：候选/作者/版本/状态/当前已安装版本适用性、自动选项、≥2 可用候选冲突提示、失效回退与损坏告警、选择写入/清除/失败提示、内部标识折叠与不进备份说明；订阅页新增导入重复/官方冲突预检、官方旧来源迁移确认与失效提示、官方归档列表/恢复确认/默认暂挂自动更新/`restored` 历史/重新开启/损坏拒绝（`OfficialArchiveGateway` 独立适配，恢复后更新 `rules_update_state.json` 并重载调度）；补充中英 l10n 与回归测试（`auto_rules_gateway_test.dart`、`auto_rules_page_test.dart`、`auto_subscription_page_test.dart`），重生成 FRB 绑定并重编双 ABI `.so`/刷新 `native-artifacts.lock`，同步 UI 规格与 ADR 索引；`docs/rules/README.md` 因整目录冻结门禁未改字节。

## 2026-12-25 规则包 v2 规范冻结与 ADR-0102 定稿（V2-0）

- 新增 [`docs/adr/ADR-0102-rule-pack-v2.md`](../adr/ADR-0102-rule-pack-v2.md)（状态：已接受；吸收 r2 O1–O7 方向、r3 单轨精简定调、P1/P2 确认与 V2-S 方案 A 结论）并在 [`docs/adr/README.md`](../adr/README.md) 追加索引行：冻结 `schema: 2` / `minEngine: 2`、11 原语族与有界 `branch`、命名冻结内核、`emit.sourcePolicy`、`stop` 三态与不可关闭引擎闸门、OCR 保守语义与诊断、单轨 4 条 v2 官方 URL、`kRulesFeedConsentVersion = 1`、无迁移 API、仅 v2 三版本归档、O3① 随包种子与 O4 发布硬门禁、O5 10 App 及 O6 两项 `auto_rules.ini` 覆盖。
- 新增 `docs/rules/v2/`：`rule-pack-v2.md`（冻结规范正文，吸收 V2-S 新增 `select.afterIndex`/`matchedIndex`、整数比较 `intCmp`、`sliceFromNode`/`afterAnyKey`、页级 `emit.empty` 及上限 `steps ≤ 192` / `selectors ≤ 64`）、`rule-pack-v2.sha256`、`README.md`、`examples/minimal.json`、`examples/full-features.json`、`test-vectors/README.md` 与 `test-vectors/schema-cases.skeleton.json`。
- 在 [`scripts/check-rule-skill.sh`](../../scripts/check-rule-skill.sh) 的 `FROZEN` 清单仅追加 7 个 v2 新文件摘要，9 个 v1 冻结文件与校验逻辑保持字节不变；在 [`docs/README.md`](../README.md) 追加 v2 规范目录入口。本卡纯文档/清单改动，不改生产代码、不写 `official-v2.json` 或 `rules-feed/v2` 产物，也不声称 38/38 等价审计已完成（归属 V2-4）。
- 按两路独立复核（Codex B1–B7、OpenCode B1–B11）完成规范收紧：ADR-0102 明确官方归档仅接受 `schema == 2` / `minEngine == 2`（彻底去除 v1/v2 归档表述）；`rule-pack-v2.md` 补齐全部嵌套对象白名单与固定字段顺序、source 与逐 op 输入/输出类型表、163 项 `ISO_4217_ACTIVE` 与全量 OCR/通知/分类/内核冻结常量与公式、`emit` 15 字段契约（`empty:true` 严禁 `amount`、`sourcePolicy` 精确谓词）、`take`/`require`/`map.byHourMode`/`defs` 合并语义与运行原因对照表；修正 `examples/full-features.json` 与 `test-vectors/schema-cases.skeleton.json` 并刷新 `rule-pack-v2.sha256` 与 `FROZEN` 摘要。
- 按 Codex 二轮复评（R1–R4）与 OpenCode 二轮复评（B7/B8/B9、N1–N8 及非阻塞项）继续收紧：拆分 `direction` 与 `map`（含仅 `byHour`）按策略的 `source` 可行类型并补全 `direction` 附加字段；统一 `emit` `templateRef` 允许位置（含 `orderId`/`categoryHint`）、`currency` 省略绑定规则与 `time` 静态类型区分；明确 `when: {}` 合法恒真、`select.where` 禁填 `source`（并修正 `full-features.json`）、`defs.selectors` 展开算法、`defs.tables` `match`/`fallback` 枚举、`time.labels` `valueRef` 及 `equals.right` 引用包装；补全 `select.anchor`（`label`/`next`/`prev`/`nextNonEmpty`/`offset`）、`time.stale`、`ocr.pairs[]` 与 `extend_continuation` 可执行语义；新增冻结附录 `docs/rules/v2/references/category-expense-default.md`（147 条顺序敏感表，与 `mapping.rs` 逐字一致）；按 `ocr.rs` 修正 `find_label_occurrence` 尾 `.trim()` 与 `build_generic_excluded` / `classify_currency_internal` 调用拆分；同步修正 ADR-0102 `dotTwo`/`categoryFor` 摘要并刷新 `rule-pack-v2.sha256` 与 `FROZEN` 清单（17 个冻结文件：9 v1 + 8 v2）。
- 按 Codex 三轮复评（B1–B4）与 OpenCode 三轮复评（APPROVE，6 条非阻塞观察）完成收口：冻结 `select` 并存 `where`+`anchor` 的固定顺序（先 `afterIndex`+逐元素 `where` 过滤保留原始下标，再做 `anchor` 查找，`matchedIndex` 绑定原下标，并同步 `defs.selectors` 第⑥步）且限定 `select.where` 仅逐元素原子；静态禁止 `anchor.offset` 与顶层 `select.offset` 并存；移除不可达的 `direction.precedence`，补齐 `tokenScan` 的 `tokens`/`skipLabels`/`conflict`/`onMissing`/`default` 缺省与规则（`onMissing != "default"` 统一忽略）；冻结 `terminal` 为须省略 `source` 的元素级文本 Cond（恒对 `next.text` 求值）；限定 `emit.currency` 省略绑定仅适用于 OCR 规则、细化 `match:"token"` 连续子序列及 `extend_continuation` v2 扩展说明；刷新 `rule-pack-v2.sha256` 与 `FROZEN` 摘要。
## 2026-12-25 Skill 发布到 GitHub 与 App 真实链接/版本同步（Item 78-B）

- 经 owner 明确授权，在基线 commit `103d40c5b507ebdb431e1cf7c53dbc784d0edd51` 创建两个 annotated tag 与 GitHub Release（均使用 `--latest=false`，已核验仓库 `releases/latest` 仍为 `v1.91`）：
  - `rstar-rule-author-v1.0.0`：`rstar-rule-author-skill-1.0.0.zip`（186,228 B，SHA-256 `222e2051d74e747f639158d6ef4bac727ea8ca9fa9d4ffdbf6396bf6a07c3c0e`）+ `SHA256SUMS`。
  - `rstar-ledger-converter-v1.4.0`：`rstar-ledger-converter-skill-1.4.0.zip`（478,889 B，SHA-256 `2f600414ec7679831e6e857f19ae792f4a48a7a3b3ceb2412ddf9b4702ea1d1a`）+ `SHA256SUMS`。
- 发布前通过 `package_skillhub.py --check`、`check-rule-skill.sh`、`check-import-skill.sh` 与 `validate_photo_package.py` 全量校验与两次确定性打包（确认 `SKILL.md` 32 KiB / 500 行预算检查已内置于 `scripts/package_skillhub.py` 的 `assert_skill_md_budget`，规则 20,358 B / 222 行、转换 32,094 B / 184 行）。发布后实测两个 Release 页面、全部资产 URL 与 `docs/skills/quick-start.md` 均 HTTP 200，下载 ZIP 与本地 `dist/` 逐字节一致。
- App 侧 `app/lib/src/skill_links.dart` 维持「只复制链接、不打开、不联网」设计：将转换 Skill 版本从旧 `1.1.0` 同步为 `1.4.0`，并把 `kRuleAuthorSkillGithubUrl` / `kLedgerConverterSkillGithubUrl` 指向已实测 200 的 GitHub Release 页面；SkillHub 两个常量保持 `null`（待 owner 同步并回传链接后另行回填），不新造「快速上手教程」入口。
- 更新 `app/test/skill_links_test.dart`（新增直接读取 `skills/*/VERSION` 校验单一来源及默认常量 GitHub 可复制/SkillHub 禁用断言）与 `app/test/import_export_page_test.dart`；同步历史设置管理页规格（内部规格已清理）与 `docs/maintenance/release.md`（修正旧 `1.1.0` 版本说明并追加 §5.10 发布记录）。

## 2026-12-25 规则包 v2 校验器/编译器与 validation parity（V2-1）

- Rust 新增 [`crates/rstar-autoparse/src/v2schema.rs`](../../crates/rstar-autoparse/src/v2schema.rs)（`schema: 2` / `minEngine: 2` 常量、全嵌套对象允许键与固定字段顺序表、`ISO_4217_ACTIVE` 163 项、`CANONICAL_APPS` 包名精确匹配、类型系统与模板 EBNF/变量路径解析）与 [`crates/rstar-autoparse/src/v2compile.rs`](../../crates/rstar-autoparse/src/v2compile.rs)（`V2CompiledPack` 最小占位不求值；严格未知键优先扫描、固定顺序短路、11 原语族静态校验、`defs` DAG/环/深度≤8、`steps ≤ 192`、`selectors ≤ 64`、`branch` 深度≤4/节点≤16、`emit.sourcePolicy` 精确谓词、OCR 规则 `template`/`timeFallback`/`currency` 约束、`min_engine_required`）。`lib.rs` 仅注册模块；`v1rules.rs` 新增 `compile_pack` schema 分派（`schema == 2` 走 v2，其余走原 v1 路径 `compile_pack_v1_legacy`；`V1RulePack` 增 `v2: Option<Box<V2CompiledPack>>` 元数据包装并在 v1 求值入口短路拒绝 v2 包）。冻结 v1 测试的 3 处 `schema: 2` 旧拒码断言改走 `compile_pack_v1_legacy`，v1 语义零变化。
- Python 侧 `skills/rstar-rule-author/scripts/{rule_common.py,rule_validate.py,validate_rule_pack.py,self_test.py}` 实现独立 v2 校验（遵循 `rule-pack-v2.md` 与纯度约束），`validate_rule_pack.py --schema 2` 可用；`self_test.py` 默认保持既有 5 行锁定输出并静默校验仓库 v2 向量（`--v2` 附加打印 v2 摘要）。`VERSION` 与 Skill 打包元数据不变（归属 V2-3）。
- 新增共享静态校验向量 [`docs/rules/v2/test-vectors/validation-cases.json`](../rules/v2/test-vectors/validation-cases.json)（187 条，覆盖全部 11 个稳定错误码与旧 v1 拒码）、Rust 测试 [`crates/rstar-autoparse/tests/v2_validation.rs`](../../crates/rstar-autoparse/tests/v2_validation.rs) 与双端 parity 脚本 [`scripts/check-rule-v2-parity.py`](../../scripts/check-rule-v2-parity.py)（`--validation` 断言 Rust == Python == expect 全量一致）；同步更新 `docs/rules/v2/README.md`、`docs/rules/v2/test-vectors/README.md` 与 `scripts/check-rule-skill.sh` 的 `FROZEN` 清单（9 个 v1 摘要与其余 6 个 v2 条目不变）。未改冻结规范正文、bridge/Dart/`subscription.rs`/`gate.sh`。
- 按三轮复核（Codex R1 B1–B8 / OpenCode R1 B1–B7、OpenCode R2 B1–B3 / Codex R2 B1–B4、OpenCode R3 B1 / Codex R3 B1–B4）完成收口并基于 `origin/main` `2297f4a2` 交付（保留 `416bf164` 新链接与 `rule-pack-v2.md`/`.sha256` 哈希）：`step`/`transform.ops[]`/`validate.checks[]` 先扫未知键；`direction`/`emit`/`map`/`extract.int`/`ocr.classifyCurrency`/`defs.selectors` 严格按固定字段顺序短路并后置跨字段互斥；OCR `emit.empty:true` 仅免 `amount`；`defs.selectors` 深度起点统一为 `0`（8/9 边边界），按 §6.11 ④ 提升合并 `source`，跨 def 冲突移至展开合并后的调用点校验（支持 step 显式字段覆盖消除冲突），并在 `anchor`/`afterIndex` 字段位置即时按规则帧复核 `anchor.ocr` 模式/`anchor.ocr.ref`/`afterIndex`（短路后续 `offset`/`take` 等字段）；`branch` 合并改为先合两分支最终帧（允许两分支同名同类型覆盖外层变量）；`emit.fallbacks` 仅接受 `string` 路径；统一 `examples[].texts[]` 与 v1 兼容 `when.text` 双端口径为 1..512，移除全部未声明额外长度/条数上限（含 `direction.tokens` 项 128→4096，统一放宽至全局 4096 标量 / 2000 项数组，保留规范明列的表项/模板/`skipLabels`/`skipNodes` 上限）并仅在 OCR 强制 `emit.currency` ISO 白名单；`validate.equals`/`match` 增加类型兼容检查；累计补齐 72 条回归向量（115 → 187 条）并刷新 `FROZEN`。

## 2026-12-25 规则包 v2 的 Dart 最小封套与导入不半存（V2-1D）

- 用户侧：App 现在能识别 `schema: 2` 的新版规则包并预览包名、版本、应用数与规则数；若当前 App 尚未满足规则包所需的引擎版本（`minEngine` 缺失或 `< 2`），会明确提示「此规则包需要更新版本的引擎，请升级应用后再导入」，不会写入半截订阅、也不会改动已有订阅；`minEngine > 2` 仍提示引擎过新。完整的 v2 语义校验仍由 Rust 编译器负责，Dart 只做最小封套，避免两端规则表漂移。
- Dart `auto_subscription_parser.dart` 按 `schema` 分派（严格 JSON 解码与控制字符检查后：`1` → 原 `_validateV1` 原顺序；`2` → 新 `_validateV2Envelope`；`0`/`3` 等 → `unsupported_schema`@`schema`；缺失/非整数 → `invalid_json`@`schema`）。v2 封套按规范固定字段顺序校验顶层（`id`/`name`/`version`/`minEngine`/`defs`/`apps`/元数据，`minEngine` 必须为 `2`，新增 `min_engine_required` 与既有 `min_engine_too_new`），顶层未知键按 v2 白名单报 `unsupported_rule_feature`；只做 apps/scenes/rules 形状级校验与 1..50 / 总规则 1..200 计数（`too_many_rules`），不复制 11 原语静态表/`CANONICAL_APPS`/`sourcePolicy`/DAG。新增 `parseSubscriptionPackV1Legacy` 对齐 Rust `compile_pack_v1_legacy`，共享 v1 向量逐条锁定（仅 schema:2 与无 schema 探针按新分派单独断言）。
- 新稳定码 `min_engine_required` 接入 `ruleErrorText`（`format.dart`）与 `subscriptionErrorText`（`auto_subscription_models.dart`）中英文映射、`l10n.dart` 中英键与 `kRulesFeedNonRetryableCodes`；补 `auto_subscription_parser_test.dart`（v2 最小封套/分派/首错顺序/形状上限/1 MiB/冻结示例）、`auto_subscription_gateway_test.dart` 与 `auto_subscription_page_test.dart`（Dart 封套与 Rust `compile_pack` 拒绝均不落盘、原订阅不变、`min_engine_required` 文案正确）。写盘前 Rust `compile_pack` 校验既有 `import_pack`/`update_pack` 已覆盖，未改 Rust/Python/规范/bridge/`gate.sh`。
## 2026-12-25 规则包 v2 运行期澄清与 ADR-0103（V2-2 I0）

- 新增 [`docs/adr/ADR-0103-rule-pack-v2-runtime-clarifications.md`](../adr/ADR-0103-rule-pack-v2-runtime-clarifications.md)（owner 于 2026-12-25 在事项 108 确认选项 1，事件 `e2735`/`e2736`）并在 [`docs/adr/README.md`](../adr/README.md) 追加索引行：冻结 `extract.kind:"standaloneAmount"`、`a11y.extraActivities` 与 `in`/`notIn` 动态 `values.source`、OCR 专用两阶段声明序（修订 §5.1，`a11y`/`notice` 保留 `version_groups`）、两阶段闸门与 v1/builtin 隔离、additive OCR 诊断（不改 `OcrParsed`）、`ocr:<Variant>` 令牌与 13 变体成对聚合、`category_overrides` 适用范围（仅 v2 `a11y`+`notice`）、`builtinMoney` 5 步零元语义与 `ocrSignedAmount` 溢出语义。
- 修订 [`docs/rules/v2/rule-pack-v2.md`](../rules/v2/rule-pack-v2.md)（§3.5/§3.6/§4.1/§5.1/§5.2/§6.0/§6.1.2/§6.4.1/§6.9/§7.3/§7.14/§8.2/§8.3/§9.2）并重算 `rule-pack-v2.sha256`；更新 `docs/rules/v2/README.md` 与 `docs/rules/v2/test-vectors/README.md`。
- Rust `v2schema.rs`/`v2compile.rs` 与 Python `rule_validate.py` 同步支持 `mode` 透传、`a11y.extraActivities`（仅 `a11y` 模式）、`in`/`notIn` 动态 `values.source` 与 `extract.kind:"standaloneAmount"`（仅 `ocr` 模式，`onMultiple` 仅省略或 `"reject"`，`excludePairs ≤ 64`，`contextAnchors` 0..=256 / 1..=128 标量，两端统一 `contextAnchors` 首错字段路径）；[`docs/rules/v2/test-vectors/validation-cases.json`](../rules/v2/test-vectors/validation-cases.json) 保留原 187 条并追加 34 条 I0 正反向量（共 221 条）；仅刷新 `scripts/check-rule-skill.sh` `FROZEN` 中 v2 条目（9 个 v1 摘要不变）。本步仅含规范/ADR/静态校验与向量，运行期求值器与原生产物归属 I1–I9。

## 2026-12-26 新版规则包（2.0）自动记账引擎与内置组件更新

- 现在无障碍读取支付页面、通知栏消息和截图识别三种自动记账方式都可以运行新版规则包，并继续沿用现有的订阅链接规则（支持自动与手动更新）、多来源优先级选择与多版本自动匹配/手动选择能力；已有账本、备份与导出格式保持不变。
- 截图识别新增独立金额行识别，并补充更清楚的识别原因与低置信度提示；遇到过旧账单、退款页面、多个金额无法判断、缺少时间/币种或已关闭的场景时会安全拦下，避免误记。
- 支持继续使用自定义的分类覆盖以及额外的支付宝页面识别列表，关闭某类场景或方式时也会直接停下，不会悄悄换用其他来源误记。
- 规则制作工具同步完成新版规则包的离线模拟与双端一致性核验（共补齐 221 条校验样例与 189 条模拟样例），方便在发布前检查规则是否按预期工作。
- 已重新构建 Android 两种常见架构（arm64-v8a 与 x86_64）的内置解析组件并刷新校验记录，同时移除了构建环境中的本机路径信息，并完成全部常规检查与 Android 构建验证。
- 说明：内置兜底规则与官方新版订阅切换尚未移除或切换，后续按单独发版步骤推进。

## 2026-12-26 规则作者 Skill 1.1.0 支持新版规则包（V2-3）

- 规则作者 Skill 版本升至 `1.1.0`：`SKILL.md` 保持简洁并补充 v2 概览、正确用法与反例，v2 详细用法放到新增的 `references/v2-authoring-guide.md` 与 `references/v2-fields-quick-reference.md`；正文提醒只使用冻结字段与内核，遇到未列字段先停下询问，不编造。
- 新增两份可直接参考的 v2 合成模板 `templates/v2-minimal.json` / `templates/v2-full-featured.json`（覆盖 `steps`、`defs`、`standaloneAmount`、`branch`、`stop` 等已冻结特性）与对应合成 fixture `fixtures/v2/*.case.json`；`self_test.py` 默认同时校验 221 条 v2 校验向量、189 条 v2 模拟向量、两个 v2 示例、两个模板与 fixture，输出仍保持旧版 5 行不变，`--v2` 额外显示 v2 摘要。
- `package_rule_skill.py` 与 `package_skillhub.py` 打包 v2 规范/示例/向量/参考与新增模板引用；`check-rule-skill.sh` 追加 v2 冻结/解包/模板/确定性校验但仍保持 19 个冻结文件（9 个 v1 + 10 个 v2）及 v1 旧输出断言；`skill-distribution.json`/`skill-capabilities.json` 与 App `skill_links.dart` 同步 `1.1.0`，SkillHub 链接仍为 `null`，GitHub 链接沿用已发布的 v1.0.0 Release 待 owner 发布 1.1.0 后更新。

## 2026-12-26 官方 v2 规则源三方审计与 v2 feed 构建（V2-4B）

- 新增 [`scripts/audit-v2-expressiveness.py`](../../scripts/audit-v2-expressiveness.py)（`--write` / `--check`）：串接真实内置 `expressiveness_oracle`、临时 crate 公开 API 运行的 Rust v2 引擎与 Python v2 模拟器，对 `rules-source/official-v2.json`（10 App / 29 场景 / 38 规则 / 278,021 bytes，紧凑 JSON < 300 KiB）及 38 条合成基准用例做逐字段三方比对（含 `source`、无草稿 `hints` 与 `ocrDiag`）。结果：**38/38 `v2Covered`、0 `partial`、0 `excluded`、三方零差异**（`draft=29`、`emptyDraft=2`、`noMatch=7`）；产出 [`rules-source/expressiveness-v2-result.json`](../../rules-source/expressiveness-v2-result.json) 与 [`docs/reports/v2-expressiveness-audit.md`](../reports/v2-expressiveness-audit.md)。
- `rules-source/expressiveness-cases-v2.json` 仅统一 `wechat.a11y.bill_detail` 的 `expectedOutcome`（`emptyDraft` → `noMatch`，与其退款否定闸门及三端实际行为一致，保留 `expect` 原值）并更新描述文案；`rules-source/official-v2.json` 无需改动。
- 报告如实注明：基准 38 用例中 6 条 OCR 用例与 `wechat.a11y.bill_detail` 为非草稿/错误码路径，正向 OCR 与长尾分支回归留待 V2-5（`official-feed-golden-v2.json`）；相对 77-A v1 审计的 `27→28` 零覆盖唯一场景订正、`v1Covered=0`/`partial=2` 子集说明与 4 条 notice `builtinRuleId` 订正均已记录。
- [`scripts/build-rules-feed.py`](../../scripts/build-rules-feed.py) 扩为 v1/v2 双模式（默认/v1 输出逐字节不变）并支持 `--check` 校验两端；生成 `rules-feed/v2/**` 6 个文件（`official.json` 紧凑 278,021 bytes、`official.sha256`、`official.check.json` 仅 `{id,version}`、`CHANGELOG.md`、`README.md`、`release-assets.sha256`）。[`scripts/check-rules-feed.sh`](../../scripts/check-rules-feed.sh) 保留全部 v1 断言与 URL 常量检查，新增 v2 重建/摘要/形状/校验与三方审计钩子。未切换客户端 URL（留 V2-6），未发布 Release，未执行 77-C。

## 2026-12-26 官方 v2 规则包对齐 v1 内置与 191 条合成黄金回放（V2-5）

- 规则引擎契约与语义对齐 v1 内置：新增/修订 OCR 失败页探针、`select.anchor.at` 变量下标、`intCmp(amountCents)`、单一 `a11y` 详情页后置硬闸门与 `parse_other` 清理规则，并统一 OCR 几何排序；v2 规范/ADR/测试向量同步为 228 validation / 202 simulate，双 ABI 原生桥接产物按路径重映射重建。
- 官方 v2 规则包升至 `version: 3`（仍 schema 2 / minEngine 2、10 应用 / 29 场景 / 38 规则、304,862 bytes < 300 KiB）：按修复清单对齐 37 项差异（微信详情/退款与账户扫描、OCR 探针/锚点清洗/金额误入商户过滤、京东/美团/抖音/云闪付/数字人民币/支付宝长尾等），全部 OCR `select(source:"ocr.lines")` 显式启用几何序 `sort:"ocrRows"`；`rules-source/expressiveness-cases-v2.json` 与全部 v1 冻结文件零改动。
- 新增 [`docs/reports/v2-golden-coverage.md`](../reports/v2-golden-coverage.md) 与 [`scripts/gen-official-feed-golden.sh`](../../scripts/gen-official-feed-golden.sh)：从基线 `b2586fc9` 生成并逐字节冻结 191 条合成黄金用例；`official_feed_golden` 回放 **191/191 PASS**，并新增 OCR `sort:"ocrRows"` 递归静态断言（65 处命中）。38/38 表达力基准三方审计与 228/202 向量保持零差异。
- `rules-feed/v2/**` 重新生成（version 3，`rules-feed/v1/**` 逐字节不变）；`scripts/gate.sh` 与 `scripts/check-rules-feed.sh` 接入 v2 parity、审计与黄金回放钩子。说明：以上均为合成用例覆盖，不代表所有真实页面；客户端默认订阅与内置解析未切换/未删除，2.0 未发布，发布流程未改动。

## 2026-12-26 官方规则订阅切到 v2 单轨并收敛迁移/归档（V2-6）

- 客户端官方规则订阅默认源现按 jsDelivr → jsdmirror → GitHub raw → gh-proxy 顺序使用 4 条 `rules-feed/v2/official.json` URL，canonical 来源与来源身份校验同步切换；同意版本保持 `1`，首次说明如实展示 v2 包覆盖 10 个应用 / 29 个场景 / 38 条规则及 `/rules-feed/v2/` 路径，冻结同意摘要不变。
- 移除了未公开版本之间的官方来源迁移入口、桥接 API、FRB 绑定和错误文案；若非官方订阅占用 `rstar.official`，不再自动切换或覆盖，只提示删除旧订阅后重装。规则更新状态不再迁移旧结构；缺失/非法 `schemaVersion` 或 `consentGeneration` 会按损坏文件回落默认。
- 官方历史归档仅列出并恢复 `schema == 2` / `minEngine == 2` 的 v2 包；`schema == 1`、缺失或错误 `minEngine` 的归档统一按不支持处理且不会写入归档。Android 双 ABI 原生桥接产物与 FRB 生成物已同步重建，规则源门禁新增 v2 四常量同序及负例校验。
- 说明：本卡未发布 v2 feed 或 2.0，未执行 `--remote`，未做真机验证，也未删除内置规则；`rules-feed/v1/**` 暂留到 V2-7 清理，`rules-feed/v2/README.md:27` 的“客户端默认源尚未切换”属于冻结产物旧文案残留，留待 V2-7 重建更新。

## 2026-12-26 独立 Skill 仓库暂存布局与同步脚本（SkillHub 未发布）

- 新增 [`scripts/sync_skill_repos.py`](../../scripts/sync_skill_repos.py)（Python 3.8+ 标准库）：调用现有 `scripts/package_skillhub.py` 生成两个 SkillHub 变体，按独立仓库根布局整理并校验（`--check` 临时生成后清理；`--stage-dir <主仓外目录>` 保留 staging），`--push <owner>` 以普通 git 提交/推送同步独立 Skill 仓库的 `main`（保留 `.git`，拒绝非 fast-forward，不 force push、不读写或打印凭据）。`--push` 默认走 SSH（`git@github.com:<owner>/<slug>.git`，沿用本机 `insteadOf` 自动走 `ssh.github.com:443`），`--protocol https` 可选（需 `gh auth setup-git` 或已有 credential helper）；支持空仓库首次推送并区分空仓/缺失/无权限/无 `main`，提交信息记录源提交、源仓库与版本。
- 本地暂存两份独立 Skill 仓库内容（仓库外）：`rstar-rule-author` 55 文件、`rstar-ledger-converter` 103 文件，与既有 SkillHub 变体 ZIP 解包后逐文件 SHA-256 一致，暂存根自测（规则默认与 `--v2`、转换 packed）通过；转换 9 个二进制夹具与规则合成测试 keystore 保留，未发现禁止文件、本机用户路径或凭据模式；两个独立仓库已由 owner/协调者侧创建并推送首版（`b5c7e2a` / `c22e899`），未在 SkillHub 绑定或发布，本卡未对真实独立仓库执行 `--push`。
- [`docs/maintenance/release.md`](../maintenance/release.md) 补充独立 Skill 仓库说明：owner 在 SkillHub 用仓库 URL 绑定 `SSRYLJRSS/rstar-rule-author` / `SSRYLJRSS/rstar-ledger-converter`，以后执行 `python scripts/sync_skill_repos.py --push SSRYLJRSS` 推送更新、不再手动上传 ZIP；同时记录 `--push` 的 SSH 默认/HTTPS 可选、空仓库首推、部分失败语义与 `gh auth setup-git`；SkillHub 服务端对 9 个二进制夹具/keystore 的过滤行为与 GitHub 导入后的自动更新机制仍属 UNVERIFIED。

## 2026-12-26 随包官方 v2 种子（V2-6S）

- APK 新增 `assets/official-v2/official.{json,sha256}`（`rules-feed/v2/` 逐字节副本；`app/pubspec.yaml` 逐条声明、`.gitattributes` 精确行 `app/assets/official-v2/** -text` 保护）；`scripts/check-rules-feed.sh` 改为种子白名单 + 逐字节/SHA/交付常量门禁并拒绝其它规则 JSON，`scripts/verify_release_apk.sh` 新增 `--seed-assets-only` 与 release 资产段（debug APK 实测通过，正式 release APK UNVERIFIED）。
- 启动流程先本地安装种子（不检查总开关/同意、不联网）：无有效官方时校验 SHA/封套/3-10-29-38 后导入 v3；已有合法官方（含低/同/高、停用）只 adopt 不覆盖；非官方来源占用 `rstar.official` 时冲突不覆盖并保留警示；`official.seedBootstrapDone` 一次性标记防删除/停用/撤回后复活（旧 JSON 缺省 false；77-A 旧态首次装一次）。
- 调度器单飞/`_opBusy` 互斥/busy fail-closed、基于最新状态的 save-first 合并与两路（快照非空恢复旧字节、快照为空删除并 reload）回滚；`runDue`/`checkOfficial` 区分 busy 与 corrupt/storageError，种子失败不伪造成功状态。规则页订阅 Tab 入口初始化、`_load` queued rerun、busy 一次性 listener（dispose 移除）、`_onSubscriptionsChanged` 立即 force load；新增/更新合成单测与 Widget 用例。
- 说明：未发布 v2 feed/2.0，未执行 `--remote`，未做模拟器/真机实测（留给协调者），未删除内置规则；`rules-feed/v2/**` 与冻结文件零改动；升级矩阵与未跑格见 `docs/reports/upgrade-path-matrix.md`。

## 2026-12-27 自动记账改为完全依赖规则包（V2-7 / 77-C 分支实施，未发布）

- 自动记账不再内置兜底解析：无障碍、通知与截图识别都只按已安装的规则包（随包官方 v2 规则或手动导入/订阅的 v1、v2 规则）生成账单；没有任何可用规则时不会生成草稿、不会报成功，账本数据与已有订阅不受影响。
- 规则页在没有可用规则时直接说明“当前没有可用规则，不会自动生成账单”，并给出打开订阅页签的真实入口；系统应用行仍保留用于采集开关管理，但不再伪装成规则；采集开关、自定义分类覆盖与规则包各自的职责在界面中分开说明，系统行不再进入空白伪规则详情页。
- 截图识别在微信/支付宝没有任何订阅规则时返回“无规则”，未知应用仍返回“不支持的应用”，空文本与列表页仍先报“没有文字/列表页”；通知内容闸门继续优先于无规则诊断。
- 升级与回滚：首次启动/升级仍先本地安装随包官方 v2 规则（离线、未同意也可用）；已有合法官方订阅只登记不覆盖；非官方来源占用官方 id 时保留冲突提示；v1 与 v2 规则源都继续保留，旧 v1 客户端仍可拉取；行为回滚采用发布更高版本 v2 修复包或恢复 v2 归档，不承诺 APK 降级安装。
- 维护与门禁：新增规则源边界扫描器（旧内置模块、入口与候选字段不得回归，保留文件 dry-run 0 命中）；原生门禁缺少 NDK 即失败，并核对 15 个 JNI 名称集合、15 个声明签名摘要、每 ABI 实际 LOAD 段的 16KB 对齐及 Java 209 行上限；重建 arm64-v8a 与 x86_64 桥接库并刷新校验记录。
- 证据：完整 `bash scripts/gate.sh` GATE PASS（`cargo test --workspace` 1126、`flutter test` 1951、官方 v2 golden 191/191、v1/v2 审计与 parity 与冻结产物一致、`check-native.sh` 通过）；测试下限按已删内置专属测试的一次性例外由 1225 调为 1126，删/迁映射见 ADR-0101。
- 说明：本分支（`SSRYLJRSS/v2-7`，A `c07a80af`、B `62e2421c`）未合并 `main`、未发布 v2 feed/2.0、未执行 `--remote`；api34 模拟器/真机升级回滚矩阵与正式签名 release 为 **UNVERIFIED**，留给协调者/owner，不宣称 77-C 完成。

## 2026-12-27 V2-7 实现复核修复（详情可达性、文档口径与回归）

- 修复规则详情页可达性回归：只要应用还有可管理场景（`scenes` 非空）就能进入并留在详情页，即使该订阅的所有场景都已关闭、`activeModes` 为空也不会被替换成空态，可在详情里重新开启最后一个场景；系统无场景空壳行仍只会跳到订阅页签。无可用规则提示卡仍按是否存在可见且可激活的规则行判断，不掩盖“当前没有可用规则”的诚实状态。
- 维护口径更正：`scripts/gen-official-feed-golden.sh` 是固定 `git archive b2586fc9` 到临时目录离线编译的历史生成器，当前树仍可执行，但默认会覆盖冻结 golden——发布流程禁止重生成，演练只能用 `--out` 指向工作树外临时文件并核对零 diff；`scripts/audit-v1-expressiveness.py` 冻结脚本不改、禁止 `--write`，`--check` 仍随门禁执行。清理删除内置后遗留的过期注释，并补“通知内容闸门优先于无规则诊断”的直接回归。
- 说明：本修复未改公共契约、schema/迁移、备份/CSV、DTO/FRB/JNI 或依赖；未合并 `main`、未发布 2.0、未执行 `--remote`；设备矩阵与正式签名 release 仍为 **UNVERIFIED**。

## 2026-12-27 小星残留清理与转换 Skill 1.5.0（未发布）

- 记账界面与历史文档清理：移除已无入口的 26 条小星导入界面文案，保留通用的“读取所选文件失败”提示；反编译产物与已清理内部资料路径统一改为中性表述，仅调整注释与文档，不改变记账逻辑与数据。
- 转换 Skill 删除对外“小星记账”第三方来源（9 类改为 8 类），不再提供小星表头说明或合成样例；账本格式规范中的历史 `xiaoxing` 枚举与旧六表识别保留，已有历史数据仍可只读保留与校验。
- 转换 Skill 版本号升为 1.5.0（`VERSION`、分发清单与 App 下载入口同步）；**1.5.0 尚未发布**，尚未创建新 tag/Release，App 中的新版本下载链接在发布前暂不可用；规则作者 Skill 版本不变。

## 2026-12-27 SkillHub GitHub 导入合规修复（事项 78，转换 1.5.0 / 规则作者 1.1.0 未发布）

- 按 owner 2026-12-27 事项 78 `e2955` 批准与方案 r3 实施（ADR-0105）：主仓两个 Skill 源文件改名为 `skills/rstar-rule-author/SKILL.source.md` 与 `skills/rstar-ledger-converter/SKILL.source.md`，主仓不再有名为 `SKILL.md` 的候选文件；三个打包器读取 `SKILL.source.md` 并输出包根/独立仓库根 `SKILL.md`，包内与独立仓库禁止 `SKILL.source.md` 残留或指向它的链接，源内链接在打包时统一映射回包内 `SKILL.md`。
- 转换 Skill 删除 9 个 tracked 二进制示例（4 个 XLSX、2 个 ZIP、3 张图片），原始字节的精确 base64、大小与 SHA-256 内嵌到 `skills/rstar-ledger-converter/scripts/materialize_examples.py`；解压包/独立仓库首次使用先运行 `python3 scripts/materialize_examples.py --out examples`（`--out` 为 examples 根；同目录文本复制为 no-op、只解码 9 个二进制并校验 SHA-256，连续两次幂等；不同目录复制文本并解码，目标不同字节报错）。冻结的 `docs/import/**` 原文不改，物化后其中 `examples/...` 命令仍可原样执行；仓库/包不提交生成二进制，生成路径加入 `.gitignore`，打包器拒绝生成物。
- 规则作者 Skill 删除 `fixtures/android-rstar-skill-lab/lab-debug.keystore`，原始字节 base64、大小与 SHA-256 内嵌到 `fixtures/android-rstar-skill-lab/build_apk.py`，构建时只解码到临时 stage 并清理，保持原签名行为；`self_test.py` 校验字节摘要与损坏常量负例。
- `scripts/package_skillhub.py` 提供唯一共享合规检查器 `validate_skillhub_tree`（42 个 SkillHub 禁用扩展名含 `.DS_Store` 大小写不敏感 + `.keystore`、junk/禁止文件名、无符号链接/junction/reparse、无 `..`/反斜杠路径、严格 UTF-8/无 NUL/无零字节文件、≤200 文件、≤10,485,760 B、根 `SKILL.md` 及 frontmatter 校验、无 `SKILL.source.md` 残留），接入 `build_skillhub`、`package_skillhub.py --check`（系统临时目录构建两变体）、`sync_skill_repos.py --check`、`--stage-dir` 与 `--push` 提交前校验，并带负例自检；源树复制跳过 `.pyc`/`__pycache__`，产物/staging 拒绝。
- `scripts/gate.sh`、`scripts/check-import-skill.sh`、`scripts/check-rule-skill.sh` 与 `self_test.py` 改为受控临时目录物化示例，不向仓库根 `work/` 或 `skills/*/examples` 写生成物；转换 Skill `self_test` 的 `scripts=14` 精确输出同步为 `scripts=15`（含 onboarding/quick-start 文档）。
- 冻结 `docs/rules/README.md` 仅按 owner 批准修改一行仓库 Skill 导航链接为 `SKILL.source.md`，并同步 `check-rule-skill.sh` 对应 `FROZEN` 摘要；其余 `docs/rules/**` 与 `docs/import/**` 8 文件字节不变。
- 新增 `docs/adr/ADR-0105-skillhub-github-import-text-only-skills.md` 并更新 ADR 索引，标注 ADR-0084/0095/0097 的 Skill 结构约定被 ADR-0105 取代；更新 `docs/maintenance/release.md` §5.11、`docs/maintenance/pitfalls.md`、`docs/skills/quick-start.md`；`gate.yml` 增加仅限直接 push `main` 且 base 为迁移前旧 main、head 含新布局标记与 10 个删除路径的一次性 base-gate 例外，其余继续 base gate。
- 转换 Skill 保持 `1.5.0`、规则作者保持 `1.1.0`：本次**未发布新版本、未建 tag/Release、未操作 SkillHub 账号/凭据**；独立仓库同步与 SkillHub 实际导入结果待协调者/owner 执行确认。

## 2026-12-27 SkillHub 实装兼容兜底（事项 78，转换 1.5.0 / 规则作者 1.1.0 未发布）

- owner 2026-12-27 从 GitHub 导入并 `skillhub install` 实测发现：SkillHub 服务端按扩展名白名单静默跳过无扩展名文件（`LICENSE`、`VERSION`、`SHA256SUMS`）与全部 `.sha256` 文件——转换 Skill 缺 7 个（上述 3 个 + `references/standard-ledger-v1.sha256`、`standard-ledger-v2.sha256`、`photo-package-v1.sha256`、`photo-package-v2.sha256`），规则作者缺 5 个（上述 3 个 + `references/rule-pack-v1.sha256`、`v2/rule-pack-v2.sha256`），另有平台注入 `_meta.json`（忽略）；旧安装副本 `self_test.py` 分别以 `FileNotFoundError` exit 1 与“无法识别根”exit 2 失败，确认并非“无影响”。平台页/CLI 版本显示 `1.0.0` 是上传表单默认值，owner 重传/更新时需手动改为转换 `1.5.0`、规则作者 `1.1.0`。
- 转换 Skill：`skills/rstar-ledger-converter/scripts/ledger_common.py` 内置四个冻结规范 SHA-256（`BUILTIN_SPEC_SHA256`：standard-ledger-v1/v2、photo-package-v1/v2）与 `read_skill_version()` 的 `VERSION` → `SKILL.md` frontmatter `version:`（兼容 CRLF/引号）→ 内置 `1.5.0` 兜底；`self_test.py` 在 packed/SkillHub 布局缺 `references/*.sha256` 时用内置预期 SHA 文本继续严格校验规范 md 字节（仍拒绝 CRLF、损坏 md、错误摘要），仓库布局仍要求 `docs/import/*.sha256` 存在且与内置一致、references 存在时逐字节一致；新增内置摘要/版本与 receipt `tool_version=1.5.0` 断言。
- 规则作者 Skill：`skills/rstar-rule-author/scripts/rule_common.py` 内置 `rule-pack-v1.md`/`rule-pack-v2.md` 期望 SHA-256；`self_test.py` 的 `classify_root` 在 `references/rule-pack-v1.md` 与 `v2/rule-pack-v2.md` 存在但 `.sha256` 缺失时仍识别为 skill root（repo root 保持严格），`check_spec_sha` 与 `run_v2_validation_if_present` 在 `.sha256` 缺失时使用内置摘要校验 md 字节，文件存在时仍校验且与内置一致；新增内置摘要比对与 SkillHub 布局识别断言，所有现有负例保持。
- `scripts/check-import-skill.sh` 与 `scripts/check-rule-skill.sh` 新增 SkillHub 过滤后安装布局回归：构建 SkillHub 包并按上述缺失清单删除文件后运行 `self_test.py` 必须 PASS（转换 `scripts=15` 精确行全部不变，规则作者 validation 130/simulate 55/override 21/examples 2），转换过滤布局另断言 `read_skill_version()==1.5.0`；损坏 md/错误摘要负例必须失败。更新 `docs/maintenance/pitfalls.md`、`docs/maintenance/release.md` §5.11 记录实测缺失清单、兜底与上传版本文案；未改 `docs/import/**`、`docs/rules/**`、`rules-source/**`、`rules-feed/**`、`app/**`、`crates/**`、`VERSION`（仍 1.5.0/1.1.0）与仓库/包内文件布局，不建 tag/Release、不操作 SkillHub 账号。

## 2026-12-29 2.0 开发里程碑（事项 110 / 111；尚未发布）

- 事项 110 规则管理页重设计（Batch 0–3）：规则按应用归类，新增独立二级页、订阅列表与共享设置，并补齐每 App 总开关的后端支持，让自动记账规则的查看、订阅与开关更清楚。
- 事项 111 统一账单导入导出（Batch 0–5）：账单导入导出改为单一 ZIP 账单包，导出支持 3 项内容；转换 Skill 升至 2.0.0，提供统一包命令行工具与面向新手的教程，并加入四重防改账保护。
- 验证结果：完整门禁通过，`cargo` 测试 1162 项、Flutter 测试 2032 项全部通过；转换 Skill 自测输出 `ledger_packages=30` / `scripts=18`，`check-import-skill` 通过。
- 当前状态：以上改动尚未发布，没有创建 tag 或 Release。

## 2026-12-31 转换 Skill 3.0.0 纯文档精简（Card 2，未发布）

- 转换 Skill 改为纯格式文档：仓库源只保留 `VERSION`、`SKILL.source.md` 与 `references/format-spec.md` 三个文件，删除 18 个脚本、33 个示例、4 个模板、10 个测试向量与 27 篇旧参考文档，不再分发 `photo-package-v1/v2`、`rstar-book-context.v1` 与旧 `rstar-mapping.v1` 的说明或工具。
- 说明覆盖 18 列 `standard-ledger-v1`、29 列 `standard-ledger-v2`、9 列 `rstar-account-init-v1` 与 `rstar-ledger-package-v1` ZIP 的结构、限额、枚举和错误语义；转换改由用户本机 Agent 使用自身工具写一次性脚本，执行只读探查、映射确认、转换和对账，不内置命令、不联网、不外发真实账单。
- 打包器改为确定性生成 8 文件纯文本 ZIP（`VERSION`、`SKILL.md`、`LICENSE`、`QUICKSTART.md`、`README.md`、`references/format-spec.md`、`references/SOURCES.md`、`SHA256SUMS`），`package_skillhub.py` 对纯文档转换 Skill 返回 `self_test=n/a (doc-only)`，`check-import-skill.sh` 保留冻结规范摘要与包内容校验并瘦身。
- 同步 App 转换 Skill 版本常量为 `3.0.0`、能力与分发元数据、维护文档与 ADR-0107 修订注记；`docs/import/**`、`docs/rules/**`、`rstar-rule-author` 与 App 业务逻辑不变，契约未改，未创建 tag 或 Release。

## 2027-01-01 规则作者 Skill 2.1.0 / 转换 Skill 3.0.1（版本号与发布准备）

- 规则作者 Skill 升至 `2.1.0`（向后兼容 minor）：真机采集改为 R星 App 开发者通道 + 本机 `adb` 转发（在 App 开发者选项开启真机采样通道，经 `adb forward` 访问本机回环接口），`references/device-sampling-optional.md` 同步为开发者通道采集流程；修正 notice 文案与截断字段文档，并同步共享 quick-start。`SKILL.source.md` 与 `references/**` 正文未在本轮再次改动。
- 转换 Skill 升至 `3.0.1`（patch）：仅同步共享 quick-start 文案；仍为纯文档 8 文件包，格式规范与包结构不变。
- 同步两个 `VERSION`、`scripts/skill-distribution.json` 的 `version`/`file` 与 `app/lib/src/skill_links.dart` 的展示版本常量及其测试；维护文档的现行版本/发布口径改为 2.1.0 / 3.0.1，并说明两个独立仓库的 GitHub Release：历史 `v2.0.0`（规则作者）/`v3.0.0`（转换）与本轮 `v2.1.0` / `v3.0.1`（独立仓库推送与 Release 由协调者执行；本提交不创建 tag/Release）。
- 验证：`check-rule-skill.sh`、`check-import-skill.sh`、`package_skillhub.py --check`、`sync_skill_repos.py --check`、`check-docs.sh` 与完整 `gate.sh` 通过；定向 Flutter 测试通过；两个 Skill 的两次打包 SHA-256 一致，规则作者包内 `self_test.py --root .` 输出 PASS，转换包为 8 个文本文件且 `VERSION` 为 `3.0.1`。

## 2027-01-01 官方规则 v5（4 App）与通知闸门强收款定向豁免（事项 144 / ADR-0114；规则作者 Skill 2.2.1）

- 通知闸门（ADR-0114）：Rust `subscription_notification_content_allowed` 与 Python `rule_sim.py` 逐字等价——保留 `NOTIF_DENY_STATUS` 28 词与 `NOTIF_DENY_MARKETING` 7 词，新增 `NOTIF_RECEIVE_STRONG = ["已成功收款","收款成功","收款到账"]`（不含「入账」「的收入」）；命中强收款词时仅豁免 `"转入"` 与营销闸门，其余 27 词在任何情况下绝不豁免；`txn = 支出词 || received_strong`；`NOTIF_INCOME` 增 `"已成功收款"`（`crates/rstar-autoparse/src/v2/kernels.rs`）。`notification_gate_keywords_match_v2_kernel` 单测改为从内核常量派生并覆盖 8 条新向量。
- 冻结规范 v2 解冻刷新（仅 ADR-0114 批准范围）：`docs/rules/v2/rule-pack-v2.md` §5.2/§7.15/§8.1/§9.1 与 `.sha256`、`docs/rules/v2/README.md`、`docs/rules/v2/test-vectors/README.md`、`simulate-cases.json` 202→210 条（放行 3：实机支付宝收款「已转入余额」、强收款+营销词、收款到账含转入；拦截 5：余额宝转入、基金自动转入含「已入账」、零钱通转入、零钱提现、退款含强收款词与「转入」）。`scripts/check-rule-skill.sh` 仅更新 5 项 v2 `FROZEN` 摘要与 `rule_common.py` 的 `BUILTIN_SPEC_SHA256["rule-pack-v2.md"]`；9 项 v1 摘要、`docs/rules/README.md`、`rules-feed/v1/**`、`scripts/rule_v1_legacy/` 零改动。
- 官方规则源 `rules-source/official-v2.json` 升至 `version: 5`：**4 App（支付宝/微信/京东/美团与大众点评）/ 15 场景 / 41 规则**（18 条旧规则 + 23 条 v3 规则按重映射表归并到 `catalog.rs` 规范 sceneId；删 6 App 与 14 表/2 值）；微信 6 条旧 a11y 拆入 `codes.max: 3239` 旧版本组、17 条 v3 OCR + 2 条旧英文 OCR（去 `"8.0."` 锁）+ 2 条 v3 通知入无约束组；修京东/美团 4 条通知 `examples`。`validate --lint` 对仅含 `codes.max` 的旧版本退役组不再报 `missing_generic_version`（`rule_validate.py`、`references/troubleshooting.md`、`self_test.py` 同步；其余缺泛化组仍报警）。
- `build-rules-feed.py --feed v2` 实测：`official.json` **186,202 B**（SHA-256 `58801a10820d3066d0709bca0b542855d073245829066fead81738457d5da412`）、`official.sha256` 80 B、`official.check.json` 36 B（`{"id":"rstar.official","version":5}`）、`CHANGELOG.md` 4,481 B、`README.md` 2,501 B、`release-assets.sha256` 403 B；`ocr.lines` 带 `sort:"ocrRows"` 65 处；`rules-feed/v2/**` 重生成并逐字节同步 `app/assets/official-v2/**`。连带更新 `official_seed_bootstrap.dart`、`l10n.dart` `rulesOfficialScopeNote`、`official_seed_bootstrap_test.dart`、`auto_feed_defaults_test.dart`、`check-rules-feed.sh` 与 `build-rules-feed.py` 的 v5 发布说明。
- 回归资产：`official-feed-golden-v2.json`（原 191 例）归档到 `crates/rstar-autoparse/tests/fixtures/archive/official-feed-golden-v2.json`（另归档 `official-v2-v4-oracle.json` 与 `expressiveness-cases-v2-v4.json` 供冻结的 v1 审计继续读取）；新 v5 回归集 `official-feed-golden-v5.json` **86 例**（京东 11 + 美团 9 + `v3.*` 45 例含实机支付宝正例 + 微信版本路由/无版本证据 7 例 + stale overrides/禁用 8 例；旧 a11y 显式 `versionCode <= 3239`），`ocrRows` 静态断言下限 65（实测 65）。`rules-source/expressiveness-cases-v2.json` 重建为 **64 例**（19 条保留 v1 基线 + 45 条 v3 迁移，覆盖全部 41 条规则），`scripts/audit-v2-expressiveness.py --check` 64/64 `v2Covered`、3-way diffs=0；`rules-source/expressiveness-v2-result.json` 与 `docs/reports/v2-expressiveness-audit.md` 由 `--write` 重生成。
- 既有测试适配 v5（仅测试代码，不改产品断言）：`rstar-autoparse/src/ocr_tests.rs` 旧版合成页补「当前状态/支付成功」并按 v5 规则重写 4 例；`tests/fixtures.rs` 支持 `versionName`/`versionCode` 字段，4 个旧 fixture 改为 v5 可命中（2 个旧通知正文、2 个微信旧 a11y 显式 `8.0.80`/`3239`），抖音 3 个无规则 fixture 归档到 `tests/fixtures/archive/`；`rstar-bridge/src/auto_ocr_test_support.rs` 的微信账单详情合成页改为 v5 通用样式（「当前状态」「交易单号」标签、金额带方向符号，`US$` 金额以带负号数字金额+邻行 `币种:USD` 表达）；`auto_ocr_tests.rs` 诊断来源断言改为 `auto:wechat:ocr_bill_detail_generic`，原 `version_unknown` 用例改名并验证无约束组缺版本证据时 `version_unknown=false` 且仍返回存储码 2/1；`auto.rs` 3 个红包 a11y 端到端用例显式传旧版版本证据（`8.0.80`/`3239`）。
- 双 ABI `.so` 重编（`cargo ndk -t arm64-v8a -t x86_64 build -p rstar-bridge --release`，显式 `ANDROID_HOME`/`NDK_HOME` 28.2.13676358）：arm64-v8a 5,115,648 B SHA-256 `c7739cef5a14f068e132558f46fee35811eb3634bbce65f48cf00ba2162d46dc`；x86_64 6,316,424 B SHA-256 `f11fee87f159e2c5b9d5342e17695e08f8c2420a0248a064d5371e67bbb5ced3`；`scripts/native-artifacts.lock` 由 `sha256sum` 刷新，`check-native.sh` PASS；不改 FRB DTO / JNI 签名（15 个导出符号与声明摘要 `ef127e0d…` 未变）。
- 版本：事项 145 合入 `origin/main`（`0cbd9708`，规则作者 Skill 2.2.0）后本卡 rebase，并顺延升至 **2.2.1**：`skills/rstar-rule-author/VERSION`、`scripts/skill-distribution.json`（`version`/`file`）、`app/lib/src/skill_links.dart`、`app/test/skill_links_test.dart`、维护文档现行版本；`check-rule-skill.sh` 的 `VERSION`/frontmatter/`SHA256SUMS`/打包一致性校验通过；复核修复轮再 rebase 到 `origin/main` `566b2a09`（含 ADR-0113 与 B1b2 修复）后 `docs/adr/README.md` 保留本卡行与上游 0113 行（本卡 ADR 后于改号轮顺延为 ADR-0114）；`skills/rstar-rule-author/references/{troubleshooting,v2-authoring-guide,v2-fields-quick-reference}.md` 的通知闸门文案改为新口径（28 词仅「转入」在命中 `NOTIF_RECEIVE_STRONG` 时定向豁免、其余 27 词任何情况绝不豁免、强收款词同时豁免营销词），重打包后 35 文件、3,332,524 B、`content_sha256 b3f450278968c8a050d7a1a122c606c0b996086864dd3ec29ee412d0e99f12f1`、SHA256SUMS 34 项一致。`skill-capabilities.json` 不含版本未改。
- 文档：新建 `docs/adr/ADR-0114-notice-gate-receive-transfer-in-exemption.md`（已批准，2027-01-01 owner 批准）并登记 `docs/adr/README.md`；更新 `docs/maintenance/{release,rule-skill-dev,pitfalls}.md`、`docs/reports/{v2-golden-coverage,upgrade-path-matrix}.md`（历史表标归档并补 v5 实测）；`docs/adr/ADR-0114…md` 将「其余 27 词」等表述统一为「28 词中仅「转入」在命中 `NOTIF_RECEIVE_STRONG` 时定向豁免、其余 27 词任何情况绝不豁免」；改号复核轮（dsh r4）rebase 到 `origin/main` `a3024e0f`（上游 `732207ca` 已占用 ADR-0112 `.rstar` v5 分域容器与选域恢复，另有上游 ADR-0113）后，本卡 ADR 文件改名为 `docs/adr/ADR-0114-notice-gate-receive-transfer-in-exemption.md`（正文仅题头编号与「编号依据」行改动），`docs/adr/README.md` 上游 0112/0113 两行原样保留、本卡行移至其后并改链 `0114`；全仓本卡 ADR 引用由 `git grep 0112` 逐处改为 0114（含 `docs/maintenance/release.md`、`docs/reports/{upgrade-path-matrix,v2-golden-coverage,v2-expressiveness-audit}.md`、`docs/rules/v2/README.md`、`rules-feed/v2/CHANGELOG.md`、`scripts/{audit-v2-expressiveness,build-rules-feed}.py`、`rules-source/expressiveness-v2-result.json`、`crates/rstar-autoparse/tests/{official_feed_golden.rs,fixtures/official-feed-golden-v5.json}`），上游 ADR-0112 及其引用零改动；`docs/skills/quick-start.md` 核对无过期规模/版本字样、未改；`docs/history/CHANGELOG.md` 追加本条。
- 改号复核轮（dsh r4）说明：上游 `origin/main` 先合入 `732207ca`（ADR-0112 `.rstar` v5 分域容器、`configs` 三分类与选域恢复）等提交，本卡分支 rebase 到 `origin/main` `a3024e0f` 后不再占用 0112/0113，本卡 ADR 顺延为 **ADR-0114**；`docs/rules/v2/README.md` 中 ADR 跨引用的改动同步刷新 `scripts/check-rule-skill.sh` 的 `FROZEN["v2/README.md"]` 摘要（其余 19 项冻结摘要与 `rule-pack-v2.md` 零改动）；`rules-feed/v2/**` 由 `build-rules-feed.py --feed v2` 重生成（`official.json` 仍 186,202 B / SHA-256 `58801a10820d3066d0709bca0b542855d073245829066fead81738457d5da412`，仅 `CHANGELOG.md` 与 `release-assets.sha256` 更新），Skill 2.2.1 包内容未变（无 skills 源改动）并重打包校验通过；关键门禁在改号后全 PASS：validate `{"ok":true,"warnings":[]}`、simulate 45 例失败 0 组、self_test PASS、parity --all 225 validation + 210 simulate、check-rule-skill PASS、package_skillhub --check `check: ok`、sync_skill_repos --check `check: ok`、check-docs 通过、check-rules-feed `RULES-FEED CHECK PASS`（4 apps / 15 scenes / 41 rules / version 5 / 186202 B、v2 audit 64/64、official v2 golden 2 passed）、check-native 通过（15 符号摘要 `ef127e0d…` 未变）；复跑完整 `gate.sh` 日志 `target/v3-work/logs/gate-r6.log`（不提交）。
- 验证：`validate_rule_pack.py --all-errors --lint --json` → `{"ok":true,"warnings":[]}`；`simulate_rule_pack.py --batch <v5-fixtures> --check-expect --summary` → 45 例失败 0 组（`alipay_notice_receive_gate_blocked` 改成正例 `alipay.notice.receive_success`/1234 分收入）；`self_test.py --root .` → PASS；`check-rule-v2-parity.py --all` → 225 validation PASS + 210 simulate PASS；`check-rule-skill.sh` PASS；`package_skillhub.py --check` → `check: ok`；`sync_skill_repos.py --check` → `check: ok`；`check-rules-feed.sh` → `RULES-FEED CHECK PASS`；`check-native.sh` → 通过；完整 `gate.sh` → **GATE PASS**（21 步全 PASS，墙钟 1420s：`cargo test --workspace` 869s、`cargo 用例数 1196（floor 1160）`、`flutter test` 217s / 2135 passed、`check-native` 未跳过、v2 parity 225 + 210、v2 audit 64/64、official v2 golden 2 passed（86 例）、`check-rules-feed` PASS；文档定稿后同一提交树复跑仍 **GATE PASS**：`cargo test --workspace` 713s / 用例 1196、`flutter test` 635s / 2135 passed；详见 `docs/reports/upgrade-path-matrix.md` V5 节）。复核修复轮最终树（rebase 到 `566b2a09` 后）重跑全部门禁全 PASS：validate `{"ok":true,"warnings":[]}`、simulate 45 例失败 0 组、self_test PASS、parity --all 225 + 210、check-rule-skill PASS、package_skillhub --check `check: ok`、sync_skill_repos --check `check: ok`（35 文件 / 3,332,524 B / `content_sha256 b3f45027…` / SHA256SUMS 34 项）、check-rules-feed `RULES-FEED CHECK PASS`、check-native 通过、check-docs 通过；完整 `gate.sh` 最终树 **GATE PASS**（`gate-r5.log`，21 步全 PASS，墙钟 1094s：cargo test 469s / 用例 1196、flutter test 362s / 2175 passed；同一代码/包树此前 `gate-r3.log` 亦 21 步 GATE PASS，中间 `gate-r4.log` 仅未改动的 `wp14_font_scale_migration_test.dart` 既有主题字体用例时序抖动 1 例，单文件复跑 20 passed、整包 `flutter test` 复跑 2175 passed，不涉本卡改动）。
- 范围边界：本轮未改 Skill 版本号以外的独立仓推送、未 push、未创建 `rules-feed-v2` GitHub Release、未执行 `--remote`、未构建签名 Release APK；真机实测（支付宝「已转入余额」收款、余额宝转入拦截、微信 8.0.81 路由与 OCR 坐标）与旧端升级 APK 后的闸门生效留待合入后。
