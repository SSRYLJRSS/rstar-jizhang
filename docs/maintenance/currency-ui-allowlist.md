# 币种与金额裸格式化豁免清单（多币种 Stage 1 / C5）

> **历史说明（ADR-0083）**：`showUnit: false` 是单币种收敛前的调用口径；现在
> `MoneyText`/`moneyTextOf` 恒输出纯数字，已无 `showUnit` 参数与 `currency.unit`
> 单位拼接。本表的旧规则（`¥`、`s.yuan`、裸 `formatCents(` 等）与下表登记继续原样
> 生效；单币种方向的新规则（Hero 唯一胶囊、无币种代码/符号/后缀/轮盘、字面量
> 扫描）见 [currency-display-allowlist.md](currency-display-allowlist.md) 与
> [currency_display_guard_test.dart](../../app/test/currency_display_guard_test.dart)。

[currency_ui_guard_test.dart](../../app/test/currency_ui_guard_test.dart) 静态扫描
`app/lib/src/**/*.dart`，排除 `amount.dart`、`money_text.dart`、`currency.dart`
与测试文件：

- 不得出现 `¥` 字面量或 `s.yuan`；
- 不得直接调用 `formatCents(` / `formatMoney(` / `formatMoneySigned(`，除非该行带
  `// currency-ui-allow: <原因>` 注释且登记在下表。

页面展示应使用 `MoneyText(currency:)` 或 `moneyTextOf(...)`（纯数字，`currency`
仅提供小数位）；可编辑输入框预填使用 `moneyInputTextOf(...)`（纯数值无千分位），
空态用 `AmountInput.emptyDisplay`。

| 文件 | 行内原因 | 说明 |
|---|---|---|
| `app/lib/src/pages/budgets_page.dart` | `百分比数值格式化` | 预算剩余百分比仅借用分 → 两位小数的数值格式化，不展示货币金额 |
