# WP-10a 完整度批次·第一波（i18n 迁移 / 回收站 / CSV 导出导入 / 主题）

> WP-10（11 项清单见 WP-10-polish.md）拆为三波顺序派发，本文件为第一波。
> 第二波：预算 + 周期账单；第三波：借贷/报销/币种汇率应用/图标库（视时间）。

## 目标（P1 清单四项 + 一笔遗留迁移）
1. **i18n 迁移（WP-09 遗留，首项）**：auto.rs 的 4 个通知/备注常量（NOTICE_TITLE/NOTICE_TEXT_ADDED/NOTICE_TEXT_SKIP_TRANSFER/REMARK_CONFIRM_ACCOUNT）迁入 i18n.rs 双语键；
   Lang 来源：服务回调线程经 JNI 查 `thiz.getResources().getConfiguration().locale.getLanguage()`（jni_bridge 新私有 helper，失败兜底默认中文）；
   `store_draft`/`map_draft` 通知文案按 Lang 组装（签名加 lang 参数；相关单测同步更新）。
2. **回收站**：四类软删恢复页（明细/账户/分类/账本）——storage 加「列出软删 + 恢复（deleted=0）」repo 方法（明细化，勿破坏既有接口）；UI 单页 Tab 切换四类，行级恢复 + 彻底删除（彻底删除=物理 DELETE，仅回收站内允许，需二次确认）；恢复明细后重算关联账户余额。
3. **CSV 导出/导入**：storage 新增 csv 模块（host+android 均可用）——列格式对齐 `docs/research/app-data-model.md` §6（原 App CSV 列），导出含 UTF-8 BOM；导入按列解析→Draft→入库（from=IMPORT=4），金额/时间严格 i64 分/毫秒；单测覆盖往返（导出→导入→金额一致）与异常行跳过。
4. **主题**：跟随系统深浅色（UiEnv 已有 locale 通道的思路，深浅色经 JNI `thiz.getResources().getConfiguration().uiMode` 判 night mode；egui Theme 切换已有 apply_base_style 双主题基础）+ 跟随切换入口留设置简页或首项放 Books 页（简单优先）。

## 允许修改/新建的文件
| 文件 | 动作 |
|---|---|
| `crates/xxjz-core/src/i18n.rs` | 追加键 |
| `crates/xxjz-storage/src/repo/*.rs` | 追加恢复/列出软删方法；`crates/xxjz-storage/src/csvio.rs`（新建）+ `lib.rs` 导出 |
| `crates/xxjz-android/src/auto.rs` | 常量迁出（改用 strings(lang)） |
| `crates/xxjz-android/src/jni_bridge.rs` | 服务 Lang/夜间模式 JNI 查询 |
| `crates/xxjz-android/src/ui/recycle.rs` | **新建**（回收站页） |
| `crates/xxjz-android/src/ui/nav.rs` / `mod.rs` / `books.rs`（主题开关入口） | 挂页/入口 |
| `crates/xxjz-android/src/ui/env.rs` | 夜间模式探测接入 UiEnv |
| `docs/workpackages/WP-10-polish.md` | 勾选完成项 |

## 验收（全部必须绿）
```
cargo fmt --all
cargo clippy --workspace --all-targets --features xxjz-android/host-preview -- -D warnings
cargo test --workspace --features xxjz-android/host-preview
```
（workspace 级别现在无并行代理，要求全绿；若遇偶发锁冲突重试。）

## 红线（AGENTS.md）
金额 i64 分 / 时间 i64 毫秒；非测试代码禁 unwrap；文案全走 i18n 双语；UI 数据 on_enter 经 repo 加载；
CSV 导入仅在**副本/新建库**上测试，禁碰 ../apk/ 真实数据原库（§1 红线）。
