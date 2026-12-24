# 导入缺失项确认与建项（Q2）

- 状态：合同依据 [ADR-0098](../adr/ADR-0098-import-missing-items-confirm-and-create.md) 已批；**Q2 Storage 内部链路（缺项清单、同事务建项/映射/重校验/回滚/幂等）已由 93-P2-5 落地，Q2 的 Bridge 公共 API/DTO、FRB 绑定、`import_commit_skipping` Q2 边界与 Dart 错误码/ l10n 映射已由 93-P2-6 落地**（`import_preflight` 追加缺项字段、新增 `import_commit_with_plan`）；**标准 CSV/XLSX 导入预检/确认页 UI（含缺项映射/新建、跨父组同名小类改名、整组跳过与截断守卫）与对应 l10n 已由 93-P2-10 落地**。账户初始化包（[`rstar-account-init-v1.md`](rstar-account-init-v1.md)）页面审阅/确认/导出交互与 v2 导出原因/提示、导出预检阻塞、版本拒绝等其余页面 UI/l10n 已由 93-P2-11 落地。Q4 的 Storage 预检/跳过与 Bridge `import_preflight`/`import_commit_skipping` 已分别由 93-P2-3/93-P2-4 落地。
- 互引：[`import-preflight-and-skip.md`](import-preflight-and-skip.md)（Q4 预检/跳过/批次撤销及 Bridge API+DTO，已同步 `import_commit_skipping` 的 Q2 缺项整单拒边界）、[ADR-0098](../adr/ADR-0098-import-missing-items-confirm-and-create.md)、[ADR-0096](../adr/ADR-0096-import-row-skip-and-batch-undo.md)、[ADR-0095](../adr/ADR-0095-standard-ledger-v2-and-export-preflight.md)（v2 结构与 §7 导出前预检，与本 Q2 进口流程独立；既有导出响应加法字段与 `EXPORT_ERR:` 已在 93-P2-4 落地）、[ADR-0097](../adr/ADR-0097-account-init-package.md)（账户初始化包，顺序流程工具）。

## 1. 目标与范围（ADR-0098）

- 只针对标准 CSV/XLSX（v1/v2）；图文包仍整包拒绝/不自动建项。
- 预检列出目标账本缺失且可由用户确认后处理的实体：`account`（账户/对方账户）、`group`（大类）、`category`（小类）、`member`（借贷对方成员）；币种不自动新建，未知/重名币种只能映射现有币种或先在币种管理补建后重新预检；币种单元格为空/全空白的历史外币快照行不列缺项、不能靠 resolution 修复，即使同行还缺账户/分类/成员也整行按 `csv_currency_unknown` 作为 Q4 坏行处理，只能改源文件补币种。
- 用户逐项选择「映射到现有（`map_existing`）」或「按默认属性新建（`create`）」；重名歧义必须显式选候选，不猜、不静默新建；确认前零写库。
- 新建项与导入明细在同一事务内先建后导、失败全撤；撤销批次只软删明细/派生行，不删除本次新建的账户/大类/小类/成员。
- 确认页显示「将导入到：<当前账本名>」，目标账本始终是当前账本。

## 2. 当前实现边界（93-P2-6 后可核对的事实）

- 已交付的 Q4 Storage 基线与内部策略（`crates/rstar-storage/src/import_preflight.rs`）：
  - Q4 只读预检 `import_preflight_path` 返回 `ImportPreflight`：`total/valid_rows/needs_mapping_rows/invalid_rows` 守恒，`groups` 返回退款组/组合组行关系与 `has_invalid_line`，`issues` 脱敏 ≤200，`issues_truncated = invalid_rows > 200`，`duplicate_batch_id` 只读返回。
  - 旧 Q4-only 跳过提交 `import_commit_skipping_path`（缺项旧码计入 `invalid_rows` 且不可跳过）仅保留为 Storage 内部基线入口与旧回归；**公共 Bridge `import_commit_skipping` 已切换到 `import_commit_skipping_q2_path`**（见下）。
  - 内部 `MissingItemPolicy::NeedsMapping` 把不属必跳整组的纯缺项行计入 `needs_mapping_rows` 而不进 `invalid_rows`/`issues`，并让跳过提交遇 `needs_mapping_rows > 0` 整单拒 `missing_item_unresolved`（零写入、不建批次/指纹、不落入 `no_valid_rows`）。
- 已交付的 Q2 Storage 入口（93-P2-5，仍保留旧入口语义，供公共 Bridge 接入）：
  - 只读预检计划 `import_preflight_plan_path -> ImportPreflightPlan`：在 Q4 预检字段上追加 `missing_items: Vec<ImportMissingItem>` 与 `missing_items_truncated`；缺项去重键为 `(kind, trim(name), detail_type, trim(parent_group_name))`，候选 `ImportEntityOption` 仅来自当前账本存活项；小类同名跨父组或与当前账本存活小类跨父组同名时置 `name_conflict=true` 并给 `conflicting_parent_groups`；唯一缺项 >200 截断并标记。确认前零写库。
  - 确认计划提交 `import_commit_with_plan_path(conn, book_id, path, now_ms, utc_offset_ms, allow_duplicate, expected_source_sha256, item_resolutions, skipped_lines) -> ImportPlanCommit`：单事务内重读源文件/SHA 校验、完整扫描与 Q2/Q4 优先级复核、跳过选择与整组闭合校验、缺项 resolution 完整性/唯一性/shape 校验、按大类→小类→账户→成员→币种顺序映射或新建、用增广查找缓存对全部行重校验，再写批次/明细/指纹并重算受影响账户余额；任一步失败整单回滚零残留。`ImportPlanCommit` 含沿用 Q4 语义的 `report: ImportReport` 与 `created_accounts/created_groups/created_categories/created_members`。
  - 跳过提交的 Q2 扫描边界 `import_commit_skipping_q2_path -> ImportReport`：以 `NeedsMapping` 策略重扫，存在缺项行即整单拒 `missing_item_unresolved` 零写入，成功路径恒有 `needs_mapping_rows == 0`；旧 `import_commit_skipping_path` 保持 Q4-only 基线供旧回归、不对外暴露，公共 Bridge 已使用本入口。
  - `ImportItemResolution` 字段：`kind/name/detail_type/parent_group_name/action/existing_id/create_name/create_account_type/create_icon`；`create` 仅账户/大类/小类/成员可用，币种只能 `map_existing` 且目标须为当前库未删、启用、小数位受支持（0 或 2 且 `decimals_unknown=false`）的币种；空/全空白币种且原币金额或汇率非空的历史外币快照行不进入 `missing_items`（不能靠 resolution 修，只能改源文件补币种），即使同行还缺账户/分类/成员也整行按原错误码 `csv_currency_unknown` 归 Q4 计入 `invalid_rows`/`issues`，不要求 resolution、可按 Q4 跳过。新建账户固定期初 0、主币种、`sort` 接队尾；大类/小类同账本同类型查重、小类唯一域跨父组且父组解析失败拒 `category_parent_unresolved`；成员默认非默认成员。
  - 稳定错误码：`missing_item_unresolved`（缺/多/重复/键不匹配 resolution、重校验后仍有未解析缺项）、`missing_item_conflict`（同文件多个小类 `create` 解析到相同 `(detail_type, trim(create_name))`）、`missing_item_choice_invalid`（非法动作/字段、币种 `create`、映射跨账本/已删/类型或父组不符、映射导致行非法）、`missing_item_ambiguous`（重名缺项映射未选候选/选非候选、并发下新建目标出现多条同名存活）、`create_name_duplicate`（重名缺项按原名 `create`、同批多个 `create` 目标同名、小类新建目标已存在但父组不同）、`too_many_missing_items`（唯一缺项 >200）。
  - 报告脱敏：`issues` 仅 Q4/整组跳过问题（`line/code/reason`），缺项名/候选名只出现在 `missing_items` 与错误消息中，不进入 `issues`；缺失/歧义/币种规则与 Q2/Q4 优先级按 ADR-0098 §1–§4。
- 已交付的 Q2 Bridge 公共层（93-P2-6，接 Storage 93-P2-5）：
  - `import_preflight` 改用 `import_preflight_plan_path`，`ImportPreflightDto` 追加 `missing_items: Vec<ImportMissingItemDto>` 与 `missing_items_truncated: bool`；新增 `ImportMissingItemDto`（`kind/name/detail_type/parent_group_name/ambiguous/candidates/name_conflict/conflicting_parent_groups`）与 `ImportEntityOptionDto`（`id/name/kind/detail_type/parent_group_name`）。纯缺项行计 `needs_mapping_rows`、不列 `issues`；混合行与必跳整组全部成员计 `invalid_rows`、不进 `missing_items`、不要求 resolution。
  - 新增 `import_commit_with_plan(path, now_ms, utc_offset_ms, allow_duplicate, expected_source_sha256, item_resolutions, skipped_lines) -> ImportPlanCommitDto`，接 `import_commit_with_plan_path`；`ImportItemResolutionDto`（`kind/name/detail_type/parent_group_name/action/existing_id/create_name/create_account_type/create_icon`）与 `ImportPlanCommitDto`（`report: ImportReportDto` + `created_accounts/created_groups/created_categories/created_members`）。同一事务建项/映射并导入，失败整单回滚；`allow_duplicate` 透传、可同时带 `skipped_lines`。
  - `import_commit_skipping` 函数名/参数/`ImportReportDto` 响应不变，但调用切换到 `import_commit_skipping_q2_path`：重校验发现 `needs_mapping_rows > 0`（含混合与全缺项文件）整单稳定拒 `missing_item_unresolved`（零写入、不建批次/指纹、不落 `no_valid_rows`），提示改走 `import_commit_with_plan`；成功路径恒有 `needs_mapping_rows == 0` 且 `imported = total - skipped`。
  - 旧 `import_csv`/`import_xlsx` 签名、整单原子行为与旧错误码不变；图文包仍整包拒绝/不自动建项；不新增导出 probe API/DTO。
  - FRB 绑定由 `flutter_rust_bridge_codegen generate` 重生成，双 ABI `.so` 重编并刷新 `scripts/native-artifacts.lock`；Dart `format.dart` 在 `CSV_ERR:`/`XLSX_ERR:` 解析下映射 Q2/Q4 导入稳定码，`l10n.dart` 中英成对短句与 `app/test/l10n_test.dart` 映射/未知码兜底回归已补；Item 90 冻结 key/断言不变。
- 已交付的 Q2/Q4 导入确认页（93-P2-10，`app/lib/src/pages/import_export_page.dart` + `app/lib/src/l10n.dart`）：
  - 选文件后原地展示只读预检：目标账本「将导入到：<账本名>」与未勾选确认、文件名、v1/v2、`total/validRows/needsMappingRows/invalidRows` 四计数、重复批次警告与未勾选「仍要再导入一次」、可复制脱敏报告；确认前不调用提交、取消零写入；仅 `cacheCopy=true` 时清理缓存副本，用户源文件不删。
  - Q4：`issues` 按行号升序显示本地化短句并可展开脱敏 `reason`；普通坏行默认未勾选；`groups.hasInvalidLine=true` 的退款组/组合组只有组级单个复选框，勾选后把 `group.lines` 全部加入 `skippedLines`，组内行无独立复选框（含仅缺项的成员随整组跳过）；`issuesTruncated=true` 显示固定提示并禁用确认/跳过（即使 `issues` 仅 1 条，如 201 成员组），允许取消。
  - Q2：每条 `missingItems` 显式选「映射到现有」或「按默认属性新建」（默认都未选）；币种仅映射且无候选禁用并显示提示；歧义项禁用新建并要求选候选；候选单选且不显示 id；新建名默认 `item.name`（可编辑、trim 非空）；账户提供 0..7 类型（默认 0）与可选图标及默认属性提示；跨父组同名冲突/`nameConflict` 小类显示冲突警告与涉及大类，必须改用与原名不同的新建名或映射；同批同类型新建小类同名内联报错；可重置单条选择；`missingItemsTruncated=true` 显示固定提示并禁用提交。
  - 提交按 `needsMappingRows > 0 || missingItems.isNotEmpty` 调用 `importCommitWithPlan`（按原顺序组装 `itemResolutions`，`existingId=0`/`createName=''`/非账户 `createAccountType=0`/`createIcon=''` 等字段按合同），否则调用 `importCommitSkipping`；透传 `allowDuplicate`（未勾选确认时必须为 `null`；确认重复后为 `true`）、`expectedSourceSha256` 与升序去重 `skippedLines`（含整组全部成员）。
  - 成功显示报告（总/导入/跳过/批次 id、可选本次新建计数）、刷新批次、toast、重置预检；拒绝报告或提交抛错显示本地化短句、不弹成功 toast、零写入提示，可关闭/重新预检/复制错误；提交失败/拒绝同样清理缓存副本。确认页期间源文件入口锁定；提交中禁用全部操作防重复提交。
  - 回归：`app/test/import_preflight_ui_test.dart`（16 用例，合成数据/注入网关）与 `app/test/l10n_test.dart` 新增文案成对/固定短语/无技术码检查。
- 已交付（93-P2-11，`app/lib/src/pages/import_export_page.dart` + `app/lib/src/l10n.dart`）：
  - 账户初始化包（[`rstar-account-init-v1.md`](rstar-account-init-v1.md)）导入审阅/确认与导出入口：只读预检、目标账本确认、五计数、虚拟滚动账户清单（含 `openingIgnored`「已有账户：期初不修改」与仅 `UpdateCandidate` 的默认未勾选「更新此账户属性」）、`invalidRows>0` 脱敏 issues/禁用提交、空清单禁用、顺序流程提示且无同事务合并/撤销承诺、`accountInitCommit(path, expectedSourceSha256, updateExistingNames)` 精确提交与成功「新建 X，更新 Y，保持不动 Z」/不建批次/无撤销、失败与版本拒绝本地化、导出 `rstar-account-init-v1.csv` 与 `account_export_duplicate_name` 零保存零文件；
  - v2 导出原因/提示卡（`needsV2`「此文件需新版 Rstar」+本地化原因、warnings 映射/数量、`issuesTruncated`、`reimportable=false`、复制/关闭）、`EXPORT_ERR:` 阻塞本地化（不保存、无提示/成功）、保存取消不弹提示且清理临时文件；
  - 标准导入 `CSV_ERR:/XLSX_ERR:standard_ledger_version_unsupported` 与账户初始化版本拒绝统一短提示「此文件需要新版 Rstar，请升级后再导入」，不显示原始码/路径；回归见 `app/test/account_init_ui_test.dart`、`app/test/export_notice_ui_test.dart` 与 `app/test/l10n_test.dart`。
  - 本次无连接设备/模拟器：真机空白设备启动验收与 App 侧截图（`drafts/device/item93-*.png`，不进仓库）未执行，如实记录；未暴露只 toast 或假按钮入口。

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

## 4. Q2 Bridge 公共合同（93-P2-6 已交付，接 ADR-0098 §3）

- `import_preflight` 在已落地的 Q4 `ImportPreflightDto` 字段上追加 `missing_items`、`missing_items_truncated`（对应 Storage `ImportMissingItem`/`ImportEntityOption`）；不改变 Q4 已定字段语义。`missing_items` 最多 200 条，唯一缺项 >200 时截断并置 `missing_items_truncated=true`，计划提交必拒 `too_many_missing_items`；纯缺项行不列 `issues`，混合行/必跳整组不进 `missing_items`、不要求 resolution。
- `import_commit_with_plan(path, now_ms, utc_offset_ms, allow_duplicate, expected_source_sha256, item_resolutions, skipped_lines) -> ImportPlanCommitDto`：沿用源 SHA 绑定、完整重校验、整组闭合；同一事务内建项/映射后写明细、批次、指纹与余额重算；失败全回滚零残留；`report` 复用 `ImportReportDto`（无跳过时 `skipped=0`，成功恒有 `imported = total - skipped`）并返回 `created_accounts/created_groups/created_categories/created_members`（仅计本次实际新建；映射/复用不计）。`allow_duplicate=Some(true)` 才允许显式重复导入。
- 稳定错误码（`CSV_ERR:`/`XLSX_ERR:` 容器前缀归一化，不带「非法数据: 」外壳）：`preflight_stale`（源文件变化）、`missing_item_unresolved`（缺/多/重复/键不匹配 resolution、重校验仍有缺项；亦为 `import_commit_skipping` 遇 `needs_mapping_rows > 0` 的整单拒码）、`missing_item_choice_invalid`（非法动作/字段、币种 `create`、映射跨账本/已删/类型或父组不符）、`missing_item_ambiguous`（歧义缺项未选候选/选非候选/重名目标多条存活）、`create_name_duplicate`（新建名与存活项重名、小类跨父组同名或挂靠父组不一致、同批多个 `create` 目标同名）、`missing_item_conflict`（同批多个小类 `create` 解析到相同 `(detail_type, create_name)`）、`category_parent_unresolved`（小类父组未解析或类型不符）、`too_many_missing_items`（唯一缺项 >200）；Q4 跳过码 `skip_selection_invalid`/`skip_group_incomplete`/`skip_line_not_invalid`/`too_many_invalid_rows`/`no_valid_rows` 沿用。错误消息与报告不回显缺项名、新建名、原文、备注、路径或订单号；缺项/候选名只在本地预检/确认响应中给用户看。
- `import_commit_skipping` 无 resolution 能力：存在未解析缺项行（`needs_mapping_rows > 0`，含 `valid_rows > 0` 的混合文件与全缺项文件）必须整单拒 `missing_item_unresolved` 零写入，不建批次/指纹，不落入 `no_valid_rows`；须改走 `import_commit_with_plan` 并提交完整 `item_resolutions`（可同时带 `skipped_lines`）。
- `no_valid_rows` 口径：① `valid_rows == 0 && needs_mapping_rows == 0`（全坏、全被必跳整组跳过等）零写入拒；② `valid_rows == 0 && needs_mapping_rows > 0` 且提交全部缺项的有效完整 resolution 时允许建项并导入（`imported > 0`），不误判；缺失/无效 resolution 按 `missing_item_unresolved`/`missing_item_choice_invalid` 拒；③ 任一步后按实际可写行重算 `imported == 0` 仍拒，不建空批次/指纹。
- 小类唯一域 `(book_id, detail_type, trim(name))`（跨父组唯一；`parent_group_name` 只作挂靠/上下文）；跨父组同名缺项须标 `name_conflict=true` 与 `conflicting_parent_groups`，让用户改不同 `create_name` 或映射匹配父组的既有小类，不静默复用/改挂靠；同批两个按原名 `create` 拒 `missing_item_conflict`；与既有存活小类跨父组同名拒 `create_name_duplicate`。小类排序/创建与父组引用口径沿用 Storage。
- 账户/大类/小类/成员默认属性与新建/映射校验见 ADR-0098 §2/§3；币种只允许 `map_existing` 且须指向当前库未删、启用、小数位受支持的现有币种（`create` 拒 `missing_item_choice_invalid`）。
- 撤销 `undo_import_batch` 只软删该批明细（含 v2 子单/差额），本次新建的账户/分类/成员保留，不删用户可能已改名/在用的项；重导复用新建项。App 标准表导入确认页交互与上述 Q2 映射/新建/冲突改名已由 93-P2-10 落地；账户初始化包审阅/确认/导出 UI 与 v2 导出提示等页面级 l10n 已由 93-P2-11 落地。

## 5. 与导出前预检及账户初始化包的边界

- 导出前预检（[ADR-0095 §7](../adr/ADR-0095-standard-ledger-v2-and-export-preflight.md)）是独立只读路径，不新增公共 `export_preflight` API/DTO，不改导出行为；本 Q2 文档不定义导出字段。
- 账户初始化包（[ADR-0097](../adr/ADR-0097-account-init-package.md)、[`rstar-account-init-v1.md`](rstar-account-init-v1.md)）的 Storage+Bridge API/DTO 已由 93-P2-7 落地，是 Q2 建项的顺序工具而非同事务合并：先导账户初始化包再导流水（流水按名匹配不报缺账户），或先 Q2 流水自动建账户（期初 0）后再导同名初始化包（保持不动、不叠期初）；不承诺与流水同确认流程合并提交。账户初始化包页面审阅/确认/导出 UI 与页面 l10n 已由 93-P2-11 落地、Skill 归 93-P2-8；标准表导入的 Q2/Q4 确认页已由 93-P2-10 接入；v2 导出提示/阻塞/版本拒绝页面提示由 93-P2-11 接入。
- Q2 合并后，`import_commit_skipping` 的成功路径仍恒有 `needs_mapping_rows == 0`、`imported = total - skipped`；带缺项又含坏行/整组跳过的确认必须走 `import_commit_with_plan`。

## 6. 验收归属

- 93-P2-3（已落 Storage 基线）：Q4 预检/跳过/整组原子/批次撤销与 `missing_item_unresolved` seam 守卫见 [`import-preflight-and-skip.md`](import-preflight-and-skip.md) §11。
- 93-P2-5（已落 Storage 内部，93-P2-6 已接入 Bridge）：Q2 缺项清单、映射/新建、跨父组同名小类冲突、混合/全缺项计数与 `import_commit_with_plan_path`、`import_commit_skipping_q2_path` 遇缺项整单拒 `missing_item_unresolved`、同事务回滚零残留、撤销后建项保留/重导幂等、币种映射与脱敏，集成回归见 `crates/rstar-storage/tests/import_missing_items.rs`（合成数据，按 ADR-0098 §6/ADR-0096 矩阵）。
- 93-P2-6（已交付 Bridge 公共层）：`ImportPreflightDto` 加法字段与缺项/候选 DTO、`import_commit_with_plan`/`ImportPlanCommitDto`/`ImportItemResolutionDto`、`import_commit_skipping` 切换 Q2 缺项整单拒边界、FRB 重生成、双 ABI `.so`/`native-artifacts.lock`、`format.dart` 稳定码映射 + `l10n.dart` 中英短句 + `l10n_test.dart` 回归；Bridge 回归见 `crates/rstar-bridge/src/api/tests/item93_p2_6_tests.rs` 与更新后的 `item93_p2_4_tests.rs`（合成数据覆盖全缺项 resolution 成功/混合 Q4/Q2 优先级/必跳整组仅缺项成员/no_valid_rows ①②③/跨父组同名小类冲突/币种只映射/歧义候选/错误脱敏/超限/stale）。
- 93-P2-7（已交付）：账户初始化包 `rstar-account-init-v1` Storage 解析/预检/单事务幂等 upsert/导出与 Bridge `account_init_preflight`/`account_init_commit`/`account_init_export`/DTO、FRB、双 ABI `.so`/lock；文档见 [`rstar-account-init-v1.md`](rstar-account-init-v1.md)，回归见 `crates/rstar-storage/tests/account_init.rs` 与 `crates/rstar-bridge/src/api/tests/item93_p2_7_tests.rs`（含先初始化后流水、先 Q2 建账户后初始化保持期初 0 的顺序衔接）。
- 93-P2-8（已交付 Skill 侧）：账户初始化 Skill 模板/校验/教程与 `rstar-account-init-v1` 对齐，见 [`rstar-account-init-v1.md`](rstar-account-init-v1.md)。
- 93-P2-10（已交付 App 标准表导入确认页）：预检只读/目标账本确认/四计数/重复确认、Q4 单行与必跳整组跳过/`issues_truncated`、Q2 缺项分组/映射/新建/歧义/币种只映射/跨父组同名小类改名/同批同名/`missingItemsTruncated`、`importCommitWithPlan`/`importCommitSkipping` 分发与精确实参、成功/拒绝/异常报告、复制脱敏与缓存副本清理；回归见 `app/test/import_preflight_ui_test.dart` 与 `app/test/l10n_test.dart`（合成数据，覆盖中英成对与固定短语）。
- 93-P2-11（已交付 App 账户初始化包审阅/确认/导出与 v2 导出提示/阻塞/版本拒绝 UI）：只读预检/目标确认/五计数/虚拟滚动 items/`openingIgnored`/仅 `UpdateCandidate` 更新勾选（trim/去重/items 顺序）/invalidRows 脱敏 issues 与禁用/空清单禁用/顺序提示无合并撤销/精确提交成功与失败零写入/版本拒绝/导出同名阻断与临时清理；CSV/XLSX 导出 `needsV2` 提示与原因、warnings/数量/截断/不可重导、复制关闭、无提示仅 toast、保存取消、`EXPORT_ERR:` 阻塞零保存、`standard_ledger_version_unsupported` 两前缀短句；中英文案成对；回归见 `app/test/account_init_ui_test.dart`、`app/test/export_notice_ui_test.dart` 与 `app/test/l10n_test.dart`（合成数据/注入网关）。本次无设备/模拟器，真机截图验收未执行；相关入口不暴露只 toast 或假按钮。
