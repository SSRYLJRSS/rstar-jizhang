# UI 规格库（原版拆解 → 重做依据）

本目录是 **重写 UI 的唯一事实来源**。所有 Flutter 页面必须按这里写，不再凭感觉发明。

## 为什么有这一层

WP-11~14 的教训：按「后端有什么就配一个页」推进，结果是 11 个页面、自造的信息架构、
Material 默认件直出——用户评价「毛坯房」，且功能面相对原版缺失严重。
本目录改用 **「先拆原版 → 定语言 → 按规格实现 → 逐页对照验收」**。

## 采集方法（可复现）

- `scripts/orig_ui_capture.py`：真机（818ebed9，1080×2400，440dpi → 2.75 px/dp）
  逐页 `screencap` + `uiautomator dump`，产出 `build-cache/orig-ui/<name>.{png,xml,txt}`。
  该目录已 gitignore；截图含真实账单，**只本地分析，不进 docs/、不进提交**。
- 安全纪律：只做浏览/单次 tap/back，绝不长按、滑动删除、输入并保存。
- 反编译侧：`reference/decoded/res/layout/`（407 个 layout）+ `reference/jadx/` 源码，
  用资源 id 与 uiautomator 的 `resource-id` 对齐，得到「组件 → 行为」的对应。
- 设备换算：**dp = px / 2.75**；屏幕 393×873 dp。

## 文件索引

| 文件 | 内容 |
|---|---|
| [01-app-map.md](01-app-map.md) | 屏幕清单（P0/P1/P2）、导航图、每个入口的触发方式 |
| [02-design-language.md](02-design-language.md) | 原版视觉实测（颜色/尺寸/组件）+ 新语言定调（极简·苹果·M3 Expressive） |
| [03-spec-shell-home.md](03-spec-shell-home.md) | 应用外壳 + 首页 1:1 规格 |
| [04-spec-create.md](04-spec-create.md) | 记一笔（四档 + 全部 chips + 选择器 + 键盘） |
| [05-spec-list-search.md](05-spec-list-search.md) | 明细列表 / 明细详情 / 全局搜索与高级筛选 |
| [06-spec-account-report.md](06-spec-account-report.md) | 账户 Tab / 资产报表 / 报表 Tab |
| [07-spec-settings-admin.md](07-spec-settings-admin.md) | 设置 8 页 + 账本/分类/标签/角色/商家管理 + 预算/周期/报销/回收站/备份 |
| [08-gap-analysis.md](08-gap-analysis.md) | 原版 ↔ Rust 后端 ↔ 当前 Flutter 三列差距表（含缺失功能清单） |
| [screens.json](screens.json) | 机读屏幕清单，子代理直接消费 |
| [../adr/ADR-0017-ui-language.md](../adr/ADR-0017-ui-language.md) | UI 语言与设计系统决策 |

## 实施纪律（给子代理）

1. **页面结构以本目录规格为准**；规格没写的，回原版截图确认，不许自创。
2. 一律用 `design/` 里的设计令牌与组件（金额色、分类圆标、卡片、胶囊页签、分组列表），
   禁止在页面里硬编码颜色/圆角/字号。
3. 验收必须 **并排对照原版截图**：组件齐全、顺序一致、点击结果一致，再看数字正确。
4. 每个 P0 页交付三张证据：浅色、深色、关键交互后状态。
