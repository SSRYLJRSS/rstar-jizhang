# 单币种显示守护豁免清单（ADR-0083）

[currency_display_guard_test.dart](../../app/test/currency_display_guard_test.dart)
静态扫描 `app/lib/src/**/*.dart`（排除 FRB 生成物 `app/lib/src/rust/**` 与
`frb_generated.*`，不扫 `app/test/**` 与文档），落实
[ADR-0083](../adr/ADR-0083-single-currency-ledger-display.md)：

- 只读金额纯数字，不出现币种符号/ISO 代码/单位后缀/胶囊；
- 唯一展示币种文字的位置是首页「本月结余」Hero 右上角胶囊；
- 记账/模板/输入不再有币种轮盘、换算预览与单位后缀；
- 输入/模板写入固定主币 identity。

旧的多币种 C5 守护（`¥`、`s.yuan`、裸 `formatCents(`/`formatMoney(`）仍在
[currency_ui_guard_test.dart](../../app/test/currency_ui_guard_test.dart) 与
[currency-ui-allowlist.md](currency-ui-allowlist.md) 独立运行，本文件只增补单币种
方向规则，不替代旧规则。

## 规则

| 规则 | 命中内容 | 范围 |
|---|---|---|
| 1 | 已删除组件/API 标识符 `CurrencyAmountBlock`、`CurrencyInlineAmount`、`resolveDetailAmount`、`CurrencyResolution`、`showUnit`；并断言 `currency_display.dart`、`currency_amount_block.dart` 不存在 | `app/lib/src` 全部 |
| 2 | `CurrencyPill(`、`CardCurrencyHeader(` | 仅可出现在 `design/components/currency_pill.dart`（定义，`file-exclusion` 规则 2）、`pages/home_page.dart`（仅 Hero，`line-allow`）、`design/design_gallery_page.dart`（debug 陈列 demo，`line-allow`） |
| 3 | `suffixText:` / `suffix:` 表达式出现 `.unit`、`currency`、`.symbol`、`.code`；允许 `periodDay`、`cycleExecuteCount`、`installmentPeriods` 等非币种后缀 | `app/lib/src/pages/**`、`app/lib/src/design/components/**` |
| 4 | `.code` / `.symbol` 且接收者为币种表达式：标识符 `currency`、`effective`、`scopeCurrency`、`displayCurrency`、`bookCurrency`、`mainCurrency`、`targetCurrency`、`currencyInfo`、`effectiveCurrency`（含 `?.`），以及 `CurrencyScope.currencyOf/maybeCurrencyOf(...)`、`displayCurrencyFor* (...)` 的返回值；`issue.code`、`callback.code`、`FxException.code`、`c.code`、`e.code`、`error.code` 不命中 | `app/lib/src` 全部 |
| 5 | `.unit` 成员访问或 `unit:` 展示 | `app/lib/src` 全部 |
| 6 | Dart 字符串字面量内容中的 `¥`/`￥`、字面 `$`、ISO 代码 `CNY`/`USD`/`JPY`/`EUR`/`HKD`（前后非 ASCII 字母）；扫描器跳过注释，按单/双/三引号、raw string、转义词法提取字面内容并剥离 `${...}`（平衡花括号）与 `$identifier` 插值；`\$` 解码为字面 `$`；raw string 末尾紧邻结束引号的 `$` 视为正则结尾锚点不计 | `app/lib/src` 全部（排除项见下表） |
| 7 | `pages/create_page.dart` 不得出现 `CurrencyWheelPicker`（含构造函数与 `.show(` 入口）、`_pickCurrency`、`convertCurrencyAmount`、`convertAmount`；`pages/create/create_data_source.dart` 不得出现 `loadCurrencies`、`convertAmount` | 仅这两个文件 |

失败信息格式为 `文件:行 规则 N ...`。

## line-allow 表

命中行必须带完全一致的 `// currency-display-allow: <原因>` 行内注释；测试校验：

- 未登记命中失败；
- 登记行对该规则不命中失败；
- 行号/文件/原因与源码注释不一致失败；
- 源码有 allow 注释但无对应命中/登记失败。

允许登记的行级豁免（全部属于 ADR-0083 的非金额元数据例外）：

| 文件 | 行 | 规则 | 原因 |
|---|---|---|---|
| `app/lib/src/pages/home_page.dart` | 481 | 2 | `Hero 唯一胶囊` |
| `app/lib/src/pages/home_page.dart` | 483 | 4 | `Hero 显示有效币种代码` |
| `app/lib/src/design/design_gallery_page.dart` | 153 | 2 | `debug 陈列示例` |
| `app/lib/src/design/design_gallery_page.dart` | 161 | 2 | `debug 陈列示例` |
| `app/lib/src/pages/books/book_form_sheet.dart` | 207 | 6 | `CNY 基准判断` |
| `app/lib/src/pages/books/book_form_sheet.dart` | 356 | 6 | `新建账本币种元数据` |
| `app/lib/src/pages/books_page.dart` | 254 | 6 | `CNY 基准判断` |

## file-exclusion 表

只对下列明确列出的文件/glob + 规则排除；不要求源码 allow 注释，也不要求命中；
测试拒绝把普通生产业务页（如 `charts_page.dart`、`list_page.dart`）加入整文件
豁免。`currency_pill.dart` 只排除规则 2（定义），其他规则仍扫描该文件；
`design_gallery_page.dart` 的规则 2 调用行仍需按上表 `line-allow`。

| 文件或 glob | 规则 | 原因 |
|---|---|---|
| `app/lib/src/design/components/currency_pill.dart` | 2 | 胶囊定义文件（内部自调用，其他规则仍扫描） |
| `app/lib/src/l10n.dart` | 6 | 历史/合法 CNY 元数据文案（非金额展示单位） |
| `app/lib/src/currency.dart` | 6 | 币种符号常量定义与元数据映射 |
| `app/lib/src/design/components/money_text.dart` | 6 | 金额格式器定义（纯数值） |
| `app/lib/src/amount.dart` | 6 | 金额输入/数值格式化定义 |
| `app/lib/src/design/design_gallery_page.dart` | 6 | debug 设计陈列页 demo 文本（release 不注册） |
| `app/lib/src/migration_preview_dialog.dart` | 6 | 迁移预览 `currencyName` 元数据例外（无币种字面量） |
| `app/lib/src/fx/**` | 6 | 网络/FX 币种与汇率元数据 |
| `app/lib/src/rust/**` | 6 | FRB 生成物（全局扫描范围排除） |
| `app/lib/src/frb_generated.*` | 6 | FRB 生成物（全局扫描范围排除） |

ADR-0083 §5 的非金额元数据例外逐项对应：

| 例外 | 落点 |
|---|---|
| 新建账本选择器 / `CurrencyWheelPicker`（仅新建账本） | `book_form_sheet.dart`、`books_page.dart` 的 CNY 元数据行按规则 6 `line-allow`；`currency_wheel_picker.dart` 动态拼 `symbol/code` 不触发规则 4（`c` 不在接收者白名单） |
| 币种管理 / FX 设置 | `books_page.dart` 的 CNY 基准判断 `line-allow`；`fx/**` 规则 6 exclusion |
| 迁移预览 `currencyName` | `migration_preview_dialog.dart` 规则 6 exclusion（无币种字面量） |
| 旧非 RMB 待审计只读提示 | `l10n.dart` 规则 6 exclusion |
| debug 设计陈列页 | `design_gallery_page.dart` 规则 6 exclusion + 规则 2 `line-allow` |
| 跨账本对比混合提示文案（不含币种代码/符号） | `l10n.dart` 规则 6 exclusion；页面不直接读 `.code`（有效身份键在 `currency.dart`） |
| 首页 Hero 唯一币种胶囊 | `home_page.dart` 规则 2 + 规则 4 `line-allow` |
| 定义常量 / 格式器 / FX / 生成物 | `currency.dart`、`money_text.dart`、`amount.dart`、`fx/**`、`lib/src/rust/**`、`frb_generated.*` 规则 6 exclusion |

## 复核要求

- 新增或调整豁免必须同时改源码行内注释与本表（文件/行/规则/原因完全一致），
  并在评审说明为何属于 ADR-0083 §5 的元数据/定义/debug/衍生/网络 FX 例外。
- 不得整文件豁免普通业务页；若展示层确实需要新的例外，先更新 ADR-0083 §5
  与守护测试的允许矩阵，再复审。
- 源码行增删导致行号变化时同步更新 `line`，否则守护测试会报「登记行对该规则
  不命中」或「未登记命中」。
- 改显示层行为（新增金额展示/输入控件）时先跑
  `flutter test test/currency_display_guard_test.dart` 与旧 `currency_ui_guard_test.dart`。
