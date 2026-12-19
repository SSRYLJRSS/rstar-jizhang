# ADR-0041：小星导入的预检 / 候选 / 原子发布

- 状态：**拟被 [ADR-0088](ADR-0088-standard-tabular-import-and-legacy-removal.md) 取代**（Superseded by ADR-0088 草案，待 owner 书面批准 M-GATE 后生效；其中通用备份恢复与原子换库安全保障由 `crates/rstar-storage/src/backup.rs` 与 [ADR-0087](ADR-0087-db-rescue-contract.md) 承接；原状态：已实施 I2 宿主组件）
- 相关：`01-source-import.md` I2、ADR-0019、ADR-0030、ADR-0039
- 实施：`crates/rstar-storage/src/importer/pipeline.rs`；
  `crates/xtask/src/main.rs::cmd_import`

## 背景

旧 `import_to_db` 会先删除输出、直接写目标库，只在报告里给出金额合计，
“不等”不会阻止提交；也没有预检凭证、幂等或回滚。导入是整库模型转换，
不是把 `data.mdb` 改后缀，也不能与既有账目合并。

## 决策

1. **三阶段**
   - `preflight`：只读输入与目标（目标可用只读预览副本），冻结输入 SHA-256、
     转换版本、活动本与目标修订摘要，生成一次性 `token`；无账本/空来源/
     明细缺失归属或未知枚举为阻断项。
   - `build_candidate`：在目标同目录创建唯一隐藏候选，迁移到当前 schema，
     单个事务写入全部实体/关系/设置，重算余额，随后执行硬对账；任何失败
     删除候选，目标不变。
   - `publish_candidate`：校验候选 SHA-256 与预检 token；目标存在时复用
     `restore_snapshot_with_safety`（安全副本 → 关连接 → 同卷 rename →
     重开复验 → 失败回滚），目标不存在时按首次安装 rename。成功后才写回执。
2. **不合并**：候选由来源独立构建，不复制目标设置/账目；目标非空必须二次
   确认整库替换。活动本只写 `configs.current_book_id`，缺少 id=1 也能启动。
3. **硬对账**（任一失败拒绝提交）：`integrity_check`、`foreign_key_check`、
   `total = imported + skipped`、明细不得静默丢弃、关系端点不得丢失、
   源/库条数与金额合计、逐本计数/合计/时间范围、逐行 id→(本/时间/金额/类型/
   软删)、每账户独立重放余额、币种引用、输入摘要未变。
4. **幂等**：token = SHA-256(输入摘要 + 转换版本 + 活动本 + 目标修订)；
   发布成功后在 `state_dir` 原子写脱敏回执（不是数据库日志表）。同一绑定且
   目标摘要与回执一致时再次预检返回 `already_imported`，不重复写入；目标
   之后新增/修改账目 → 旧回执失效，必须重新预检并再次确认替换。
5. **候选完整性**：`Candidate` 记录文件 SHA-256，发布前复验，构建后被替换/
   截断/改写一律拒绝。

## 影响

- `EntityStat.skipped` 不再包含“已导入但修复”的掩码行（修复计入
  `repaired`），使 `total = imported + skipped` 可作为提交门。
- `restore_snapshot_with` 新增返回安全副本路径的变体，旧调用方不变。
- 回执是文件而非通用日志表；符合“未批准前不私增通用日志表”。
- 目标修订是计数/合计/更新时间摘要，不是内容 Merkle；发布仍以
  `integrity_check` + 重开读验证兜底。

## 未决 / 边界

- 产品内入口（I3）仍依赖两项未决：内置 `.lch` 口令不得嵌入；端上 LMDB
  reader 在 Windows 宿主交叉编译 Android 时链接失败（I0）。
- 照片代目录、跨进程并发锁、真机性能与断电容灾未在 I2 验证。
