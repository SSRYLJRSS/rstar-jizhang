# WP-14 Flutter 功能页组（回收站/预算/周期/报销/借贷收尾）+ 无障碍服务接入

## 前置
WP-12/13 完成。本包把剩余功能页搬进 Flutter，并把自动记账服务接进 Flutter 工程。

## 页面规格
1. **回收站**：TabBar 五档（明细/账户/分类/账本/预算/周期——按 storage 现有五类实际为准）；
   行级 Restore / Delete forever（两击确认）。Bridge：四/五类 `list_deleted / restore / purge`。
2. **预算**：当月列表卡（行名/已花/剩余/超支红字）+ FAB 新建（绑定档位+金额）+ 编辑/软删。
   Bridge：`list_budgets(book_id, month_start_ms, utc_offset_ms)`（已花聚合在 Rust 侧）/
   `insert_budget / update_budget / soft_delete_budget`。
3. **周期账单**：列表卡（名称/金额/周期/下次执行/启用 Switch）+ 新建/编辑（名称/金额/周期单位
   SegmentedButton/分类）+ 导入历史行禁编辑标注「需重建」；保存后立即 bridge `run_due_cycles(now)`
   触发补跑（幂等由 storage 保证）。Bridge：`list_cycles / insert_cycle / update_cycle /
   soft_delete_cycle / run_due_cycles(now_ms)`。
4. **报销**：待报销列表 + Pending total 头卡 + 行级切换（无→待→已→无）。Bridge：`list_wait_reimburse /
   set_bx_state(id, state)`。
5. **借贷**：WP-12 记一笔已含四档 Tab——本包补：借贷行符号/金额方向在明细行的展示确认（旧逻辑
   borrow_sign 语义经 bridge DTO 字段带出，Dart 不重复实现）。
6. **无障碍服务接入（关键）**：
   - `app/android/app/src/main/AndroidManifest.xml` 注册 `XxjzAccessibilityService`
     （accessibility-service + @xml/auto_service_config，配置抄 rust-rewrite/java/ 旧桩与 res/xml）；
   - Java 类放 `app/android/app/src/main/java/com/cxincx/xxjzrs/XxjzAccessibilityService.java`
     （照抄旧桩 ≤150 行；System.loadLibrary 改为加载 FRB 产物 `libxxjz_bridge.so`——以 WP-11 实际
     so 名为准，报告注明）；res/xml/auto_service_config.xml + strings 资源迁入 Flutter 工程；
   - JNI 导出 `Java_com_cxincx_..._nativeOnEvent` 从旧 xxjz-android/jni_bridge.rs 迁入
     xxjz-bridge（代码基本原样：预检→parse→短连接→入库→通知；通知文案经 lang 参数）；
   - 模拟器验收：settings put secure 启用 → dumpsys 绑定成功 → 遍历无关页面零误入库 → logcat 无 JNI 异常。
7. **币种**：记账页 chips 已在 WP-11/12 基建中——本包确认换算入库链路（to_base_cents 语义在
   bridge 侧）+ 明细行原币小字。

## 验收
1. 四门 + flutter analyze 0 issue。
2. 模拟器走查截图 docs/evidence/flutter-wp14-{recycle,budgets,cycles,reimburse}.png +
   服务绑定 dumpsys 输出摘录进报告。
3. 端到端：新建预算 → 记一笔超支 → 预算页红字；新建每日周期 → 触发 run_due_cycles → 明细出现
   from=CYCLE 行且二次触发不重复；软删周期 → 回收站 Cycles Tab 可恢复。

## 红线
同 WP-12/13；jni/auto 迁移不改业务逻辑（与旧实现逐函数对齐，报告列差异）；PowerKeeper/MIUI 适配不做。
