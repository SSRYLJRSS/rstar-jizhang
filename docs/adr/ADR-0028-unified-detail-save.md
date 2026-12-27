# ADR-0028：账目写入统一事务命令

- 状态：接受（2026-11-30）
- 相关：RP-11 / A6 / B1 / N07

## 背景

旧保存流程由 Dart 连续调用 `createExpense → setDetailTags → setDetailMembers →
setBxState`，每次都是独立写入。任何一步失败都会留下「明细已入库、关系没写全」
的半成品；余额重算失败只 `log::error!` 后继续返回成功。账本 purge 的删除顺序
也不满足外键（先删 `budgets` 再删 `budget_items`），含预算的账本无法彻底删除。

## 决策

1. 新增 bridge 命令 `save_detail_full(input: DetailSaveInput)`，在一个 SQLite
   事务内完成：读旧值 → 写明细（新建或编辑）→ 写标签/成员/报销 → 收集新旧账户
   → 重算余额 → 提交。任一步失败整体回滚。
2. `DetailSaveInput` 用 `Option` 区分「未修改」与「明确清空」：
   `tag_ids/member_shares/bx_state` 为 `None` 不触碰，`Some`（含空）覆盖式写入。
3. 余额重算使用严格版：`recalc_balance` 出错直接向上返回，事务回滚；
   旧调用点的容错行为保留，仅新命令与删除/恢复路径使用严格版。
4. 明细软删/恢复也改为事务 + 严格重算，注入余额错误时 `deleted` 状态不变。
5. `BookRepo::purge` 调整为 FK 安全顺序：
   `detail_tags → detail_members → details → budget_items → budgets →
   budget_groups → tags → tag_groups → shops → shop_groups → members →
   cycles → templates → categories → type_groups → accounts → books`。
6. Dart 记账页 `_save` 只调用一次该命令，不再连续发多个写请求。

## 影响

- 正常路径结果与旧流程一致；故障注入测试证明每种失败都无部分提交。
- 旧的 `createExpense/updateDetail/setDetailTags/...` 仍保留供其他调用点使用，
  但记账页不再组合它们。
- 公共 API 变更已用 FRB codegen 重新生成，双 ABI 已重建。
