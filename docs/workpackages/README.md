# 工作包索引

分派规则见 `../AGENTS.md` §5。每个 WP 一个文件；**一次只派一个**。
状态：⬜ 未开始 / ⏳ 进行中 / ✅ 已验收。

| WP | 标题 | 依赖 | 状态 | 详细文件 |
|---|---|---|---|---|
| WP-00 | Cargo workspace 骨架 | - | ✅（主导完成） | 已并入仓库 |
| WP-01 | 存储层：SQLite schema + Repository + 单测 | - | ✅（flash-coder，验收通过） | [WP-01-storage.md](WP-01-storage.md) |
| WP-02 | ObjectBox 导入器（PC CLI） | WP-01 | ✅（flash-coder 实现；验收复跑：1791 明细、金额对账一致、抽检 10/10） | [WP-02-importer.md](WP-02-importer.md) |
| WP-03 | 自动记账规则引擎 | WP-01 | ✅（核心：alipay/wechat/映射表/公共设施；主导实现） | [WP-03-autoparse.md](WP-03-autoparse.md) |
| WP-03b | 其它 App 深度解析体（云闪付/京东/淘宝/美团/抖音/拼多多/数币，源码 a4/f+ h） | WP-03 | ✅（flash-coder 实现 + 验收通过：43 tests/包名分发/乱码段 smali 核对；红包解析器留 WP-03c） | 同 WP-03 文档 §1 |
| WP-04 | Android 骨架 + APK 打包流水线（M1） | - | ✅（主导完成，模拟器全过） | [WP-04-android-skeleton.md](WP-04-android-skeleton.md) |
| WP-05 | 记一笔 UI | WP-01/04 | ✅（flash-coder 实现 + 验收 e2e 通过；insets 每帧刷新/键盘停靠两缺陷已修） | 大纲已并入实现 |
| WP-06 | 明细列表/搜索 UI | WP-05 | ✅（flash-coder 实现 + 验收 e2e 通过：月视图/编辑/软删；right_to_left 布局缺陷已修；搜索移至 WP-10） | [WP-06-ui-detail.md](WP-06-ui-detail.md) |
| WP-07 | 账户/分类/账本 UI | WP-05/06 | ✅（flash-coder 实现 + 主导代码验收：三门 51 tests 全绿、move_plan/账本切换抽查通过；模拟器 e2e 待 WP-09 落地一并装机） | [WP-07-ui-manage.md](WP-07-ui-manage.md) |
| WP-08 | 统计图表 | WP-06 | ✅（flash-coder 实现 + 主导验收：57 tests 全绿、聚合口径与 month_summary 一致、联合 e2e 餐饮 100%/28 日尖峰与数据吻合） | [WP-08-charts.md](WP-08-charts.md) |
| WP-09 | 无障碍服务 JNI 桥接线 | WP-03/04 | ✅（flash-coder 实现 + 主导代码验收：130 tests 全绿、precheck/窗口去重/映射/锁重试抽查通过、模拟器服务启用+零误入库；偏差留档：通知文案 4 常量待迁 i18n（列入 10a）、API33+ 通知权限缺→真机需授权） | [WP-09-accessibility.md](WP-09-accessibility.md) |
| WP-10 | 完整度批次（周期/预算/回收站/导出…） | WP-06 | ⏳ 拆三波顺序派发：[WP-10a](WP-10a-polish-a.md)（i18n 迁移/回收站/CSV/主题）✅（flash-coder 实现 + 主导验收：203 tests 全绿复跑、purge 解引用/CSV 往返抽查通过、回收站恢复+主题浅色 e2e 通过；android 目标编译漏网缺陷已修并固化进 AGENTS.md §2）；10b 预算+周期账单 ✅（flash-coder 实现 + 主导验收：四门 220 tests 复跑、run_due_cycles 事务原子/spent_cents 口径抽查、Budgets/Recurring bills 页 e2e 渲染通过；AlarmManager 留 P2）；10c 借贷/报销/币种应用 ✅（flash-coder 实现 + 主导验收：228 tests 全绿复跑、borrow_sign/to_base_cents 抽查、Loan 记账+100 不进三卡/报销状态机待报销合计/币种 chips e2e 通过；基准币统一人民币口径留档；图标库/小组件 P2 不做）（[WP-10c](WP-10c-polish-c.md)）；剩余：备份（全库 zip，主机侧 ledger.db 文件+CSV 可代）——**三波全部完成，终稿见 GOALS.md §7 完成审计** | [WP-10-polish.md](WP-10-polish.md) |

| WP-11 | Flutter 脚手架 + FRB 最小闭环 | ADR-16 | ✅（flash-coder 实现 + 主导验收：234 tests + analyze 0 issue 复跑、深浅色截图/真实数据装机核验、FRB 2.13.0 锁版、16KB 对齐 readelf） | [WP-11-flutter-scaffold.md](WP-11-flutter-scaffold.md) |
| WP-12 | Flutter 主界面组（首页/记一笔/明细） | WP-11 | ✅（flash-coder 实现 + 主导验收：15 bridge 单测、analyze 0 issue、release APK 装机 e2e——新建 88→本月 100.34、编辑改 66→78.34、两击删除→12.34 逐分吻合；验收中发现并修复「首页返回不刷新」真实缺陷；深浅色截图归档） | [WP-12-flutter-main.md](WP-12-flutter-main.md) |
| WP-13 | Flutter 管理页组（账户/分类/账本/图表） | WP-11 | ✅（flash-coder 实现 + 主导验收：258 tests 独立复跑全绿、analyze 0、双 ABI 符号校验；装机走查账户新建 1000→净资产 1084.50 逐分吻合、分类 5 档+展开、账本切换/币种、图表横条+fl_chart 折线数据一致；修复 BottomSheet IME 下不可达真实缺陷；留档 xtask dist 不刷 jniLibs 的流程缺口） | [WP-13-flutter-manage.md](WP-13-flutter-manage.md) |
| WP-14 | Flutter 功能页组（回收站/预算/周期/报销/借贷/币种）+ 无障碍接入 | WP-11/12 | ✅（flash-coder 实现 + 主导验收：bridge 55 函数、285 tests 复跑、双 ABI 符号/16KB 校验、无障碍绑定确认、周期幂等补跑；**验收中修复「周期模板缺 group_id → 编辑回填错分类」真实缺陷**并加回归测试） | [WP-14-flutter-features.md](WP-14-flutter-features.md) |
| WP-15 | Flutter 打磨与验收（对照走查+真机清单） | WP-12~14 | ⏸ 暂缓（被 M8 重做取代，见 ADR-0017） |
| WP-16 | 设计系统（tokens/theme/components） | ADR-0017 | ✅（flash-coder 实现 + 主导验收：analyze 0、17 文件 3167 行、14 组件陈列装机深浅截图、修 `_Mark` 撑满整行缺陷；主题已接入 MaterialApp） |
| WP-17 | 外壳 + 首页 1:1 | WP-16 | ✅（flash-coder 实现 + 主导装机对照：三 Tab/抽屉 9 项/首页 6 区块、深浅两套；修复今日重复、FAB 形态、账户顶栏 3 处缺陷） |
| WP-18 | 记一笔重做 | WP-16/17 | ✅（flash-coder 实现 + 主导装机逐项实点：四档独立金额/分类、分类选择器、备注弹层、计算器 2×3=6.00、88→66 编辑、深浅两套；修复计算器满盘主色、全局按钮禁用态未降级、保存键禁用态、模板图标语义、四档串值、借贷默认「自己」6 处缺陷） |
| WP-19 | 明细列表 + 搜索 | WP-17/18 | ✅（flash-coder 实现 + 主导装机：日分组/排序/批量态/紧凑样式、搜索 `>50` 命中 2 笔 166.00；**修复 Rust 搜索未过滤软删行**（曾返回 4 笔 320.00 含回收站行）+ 回归测试） |
| WP-20 | 账户 Tab + 报表 Tab | WP-16 | ✅（flash-coder 实现 + 主导装机：净资产 1,010.50 逐笔可对、占比 73.7+24.0+2.3=100.0；修复排行重复渲染，占比并入图例） |
| WP-21 | 设置/管理/预算/周期/报销/回收站 | WP-16 | ✅（拆 21a/21b/21c 三包：8 入口逐字对齐、账本/分类/预算/周期/报销/回收站重做、6 个设置项真正接线；装机实点每项并查库） |
| WP-22 | bridge 补齐（标签/角色/商家/configs/搜索） | — | ✅（flash-coder 实现 + 主导验收：+21 函数、294 tests 复跑、content hash 双边一致、双 ABI 0x4000、release 装机启动无异常；留档 schema 缺列限制） |
| WP-22b | schema v2 迁移（标签颜色/商家地址/明细优惠·手续费·地址） | ADR-0018 | ⬜ P1 |
| WP-23a | 自动记账：开关门控 + 设置页 + 已保存明细 | WP-09/21 | ✅（主导实现：配置门控 + 10 应用开关 + 统计 + 已保存明细；bridge 70 tests） | [WP-23a-auto-bookkeeping-ui.md](WP-23a-auto-bookkeeping-ui.md) |
| WP-23a2 | 自动记账悬浮窗 + 草稿确认流（原生 overlay） | WP-23a / ADR-0020 | ✅（主导实现：草稿 KV + panel_json + AutoPanel.kt + 预览入口；待真机支付复测） | [WP-23a2-auto-overlay.md](WP-23a2-auto-overlay.md) |
| WP-23b | 本地备份/恢复 + CSV 导入导出（设备端 SAF） | WP-23a | ✅（主导实现：快照/校验/安全副本/穿越防护 + 区间 CSV；备份页/导入导出页；待装机） | [WP-23b-backup-local.md](WP-23b-backup-local.md) |
| WP-23c | 阿里云盘备份（PKCE oob + openFile API） | WP-23b | ✅（主导实现：Dart dart:io 客户端 + 云盘页 + 自动上传；真实链路待 client_id 实测） | [WP-23c-aliyunpan.md](WP-23c-aliyunpan.md) |
| WP-24 | P2 生态（小组件/Scheme/应用锁/通知/日历/图片/分期） | — | ⬜ P2 | [WP-15-flutter-polish.md](WP-15-flutter-polish.md) |
