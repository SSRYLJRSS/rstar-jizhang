# WP-11 Flutter 脚手架 + FRB 最小闭环（M7 第一波）

## 目标
建起 Flutter + flutter_rust_bridge 工程，产出一个**装上模拟器后、首页显示真实 ledger.db 数据**的 APK
（Material 3 深浅色自适应）。本包只打通链路，不做完整页面。

## 前置（主导已完成/进行中）
- Flutter SDK 安装到 `F:\tools\flutter`（安装脚本 build-cache/flutter-dl/install.sh，含 flutter doctor 验证）。
- Android SDK/JDK21 已在位；Gradle 由 flutter wrapper 自动下载（免管理员）。
- ADR-0016 已落档：eframe 退役为旧 UI（保留不删），新流水线 `flutter build apk`。

## 工程布局（在 rust-rewrite/ 下新增，Cargo workspace 不动）
```
rust-rewrite/
├── app/                        # Flutter 工程（flutter create --org com.cxincx xxjz_flutter → 名 xxjz_flutter）
│   ├── android/                # Manifest 加无障碍服务注册 + auto_service_config（抄 java/ 旧桩）
│   ├── lib/                    # Dart 代码（main.dart / api.dart / theme.dart / pages/）
│   └── pubspec.yaml
├── crates/xxjz-bridge/         # **新建** Rust crate：FRB API 面（core/storage 的薄封装）
│   └── src/api.rs              # 暴露给 Dart 的函数（见下）
└── (workspace Cargo.toml 挂 xxjz-bridge)
```

## API 面最小集（本包只做这些）
- `open_db(dir: String) -> AppInfo`（打开 files_dir/ledger.db + 种子幂等 + 返回默认账本名/币种）
- `home_summary(book_id, now_ms, month_start) -> HomeSummary`（今日/当月 支出·收入·转账，复用 DetailRepo::month_summary）
- `list_recent(book_id, start_ms, end_ms) -> Vec<DetailDto>`（复用 list_by_range，DTO 字段全 i64/String）
- `create_expense(book_id, amount_cents, group_id, category_id, account_id, occurred_at_ms, remark) -> i64`
  （复用 DraftBill+DetailRepo+recalc，from=MANUAL）
- 时间本地化换算沿用 timeutil（Dart 侧只传 now_ms 与 utc_offset_ms）。

## 验收（全部必须绿）
1. `flutter analyze` 0 issue；`flutter test`（如建了测试）通过。
2. `flutter run`（<emulator-serial>）装机后首页显示：账本名「日常账本」+ 今日/月汇总卡（真实 DB 数据）+ 最近明细列表。
3. `cargo clippy --workspace --all-targets --features xxjz-android/host-preview -- -D warnings` 与
   `cargo test --workspace --features xxjz-android/host-preview` 仍全绿（bridge crate 不破坏旧门）。
4. 截图证据 docs/evidence/flutter-wp11-home.png（深色一版 + 浅色一版）。

## 红线
- Dart 侧禁直接写 SQL——一切经 bridge API；金额/时间全程 i64 分/毫秒（Dart int）。
- i18n：Dart 侧 Material 3 自带文案本地化；业务文案本包先硬编码中文（WP-12 统一迁移 i18n 表）。
- 旧 egui 代码零触碰；Cargo.toml 改动仅限 workspace 成员追加。
