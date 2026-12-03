# ADR-0046：应收应付（预记）与部分确认契约

- 状态：**已实施（2026-12-02）**
- 相关：F2-02；ADR-0039（D3 未结算 pre 口径）、ADR-0033（选项补丁语义）
- 证据：只读反编译源码 `PreFragmentViewModel` / `DetailCreateFragmentViewModel.setPre`；
  原版以 `isPre` 标记待收/待付，确认后退出预记。

## 1. 决策

### D1 · 状态字段

- 沿用既有列，不加 schema：待确认 = `details.is_pre = 1 AND paid = 0`。
- 记一笔页支出/收入的「未付/未收款」chip = 预记：保存时显式 `paid=false`，
  bridge 同步 `is_pre=true`；改回已付时 `is_pre=false`。借贷的 `paid` 只表示结算，
  不进入应收应付页。
- 未确认行不进账户余额、不进普通收支/预算（ADR-0039 D3 既有谓词）。

### D2 · 确认

- 新命令 `confirm_pre_detail(id, amount_cents, now_ms)`：
  - 全额：原行 `is_pre=0, paid=1`，开始计入；
  - 部分：原行金额减去确认额继续待确认，另插一条同字段、同时间的已确认明细；
  - 超额、非待确认、带退款子单的行拒绝；改状态、插明细、余额重算同一事务。
- 新查询 `list_pre_details(book_id, detail_type)`：`detail_type` 0 应付、1 应收，
  按时间倒序；DTO 复用 `DetailDto`，不新增结构。
- 删除沿用 `soft_delete_details`（未确认行对余额无影响）。

### D3 · UI

- `/receivable` 由占位页替换为真实页面：应收/应付双页签、按日分组、待确认合计、
  行内确认（可改金额做部分确认）、删除二次确认、`+` 复用记一笔页
  （`initialKind` + `initialPaid=false`）。
- 不在本页另造「合并确认」：合并/关联剩余待 F1-04 关系能力落地后另立子卡。

## 2. 兼容

- 无表/列/DTO 变更；既有 `save_detail_full` 签名不变，只是 `paid=false` 对
  支出/收入额外写 `is_pre`。
- 导入的历史 pre 行若 `paid` 为 NULL 仍按已付解释（ADR-0039 既定），本 ADR 不改写；
  UI 确认只处理 `paid=0` 的待确认行。

## 3. 参考

- `docs/core-port-v2/03-feature-parity.md` F2-02（② 应收应付）
- `build-cache/core-port-v2/F1/REPORT.md`
