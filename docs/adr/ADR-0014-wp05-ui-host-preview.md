# ADR-0014 记一笔 UI（WP-05）宿主预览与平台门控

- 日期：2026-11-28
- 状态：被 ADR-0064 取代（代码已删除）

## 决策

1. **UI 模块树**：`crates/xxjz-android/src/ui/`（mod/home/list/create/font/env/nav），
   导航用 egui 内自实现屏幕栈（`nav.rs`），不引第三方 router。
2. **宿主预览 bin（本 ADR 的核心依赖决策）**：给 `xxjz-android` 增加
   `[dependencies] eframe = { version = "0.37", optional = true, features = ["glow", "default_fonts"] }`
   并以 **feature `host-preview`** 启用；`[[bin]] name="preview"` 挂
   `required-features = ["host-preview"]`。
   - 理由：ADR-0012 定下的「宿主端 xxjz-android 是薄桩」原则在 workspace 三件套
     （fmt/clippy/test）上保持零开销——eframe 全链（glow/winit）默认不参与宿主编译；
     开发者需要预览时显式 `--features host-preview`，代价自付。
   - 安卓目标不受影响：`[target.'cfg(target_os="android")'.dependencies]` 的 eframe
     原样保留，两个声明由 cargo 特性统一（feature 集并集）。
3. **xxjz-android 新增依赖 `xxjz-storage` + `rusqlite`（workspace 内，ADR-2 已批准）**：
   记账页经 `DetailRepo::insert` 入库（from=0 手动）、`AccountRepo::recalc_balance`
   实时重算余额；依赖方向符合 GOALS.md §4（android → storage）。
4. **预览数据**：一律内存库（`open_memory` + 种子），不落盘、不碰真实账单（AGENTS §1.3）。
5. **纯逻辑下沉**：金额键盘状态机 `src/amount.rs`、时间字段换算 `src/timefmt.rs`
   不依赖 egui，无条件编译——保证默认 `cargo test --workspace` 覆盖其单测
   （ui/ 模块仅在安卓或 host-preview 下编译）。
6. **字体方案**（ADR-0013 已知问题 2 落地）：可分发字体打包
   `assets-android/assets/fonts/NotoSansSC-Regular.otf`（Noto Sans SC，SIL OFL 1.1，
   来源 https://github.com/notofonts/noto-cjk （Sans/SubsetOTF/SC，许可同目录
   LICENSE-OFL.txt）；安卓入口经 AssetManager 读取，系统 `/system/fonts` 兜底；
   宿主预览读仓库内同文件。
7. **insets**（ADR-0013 已知问题 1）：启动时经 JNI 读
   `DecorView.getRootWindowInsets()` 的 top/bottom 系统栏高度，换算为 egui
   `Margin`（px ÷ pixels_per_point）应用于根 CentralPanel；查询失败回退 0。
   locale/时区同理经 JNI（`Locale.getDefault` / `Calendar` 偏移）。

## 影响与验证记录

- workspace 三件套在默认 feature 下不编译 eframe（`cargo tree -e features -p xxjz-android` 可核）。
- 宿主预览命令：`cargo run -p xxjz-android --features host-preview --bin preview`。
- `amount.rs`/`timefmt.rs`/`nav.rs`/`i18n.rs` 单测随 workspace test 运行。
