# ADR-0042：`.rstar` 整组恢复与照片代

- 状态：**已实施 B2（storage 组件 + 启动收敛）**（2026-12-02）
- 修订/扩展：恢复日志 v2、规则纳入同一整组恢复/回滚与 `RulesRestoreOutcome`/`.rollback-incomplete` 由 [ADR-0082](ADR-0082-auto-rule-catalog-and-overrides.md) 扩展；库/照片既有决策继续有效。
- 相关：`02-backup-restore.md` B2、ADR-0030、ADR-0040、ADR-0041（`.lch` 部分已被 [ADR-0088](ADR-0088-standard-tabular-import-and-legacy-removal.md) 取代［owner 2026-12-19 批准生效］，通用换库救援由 [ADR-0087](ADR-0087-db-rescue-contract.md) 承接）
- 实施：`crates/rstar-storage/src/restore_bundle.rs`；
  `crates/rstar-bridge/src/api.rs::open_db` 启动钩子

## 背景

`.rstar` 同时含库与照片。只替换 SQLite、或先删旧库再逐图复制，会在中断时
留下半套账本/混代照片；旧 `restore_snapshot_with` 在重开后立即删除 rollback，
无法覆盖“库已换、图未换”的窗口。

## 决策

1. **两阶段接口**：`inspect_bundle` 完整验证包，解出 DB/照片到私有暂存并
   签发一次性票据（30 分钟、进程内）；`commit_restore` 才交换。取消/过期/
   重复提交均拒绝，暂存删除。
2. **照片代目录**：`photo_root/CURRENT` + `photo_root/gen-*`。新代先完整写入
   但不可见；`CURRENT` 原子切换是唯一可见性开关。库与图必须同代可见。
3. **持久恢复日志**（主库同目录 `.rstar-restore-journal.txt`）：
   `prepared` → `db_swapped` → `committed`，临时写 + 同步 + rename。rollback
   DB 的删除推迟到照片切换、重开复验与 `committed` 写入之后。
4. **安全副本**：交换前生成 `rstar-before-restore-*` 库副本（`VACUUM INTO`
   并重新校验）与旧照片代复制（`rstar-before-restore-<ms>-photos`）；失败
   清理不删除。库安全副本可独立打开。
5. **失败回滚**：日志/照片切换/提交标记/重开任一失败，整组回滚到 A（旧库、
   旧 CURRENT、删除新代、清日志）并重开；回滚不完整返回独立严重错误并保留
   安全副本，不报成功。
6. **启动收敛**：`open_db` 在迁移/seed/建库之前调用
   `recover_pending_restore`。`committed` → 清理旧代/rollback；未提交 →
   恢复旧库与旧代；首次安装的未提交半套 B 直接删除，回到无库状态。
7. **路径校验**：日志中的 rollback 名、代名、`CURRENT` 均白名单校验；
   `CURRENT` 不得是符号链接；照片复制拒绝符号链接/特殊文件。

## 影响

- B1 的 `extract_photos` 新增：按 manifest 逐张限长/校验 SHA-256 解出。
- `photo_root` 固定为 `<app files>/rstar-photos`（bridge 启动钩子）；
  目前没有照片展示子系统，恢复只保证字节与代目录一致。
- 旧 `.db` 恢复路径不变；`.rstar` 走本模块，不复用会提前删 rollback 的旧函数。
- 包内 0 张照片会以空代替换现有照片代（整组语义），预检明确提示。

## 未决 / 边界

- 桥接层 `inspect/commit/cancel` DTO 与备份页交互属 B3；本 ADR 只定 storage
  契约与启动恢复。
- 未验证断电/磁盘满/权限失效的真机行为；测试用注入失败模拟。
- `details.img_json` 与照片逻辑标识的映射尚未实现（无照片展示链），
  因此本卡不宣称“详情可看图”。

> 修订注记：v5 见 [ADR-0112](ADR-0112-rstar-v5-container-configs-and-selective-restore.md)（v5 选域恢复；journal v3 兼容 v2 并新增无换库规则日志模式，旧 App 不收敛 v3；v1-v4 只读/恢复兼容保留；v5 加密仍全 AES-256 或全明文）。
