# WP-10 完整度批次（按 app-features.md P1 清单逐个验收）

本包按子项推进，每个子项独立可验收，完成一个勾一个（更新本文档）：

- [x] 周期账单：cycles 表 UI + 到期生成（WorkManager 不可用 → AlarmManager 由 Java 桩 + date change 广播；引擎纯 Rust 可测）——WP-10b 完成（ui/cycles.rs 列表/新建/编辑/软删+启用开关；模板存 data_json 自有 JSON v1；due/advance_next 纯函数对齐原 CycleEntity g()/i()/l()；run_due_cycles 启动+进首页事务补跑 from=CYCLE=3、同一 next_time 幂等不重生成（单测）；导入历史行（原 App 混淆 JSON+amount=0）跳过+UI 标注「导入历史，需重建」；AlarmManager 不做（P2，注释留档差异））
- [x] 预算：budget_groups/budgets 表 UI + 月度对比——WP-10b 完成（ui/budgets.rs 当月列表+当期已花/剩余对比（纯函数聚合口径同 charts.rs：not_include 剔除、只计支出）+ 超支红字；新建/编辑=绑定档位+金额；软删→回收站 Budgets Tab（预算组/预算两段 restore/purge，purge 组先解绑 budget_items.group_id）；行名取绑定对象名——budgets 表无名称列，预算以手动新建数据为准不依赖导入历史值）
- [x] 回收站：四类软删恢复页（明细/账户/分类/账本）——WP-10a 完成（storage 四类 list_deleted/restore/purge + ui/recycle.rs 四 Tab；恢复明细重算余额；彻底删除=物理 DELETE 两击确认）
- [x] CSV 导出/导入：列格式与原 App 对齐（数据模型报告 §6；导出含 BOM 方便 Excel）——WP-10a 完成（storage/csvio.rs 14 列对齐 import.csv 模板；BOM + \r\n；导入 from=IMPORT(4) + 异常行跳过 + 余额重算）
- [ ] 备份：全库 zip（ledger.db + prefs）到用户选目录 + 恢复
- [x] 借贷：借入/借出/还款流程 + 信用卡还款类型——WP-10c 完成（记账页第 4 档 Loan Tab，detail_type=BORROW=3，借入/借出/还款/收款按「借贷」组下二级分类名区分；余额方向复用 recalc_balance 分类名映射：借入/收款 +、借出/还款 −，列表符号 borrow_sign 同口径；借贷行只读不进编辑流、不进收支/转三卡与图表；信用卡还款=转账组「信用还款」二级分类，走既有转账流程）
- [x] 报销：bx 状态机（无/待报销/已报销）+ 报销列表页——WP-10c 完成（bx_state 0/1/2 循环切换；明细行「报销」按钮仅支出行；首页「报销」页=待报销列表+合计+单行切换（list_wait_reimburse 查询）；切换即 update 不改余额）
- [x] 币种汇率应用：多币种明细（currency_amount 与基准 amount 换算展示）——WP-10c 完成（记账页币种 chips 默认当前账本币种；非基准币按 rate_x1000 换算基准币入库（i128 防溢出、除法截断 <1 分、溢出拦截）；明细行金额后原币小字 `($1.80)`；余额一律基准币=人民币，与 csvio 导入口径一致）
- [x] 主题：跟随系统深色模式（egui 主题切换）+ 主色——WP-10a 完成（UiEnv.dark JNI uiMode 探测 + ThemePref 跟随系统/浅色/深色入口放账本页；主色未做，留后续）
- [ ] 桌面小组件：AppWidget（RemoteViews Java 桩 + 数据经 JNI 读取）P2 视时间
- [ ] 图标库：分类/账户图标资源（用 SVG→PNG 预生成，打包进 assets，egui 按名加载）

## 验收
每子项：三件套全绿 + 模拟器手测 + 本文勾选；全部完成后对照 app-features.md §15 P1 清单做完成审计并更新 GOALS.md 里程碑 M6。
