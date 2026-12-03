# WP-05 记一笔 UI（核心记账页）

## 目标
实现记账创建页：支出/收入/转账三型切换、金额键盘、分类/账户选择、时间、备注；保存入库。

## 前置
- WP-01（存储）已验收；WP-04（M1 骨架 + IME 结论 ADR-0013）已验收。
- 字体：确认 ADR-0013 的中文字体方案落地（系统字体加载函数在 `app.rs` 已有雏形，正式化为 `font.rs`，并把可分发字体放入 `assets-android/assets/fonts/`，只允许 OFL/可商用许可字体，记录来源 URL）。

## 要做的事
1. `crates/xxjz-android/src/ui/` 模块树：`home.rs`（占位首页：今日收支 + 明细入口）、`create.rs`（记账页）、导航栈（egui 内自实现简单 screen 栈，勿引第三方 router）。
2. 记账页（`create.rs`）：
   - 自绘金额键盘（0-9、小数点、退格、加减切换），金额显示 `xx.yz 元`（内部 i64 分），**禁止 f64**；
   - 类型切换 Tab（支出/收入/转账；转账出现目标账户选择）；
   - 分类二级选择（从 storage 读，icon 先用文字/色块，图标库 WP-10）；
   - 账户选择、时间编辑（默认当前，可改年月日时分）、备注文本框；
   - 保存 → `DetailRepo::insert`（from=0 手动）→ 返回首页并刷新。
3. `i18n.rs`：本页所有文案集中定义（`&str` 常量表，中英双语，跟随系统 locale 的简单 zh/en 分派）。
4. host 预览：`cargo run -p xxjz-android`（bin target，用内存库）允许开发者不装 APK 就调 UI——[lib] cdylib 之外加 [[bin]] name="preview"，`#[cfg(not(target_os="android"))] fn main()`。
5. 单测：金额输入状态机的纯逻辑（按键序列→金额分值）抽成 `amount.rs` 纯函数并单测。

## 验收
三件套全绿；`cargo run -p xxjz-android` 宿主能记账并存进临时 SQLite（内存库）；
模拟器：APK 中能完成一笔支出→首页/明细可见（WP-06 未完成前先用临时列表页验证）。
