# 修复包 02：写事务、回收站与备份云盘

> 执行卡：RP-11～RP-13。
> 核心原则：账目写入、恢复替换、云端上传都不能把“部分成功”当成功。

---

## RP-11：统一账目写事务与回收站删除（A6/B1/N07，P0/P1）

### 目标

一次用户保存要么完整提交，要么完整回滚；任何余额、标签、成员、报销失败都不能留下界面报失败但账已写入的状态。含预算的账本可以按依赖顺序彻底删除。

### 先写失败测试

1. **余额失败回滚**：测试库建立触发器，让 `accounts` 的余额 UPDATE 抛错；调用保存明细后，`details` 不得新增。
2. **标签失败回滚**：让 `detail_tags` INSERT 抛错；明细、成员、报销、余额都必须保持原样。
3. **成员失败回滚**：让 `detail_members` INSERT 抛错，验证同上。
4. **编辑失败回滚**：旧明细、旧账户余额、新账户余额、旧关系全部保持原值。
5. **删除/恢复失败回滚**：注入余额重算错误时，明细 deleted 状态不变化。
6. **草稿保存重试**：第一次返回失败不得留下记录，用户修正后重试只能产生一笔。
7. **账本 purge**：构造 budget_items → budgets → budget_groups 及全部关联表，purge 成功且 `PRAGMA foreign_key_check` 无错误。

### 推荐实现结构

1. 在 Rust bridge/storage 提供一个完整“保存明细命令”，输入包含明细、标签、成员、报销及选项，输出 detail id。
2. 命令内部使用同一个 SQLite 事务完成：读旧值 → 写明细 → 写关系 → 写报销 → 收集旧/新账户 → 重算余额 → 提交。
3. Dart `_save` 只调用一次该命令；不再连续 `createExpense → setDetailTags → setDetailMembers → updateReimburse`。
4. `Connection::transaction` 需要 `&mut` 时直接调整本命令链路；不要在已有内部事务的 repo 方法外再粗包一层造成 nested transaction。必要时为 repo 增加“由调用方持有事务”的内部方法。
5. 所有错误返回带阶段的 `BridgeError`；禁止 `log::error!` 后返回 Ok。日志不能代替回滚。
6. `BookRepo::purge` 在同一事务中先删 `budget_items`，再删 `budgets`，最后删 `budget_groups`；其余表顺序以 FK 为准，并跑 `foreign_key_check`。

### 允许修改

- `crates/rstar-bridge/src/api.rs`，必要时新增聚焦的写命令模块
- `crates/rstar-storage/src/repo/{detail,account,tag,member,book}.rs`
- `app/lib/src/pages/create_page.dart` 保存调用
- 自动/周期写入仅在与 RP-21/RP-05 协调后复用命令

### 锁定文件

`api.rs`、上述 repo、`create_page.dart`。与 RP-21 串行，禁止两边各自实现一套余额事务。

### 禁止事项 / 停止条件

- 禁止捕获错误后继续执行剩余写入。
- 禁止为了“事务能嵌套”把所有 repo 都改成 `unchecked_transaction` 而不说明边界。
- 禁止 Dart 侧先删旧关系再调 Rust，仍然不是同一事务。
- 如果现有 repo 事务嵌套无法在不扩大范围的情况下拆开，先提交调用图和改造点，不要硬改全库。

### 完成标准

故障注入测试证明每种失败都无部分提交；正常路径保存结果与旧功能一致；A6 的 FK 测试通过；全量四门通过。

---

## RP-12：可验证、可回滚、可重试的备份恢复（B3/N05/N06，P0）

### 目标

只恢复真正兼容且完整的快照；失败时当前库和连接都保持可用；旧品牌备份可以按明确权限恢复；成功后全应用刷新，不需要重启。

### 先写失败测试

1. 只有 `details` 一表、缺少 `books/accounts/configs` 的 SQLite 文件：必须拒绝，当前库不变。
2. 非 SQLite、损坏页、完整性错误、外键错误、未来 schema 版本：分别拒绝。
3. 合法 v1 备份：在临时副本迁移并验证后恢复，不能直接在源备份上迁移。
4. 恢复替换后模拟 reopen 失败：自动回滚到恢复前库，连接可继续读写，随后可再次恢复。
5. 恢复过程中不得删除/覆盖恢复前安全副本。
6. 旧 `xxjz-*.db` 位于旧目录：能恢复；新目录外任意路径仍拒绝。
7. 旧目录按“只读兼容”决策：UI 不提供删除；若维护者改为允许删除，必须单独授权并有对应测试。
8. 恢复后当前账本、账户、首页、列表、预算、自动配置全部重新读取。

### 推荐恢复流程

```text
校验请求路径在允许目录集合内
→ 对当前库生成安全快照
→ 把候选复制到同文件系统临时路径
→ 在候选副本执行 schema 检查、必要迁移、integrity_check、foreign_key_check
→ 关闭当前连接
→ 清理已关闭连接对应的旧 WAL/SHM 状态
→ 用候选替换主库并 reopen
→ 对 reopen 后的主库再做核心读验证
→ 成功：提交状态并触发全 App reload
→ 任一失败：恢复旧主库并 reopen，返回错误，安全快照保留
```

### 具体约束

- `validate_snapshot` 不能只查 `details`；至少验证必需表、`user_version` 可升级、SQLite 完整性和 FK。
- 候选副本与主库最好位于同一文件系统，最终替换使用原子 rename；不能用跨盘 `copy_to` 后直接假设成功。
- 临时文件名必须唯一；不能用“pid + 固定备份名”处理并发恢复。
- 旧备份支持通过显式 `allowed_roots = [新目录, 旧目录]`，不要对所有父目录放行。
- `BackupFile`/UI 应携带来源（新/旧）；旧云端目录若仍声明只读，也隐藏删除按钮。
- 恢复后的刷新应是 shell/app 级数据失效，不是只刷新备份页列表。

### 允许修改

- `crates/rstar-storage/src/backup.rs`
- `crates/rstar-bridge/src/api.rs` 的备份接口
- `app/lib/src/pages/backup_page.dart`、`cloud_page.dart`、必要的 shell reload 接口
- `app/lib/src/cloud/alipan.dart` 仅用于来源标记，不改上传逻辑

### 禁止事项 / 停止条件

- 禁止在候选未验证前覆盖主库。
- 禁止恢复失败后简单 `*CONN = None` 并返回。
- 禁止删除安全快照来“修复”回滚失败。
- 禁止为了兼容旧目录而接受任意绝对路径。
- 无法在测试中可靠 reopen 旧库时不得交付。

### 完成标准

所有损坏/失败场景原库可读写且数据不变；合法新旧备份能恢复；恢复后无需重启；真机手动恢复一次并核对账目。

---

## RP-13：云盘列表全量分页与多分片上传（N12/N13，P1）

### 目标

云端文件列表不因 100 条截断；大备份按服务端分片契约完整上传；列表、上传、清理都基于真实全量。

### 先写失败测试

1. mock 三页列表（100 + 100 + 1），最终返回 201 条，按 file_id 去重并正确排序。
2. 某页返回相同 next_marker 或页数异常：报错，不能死循环，也不能静默返回部分列表。
3. mock 两分片/三分片创建响应：每个分片上传正确字节范围与 part_number，最后才 complete。
4. 第二分片失败：不调用 complete，界面显示失败；重试不能误当成功。
5. 单分片、秒传（无分片）保持原行为。
6. prune 基于完整列表，保留最新的 N 份，不误删旧品牌非本前缀文件。

### 实现要求

- `_listFolder` 按 `next_marker`/服务端实际字段循环翻页；先核对当前阿里云盘开放平台契约，不猜参数名。
- `upload` 遍历 `part_info_list`，按每片 `part_number` 和 `upload_url` 上传对应区间；不要再用 `parts.first` 上传整文件。
- 将“分片计划”拆成纯 Dart 函数测试；网络层可注入 fake transport，不在单元测试访问真实云盘。
- 完成请求所需字段以官方契约为准；若需要分片 etag 等额外数据，必须保存并回传。
- 下载建议写临时文件并校验预期 size，成功后再交给 RP-12；失败文件不得进入恢复。
- 不新增 pub 网络依赖，继续使用 `dart:io`。

### 允许修改

`app/lib/src/cloud/alipan.dart`、其纯 Dart 测试；如 UI 要显示“部分列表错误”，可小改 `cloud_page.dart`。

### 停止条件

如果当前账号/接口只支持单分片且代码无法构造官方多分片请求，停止实现并报告官方文档与真实响应结构；不得发明 complete 请求。

### 完成标准

分页与分片 mock 测试全覆盖；至少一次真实大备份上传→下载→RP-12 校验通过；云端列表超过 100 条时全部可见。
