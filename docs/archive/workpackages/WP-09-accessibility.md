# WP-09 无障碍服务接线（自动记账上线）

> 2026-11-28 精化：ADR 编号改为 **ADR-0015**（0014 已被宿主预览占用）；验收分两档——
> 模拟器合成事件（代理可完成）+ 真机真实支付（需用户配合，验收方另行安排）。

## 目标
把 WP-03/WP-03b 规则引擎接到 JNI 桥，端到端自动记账：页面文本 → 草稿 → 入库 → 通知。

## 既有设施（勿重复造）
- `jni_bridge.rs::nativeOnEvent` 已接通 Java 桩（pkg/activity/now_ms/hour/texts → `xxjz_autoparse::parse`），
  目前解析结果被丢弃（WP-04 桩，返回 handled 布尔）。
- 引擎侧已给全：`PageInput` / `ParseOutcome{page, draft, account_name, category_name, merchant}`、
  `common::{DEDUP_WINDOW_MS, DEDUP_AMOUNT_SLACK_CENTS, fingerprint, same_page, is_own_ui, is_ignored_page}`。
- 存储侧：`DetailRepo::{insert, list_by_range, get}`、`xxjz_core::source::AUTO(=2)`、`DraftBill::validated`。
- Java 桩 `XxjzAccessibilityService` 已注册（Manifest + auto_service_config）。

## 要做的事
1. **落库方案（ADR-0015）**：服务回调线程内直接 `xxjz_storage::open(files_dir/ledger.db)`
   （`jni_bridge::files_dir` 已有；经 service 的 Context 取 filesDir 需新 JNI 查询——注意服务上下文与
   activity 上下文均可 getFilesDir）。连接用完即关（事件频率低，不必长连接；规避 rusqlite Connection 跨线程）。
   WAL 并发：UI 进程持有连接写库 + 服务短连接写库，SQLite 文件级并发可接受；若遇锁冲突重试 1 次。
2. **去重状态**（原 AutoService.g/f 语义）：进程级 `static Mutex<AutoState>`（指纹、上次指纹、上次成功时间）；
   判重三件：① is_own_ui 直接丢弃；② is_ignored_page 丢弃；③ 与上次成功事件 same_page(指纹) 相似 → 丢弃；
   ④ 与近 DEDUP_WINDOW_MS 内已入库 auto 明细同金额（±slack）→ 丢弃（查 list_by_range 过滤 from=AUTO）。
3. **入库映射**：draft + outcome → Detail（from=AUTO, source="auto:<app>:<page>"）；category/account 名 → id
   映射：CategoryRepo::find_category_by_name + AccountRepo 按 name 匹配（find_by_name 若无则 list 后过滤），
   找不到账户 → 默认账户（DEFAULT_BOOK 首个）+ 备注「自动记账：请确认账户」；找不到分类 → None。
   Transfer/Borrow 类型草稿本期：TransferSuccess 页生成转账明细需目标账户——映射不到则跳过并在通知里说明。
4. **通知**：新增 Java 桩方法（≤150 行红线内扩展）`XxjzAccessibilityService.notifyAdded(String title, String text)`，
   Rust 经 JNI 调用；NotificationChannel 建在 Java 侧（API 26+ 必需）。文案走 i18n（现有「该账单已添加」键）。
5. **开关**：本期不读 configs 表（避免碰 storage，WP-02 在场）；用 SharedPreferences 经 JNI 太重——
   先默认开启 + `is_own_ui` 自保护；分 App 开关/映射表管理页 → WP-10。
6. **模拟器验收（本包必须）**：`adb shell settings put secure enabled_accessibility_services`
   启用本服务 → 用 uiautomator/`adb shell am start` 打开任意含「支付成功 ¥xx.xx」文本的合成场景
   （可用 `adb shell uiautomator dump` 难以造页——改为：临时单元测试 + 一个 debug 广播接收器**不做**，
   最低限度：logcat 过滤本服务 tag，人工触发一个真实 App 页面（如设置页）证明回调链路通、无 JNI 异常、
   无关页面正确地不入库）。

## 验收
- 三件套全绿（`-p xxjz-core -p xxjz-autoparse -p xxjz-android`，workspace 若因他包在修可缩窄并注明）。
- 模拟器：服务可启用、回调链路 logcat 无 JNI 异常、无关页面零入库。
- 去重/映射纯函数有单测（同页相似、60s 窗口、own_ui、忽略页）。
- 真机两笔真实支付自动入账（**需用户配合**，验收方记录 MIUI 后台存活设置）。

## 红线（AGENTS.md）
- 非测试代码禁 unwrap；JNI 全部失败兜底不 panic（现有 with_env 模式照抄）。
- Java 桩总行数 ≤150 行；禁碰 storage/autoparse/xtask/UI 页面文件。
