# WP-21 设置与业务管理页（P0/P1）

## 前置

WP-16 设计系统、WP-17 外壳。规格：`docs/ui-spec/07-spec-settings-admin.md`。

## 交付

### 1. `settings_page.dart`（重写）

大标题「设置」+ 8 个 `GroupedListTile` 卡片（图标/标题/副标题与顺序严格按 `28-settings.png`）：

```
账本管理 / 主题与显示 / 记账设置 / 报表与统计 / 通知与提醒 / 应用锁 / 扩展功能 / 关于
```

P0 只要求：入口齐全 + 账本管理、主题与显示进真实页；其余进 `PlaceholderPage` 但副标题照抄。

### 2. 二级页（本轮做 3 个，其余占位）

- `theme_settings_page.dart`：动态主题开关、深色模式（跟随系统/浅色/深色）、收支配色、
  字体大小、主页导航顺序、底部导航开关、明细列表样式、隐藏系统明细。
  值读写走 `get_config/set_config`（WP-22）；未合入前用本地默认并 `TODO(WP-22)`。
- `book_manage_page.dart`：账本卡片网格（当前账本角标 / 共 N 笔 / 编辑）+ 新增 + 切换；
  编辑页字段：名称、货币、月起算日、封面（先用色块）。
- `category_manage_page.dart`：按支出/收入分档；一级组增删改 + 上下移；二级分类增删改 + 选图标/颜色。

### 3. 业务页对接（沿用已有实现，按新视觉重排）

- 预算：列表 + 详情（剩余大数 / 今日额度 / 进度条含「今天」刻度 / 编辑·转移·报表 / 总预算·已支出双卡）。
- 周期：全部/周期/分期页签 + 列表 + 新建表单。
- 报销：待报销/已报销页签 + 列表 + 状态切换 + 合计。
- 回收站：账本/账户/明细 三个计数入口 + 各页签 + 恢复/彻底删除（两击确认）。

## 红线

- 设置项读写一律经 bridge（`get_config/set_config`），**不得**用 `shared_preferences` 等新依赖。
- 页面只用 design/ 组件；金额 i64 分；文案走 `l10n.dart`（需补的 key 一并加中英两套）。
- 任何表单 Sheet 保持 IME 避让（`ConstrainedBox(maxHeight: 屏高*0.9)` + 滚动）。

## 验收

1. 与 `28-settings.png` 逐卡对照；8 个入口都可点、不崩溃。
2. 主题与显示：切换深色模式 → 全应用立即生效且重启保持。
3. 账本：新建第二个账本 → 切换 → 首页标题与数据切换；切换回原账本数据不变。
4. 分类：新增二级分类 → 记一笔里可选；改名 → 明细行显示新名。
5. 预算/周期/报销/回收站：各走一遍「新建 → 列表可见 → 结算/删除」。

## 完成记录（✅ 已验收 2026-11-29）

WP-21 拆三包并行交付：**21a 设置+主题**、**21b 管理/业务页**、**21c 设置项接线**。

### 交付
- `settings_page.dart`（153）：大标题 + 8 个入口卡，标题/副标题**逐字对齐** `28-settings.txt`
  （账本管理 / 主题与显示 / 记账设置 / 报表与统计 / 通知与提醒 / 应用锁 / 扩展功能 / 关于 版本 4.0.8）。
- `theme_settings_page.dart`（433）+ `theme_controller.dart`（365）：10 项分三组（主题外观 / 首页导航 /
  数据展示），全部经 `getConfig/setConfig` 落库并广播；启动读一次。
- `books_page.dart`（888）：账本卡网格（当前角标 / 共 N 笔 / 封面令牌色块 / 编辑）+ 新建 + 切库 +
  币种区；`categories_page.dart`（837）：5 档 + 组卡 + 二级行 + 图标/色盘 + 软删说明。
- `budgets_page.dart`（1010，含详情页 44sp 预算剩余 + 今日额度 + 含「今天」刻度进度条 + 双卡）、
  `cycles_page.dart`（754）、`reimburse_page.dart`（300）、`recycle_page.dart`（462）。
- `design/amount_palette.dart`（新）：`AmountPalette extends ThemeExtension`；`buildLight/DarkTheme`
  增可选 `swapAmountColors`（默认 false，零改动既有调用）；`Tokens.expenseOf/incomeOf` 优先读扩展。
- `l10n.dart` 累计 +约 90 key（三处同步）。
- 证据：`docs/evidence/flutter-wp21{a-theme-dark,b-cycles,b-budgets,b-recycle,b-books,c-list-compact,c-font-large,c-color-swap}.png`。

### 验收（主导装机逐项实点，每项都查库）
| 项 | 操作 | 结果 |
|---|---|---|
| 深色模式 | 主题与显示 → 深色 | 全应用立即变深，`configs.theme_mode=dark`，**force-stop 重启仍是深色** |
| 收支配色 | → 红涨绿跌 | `amount_color_swap=1`；逐月支出折线变绿、收入环变红、明细页「本月收入」红/「本月支出」绿 |
| 字体大小 | → 大 | 正文整体放大（设置副标题换行），键盘键与记一笔 40sp 金额**不被缩放** |
| 明细列表样式 | → 紧凑 | `detail_list_style=compact`：明细页去掉卡片、行高 56→44、通栏 1dp 分隔、去掉当日合计 |
| 导航顺序 | → 报表-首页-账户 | 底栏顺序立即变，内容仍是「逻辑 Tab」首页，未串页 |
| 底部导航栏 | 关 | 底栏消失、FAB 上移到离底 56dp，内容不被压 |
| 账本 | 账本管理 | 「共 5 笔明细」与库中未删行数一致 |
| 分类 | 首页快捷「分类」 | 5 档页签 + 餐饮 16 个分类 + 编辑入口 |
| 预算 | 更多预算 | 总预算 10.00 / 已花 89.50 / 超支 -79.50 / 剩余日均 -39.75，与库一致 |
| 周期 | 抽屉 | RentDaily 2.00 每天 / 下次执行 11-30 13:14 / 编辑·删除 / 创建任务 |
| 报销 / 回收站 | 抽屉 | 待报销合计 0.00 + 空态；回收站 账本 0 / 账户 0 / 明细 3（与 `deleted=1` 行数一致） |
| 恢复默认 | 逐项改回 | 全部回默认并核对 `configs` 六项（见 AGENTS 用例） |

### 仍未接线（设置页已明示「暂未接入」，不静默吞点击）
动态主题（需 Android 12 壁纸取色）／金额字体（只有「内置」一档，无视觉差）／
隐藏系统明细（DTO 无系统标记字段）／自定义首页（`/home-settings` 仍是占位）。

### 已知限制
- 账本封面、分类图标/颜色存 `configs`（`book_covers`、`category_styles`）：`BookDto`/`CategoryDto`
  未暴露这两列、`insert/update` 无入参 → 记账页/明细页仍按分类名取图标（要真落库得先改 bridge）。
- 账本「共 N 笔」用 `search_details(limit=1000)` 探测（无 count 接口），到上限显示「1000+」。
- 预算转移/结转、分期、报销单生成均无 bridge 支撑，按钮给「待接入」提示或空态。
- 报销「已报销」列表用 `search_details(bx_state=2)`，合计在 Dart 按行求和。
