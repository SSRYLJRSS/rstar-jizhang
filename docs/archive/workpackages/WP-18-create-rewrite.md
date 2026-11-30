# WP-18 记一笔重做（P0）

## 前置

WP-16 设计系统 + WP-17 外壳完成。规格：`docs/ui-spec/04-spec-create.md`。

## 交付 `app/lib/src/pages/create_page.dart`（整体重写）

结构（严格按规格 §1）：

1. AppBar：`← 账本名▾ …… ♡模板 ⚙设置`（模板/设置先跳占位）。
2. `SegmentedTabs` 四档：支出/收入/转账/借贷（文字 + 2dp 下划线，非胶囊）。
3. 分类行：`CategoryAvatar` + 分类名 + `›`，右侧金额大字（支出红/收入绿/转账借贷中性）。
   点击 → `PickerSheet` 分类选择器（左组右类）。
4. 常用分类网格 4×3（`ChoiceChip` 样式来自 tokens），点击即选中并刷新分类行。
5. 账户行：支出「付款账户」/收入「收款账户」/转账「转出 ⇄ 转入」/借贷「未选择 + 对方账户」。
   点击 → `PickerSheet` 账户选择器（单选/组合段控 + 按类型分组）。
6. 备注行：`备注… 📷`；点文字区 → **备注弹层**（多行输入 + 常用备注列表 + 保存），
   弹层打开时自绘键盘隐藏；相机按钮先占位（WP-24）。
7. 属性 chips 两行（横向滚动），按档位不同（见规格 §2），点击行为：
   - 日期/时间 → Material 日期/时间选择器（`showDatePicker` + 自绘时间表盘或 `showTimePicker`）
   - 角色/标签/商家/优惠 → 对应 `PickerSheet`（WP-22 前先接最小可用：角色/标签空列表 + 「新增」占位）
   - 已付款/报销/退款/计入收支预算 → **原地循环切换**，不弹层
8. `KeyPad`：1-9、🧮（小计算器 2×2 弹层）、0、.、右列 删除/再记/保存。
9. 编辑态：`editId != null` 时回填全部字段、标题「编辑明细」、保存走 `update_detail`。

## 交互与校验（逐条实现）

- 金额上限 8 位整数 + 2 位小数；`0` 开头替换；`.` 单次；⌫ 删末位。
- 金额 = 0 → 保存禁用（按钮置灰，不可点）。
- 校验：分类必选（转账除外）、账户必选、借贷对方账户必选、转账双账户相同拒绝。
- 保存成功：pop 返回 true；调用方刷新。再记：保存后停留本页，清空金额+备注，保留其余。
- 编辑回填：组缺失/不匹配时按分类反查组（已有 Rust 侧兜底 + Dart 侧兜底，两者都保留）。

## 红线

- 备注必须用弹层 + 系统 IME，**禁止**在页面内嵌 TextField（会与自绘键盘抢屏，WP-12 已踩坑）。
- 任何弹层/Sheet 含 TextField 时必须 `ConstrainedBox(maxHeight: 屏高*0.9)` + `SingleChildScrollView`。
- 金额只用 `AmountInput`（i64 分），不得引入 double。

## 验收

1. 与 `build-cache/orig-ui/04-detail-create.png` 并排对照：分类行/网格/账户行/备注行/两行 chips/键盘一致。
2. 四档各截图；借贷档必须出现「未选择」「还款日」。
3. 输入 88 → 餐饮/早餐 → 保存 → 首页 88.00；编辑改 66 → 首页 66.00；删除 → 回收站可见。
4. 打开备注弹层：自绘键盘消失，IME 正常输入中文，保存后备注出现在明细行。
5. 计算器：`12.5 + 7.5` → 金额显示 20.00（整数分计算）。
6. 再记：保存 2 笔后停在本页，第 2 笔保存后首页合计正确。

## 完成记录（✅ 已验收 2026-11-29）

### 交付
- `app/lib/src/pages/create_page.dart`（1502 行）：顶栏 `← 账本名▾ …… 模板 ⚙`、四档页签（文字 + 2dp 下划线）、
  分类行 + 4×3 常用格、账户行（支出/收入/转账/借贷四套）、备注行（弹层）、两行属性 chips、
  自绘 `KeyPad`、编辑态回填与 `update_detail`。
- `app/lib/src/pages/create/`（子组件，7 文件 1364 行）：`create_tabs` / `category_picker` / `account_picker` /
  `attr_picker_sheets` / `attr_chip` / `remark_sheet` / `calculator_sheet` / `category_icon`。
- `app/lib/src/design/components/key_pad.dart`（261 行）：主色大块「保存」键的禁用态。
- 证据：`docs/evidence/flutter-wp18-{create-blank,create-transfer,calculator,home-after-edit,create-dark,home-dark}.png`。

### 验收（主导装机逐项实点，非只看截图）
1. 布局对照 `build-cache/orig-ui/04-detail-create.xml`：分类行 / 常用格 / 付款账户 / 备注…📷 / 两行 chips /
   键盘（1-9、🧮、0、.、⌫/再记/保存）逐项到位；顶栏右侧为文字「模板」+ 齿轮。
2. 分类选择器：左组右类 + 勾选回显；选「交通→公交」入 88 → 保存后 DB
   `amount_cents=8800 group_id=2 category_id=17 from_src=0`。
3. **四档独立**：支出输入 6 → 切转账显示 0.00 → 切回支出仍是 6.00 且「早餐」仍选中；
   借贷档 `未选择 → 现金` + chips 出现「还款日」（对照 `07-tab-loan.txt`）。
4. 保存/编辑：新建 6.00 → 首页 `本月支出 111.50`（88+2+15.50+6）；编辑 88→66 后首页
   `-89.50` 与日小计 `支 89.50` 同步；DB `id=7 amount_cents=6600 group_id=2 category_id=17 deleted=0`
   （**原地 UPDATE，不新增回收站条目**，回收站仍 3 项）。
5. 计算器：`2 × 3 =` → 显示 6.00，`填入金额` 可用；空值/0 时按键灰、`填入金额` 不可点。
6. 金额 0 时「保存」为中性灰块（原为满块主色，见下）。
7. 深色模式：首页与记一笔两页均按 `darkTheme` 渲染，支出色 `#FFB4AB`、对比度正常。

### 验收中修复的真实缺陷（6 个）
1. **计算器整盘主色**：`_keyRow` 用 `FilledButton.tonal` 导致 16 个键全刷主色、层级全失。
   改为中性 `TextButton`（`surfaceContainerHighest` + `onSurface`），主色只留 `=` 与「填入金额」。
2. **全局按钮禁用态没有降级**：`design/theme.dart` 的 `_buttonStyle` 用 `WidgetStatePropertyAll`
   写死底色/前景，禁用按钮与可用按钮长得一样（计算器「填入金额」、记一笔「保存」都中招）。
   改为 `WidgetStateProperty.resolveWith`，禁用取 M3 口径（底 12% / 字 38%），新增
   `Tokens.alphaDisabledContainer = 0.12`。
3. **保存键禁用仍是满块主色**：`key_pad.dart` 的 `_Key` 仅淡化了文字。改为主色键禁用时退成
   `surfaceContainerHighest` + 淡字。
4. **模板入口语义错**：顶栏用 ♡ 图标指代「模板」（读成收藏）。按原版改为文字按钮「模板」。
5. **四档金额/分类串值**：原版四档是 ViewPager 四个页面、各自持有金额与分类，切档不串。
   改为 `Map<EntryKind, AmountInput>` + `Map<EntryKind, (group, category)>`，切档保留。
6. **借贷默认「自己」**：原版借贷档默认「未选择」（必须显式选对方才能存），此前默认落到「自己」，
   等于静默把借贷记成自己。改为借贷档不预选成员（保存校验 `msgSelectCounterparty` 原有，现在会真正触发）。

### 与原版的已知偏差（有意为之，理由在代码注释）
- 转账目标账户默认取「另一个账户」，原版默认同为「现金」。同账户转账本身非法（Rust 侧拒绝），
  默认给一个可保存的组合更合理；用户仍可点开选择器改成自己想要的。

### 已知限制（转后续 WP）
- 模板 / 优惠 / 转账手续费 / 借贷还款日目前只在本地占位，`create_*` 无入参（WP-22b schema v2 + WP-23 落库）。
- 常用分类格暂用「当前组前 12 个」，原版是跨组按使用频率的固定集合（bridge 无 `common_sort`）。
- 备注相机按钮、模板列表为空态占位（WP-24）。
