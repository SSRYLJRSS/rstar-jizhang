# ADR-0050：`.rstar` 可选加密、manifest v2 与云上传格式

- 状态：已批准（2026-12-04，用户明确要求“立即备份时询问是否设置密码”）
- 修订/扩展：v3 加密/v4 明文、自动备份口令门与规则/订阅入包由 [ADR-0082](ADR-0082-auto-rule-catalog-and-overrides.md) 扩展；v1/v2 既有决策继续有效。
- 相关：ADR-0019、ADR-0040、ADR-0042、ADR-0051
- 实施：`crates/rstar-storage/src/backup_package.rs`、`restore_bundle.rs`、
  `crates/rstar-bridge/src/api.rs`、`app/lib/src/pages/backup_page.dart`

## 背景

ADR-0040 规定 `.rstar` 一律 WinZip AES-256、不生成明文包。用户现在要求：
点击“立即备份”后询问是否设置密码；不设密码就不加密，设了才加密；默认后缀
仍为 `.rstar`。自动备份无法在后台弹窗，因此必须为“无口令包”定义格式与
兼容边界。另发现 `.rstar` 的照片读取目录与 Flutter 照片目录不一致，且
照片代布局与 `details.img_json` 的逻辑路径没有打通，备份/恢复会丢照片。

## 决策

### 容器版本

1. **加密包保持 v1 不变**：manifest `version=1`，全部条目 AES-256；旧版
   客户端继续可读。
2. **不加密包使用 manifest v2**：`version=2` 且新增必填键
   `encryption=none`；ZIP 条目不加密（deflate）。旧版客户端遇到 v2 会
   安全拒绝，这是预期行为。
3. v2 仅定义 `encryption=none`；不新增 v2 加密变体，避免同一版本号下
   多义。读取端同时接受 v1（必须 AES）与 v2（必须明文），并拒绝
   “v1 明文、v2 加密、同包混态”。
4. manifest 其余键、条目白名单、大小上限、SHA-256、照片序号规则不变；
   两条路径都执行 `alipan_` 前缀凭据清洗。

### 口令与确认

1. 手动“立即备份”：弹窗三选一——**不加密**、**设置密码**、**取消**。
   “不加密”必须二次确认，明确写出“包内账单与照片可被任何拿到文件的人打开”。
2. 密码规则沿用 ADR-0040：至少 8 字符、二次输入、不保存、不找回。
3. 自动备份：固定生成 **v2 不加密包**（后台无法弹窗）；备份页与列表用
   “未加密/已加密”徽标区分，不写成“已校验/安全”。
4. 恢复：按 manifest 版本自动判断是否需要口令；v2 不弹密码框，v1 必须
   输入口令；错误口令与损坏包必须给出不同提示。

### 云上传

1. “即时/每日”自动上传只上传轻量 **`.db` 快照**（现有 `create_snapshot`
   格式），上传前仍剔除设备云会话凭据；UI 明示“自动上传为未加密数据库快照”。
2. 手动“上传备份包”可上传任意本地 `.rstar`（包括加密包），上传过程不再
   需要口令，因为文件已由用户创建。
3. 云端保留份数按同一策略清理 `rstar-` 前缀文件；不得在文件仍在上传时
   被 prune 删除（单飞 + 代际检查）。

### 照片链路（与 ADR-0042 对齐）

1. 照片根统一为 bridge 的 `<app support>/rstar-photos`。Flutter 首次启动把
   旧 `<documents>/rstar-photos/book_*` 迁入 `gen-migrated-*` 并写 `CURRENT`。
2. 新照片写入当前代的 `photos/book_<id>/<name>`；`details.img_json` 仍只存
   相对键（`book_<id>/<name>`），不因代目录改变。
3. `current_photos` 递归读取当前代 `photos/` 下的相对键；包内 manifest
   的 photo `key` 保存该相对键。
4. 恢复时 `extract_photos` 按 `key` 落盘到暂存 `photos/`，提交后整体切换
   代目录；`CURRENT` 原子切换仍是唯一可见性开关。
5. 图片 ZIP 导出读取当前代，ZIP 内条目仍为 `book_<id>/<name>`。

## 影响

- 新增 manifest v2 解析；`write_package`/`verify_package`/`inspect_bundle`
  的口令参数改为 `Option<&str>`；bridge 与 FRB 生成物同步重生成。
- `RstarBackupDto` 增加 `encrypted`；新增只读 `rstar_package_encrypted(path)`，
  让 UI 在询问口令前可靠区分“未加密/需要口令/损坏”。
- 旧 `.rstar` v1 加密包无需迁移；无口令 v2 包不能被 v1.0.1 读取，UI 明示。
- 明文包不具备来源认证，只做完整性校验；不得宣称“安全/已加密”。
- 自动备份改为 v2 包后，本地列表、保留份数、云上传候选统一按扩展名与
  修改时间处理；旧 `.db` 仍只读列出与恢复。

## 备选与否决理由

- “空口令等于不加密”：无法区分用户取消与明确不加密，否决。
- “v1 里加 encryption 键”：旧版严格解析会拒绝，等于破坏兼容，否决。
- “用内置固定口令自动加密”：等于假加密且违反 ADR-0040，否决。
- “自动上传加密包并保存口令”：没有可信密钥管理，否决。

> 修订注记：v5 见 [ADR-0112](ADR-0112-rstar-v5-container-configs-and-selective-restore.md)（v5 容器沿用全 AES-256 或全明文且禁止混合；v1-v4 只读兼容保留；v5 容器与选域恢复见 ADR-0112）。
