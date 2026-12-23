# 导入缺失项确认与建项（Q2）

- 状态：合同依据 [ADR-0098](../adr/ADR-0098-import-missing-items-confirm-and-create.md) 已批；**Q2 功能（缺项清单字段、`import_commit_with_plan`、自动建项/映射 API、Q2 UI）尚未实现**（归 93-P2-5/6）；Q4 的 Storage 预检/跳过与 Bridge `import_preflight`/`import_commit_skipping` 已分别由 93-P2-3/93-P2-4 落地，但**不表示 Q2 已完成**。本文件记录 Q2 边界与待联调接口。
- 互引：[`import-preflight-and-skip.md`](import-preflight-and-skip.md)（Q4 预检/跳过/批次撤销及 Bridge API+DTO）、[ADR-0098](../adr/ADR-0098-import-missing-items-confirm-and-create.md)、[ADR-0096](../adr/ADR-0096-import-row-skip-and-batch-undo.md)、[ADR-0095](../adr/ADR-0095-standard-ledger-v2-and-export-preflight.md)（v2 结构与 §7 导出前预检，与本 Q2 进口流程独立；既有导出响应加法字段与 `EXPORT_ERR:` 已在 93-P2-4 落地）、[ADR-0097](../adr/ADR-0097-account-init-package.md)（账户初始化包，顺序流程工具）。

## 1. 目标与范围（ADR-0098）

- 只针对标准 CSV/XLSX（v1/v2）；图文包仍整包拒绝/不自动建项。
- 预检列出目标账本缺失且可由用户确认后处理的实体：`account`（账户/对方账户）、`group`（大类）、`category`（小类）、`member`（借贷对方成员）；币种不自动新建，未知/重名币种只能映射现有币种或先在币种管理补建后重新预检。
- 用户逐项选择「映射到现有（`map_existing`）」或「按默认属性新建（`create`）」；重名歧义必须显式选候选，不猜、不静默新建；确认前零写库。
- 新建项与导入明细在同一事务内先建后导、失败全撤；撤销批次只软删明细/派生行，不删除本次新建的账户/大类/小类/成员。
- 确认页显示「将导入到：<当前账本名>」，目标账本始终是当前账本。

## 2. 当前实现边界（93-P2-3 交付后可核对的事实）

- 已交付（Storage 内部，`crates/rstar-storage/src/import_preflight.rs`）：
  - 只读预检 `import_preflight_path` 返回 `ImportPreflight`：`total/valid_rows/needs_mapping_rows/invalid_rows` 守恒，`groups` 返回退款组/组合组行关系与 `has_invalid_line`，`issues` 脱敏 ≤200，`issues_truncated = invalid_rows > 200`，`duplicate_batch_id` 只读返回。
  - 确认跳过 `import_commit_skipping_path`：重读源文件/校验 SHA、完整重校验、整组闭合、批次 `total/imported/skipped`、跳过行不落库、指纹与撤销沿用既有语义。
  - 缺项类旧码（`account_not_found`/`target_account_not_found`/`group_not_found`/`category_not_found`/`member_not_found`/`*_ambiguous`/`csv_currency_unknown`）在基线计入 `invalid_rows` 且**不可跳过**（列入 `skipped_lines` 返回 `skip_line_not_invalid`）。
  - 内部 `MissingItemPolicy` seam：`NeedsMapping` 策略把不属必跳整组的纯缺项行计入 `needs_mapping_rows` 而不进 `invalid_rows`/`issues`，并让 `import_commit_skipping` 遇 `needs_mapping_rows > 0` 整单拒 `missing_item_unresolved`（零写入、不建批次/指纹、不落入 `no_valid_rows`）；模块内单测覆盖守卫。
- 已交付的 Q4 Bridge 基座（93-P2-4，不含 Q2 能力）：`import_preflight -> ImportPreflightDto` 与 `import_commit_skipping -> ImportReportDto`、`ImportRowGroupDto`、FRB 绑定；详见 [`import-preflight-and-skip.md`](import-preflight-and-skip.md) §2.1/§2.2。
- 未交付（后续 Q2 实施卡 93-P2-5/6/10）：
  - 预检追加 `missing_items` / `missing_items_truncated`、缺项 DTO、`name_conflict`/`conflicting_parent_groups`、候选列表；
  - `import_commit_with_plan` 与 `item_resolutions`、同事务建项/映射、`created_accounts/groups/categories/members`；
  - Q2 的 Bridge 公共 API/DTO 扩展、FRB 重生成、App 确认页与 l10n（Q4 公共 API/FRB 已由 93-P2-4 落地）。
- 本文档不把上述未交付项写成已完成能力；实现前不得对外暴露只 toast 或假按钮入口。

## 3. 与 Q4 坏行跳过的优先级（定死，ADR-0096/0098）

每个数据行恰落入一类，恒满足：

```text
total = valid_rows + needs_mapping_rows + invalid_rows
```

优先级：

1. v2 结构错误/业务重复（导入键冲突）→ 整单稳定拒绝，不进计数可跳列表。
2. 必跳整组（`groups.has_invalid_line = true` 的退款组/组合组）全部成员——坏行、无错误行与仅缺 Q2 项行——统一计入 `invalid_rows`，不计入 `valid_rows`/`needs_mapping_rows`，不列 `missing_items`、不要求 resolution、不触发建项；整组必须列入 `skipped_lines`，提交响应非 Q4 成员记 `skip_group_member`。
3. 行含任一 Q4 行级错误（坏日期/坏金额/未知枚举等）→ 整行归 Q4，计入 `invalid_rows`/`issues`；即使同时缺账户/分类/成员也不进入 `needs_mapping_rows`/`missing_items`、不要求 resolution。
4. 不属于必跳整组的纯 Q2 缺项行（其余字段合法，仅缺账户/分类/成员/币种或重名）→ 计入 `needs_mapping_rows`，不计入 `invalid_rows`，不进 Q4 `issues`，不能被列为 Q4 `skipped_lines`（列入应拒 `skip_line_not_invalid`/`missing_item_unresolved` 零写入；唯一例外是必跳整组成员随整组跳过）。
5. 其余完全合法行 → `valid_rows`。

补充：

- 跳过行不触发建项、其缺项不要求 resolution；`missing_items` 只按未被跳过且无 Q4 错误且不属必跳整组的有效行计算。
- `no_valid_rows`：`valid_rows == 0 && needs_mapping_rows == 0`（全坏/全被整组跳过）拒；`valid_rows == 0 && needs_mapping_rows > 0` 在计划提交提供完整有效 resolution 时允许建项并导入，不误判；任何路径按实际可写行重算 `imported == 0` 仍拒。
- `import_commit_skipping` 无 `item_resolutions` 能力：仅当重校验 `needs_mapping_rows == 0` 且无未解析缺项时可用；存在缺项（无论 `valid_rows` 是否 > 0、含全缺项文件）必须整单拒 `missing_item_unresolved` 零写入、不建批次/指纹，提示改走 `import_commit_with_plan`；不得只导 `valid_rows`、静默跳过缺项行或把缺项行计入 `skipped`/`imported`。

## 4. 预期的 Q2 Bridge 合同（待实现，归 93-P2-6，见 ADR-0098）

- `import_preflight` 在已落地的 Q4 `ImportPreflightDto` 字段上追加 `missing_items`、`missing_items_truncated`（及缺项 DTO：`kind/name/detail_type/parent_group_name/ambiguous/candidates/name_conflict/conflicting_parent_groups`）；不改变 Q4 已定字段语义。
- `import_commit_with_plan(path, now_ms, utc_offset_ms, allow_duplicate, expected_source_sha256, item_resolutions, skipped_lines)`：沿用源 SHA 绑定、完整重校验、整组闭合；同一事务内建项/映射后写明细、批次、指纹与余额重算；失败全回滚零残留；返回报告与 `created_*` 计数。
- 小类唯一域 `(book_id, detail_type, trim(name))`（跨父组唯一；`parent_group_name` 只作挂靠/上下文）；跨父组同名缺项须标冲突并让用户改不同 `create_name` 或映射匹配父组的既有小类，不静默复用/改挂靠。
- 账户/大类/小类/成员默认属性与新建/映射校验见 ADR-0098 §2/§3；币种只允许 `map_existing` 且须指向启用未删币种。

## 5. 与导出前预检及账户初始化包的边界

- 导出前预检（[ADR-0095 §7](../adr/ADR-0095-standard-ledger-v2-and-export-preflight.md)）是独立只读路径，不新增公共 `export_preflight` API/DTO，不改导出行为；本 Q2 文档不定义导出字段。
- 账户初始化包（[ADR-0097](../adr/ADR-0097-account-init-package.md)、`docs/import/rstar-account-init-v1.md`）与本 Q2 建项是顺序工具而非同事务合并：先导账户初始化包再导流水，或导入后手工补期初；不承诺与流水同确认流程合并提交。
- Q2 合并后，`import_commit_skipping` 的成功路径仍恒有 `needs_mapping_rows == 0`、`imported = total - skipped`；带缺项又含坏行/整组跳过的确认必须走 `import_commit_with_plan`。

## 6. 验收归属

- 93-P2-3（已落 Storage 基线）：Q4 预检/跳过/整组原子/批次撤销与 `missing_item_unresolved` seam 守卫见 [`import-preflight-and-skip.md`](import-preflight-and-skip.md) §11。
- 93-P2-5/6（待实施）：Q2 全链路（缺项清单、映射/新建、跨父组同名小类冲突、混合/全缺项计数与 `import_commit_with_plan`、`import_commit_skipping` 遇缺项整单拒 `missing_item_unresolved`、事务回滚零残留、撤销后建项保留/重导幂等）按 ADR-0098 与 ADR-0096 测试矩阵验收。
