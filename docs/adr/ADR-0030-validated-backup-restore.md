# ADR-0030：可校验、可回滚的备份恢复

- 状态：接受（2026-11-30）
- 相关：RP-12 / B3 / N05 / N06

## 背景

1. `validate_snapshot` 只检查 `details` 表是否存在；缺 `books/accounts/configs` 的
   残缺库、损坏页、外键悬空、未来 schema 都会被放行，替换主库后应用无法启动。
2. 恢复直接 `fs::copy` 覆盖主库：先关闭全局连接，复制失败或重开失败后
   `*CONN = None` 直接返回，应用只能重启且可能已丢库。
3. 旧品牌目录 `xxjz-*.db` 会并入备份列表，但恢复/删除只按新目录 `ensure_inside`，
   操作必然失败。

## 决策

1. **恢复前完整校验**：文件头必须是 SQLite 3；必需表
   `books/currencies/categories/accounts/details/configs` 齐全；
   `user_version` 在 `1..=SCHEMA_VERSION`；`PRAGMA integrity_check = ok`；
   `PRAGMA foreign_key_check` 无行；至少一个账本与币种（否则无法确定当前账本）。
2. **不在源备份上迁移**：候选复制到主库同目录的唯一临时文件
   （pid + 纳秒 + 进程内序号），在副本上 `migrate`、完整性/外键/核心读校验。
   源备份字节保持不变。
3. **原子替换 + 自动回滚**：
   - 先 `VACUUM INTO` 恢复前安全副本（失败也保留，不删除）；
   - 关闭连接、清理 `-wal/-shm/-journal`；
   - 主库 rename 为 rollback 临时文件，候选 rename 为主库（同文件系统原子）；
   - 重开并复验；任一失败：删新库、rollback 移回、重开旧库、复验，再返回错误；
   - 成功后删除 rollback 临时文件；安全副本永久保留供人工兜底。
4. **显式允许目录集合**：`restore_backup(dirs)` 只接受调用方给出的新/旧备份目录，
   逐项 canonicalize 后 `starts_with`；不放行任意父目录。
5. **旧品牌只读兼容**：`BackupInfo.legacy` 标记来源；旧目录快照可恢复/另存，
   UI 不提供删除；安全副本固定写入新目录。
6. **恢复后全应用失效**：bridge 返回新 `AppInfo`；Dart 侧 `ensureDb` + 外壳
   `_refreshAll` 重新读取首页/账户/报表/外壳信息，无需重启。

## 后果

- 损坏或未来版本备份在接触主库前即被拒绝。
- 恢复中途失败时连接仍可用（回滚后重开），可立即重试。
- 安全副本不进备份列表（既有约定），但始终落盘；排障时可直接打开。
- 校验 `integrity_check` 会随库增大而变慢；仅在恢复路径执行，列表仍用轻量元信息。

> 修订注记：v5 见 [ADR-0112](ADR-0112-rstar-v5-container-configs-and-selective-restore.md)（v5 容器与选域恢复；v1-v4 只读/恢复兼容保留且默认全选；journal v3 兼容 v2，旧 App 不收敛 v3）。
