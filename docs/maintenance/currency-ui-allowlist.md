# 币种与金额裸格式化豁免清单（多币种 Stage 1 / C5）

[currency_ui_guard_test.dart](../../app/test/currency_ui_guard_test.dart) 静态扫描
`app/lib/src/**/*.dart`，排除 `amount.dart`、`money_text.dart`、`currency.dart`
与测试文件：

- 不得出现 `¥` 字面量或 `s.yuan`；
- 不得直接调用 `formatCents(` / `formatMoney(` / `formatMoneySigned(`，除非该行带
  `// currency-ui-allow: <原因>` 注释且登记在下表。

页面展示应使用 `MoneyText(currency:)` 或 `moneyTextOf(...)`；可编辑输入框预填使用
`moneyInputTextOf(...)`（纯数值无千分位），只读回显/计算器展示用
`moneyTextOf(..., showUnit: false)`，空态用 `AmountInput.emptyDisplay`。

| 文件 | 行内原因 | 说明 |
|---|---|---|
| `app/lib/src/pages/budgets_page.dart` | `百分比数值格式化` | 预算剩余百分比仅借用分 → 两位小数的数值格式化，不展示货币金额 |
