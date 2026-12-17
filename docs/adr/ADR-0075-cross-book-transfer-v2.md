# ADR-0075：跨账本转移 v2（自动建字典、组合整组随迁、照片复制与稳定错误码）

- 状态：已批准（owner 2026-12-15 最终决定；Rust 侧实施）；§6 成员分摊拒绝谓词与标签/商家自动创建部分被 ADR-0081 取代（v12 后成员仅借贷对方：带对方 BORROW 拒 `unsupported_member`，无对方且目标有 live 拒 `TRANSFER_ERR:counterparty_required:`；标签/商家退场）
- 相关：ADR-0045（组合账户）、ADR-0051（明细商家字段）、ADR-0068（云盘照片增量备份）、ADR-0046（预记）、ADR-0048（拆分/合并）
- 实施：`crates/rstar-bridge/src/api.rs`（`copy_details_to_book` /
  `move_details_to_book` / `expand_transfer_combos`）、
  `crates/rstar-storage/src/photo_sync.rs`（`PhotoCopier` / `PhotoCopyError` /
  `current_photos_dir`）

## 背景

旧版跨账本复制/迁移（RP-35）要求账户/分类/标签/商家在目标账本必须同名且唯一，缺失或
歧义即整单拒绝；组合账户直接拒绝；照片不随明细迁移；错误消息没有稳定机器码，只能靠
中文串提示。实际使用中新建账本后几乎无法迁移，组合与带图明细被挡在门外。

本决策记录 owner 2026-12-15 的三项最终决定与第二轮互审强制修正，并把实现契约（自动
创建、组合展开、照片策略、拒绝谓词、字段规则、错误前缀）固化下来。**不修改 schema、不
新增名称唯一索引**；仅新增一个只读 bridge 接口与两个 DTO（公共边界增量），旧接口签名不变。

## 决策

### 1. owner 2026-12-15 最终决定

1. 目标账本缺同名账户/分类/标签/关联组：同一事务内自动创建再映射；商家保持现状（缺失
   不报错、保留 `shop_name` 快照）。
2. 组合账户整组随迁；拆分/合并/退款/成员分摊/预记/系统行整单拒绝（补齐旧实现漏拒：
   退款子单、退款差额行、`is_pre`、`merge` 结果来源、legacy `member_amount_json`）。
3. 批量底栏排版（Dart 侧）只留 摘要 + 删除 + 更多（不在本 ADR 代码范围）。
4. **照片源文件缺失：跳过缺的那张图（移除该引用），其余照搬**，不整单拒绝；legacy 绝对
   路径文件存在则复制并重写，不存在按缺失跳过；路径安全校验照做。
5. 只勾选组合部分成员：Dart 先调用新增的只读接口展开显示整组、确认后再迁；bridge 的
   transfer 仍自行权威展开（防旧 UI 或只传一片）。
6. 目标账本自动创建信用卡账户时，复制账户信用元数据并复制源账户 live 的 `credit_fees`
   年费规则（只复制规则，不自动生成账单）。

### 2. 错误前缀契约（公共边界）

- 错误消息格式固定为 `TRANSFER_ERR:<code>: <人读诊断细节>`；稳定错误码见 §7。
- `StorageError::Invalid` 的 Display 带「非法数据: 」前缀，因此**必须在公开包装层**
  （`copy_details_to_book` / `move_details_to_book` / `expand_transfer_combos`）把消息
  截取到 `TRANSFER_ERR:` 处，保证 `BridgeError.message` 恒以 `TRANSFER_ERR:` 开头；
  非转移来源的异常统一归 `TRANSFER_ERR:internal:`。
- `BridgeError` DTO 结构不变；Dart 按前缀后的 `<code>` 映射本地化文案（未知码/`internal`
  回退通用 `transferFailed`，不直接展示原始消息）。Dart 侧用 `indexOf` 解析兜底。
- 公开路径回归测试钉住前缀（含 `no_selection`、`target_required`、`source_missing` 与
  `internal`）。

### 3. 组合账户整组随迁

- 输入 id 去重后逐条读取；若行 `combo_group_id = Some(gid)` 且 `list_combo_group(gid)`
  返回 ≥2 条有效（`deleted=0`）成员并包含当前行，则整组加入待处理集合，同一组只加入
  一次；展开成员再校验 `book_id == source_book` 且未删（跨账本 `mixed_books`、已删
  `deleted`）。
- 组内顺序：`id == gid` 的组根优先，其余按 `id` 升序。**组根缺失但仍 ≥2 条成员**时仍
  按组合整组迁移，排序取 id 升序，首条即新组根（保留首条字段）；不推算半组。
- 只有 1 条成员（或成员不在当前组）的**悬空/单成员组合视为普通行**：清空
  `combo_group_id`/`combo_name`，其余字段按普通行保留。
- 整组插入后以组内首条新行 id 回填所有成员的 `combo_group_id`；`combo_name` 保留源值，
  不连到目标已有同名组合、不合并；目标已有同名组合允许并存。
- 组合根字段（`address`、`img_json`、`preferential_cents`、`fee_cents`、
  `fee_included`）只保留在首片并正常映射/复制照片；**非首片显式清零**（即便源行带脏
  字段），避免半组字段重复计入。普通行/悬空组合保留自身字段。
- 组合任一成员含退款（`refund_amount_cents > 0` 或存在有效退款子单）→ 整单拒绝
  `unsupported_combo_refund`。
- 只读预览接口 `expand_transfer_combos(ids) -> TransferComboExpansionDto` 复用同一展开
  逻辑（不改数据），返回 `detail_ids`（展开顺序）、`total_count` 与 `groups`
  （`group_id`、`combo_name`、`member_ids` 组根优先、`member_count`）；悬空/单成员组不计入
  `groups`。空输入返回空结构。属于公共边界增量：公开项带 doc comment，经 FRB codegen 重生成。
- move 模式：对展开后的**全部**成员软删（即使只选了部分），源账户集合覆盖全部成员的
  主/对方账户并重算；copy 模式源保持不动。返回的新 id 数量 = 展开后成员数。

### 4. 自动创建目标字典

所有映射表与自动创建都在 `conn.unchecked_transaction()` 之后构建/执行，失败整体回滚；
同批第二次命中刚创建的行。源元数据行缺失 → `source_asset_missing`；源行存在但
`deleted=1` 时允许读取元数据创建目标 live 行（不复制 `deleted`；标签只复制 live 标签，
源软删标签不随明细复制）。

| 类别 | 目标查询/重名语义 | 缺失时创建与元数据 | 排序 |
|---|---|---|---|
| 账户（`account_id` 与 `target_account_id` 同等处理） | 目标 live 账户按 `name` 建 map；目标 live 重名整单拒绝 `duplicate_account` | 显式复制 `kind/icon/icon_res/currency_id/limit_cents/max_limit_cents/billing_date/repay_date/repay_day_type/include_in_net/hide_type/card_num/other_info/remark/expire_date/shared_limit_group/billing_day_mode`；`balance_cents`/`opening_balance_cents=0`（随后重算）、`books_json=None`、`recent_used_at=None`、`checked=false`、`delete_state=0`、`deleted=false`。禁止用 `Account::default()` 提交（其 `include_in_net=false` 与 schema 默认相反） | `max(目标 live 账户 sort)+1`，同批递增 |
| 账户年费规则 | 仅新建账户时复制源 `CreditFeeRepo::find_by_account` live 规则（`fee_type/value_count/value_cents/start_ms`） | 目标已有同名账户不覆盖、不复制；不生成账单；源规则非法 → `source_invalid` | — |
| 一级分类组 | 目标 live 一级组按 `(detail_type, name)` 收集 id 列表；>1 且需要复用/新建时拒绝 `duplicate_category_group`；目标软删同名忽略 | 复制 `detail_type/icon/color/name`，`deleted=false` | `next_group_sort`（含软删行，队尾） |
| 二级分类 | 目标 live 分类按 `(detail_type, 组名, 分类名)` 建 map；重复 key 整单拒绝 `duplicate_category`；源 `category_id` 存在时以其 `group_id` 为准；仅 `group_id` 时只映射/创建一级组且分类为 `None` | 复制 `detail_type/icon/color/name`；`use_count=0`、`deleted=false`；目标已有同名一级组时复用（不覆盖组元数据） | `next_category_sort`（`sort` 与 `common_sort` 同值落目标队尾；该查询含软删行，按仓库语义） |
| 标签组 | 目标 live 标签组按名收集 id 列表；>1 且需要时拒绝 `duplicate_tag_group`；软删忽略 | 复制组名，`deleted=false` | 无 sort 列 |
| 标签 | 目标 live 标签按名建 map；目标 live 重名整单拒绝 `duplicate_tag`；源用 `list_for_detail` 只取 live 标签；源标签与明细的 `detail_tags` join 缺失行静默省略 | 复制 `name/color`；`group_id` 映射到目标组（源组缺失/软删 → `None`）；`deleted=false` | `max(目标 live 标签 sort)+1`，同批递增 |
| 关联组 | 目标 live 关联按名收集 id 列表；>1 且需要时拒绝 `duplicate_link`；源 `link_id` 行缺失 → `source_asset_missing`，源关联软删 → `None`（不复活、不报错） | 只复制 trim 后的名称；源名称为空或 >64 字 → `source_invalid` | 无 sort 列（按 id 追加） |
| 商家 | 目标 live 商家按名建 map；重复整单拒绝 `duplicate_shop`；缺失不创建、不报错 | 目标有同名 live → 映射 `shop_id`；否则 `shop_id=None`；`shop_name` 保留源快照，缺失时回填源商家名 | — |

通用细节：

- 源重名账户/分类/标签映射到同一目标项（按名称查 map 先命中即复用；同批只建一行），
  用测试接受该行为。
- 源商家行缺失 → `source_asset_missing`（保持旧实现的失败口径，只是补稳定码）。
- 无账户/无分类/无商家明细不再误拒：`None` 保持 `None`。
- 分类排序冲突裁决：v2 方案 §2.1 曾建议复制源 `common_sort`；第二轮互审强制修正为
  **新建分类/组的排序一律落目标队尾**，本 ADR 采用互审修正，`sort` 与 `common_sort`
  写同一队尾值。

### 5. 照片迁移（`PhotoCopier`）

- `PhotoCopier::new(photo_root, target_book_id)` 在开始时解析一次 `current_photos_dir`
  （单一真值来源，现公开）；**`CURRENT` 缺失不在此失败**，无照片的迁移照常成功。首次
  `rewrite_img_json` 遇到实际图片引用且无可用当前代时返回 `NoCurrentGeneration`
  （`photo_generation_missing`）拒绝整单；若一条引用都没有则返回 `Ok(None)`。代在操作
  中途变化不做热切换，下一次迁移重新解析。
- 使用 `parse_photo_refs` 保持原顺序与重复项（不用 `keys_in_img_json`，它丢 legacy 并重排）；
  输出固定 `{"s":[...]}` 形状，只做 JSON 转义。
- 引用分类：
  - `Normalized::Key(key)`：源路径 = 当前代 `photos/` + key；必须存在且为常规文件。
  - `Normalized::Legacy(abs)`：源路径即历史绝对路径；拒绝控制字符与 `..` 段；存在则复制并
    重写为新相对键，绝不把绝对路径写入目标。
  - `Normalized::Invalid`：拒绝整单 `photo_invalid_path`，不静默丢弃。
- 缺失/非普通文件策略：源文件不存在 → **跳过该引用并从结果中移除**；源路径是符号链接/目录等
  非普通文件（含 dangling symlink）→ 路径安全拒绝 `photo_invalid_path`（不跟随符号链接）。
- 目标位置 `<当前代 photos>/book_<target>/`，文件名只取源基名并清洗到安全字符集：Unicode
  字母/数字、`-`、`_`、`.`，其余替换为 `_`；首字符不许为 `.`（避免隐藏文件），长度上限 120
  字（超长保留短扩展名截断主名），空名回退 `_`。避免 `]`、反斜杠、引号、控制字符破坏 Dart
  `parsePhotoPaths` 正则。
- 冲突与幂等：目标文件不存在 → `create_new` 写入并记录到 `created_files`；同名已存在且内容
  SHA-256 相同 → 复用、不记录；内容不同 → 依次尝试 `stem_1.ext`、`stem_2.ext`…；同一源引用
  在本批多次出现走缓存复用。
- 失败补偿：文件操作不在 SQLite 事务内。`transfer_details_to_book_on` 在写入/提交任一失败
  时调用 `cleanup_created()` 仅删除本次新建文件（不删复用的既有文件与源文件）；事务提交
  成功才丢弃 copier。
- move：源行软删且保留原 `img_json` 与源照片（照片引用计数含软删行，不追加删除日志）；
  目标写新键。copy 源照片与源键不动。
- 测试隔离：`transfer_details_to_book_on` 增加 `photo_root: &Path` 参数；公开接口从
  `rstar_paths()` 取 `<db parent>/rstar-photos`。
- 目标账本照片导出只打包 `book_<target>`，测试用 `export_book_photos_zip` 校验目标照片进入
  ZIP 与 manifest。
- 照片错误码与 Dart 文案对应：`photo_generation_missing`（以及保留名
  `photo_source_missing`）→ `transferPhotoMissing`；`photo_invalid_path` →
  `transferPhotoInvalid`；`photo_io` → `transferPhotoFailed`。实现不 emit
  `photo_source_missing`（缺失改为跳过），但 Dart 映射保留该码兼容旧版/异常路径。

### 6. 拒绝谓词与字段规则

校验顺序（展开后、任何写入前；任一命中整单拒绝）：

1. `ids` 为空 → `no_selection`；`target_book_id <= 0` → `target_required`。
2. 源行：不存在 → `source_missing`；`deleted` → `deleted`；混合账本 `mixed_books`；
   源账本 == 目标 → `same_book`；目标不存在/已删 → `target_missing`；币种不同 →
   `currency_mismatch`；任一方非 RMB → `non_rmb`。
3. 展开组合（§3），成员跨账本 → `mixed_books`、已删 → `deleted`。
4. 逐行结构谓词：
   - `from_src == 5`（退款子单 `detail_type=4` 与退款差额行同类型）→ `unsupported_refund`；
   - `detail_type == 4`（系统行，含对账差额 `from_src=7`）→ `unsupported_system`；
   - `is_pre` → `unsupported_pre`；
   - `refund_amount_cents > 0` 或存在有效退款子单 → 组合成员 `unsupported_combo_refund`，
     否则 `unsupported_refund`；
   - 成员分摊仅拒绝「真实分摊」：`detail_members` 多于 1 条、单条成员不是当前账本
     live 默认成员、单条金额不等于明细金额，或 legacy `member_amount_json` 非空且不
     属于单个默认成员全额 → `unsupported_member`；单个默认成员全额视同无分摊
     （item 54 方案 B，ADR-0076 §2）；
   - `split_parent_id` / `merged_into_id` 有值 或 `list_merge_sources` 非空（合并结果）→
     `unsupported_split_merge`。

字段规则（复制行基于源行 clone）：

- `book_id = target`；`time_ms` / `last_update_ms` 在 `now_ms > 0` 时覆盖为 `now_ms`，否则
  保留源值。
- `account_id` / `target_account_id` / `group_id` / `category_id` / `shop_id` / `shop_name` /
  `link_id` 按 §4 映射（`link_id` 不再一律丢弃）。
- `split_parent_id`、`merged_into_id`、`import_batch_id`、`import_row_key`、`cycle_id`、
  `refund_account_id`、`refund_amount_cents` 清空（`import_row_key` 清空避免部分唯一索引
  冲突，允许重复复制同一源单到同一目标）；`checked = false`。
- 其余共享字段（金额、`target_amount_cents`、`loan_role`、`not_include`、
  `budget_exclude`、`paid`、`due_date_ms`、`bx_state`、`is_reimburse`、`installment`、
  `borrow_date`、`from_src`、`currency_*`、`remark`、`address` 等）保留；组合字段按 §3。
- 写后余额：目标集合 = 展开后全部行的主/对方账户；move 时源集合 = 全部源成员的主/对方
  账户；统一 `recalc_accounts_checked`。

### 7. 稳定错误码清单

`no_selection`、`target_required`、`target_missing`、`same_book`、`currency_mismatch`、
`non_rmb`、`source_missing`、`source_asset_missing`、`source_invalid`（源关联名空/超长、
源年费规则非法）、`mixed_books`、`deleted`、`duplicate_account`、`duplicate_shop`、
`duplicate_tag`、`duplicate_category`、`duplicate_category_group`、`duplicate_tag_group`、
`duplicate_link`、`unsupported_combo_refund`、`unsupported_refund`、
`unsupported_split_merge`、`unsupported_member`、`unsupported_pre`、`unsupported_system`、
`photo_generation_missing`、`photo_source_missing`（保留名，不 emit）、
`photo_invalid_path`、`photo_io`、`internal`（兜底未分类异常）。码值稳定，不随文案变化；
Rust 侧只负责码与诊断串，最终中文/英文文案由 Dart l10n 按码映射。

### 8. 影响、兼容与测试

- 无 schema/迁移/唯一索引变更；无新依赖。
- 公共边界增量：新增 `expand_transfer_combos`、`TransferComboExpansionDto`、
  `TransferComboGroupDto`（只读）；`BookTransferInput` 字段不变；`transfer_details_to_book_on`
  为连接级私有函数（仅测试调用）新增 `photo_root` 参数。
- item 54 方案 B 补充（ADR-0076）：`DetailDto` 新增只读 `has_member_split`（FRB 重生成），
  与 Rust `detail_has_real_member_split` 同口径，仅用于 Dart 本地转移预检/展示；`member_ids`
  与 `unsupported_member` 码语义不变。
- 既有 `cross_book_copy_and_move_map_names_in_one_transaction` 从「缺账户失败」改为
  「自动建账户并映射」语义。
- 回归覆盖：组合只选一片 copy/move、根字段仅首片与非首片清零、重复 copy 不撞
  `import_row_key`、组合含退款/成员跨账本/悬空/缺组根、自动建账户（含 `target_account_id`、
  信用元数据、`credit_fees`、软删源账户、源重名映射）、分类/标签/关联自动创建与队尾排序、
  重名与组歧义错误码、无账户明细、字段规则与余额断言、全部拒绝谓词、照片复制/缺失跳过/
  legacy/冲突复用与后缀/非法路径/`CURRENT` 缺失/回滚清理/迁移保留源图/目标 ZIP 导出、
  公开路径错误前缀与只读组合展开接口。
- 同账本 `copy_details_on`（及 `copy_details`）的拆分/预记/退款子单等遗漏**本期不扩**，
  行为保持现状，记为后续卡；Dart 批量底栏与预检/文案映射由另一张卡实施。
- `batchActionDisabledEmpty` 是 Dart 侧幽灵键，不在本 ADR 的 Rust 契约内。

## 备选与否决理由

- **拒绝只选一片的组合 / 要求用户选齐**：跨天/跨页分片难找齐，且批量删除已有整组展开
  先例；改为 bridge 权威展开 + Dart 只读预览提示整组范围。
- **缺失字典整单拒绝（旧行为）**：新账本几乎无法迁移，用户体验差；自动创建 + 事务回滚
  保原子性。
- **照片缺失整单拒绝 / 保留原键**：拒绝阻挡迁移；保留原键在目标显示破图或越权引用；
  按 owner 决定跳过缺失引用，路径非法仍严格拒绝。
- **复制源 `common_sort`**：会插到目标分类中间/与 `common_sort` 队尾规则冲突；统一落队尾。
- **让 `BridgeError` 直接透传 `StorageError` 文案**：`非法数据: ` 前缀会破坏 Dart
  `startsWith('TRANSFER_ERR:')` 判定；在公开边界截取/兜底保证契约稳定。
