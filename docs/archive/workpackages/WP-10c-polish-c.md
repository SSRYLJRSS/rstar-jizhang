# WP-10c 完整度批次·第三波（借贷 / 报销 / 币种金额应用）— M6 P1 收尾

> WP-10 三波中的最后一波。图标库/桌面小组件按清单标注 **P2 不做**（见 WP-10-polish.md）。

## 目标（对齐 app-features.md P1 清单剩余三行）
1. **借贷**：CreatePage 增加 **Loan** 类型 Tab（detail_type=BORROW=3）。
   - 借入（方向=资金流入）/ 借出（流出）/ 还款（流出）三种，按「一级组=借贷」下的二级分类名区分（对齐原 App：DetailEntity.detailType=3 + 二级分类名语义，见 docs/research/app-data-model.md §2）。
   - 金额语义：借入/还款入账方向按二级分类名映射 balance 影响（借入 +、借出 −、还款 −（还出）/（收还款 +）以实现简单一致为准，报告里写清映射表）。
   - 明细列表行显示 Loan 类型标签；借贷行**不进**编辑流（与现有白名单一致，保持只读）。
   - 回收站/图表/月合计口径：借贷不进收/支/转三卡（与 month_summary 现口径一致），图表不进（charts.rs 已排除）。
2. **报销**：detail.reimburse 字段（以 Detail 结构体实际列为准）状态机：无(0)/待报销(1)/已报销(2)。
   - UI：明细行操作区加「报销」循环切换按钮（仅支出行显示）；首页新入口「报销」页 = 待报销列表 + 合计 + 单行切换状态；状态切换即 update（不改余额——报销不产生新账单）。
3. **币种金额应用**：记账页金额输入旁加**币种选择 chips**（CurrencyRepo 列表，当前账本币种默认选中）；选择非本位币时按 `rate_x1000` 换算本位币金额入库（amount_cents=本位币，currency_amount=原币金额列若有，currency_id/rate 写入 Detail 对应列，列名以 Detail 为准）；
   明细行金额后附原币小字（如 `¥12.34 ($1.80)`）；多币种仅展示层换算，余额一律本位币（报告注明）。

## 允许修改/新建的文件
| 文件 | 动作 |
|---|---|
| `crates/xxjz-android/src/ui/create.rs` | Loan Tab + 币种 chips + 换算入库（save_draft 对应逻辑在 mod.rs） |
| `crates/xxjz-android/src/ui/mod.rs` | save_draft 借贷/币种分支 + 报销页挂载 + reload |
| `crates/xxjz-android/src/ui/list.rs` | 行内报销切换按钮 + 原币小字展示 |
| `crates/xxjz-android/src/ui/reimburse.rs` | **新建**（报销列表页） |
| `crates/xxjz-android/src/ui/nav.rs` | Screen::Reimburse |
| `crates/xxjz-core/src/i18n.rs` | 追加双语键 |
| `crates/xxjz-storage/src/repo/detail.rs` | 如需按 reimburse 过滤查询，可加一个查询方法（其余禁动） |

**禁碰**：charts.rs / budgets.rs / cycles.rs / recycle.rs / books.rs / accounts.rs / categories.rs（已验收冻结）；schema 迁移不做（列已存在则用，不存在则该子项留 TODO 并报告）。

## 验收（全部必须绿）
```
cargo fmt --all
cargo clippy --workspace --all-targets --features xxjz-android/host-preview -- -D warnings
cargo test --workspace --features xxjz-android/host-preview
cargo run -p xtask -- dist
```

## 红线（AGENTS.md）
金额 i64 分 / 时间 i64 毫秒；换算乘法用 i64（rate_x1000 × amount / 1000，注意除法截断写注释）；
非测试代码禁 unwrap；文案全走 i18n 双语；horizontal 禁嵌 right_to_left。
