# ADR-0067：小星记账六表导入（`.xls` / CSV ZIP + 图片）

- 状态：已批准（2026-12-11 owner 明确要求 B2 落库；同名自动加 `(2)` 并返回提示字段）；**2026-12-19 局部取代标注（草案，待 M-GATE 批准）**：仅小星六表导入实现（`xxjz_import/` 与 4 个 `*_xxjz_sheet_import` API）拟被 [ADR-0088](ADR-0088-standard-tabular-import-and-legacy-removal.md) 取代；库内历史 `xxjz-*` 批次及明细只读保留（不可撤销），照片云同步（[ADR-0068](ADR-0068-cloud-photo-incremental-backup.md)）保持有效。
- 相关：ADR-0027（Rust 只按显式区间聚合）、ADR-0039（余额口径）、ADR-0049（导入
  重复识别）、ADR-0060（支付宝导入与 `import_batches`）
- 实施：`rstar-storage/src/xxjz_import/`（`xls_read`、`preflight`、`commit`）、
  `rstar-core::source::XXJZ_SHEET`、`repo/account.rs::replay_balances`、
  `repo/book.rs::purge_in_tx`；bridge 接口见下文，Flutter 入口
  `app/lib/src/pages/xxjz_sheet_import_page.dart`

## 背景

小星记账导出的数据表是一个原生 `.xls`（OLE2/BIFF8），含支出、收入、转账、借贷、
应付款、应收款六张工作表，图片另存为 ZIP。目标是把这批流水导入 R星，但源文件不含
完整关系：账户类型、期初余额、退款、借贷与待收付语义都无法从六表恢复。

约束：

- 不引入新的 Rust/pub 依赖；`.xls` 解析由零依赖的只读 BIFF8 层完成。
- 不合并、不覆盖任何既有账本；一次导入只新建一本账本。
- 金额一律 `i64` 分、时间一律 `i64` UTC 毫秒；不把浮点金额落库。
- 撤销必须能按 `(book_id, batch_id)` 整本删除，不依赖 `current_book_id`（用户可能
  在导入后切换了账本）。

## 决策

1. **新建内容，可复用同名空账本**：账本名取源 `账本` 列。若同名未删账本存在，先
   检查它是否可复用：没有任何明细、没有任何图片引用、且不是正在写入的账本。满足时
   直接复用该账本（内容仍是本批新建），不再造 ` (2)`；只有同名且不可复用（非空）
   才自动加 ` (2)`、` (3)`…。返回 `requested_book_name` / `book_name` /
   `same_name_existing` / `name_adjusted`；`same_name_existing=true` 且
   `book_name == requested_book_name` 表示复用了同名空账本。新账本固定
   `month_start = 1`（月报按自然月）。
2. **来源常量**：`rstar_core::source::XXJZ_SHEET = 6`。0–5 已被手动/语音/自动/周期/
   导入/退款占用，6 此前未使用；用独立来源区分 CSV/支付宝导入，便于批次与审计。
   仅更新 `details.from_src` 注释，**不新增 schema**。
3. **时间**：源日期必须是文本 `yyyy-MM-dd HH:mm:ss`，固定按 **UTC+8** 解释，
   `utc_ms = 本地墙钟 - 8h`。不读设备时区、不取「现在」兜底。
4. **金额**：数值单元格在解析边界是 `f64`，先渲染成固定 6 位小数文本，再用整数运算
   取分；文本金额走严格十进制（最多两位小数）。合计只用 `i64` 分。
5. **单事务写入**：账本 → `import_batches` → 账户/分类/成员/标签 → 照片落盘 →
   明细及关系 → 配置 → 余额重算。任一步失败回滚事务，并删除本批新写入的照片文件。
   - 账户按显示名创建，`kind=0`、期初/余额 0，不猜信用卡/花呗类型。
   - 分类按 `(detail_type, 大类名, 小类名)` 创建；转账类别挂在「转账」一级分类下。
   - 成员按角色名创建，名为「自己」的 `is_default=1`。
   - 明细 `from_src=6`、`currency_id=0`、`currency_rate_x1000=1000`、
     `is_pre=0`、`paid=NULL`、`import_batch_id=批次`、
     `import_row_key="xxjz:{batch_id}:{sheet}:{source_row}"`。
    优惠写 `preferential_cents` 但不扣余额；报销映射为 `bx_state` 与 `is_reimburse`。
   - 导入批次记 `source='xxjz-xls'`、文件名、条数、状态；金额合计、源文件指纹与
     照片代名写入 `configs`（`xxjz_batch_*`），不改表结构。
6. **照片**：只接受当前 `gen-*` 代（读 `CURRENT`）。ZIP 条目按 basename 建索引，
   内容用 SHA-256 区分；每条引用写入
   `book_<id>/xxjz_{batch_id}_{sha8}_{safe_basename}`。目标文件已存在且内容相同则
   复用；同名不同内容**加 `_2` 等后缀，绝不覆盖**。同一内容被两条明细引用时共用
   同一文件。缺图按引用次数计数并在结果里报告；该行所有图片置 NULL，不静默跳过。
   `img_json` 固定为 `{"s":[...]}`，顺序等于源单元格顺序。
7. **硬对账**：提交前在事务内逐行读回比对类型/时间/金额/账户/分类/图片/批次行键，
   按账户名比对**条数与合计**（转账两条腿分别计），再比对总条数与总金额；最后对
   新账本所有账户调用共享 `replay_balances(conn, Some(book_id))`。任何差异回滚。
8. **余额重放显式放行**：`replay_accounts` 从 `host-import` 门控的 pipeline 迁到非门控
   `repo/account.rs::replay_balances`，Android 直接编译；导入路径显式调用它完成硬对账，
   `.lch` 行为不变。
9. **撤销**：`undo_xxjz_sheet_import(conn, book_id, batch_id, photo_root)` 校验批次来源
   以 `xxjz-` 开头、状态已导入、账本内没有本批之外的明细，然后在同一事务内用
   `BookRepo::purge_in_tx` 物理删除整本账本（明细/关系/批次/账户/分类等），清理
   `xxjz_batch_*` 与 `import_fp` 配置；`current_book_id` 指向该账本时一并删除。
   提交后删除 `book_<id>/xxjz_{batch_id}_*` 文件，目录为空则移除；照片删除失败不回滚
   已完成的账本删除，返回残留计数与错误说明。二次撤销返回「批次不存在」。若撤销
   后库内已无账本（典型：复用了首次启动的空种子账本），重新写入默认种子，避免
   当前账本指针与页面落空。导入页用 `import_batches` 的最近 `xxjz-` 记录提供
   「最近一次导入」撤销入口，不依赖结果页仍在栈上。

## Bridge 接口（B3a）

- `inspect_xxjz_sheet_import(xls_bytes, image_zip?, photo_root, source_file_name,
  allow_missing_images, now_ms) -> XxjzSheetPreviewDto`
- `commit_xxjz_sheet_import(ticket, now_ms) -> XxjzSheetCommitDto`
- `cancel_xxjz_sheet_import(ticket)`
- `undo_xxjz_sheet_import(book_id, batch_id, photo_root) -> XxjzSheetUndoDto`

源文件与图片 ZIP 一律传字节，不传路径；`photo_root` 是应用私有
`.../rstar-photos`，提交只写它下面的受控 `book_<id>` 子目录。预检把源文件
SHA-256、映射结果、图片 ZIP 字节与 `CURRENT` 代名冻结进一次性 ticket（30
分钟）；提交前重新读取 `CURRENT`，与 ticket 不一致则拒绝并要求重新预检。
`allow_missing_images=true` 时预检放行缺图并在汇总里报数，提交把这些行的
`img_json` 置空。DTO 金额/时间全部 `i64`（分/UTC 毫秒），不出现浮点金额。
预检的 `suggested_book_name` 与提交使用同一套命名规则：`same_name_existing=true`
且建议名等于源名即复用同名空账本，否则才是加后缀的新建。

## 容错与多账本（2026-12-11 补充）

真实用户导出与测试文件不一致，导入改为**容错但不静默丢数据**：

- **只有加密（`FILEPASS`）、非 BIFF8、OLE2/BIFF 结构损坏才拒绝整份文件。**
  未知/未支持的无害记录（`MERGEDCELLS`、定义名、批注、绘图、样式等）跳过并
  在预检提示里按记录号与首条偏移报数；真正承载单元格值的记录仍严格校验。
- **表按表名定位，列按表头名定位**：不依赖表序或列序。缺表跳过并提示
  「未找到工作表」；多出的未知表跳过并列出表名。借贷/应付款/应收款均按
  `detail_type` 正常导入（见下文「六表全量」增补）；只有未知自定义表跳过并列出
  「跳过 X N 行」。
- **多本账本**：按「账本」列的实际取值分组，1 本与多本都支持；每本各建一本，
  整次提交仍在同一事务内。预览显示总条数与「将导入 N 本账本」。
- **行级容错**：单行无法映射（金额/日期/币种/角色等）时跳过该行，预检汇总
  「跳过 N 行」并给出首个样例原因；表头缺必需列或重复时跳过整张表并说明原因。
- **金额/日期容错**：金额接受货币符号、千分位与「元」后缀；日期接受斜杠、
  不补零、省略秒与 Excel 数值序列。金额落库仍是 `i64` 分。
- **图片可选**：未提供 ZIP 时账务照常导入，`img_json` 留空并报缺图数；
  同名不同内容的图片按缺图处理（该行不带图片），不拒绝整批。
- **未映射列**：退款金额与退款账户写入 `refund_amount_cents/refund_account_id`
  并按净额统计；「收支统计设置 = 不计入收支」写入 `not_include`；
  预算统计设置写入 `budget_exclude`（v10）；关联标记写入命名关联组
  （`detail_links`）。
- **成员分摊与退款**：`amount_cents` 与 `refund_cents` 原样落库，分摊永远不
  阻塞账务导入。源「角色」合计等于净额（金额 − 退款）时，把退款额回补到
  「自己」（无该成员时回补到份额最大者），使分摊合计等于毛额；仍对不上或
  无法解析时该笔降级为无分摊并在预检警告里汇总报数。不做按比例缩放
  （ADR-0035）。
- **只读诊断**：`cargo run -p rstar-storage --example xxjz_diag -- [--commit] <文件.xls>`
  打印各表行数、账本列表、跳过原因与合计；加 `--commit` 会在临时空库与临时
  照片根上跑完整「预检 → 提交」并打印真实 `CommitError`，不碰用户数据。

## 六表全量（2026-12-12 增补，owner 批准）

目标从「支出/收入/转账」扩到六表 100% 兼容，允许新增 schema v10：

- **借贷**：`detail_type=3`，`loan_role` 取 `borrow_in/lend_out/collect/repay`，
  「借贷类别」同时作二级分类；金额恒存正数，方向由角色决定。`借贷对象` 落成员，
  `target_account_id`/`target_amount_cents` 保持 NULL。未知角色行级跳过并给原因；
  空对象导入但告警；非人民币行级跳过；账户列接受真实表头「账户」与测试别名
  「借贷账户」。
- **应付款/应收款**：分别按支出/收入表头映射到 `detail_type=0/1`，并置
  `is_pre=1, paid=false`；结算前不进余额/普通收支/预算，确认后按普通口径计入。
- **退款子单**：每笔有退款的支出/收入补一条系统子单
  （`detail_type=4, from_src=5, cycle_id=父单`），支出 `+退款`、收入 `−退款`，
  账户为退款账户，`import_row_key` 加 `:refund`；父单保留 `refund_amount_cents`。
  预记行在结算前不生成子单（避免未结算金额提前进余额）。
- **关联标记**：按 `(book, 标记原文)` 建 `detail_links`，同名跨表共用一组；
  拆分/合并的父子方向无法从单列还原，本期只落命名关联组，不臆造
  `split_parent_id/merged_into_id`。
- **逐笔预算排除（v10）**：`details.budget_exclude INTEGER NOT NULL DEFAULT 0`；
  「预算统计设置 = 不计入预算」写 1，其余写 0。预算「已花」口径增加
  `budget_exclude=0`，与 `not_include`（普通收支）分开。只加列、不回填。
- **同名空账本复用**：复用种子账本时按名称承接既有账户/成员/标签/分类，不再重复
  创建「现金」「自己」与默认分类。
- **硬对账**：逐行比对新增角色/预记/预算排除/关联；逐账户覆盖借贷腿、退款子单腿
  与预记腿；源行与子单分别比对条数与带符号合计。
- **仍不能 100% 还原**：
  1. 拆分/合并的父子方向：只恢复命名关联组（本文件 74 组/242 行），不写
     `split_parent_id/merged_into_id`；无法从导出单列判定谁父谁子。
  2. 收入表「报销=报销款」的语义：本文件 152 行金额/日期/账户/分类/标签/备注/
     图片/退款/`not_include`/`budget_exclude` 全部照常导入，`bx_state` 与
     `is_reimburse` 保持 0，不猜成已报销/非报销；预检与结果页各给一行
     「N 行『报销款』的报销口径未映射（金额已导入）」。
  借贷/应付款/应收款不还原源 App 的账户类型与期初余额；这些属于源导出本身
  不携带的信息，不按猜测写入。
- **DTO**：新增条数先放入 `warnings`，本轮不改 bridge DTO 结构。

## 影响

- 新账本不写入默认分类/账户种子；只创建源数据实际引用的实体。空账本会在后续被删除
  或由用户补充，避免导入一本全是默认分类的空壳。
- 同名多本会让账本列表出现重名，这是「新建第二本」的预期结果；本批用 ` (2)` 后缀
  降低歧义，后续 UI 可改为对话框让用户选择取消或确认。
- 固定 UTC+8 对非中国区导出可能整体平移；本卡按源 App 场景处理，若未来证明源时区
  可变，另立卡/ADR。
- 撤销是整本物理删除：导入后用户对该账本的编辑也会丢失；确认文案必须写明。存在
  本批之外明细时拒绝撤销。
- 源指纹与照片代名写入 `configs`，不新增表/列；备份导出仍按现格式携带配置。

## 备选与否决理由

- **合并进旧账本**：无法区分「同一本账的续导」与「重名不同账本」，且会污染既有
  账户/分类；否决。
- **不用 `from_src=6`，复用 `IMPORT=4`**：无法从明细上区分小星批次与 CSV/支付宝，
  撤销和审计都要额外关联；否决。
- **照片同名不同内容覆盖**：会破坏前一批/用户文件，且两条明细可能指向不同内容；
  否决，改为加后缀。
- **撤销依赖 `current_book_id`**：用户在导入后通常不在新账本上，撤销会删错；否决。
- **新依赖解析 `.xls` / JSON**：违反零新依赖约束；解析器自研，JSON 用最小转义。
