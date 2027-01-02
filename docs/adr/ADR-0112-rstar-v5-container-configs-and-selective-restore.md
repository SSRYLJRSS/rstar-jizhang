# ADR-0112：`.rstar` v5 分域容器、`configs` 三分类与选域恢复

- 状态：已接受 / 生效（B2 契约经两轮评审与 r4 双 APPROVE；B3b 参数化写入真实设备身份，仍为 v5 格式）
- 相关：[ADR-0030](ADR-0030-validated-backup-restore.md)、[ADR-0040](ADR-0040-rstar-backup-container.md)、[ADR-0042](ADR-0042-bundle-restore-generations.md)、[ADR-0050](ADR-0050-rstar-optional-encryption.md)、[ADR-0068](ADR-0068-cloud-photo-incremental-backup.md)、[ADR-0070](ADR-0070-backup-password-keystore.md)、[ADR-0082](ADR-0082-auto-rule-catalog-and-overrides.md)、[ADR-0110](ADR-0110-backup-streaming-limits-and-exclusions.md)
- 范围：仅 B2：v5 容器/严格 manifest（只支持 `embedded`、`external_sync` 两模式）、configs 三分类与 upsert、选域恢复、云端配对共享照片；不做 WebDAV/保留策略/仅 Wi-Fi/快速同步/UI 重排/头像增量/独立补图，不新增依赖/权限/日志框架，不改冻结规范或手改生成物。

## 旧 ADR 修订摘要

- [ADR-0030](ADR-0030-validated-backup-restore.md) / [ADR-0040](ADR-0040-rstar-backup-container.md) / [ADR-0050](ADR-0050-rstar-optional-encryption.md) / [ADR-0042](ADR-0042-bundle-restore-generations.md)：v5 容器与选域恢复；journal v3 兼容 v2，旧 App 不收敛 v3；v1-v4 只读兼容保留；v5 加密仍全 AES-256 或全明文。
- [ADR-0068](ADR-0068-cloud-photo-incremental-backup.md) / [ADR-0070](ADR-0070-backup-password-keystore.md)：云端新包 `external_sync` 配对、共享 v1 manifest 不变、`rebase` 固定抑制删除；无已存口令云上传须一次性明文确认，口令读取失败不降明文。
- [ADR-0082](ADR-0082-auto-rule-catalog-and-overrides.md)：v5 规则路径/限额沿用，空集/回滚不完整保持；**新增清除条件**：v5 所选含 rules 的成功提交后校验并原子删除 `.rollback-incomplete`，失败保留标记并阻断/`rescue_blocked`、不置有效/不 reload。rules-only/`settings+rules` 使用 journal v3 无换库规则日志（`mode=rules_only`，阶段与启动恢复见 §3），不是零日志。
- [ADR-0110](ADR-0110-backup-streaming-limits-and-exclusions.md)：限额/Excluded/流式写包沿用；Excluded 常量迁入 `config_domain` 并新增 `auto_event:`、`cloud_plain_upload_ack`；扫描范围改为 config API 门禁。

## 1. v5 容器、严格 JSON 与 manifest
- 单 ZIP；固定条目 `ledger/db.sqlite`、`settings/prefs.json`、`rules/auto_overrides.ini`、`rules/subscriptions/<64hex>.json`、`photos/NNNNNNNN.bin`、`manifest.json`。全 WinZip AES-256 AE-2（口令 ≥8）或全明文二选一，禁止混合；manifest 同模式、最后写、按中央目录名定位；拒绝额外/重复/目录/绝对/`..`/反斜杠/控制字符条目。
- 限额：20,000 图、20,200 条目、单图 64 MiB、DB 512 MiB、manifest 8 MiB、`settings/prefs.json` ≤1 MiB；规则沿用 ADR-0082（覆盖 ≤256 KiB、单订阅 ≤2 MiB、≤64 订阅、合计 ≤16 MiB，空集合法）；展开 >64 KiB 且（compressed=0 或 >100:1）拒；任何异常整包拒、不触活库。
- 严格 JSON：复用 `photo_package::strict_json` 解析，但写侧自写确定性序列化（固定键序、UTF-8/控制字符转义、深度≤64），显式拒绝 `Float`/NaN/Infinity、重复键、未知键与 `u64 > i64::MAX`；所有键必填，可空键必须显式 `null`（仅 `device_name`/`install_id` 允许）。

| 键 | 类型 / 约束（值单位） | 可空 |
|---|---|---|
| `format` | string 固定 `"rstar-backup-v5"` | 否 |
| `format_version` | int 固定 `5` | 否 |
| `app_version` | string 非空 ≤128 UTF-8 字节；Dart 取 `_resolveAppVersion()` 失败回退 `"unknown"`，旧包装传 `"unknown"` | 否 |
| `device_name` / `install_id` | 非 null 时非空 string ≤256/≤128 UTF-8 字节，或 null；旧入口写 null，B3b 新入口写真实值 | 是 |
| `schema_version` | int `PRAGMA user_version`（唯一 schema 来源），1..=当前支持版本 | 否 |
| `created_ms` | int UTC 毫秒 ≥0（`now_ms`） | 否 |
| `encryption` | `"aes256"` 或 `"none"`，与全部条目实际一致 | 否 |
| `domains` | `["ledger","settings","rules","photos"]` 规范序无重复子序列；必含 ledger/photos；B2 写侧四域齐备 | 否 |
| `photos_mode` | `"embedded"` 或 `"external_sync"` | 否 |
| `photo_scope` | embedded→`"details_and_avatars"`；external_sync→`"details_only"` | 否 |
| `photo_manifest_version` | int 固定 `1`（embedded 本地照片清单版本；external_sync 共享 `rstar-photo-manifest/v1` 版本） | 否 |
| `photo_key_set_sha256` | 64 位小写 hex（非空）；排序键各加 `\n` 的 SHA-256 | 否 |
| `ledger` | `{path:"ledger/db.sqlite",size:int,sha256:hex}` | 否 |
| `settings` | `{path:"settings/prefs.json",size:int≤1MiB,sha256:hex}` | 是（无 settings 域时 null） |
| `rules` | `{override:文件\|null,subscriptions:[文件],total_bytes:int}`；文件 `{path,size,sha256}`；订阅 `<64hex>.json` 按路径升序；`total_bytes`=override+订阅 size 和；空集 `{null,[],0}` | 是（无 rules 域时 null） |
| `photos` | 数组恒存在；embedded 项 `{path:"photos/NNNNNNNN.bin",key,size,sha256}` 按 key 升序、编号从 `00000000` 连续；external_sync 必须 `[]` | 否 |
| `ledger_summary` | `{book_count:int≥0,detail_count:int≥0,amount_sum_cents:i64}`（分；不重复存 schema） | 否 |

- `ledger_summary(conn)` 返回 `LedgerSummary{schema_version:i64,book_count:i64,detail_count:i64,amount_sum_cents:i64}`：`schema_version=PRAGMA user_version`；`book_count=SELECT COUNT(*) FROM books WHERE deleted=0`；`detail_count=COUNT(*) FROM details WHERE deleted=0`；`amount_sum_cents` 对 `deleted=0` 全账本全币种原始 `amount_cents` 逐行 `i64::checked_add`（不换汇），空库/空明细 0，溢出 `ledger_summary_overflow`。manifest 顶层写 `schema_version`，`ledger_summary` 对象只写后三项；写包（剥 Excluded/Settings 后快照）、验包（解出库后迁移前）、v5 预览共用并比对 `schema_version`==顶层；补软删账本/明细、多币种、空库、溢出回归。
- 照片键集：embedded 建包必须包含 `details.img_json + members.avatar_path` 的全部引用文件，缺一即写包失败 `backup_photo_missing`（备份错误码，不混用恢复 `photo_missing`）。external_sync 哈希仅按 `details.img_json`；共享全局 v1 manifest 可含多余键，引用键在 manifest/云端缺失→attach 报 `photo_missing`，manifest 畸形/重复/非法键→`invalid_photo_manifest`，多余键忽略。`ledger/db.sqlite` 快照已物理删 Excluded 并移出 Settings，Ledger/未知键留库内。
- 旧 App 拒绝主证据：旧 `parse_manifest` 首行要求 `rstar-backup`，v5 JSON 首字符 `{` 在 `backup_package.rs:1234` 即失败；`1260-1263` 仅后续版本防线；加密/明文两种包均加旧 parser 快照回归。
## 2. `configs` 三分类唯一状态机与 settings prefs
- `config_domain.rs` 单一事实源：`lookup_config_domain(&str)->Option<ConfigDomain{Settings,Ledger,Excluded}>` 仅登记键返回 Some；`classify_config_key` 只用于已登记键。匹配顺序 Excluded 精确/前缀优先，其次 Settings 精确集，再 Ledger 精确/前缀。写包未知键兜底留 Ledger（不进 prefs）并记入仅内存/测试诊断（不写 manifest/用户日志/错误文案）。读 prefs 用同一 lookup：未登记键忽略不写；已登记 Ledger/Excluded 键整包拒绝 `settings_invalid_category`。
- Settings（写 `settings/prefs.json`；写侧/恢复零账本实体 ID/外键引用，`custom_reminders` 的本地提醒 ID 不算账本实体 ID）：外观/语言 `theme_mode,dynamic_theme,theme_seed_color,amount_color_swap,amount_font,font_scale_mode,font_scale,app_language,detail_list_style,hide_system_bills,home_nav_order,home_bottom_nav`；首页/账户 `home_show_budget,home_recent_days,home_recent_limit,home_card_order,home_quick_entries,home_quick_customized,home_quick_migrated_v2,hide_amount,account_collapsed_kinds`；记账/自动记账 `create_default_kind,create_reset_amount,create_common_remarks,create_common_category_count,copy_save_time,auto_bookkeeping,auto_notify,auto_mode,auto_disabled_apps`；提醒 `daily_reminder_hour,daily_reminder_minute,remind_repay,remind_expiry,remind_repay_hour,remind_repay_minute,remind_expiry_hour,remind_expiry_minute,custom_reminders`；备份偏好 `auto_backup,auto_backup_interval_hours,auto_backup_keep,backup_retention_mode,backup_retention_days,backup_wifi_only,backup_quick_sync,backup_domains,alipan_auto,alipan_keep,alipan_upload_mode,cloud_include_bundle`；报表精确 14 键 `ui_report_preset,ui_report_views,ui_report_period_mode,ui_report_summary_visible,ui_report_budget_visible,ui_report_expense_visible,ui_report_trend_visible,ui_report_compare_visible,ui_report_daily_visible,ui_report_income_visible,ui_report_trend_metric,ui_report_trend_chart,ui_report_trend_months,ui_report_breakdown_view`（禁止开放前缀）。
- Ledger（留库）：精确 `current_book_id,auto_book_id,auto_default_account,create_default_account,migrated_default_account_per_book,fx_recent_currency_ids,mc_v11_upgrade_notice,mc_single_currency_notice,cycle_holiday_skipped_hint,book_covers,category_styles,month_start_day,home_show_quick_entry,home_data_slots`（后三休眠键显式登记）；前缀 `saved_filters_*,search_history_*,create_default_account_*,book_icon_*,import_fp:*,report_month_note:*,auto_draft:`。
- Excluded（永不入包；恢复保留本机值）：精确 `alipan_token_bundle,alipan_access_token,alipan_refresh_token,alipan_expires_ms,alipan_needs_reauth,alipan_drive_id,alipan_folder_id,alipan_client_id,alipan_client_secret,alipan_auth_state,alipan_code_verifier,network_enabled,fx_enabled,fx_consent_version,fx_source_order,fx_self_host_url,holiday_online_enabled,cloud_plain_upload_ack`；前缀 `alipan_last_*,backup_last_*,backup_db_*,backup_device_*,backup_install_*,photo_sync_*,cloud_last_*,fx_last_*,holiday_*,auto_draft_*,ocr_draft_*,auto_event:,auto_confirmed:,auto_claim:,auto_xchan:,auto_rp:v1:`（`auto_event:` 覆盖旧 v1 与 v2）。`auto_draft:`（Ledger）与 `auto_draft_*`（Excluded，含 `auto_draft_row:`/`auto_draft_book_deleted*`）边界、旧 `auto_event:` v1 样本与恢复保留测试；`alipan_auto/alipan_keep/alipan_upload_mode/fx_recent_currency_ids` 不排除。
- `settings/prefs.json` ≤1 MiB，严格 JSON `{"format":"rstar-settings-v1","version":1,"prefs":{key:string}}`（键字典序）。写侧只写已登记 Settings 并向快照移出；读侧按状态机，顶层未知/重复/类型/版本错拒。恢复按 owner 已定 **upsert**：只覆盖备份存在的 Settings 键，本机其余设置键保留不删；settings-only 单 SQLite 事务 upsert；ledger 含 settings 时以本机 Settings 为底用包内键覆盖；ledger-only 写回本机 Settings 与 Excluded；不触 Ledger/Excluded/未知键/实体表/规则/照片代。
- 扫描门禁覆盖 config API 实参、配置常量、`format!` 模板（解析/追踪被插值常量定义，新增未登记前缀常量必须失败）与 `config_domain` 表，以及 Dart config API 字面量/常量；不宣称全仓字面量；动态靠运行时 fail-closed+各前缀合成样本。旧 v1-v4 只做 Excluded 剔除。
## 3. 选域恢复、日志/标记、云端与刷新
- v5 按 manifest `format` 分派；v1-v4 `.rstar`/旧 `.db` 走现有整包路径（不提供旧包单域拆分）；页选择保持现有扩展名走法。v5 包四域齐备，可选恢复子集必须非空且为 `domains` 子集：含 ledger 任意子集、仅 settings、仅 rules、`settings+rules`；任一含 photos 且无 ledger 的选择（含仅 photos）均 `invalid_domain_selection` 零副作用拒绝。预览可读临时解出库；仅 settings/rules/settings+rules 提交不写实体表、不迁候选库。
- settings-only = 单 SQLite 事务 upsert；rules-only/`settings+rules` 的规则阶段使用下述 journal v3 无换库规则日志（空集合法，`RollbackIncomplete`/`.rollback-incomplete` 语义保留，不涉及账本/照片代）。
- journal v3 规则无换库模式（rules-only）：同一 journal 文件/格式，带 `mode=rules_only`（`settings+rules` 复用同一无换库模式并增加 `rules_done`）且无换库字段。写规则前先准备 rollback 并 fsync 写 `prepared`（含 `op_id`/`rules_rollback`）→ 改 live 前 fsync 写 `installing` → 安装并校验完 fsync 写 `committed`。启动恢复识别 rules_only：`prepared` 清理暂存（live 未动）/回滚完成；`installing` 用 `rules_rollback` 回滚旧规则（失败写 `.rollback-incomplete`+`rescue_blocked`、保留 journal）；`committed` 清旧副本/暂存并收尾；全程不碰 DB/照片代。rules-only 成功并校验后清 `.rollback-incomplete` 才 reload/置有效，删失败保持阻断。
- `settings+rules` 日志与 `rules_done`：在 rules-only 日志上，规则安装并校验成功后、settings 事务前 fsync 写 `rules_done`（记录票据/staged prefs 路径/摘要）；随后执行 settings 单 SQLite 事务 upsert；成功 fsync 写 `committed` 并清日志/旧副本，校验并原子清 `.rollback-incomplete` 后才 reload/置有效（删失败保持阻断）。启动恢复见 `rules_done` 未 `committed`：若 staged prefs 仍在则幂等前滚 settings 单事务（重复 upsert 安全），成功后 fsync `committed`/清日志收尾并按同一条件清 `.rollback-incomplete` 才 reload/置有效（删失败保持阻断）；staged 缺失或前滚失败则保留 journal/`.rollback-incomplete`、`rescue_blocked`、不 reload/不置有效（不静默留下 rules 新 settings 旧）。存在未收敛恢复日志时提交是全局阻断态：仅同票且选域恰为 `{Settings,Rules}` 的 `rules_done` 续作可前滚收尾，其余选域/跨票据提交返回 `rollback_incomplete` 并保留票据/staging/journal/规则回滚现场，须先启动恢复；取消/过期在 `rules_done` 日志仍引用该票 staged prefs（或日志不可解析）时同样返回 `rollback_incomplete` 并保留现场；启动恢复时删除规则日志失败同样返回 `rollback_incomplete` 且保留回滚副本与暂存待重试。`prepared`/`installing` 按上条恢复（此时 settings 尚未动）。
- 含 ledger 提交：候选库迁移/校验后，将本机 Excluded 原样写回，按选择合并 Settings（upsert 口径）写入候选库再校验；含 rules 纳入同一 journal v3（兼容 v2），未选 rules 不触规则；未选 photos 保留当前 `CURRENT` 代，但提交前按候选库引用键集比对当前代文件（embedded：`details.img_json + members.avatar_path`；external_sync：`details.img_json`），缺失在 journal/epoch/换库前零副作用返回 `photo_missing`，错误消息附缺失键清单供 UI；要求改选 photos（包有）或 `allow_missing_photos=true` 显式确认，确认后结果列缺失键且不生成删除墓碑。选 photos 且 `embedded` 时，包内清单缺账本引用键属整包完整性失败（`invalid_manifest`，不受 `allow_missing_photos` 影响，终态清票+暂存零副作用），`allow_missing_photos` 仅用于未选 photos 的当前代缺图确认与 `external_sync` 挂载/提交缺图确认。`bump_db_epoch` 在候选/确认通过后、实际换库前写入；失败/崩溃由 journal v3 收敛为完整旧或完整新集合；旧 App 遇 v3 journal 不收敛，须新 App 启动恢复。
- `.rollback-incomplete` 清除条件：v5 所选含 rules 的成功提交（rules-only 与 `settings+rules` 的 journal v3 `committed`/fsync 成功或启动恢复完成前滚收尾后；ledger+rules 的 journal v3 `committed`/fsync 成功后），校验并原子删除 `.rollback-incomplete` 后才 reload/置有效；提交未成、前滚失败或删除失败保留标记、`rescue_blocked`、返回严重错误且不 reload/不置有效。补「预置 marker→v5 含 rules 成功提交清 marker 并 reload」「删 marker 失败保持阻断」等测试；ADR-0082 修订注记同步。
- `external_sync` 配对：冻结布局 `<staging>/manifest.json` + `<staging>/photos/<key>`（`photos_dir=<staging>/photos`）；Dart 只下载共享 v1 manifest 与引用照片到此；Rust attach 以票据私有 staging 为根 canonicalize 校验普通文件（拒绝 symlink/junction/`..`/越界）、v1 manifest 结构/键路径、文件大小/SHA-256 与 DB 键集。attach 校验失败（缺图且 `allow_missing_photos=false` 时返回可重试 `photo_missing`）保留票据与既有成功挂载状态，确认后重试成功才挂载/提交；只有成功、显式取消、过期或终态提交失败才清理票据/暂存（含外部目录）。提交成功选 photos 切新代；失败/取消保持旧库/旧代/索引、无删除。
- 迁移确认按选域：`preview.migration_required` 仅候选账本 schema `< SCHEMA_VERSION`（预览可读临时解出库计算），`confirm_token` 仅此时非空；仅 settings/rules/settings+rules 提交不写实体表、不迁候选库、永不需要迁移确认。含 ledger 且 `migration_required` 时 `commit_rstar_restore_selected.confirm_token` 必须等于预览 token（或已用 `confirm_rstar_restore` 标记票据），否则 `MIGRATION_ERR:confirmation_required` 零副作用保留票据；`photo_missing` 与确认失败可重试保留票据，成功/终态/取消/过期清理。
- 云端与刷新：`v5Rstar` 候选走 v5 配对/选域恢复管线（非整包恢复）；`uploadLatest` 用 `create_rstar_backup_v5(ExternalSync)`+真实 `_resolveAppVersion()`/`now_ms`，空间估算改 `estimate_rstar_backup_v5(ExternalSync)`；`createRstarNow` 用 embedded。无已存口令门禁：`cloud_plain_upload_ack` 属本机 Excluded（入包剥离/恢复保留）；无已存口令时手动上传与开启自动上传前弹一次性明文风险确认并持久化 ack；无 ack 自动上传跳过并提示设置密码；口令读取失败直接失败不降明文；取消不传、确认后传、读失败失败测试。候选 `totalBytes` 计入 external_sync 共享照片字节（manifest 可解析按声明 size 和，否则远端照片大小和）。含 ledger 成功提交（本地 embedded/云端 external_sync，含 ledger-only 保留代）后调用真实签名 `PhotoSyncIndex.rebase(epoch: commit.epoch, epochAtMs: commit.at_ms, referencedKeys: 明细 only 引用键集, generation: commit.photos_generation)`（内部固定 `suppressDeletes=true`；头像仅用于 embedded 包全量/当前代缺图校验）。刷新：settings-only 仅重载设置/主题；rules-only 仅失效缓存/`reload_subscriptions`；settings+rules 两者都做；三者均不 ensureDb/不刷照片/不 bump/rebase；含 ledger 按 `ensureDb`/联网偏好/设置主题/规则 reload/照片缓存刷新矩阵执行。

## 4. 公开边界：函数/DTO/枚举/错误码冻结（第 4 步按此实现）

| 函数 | 签名（均返回 `Result<T, BridgeError>`） | 语义 / 旧包等价 |
|---|---|---|
| `create_rstar_backup` | `(dir: String, password: Option<String>, now_ms: i64) -> RstarBackupDto` | 旧签名薄包装 v5：`photos_mode=Embedded, app_version="unknown"`，`password Some/None`→AES/明文；写 v5 返回 `format_version=5`；等价仅限旧只读/恢复路径，更新现有断言 3/4 的测试与 Dart 夹具，同步 `RstarBackupDto.encrypted` 注释 |
| `estimate_rstar_backup` | `() -> RstarBackupEstimateDto` | 旧签名；等价 `estimate_rstar_backup_v5(Embedded)` |
| `create_rstar_backup_v5` | `(dir: String, password: Option<String>, now_ms: i64, app_version: String, photos_mode: RstarBackupPhotosMode) -> RstarBackupV5Dto` | 新写入口；app_version 非空 |
| `estimate_rstar_backup_v5` | `(photos_mode: RstarBackupPhotosMode) -> RstarBackupEstimateDto` | 新估算入口 |
| `inspect_rstar_backup` | `(path: String, password: Option<String>, now_ms: i64) -> RstarRestorePreviewDto` | 仅 `.rstar` 分派 v5/v1-v4；旧 `.db` 走原路径 |
| `rstar_package_encrypted` | `(path: String) -> bool` | 兼容 v5 |
| `confirm_rstar_restore` | `(ticket: String, confirm_token: String) -> ()` | 标记迁移确认 |
| `commit_rstar_restore` | `(ticket: String, now_ms: i64) -> AppInfo` | 按票据版本分派：v1-v4 走旧整包内核，v5 走 selected 默认全选（allow_missing=false，用已确认票据态） |
| `commit_rstar_restore_selected` | `(ticket: String, now_ms: i64, domains: Vec<RstarBackupDomain>, allow_missing_photos: bool, confirm_token: Option<String>) -> RstarV5RestoreCommitDto` | 新选域入口 |
| `cancel_rstar_restore` | `(ticket: String) -> ()` | 删票据与暂存（含外部暂存） |
| `rstar_external_photo_keys` | `(ticket: String) -> Vec<String>` | 排序明细引用键；仅 external_sync，否则 `invalid_photos_mode` |
| `attach_rstar_external_photos` | `(ticket: String, photos_dir: String, manifest_path: String, allow_missing_photos: bool) -> RstarExternalAttachDto` | 布局与边界见 §3；失败保留既有成功挂载/票据 |
| `commit_ledger_restore` | 现有签名不变 | 旧 `.db` 配对路径不改，不参与 v5 |

| DTO | 字段（类型 / 单位 / 可空） | 旧包等价 / 说明 |
|---|---|---|
| `RstarBackupDto` | 现有字段/类型不变（`path,name:String;size_bytes:i64;created_ms:i64;photo_count:i64;encrypted:bool;format_version:u32(1..=5);rule_override_included:bool;rule_subscription_count:i64`） | 包装写 v5 返回 5；`encrypted` 两模式均可能 true/false |
| `RstarBackupEstimateDto` | 现有字段/类型不变（字节字段 `i64`；`photo_count:i64` 项） | external_sync `photo_bytes=0,photo_count=0`，估算仅 v5 ZIP |
| `RstarBackupV5Dto` | `path,name:String;size_bytes:i64(字节);created_ms:i64(UTC ms);photo_count:i64(包内 photos 条目数);encrypted:bool;format_version:u32(=5);rule_override_included:bool;rule_subscription_count:i64;photos_mode:RstarBackupPhotosMode;photo_scope:RstarPhotoScope;domains:Vec<RstarBackupDomain>;settings_included:bool` | 全非空 |
| `RstarRestorePreviewDto` 原有字段 | `ticket,source_digest:String;created_ms,schema_version,detail_count,amount_sum_cents,photo_count,book_count,current_book_id,target_detail_count,target_book_count:i64;target_exists,encrypted,migration_required,rules_in_backup,rule_override_present:bool;migration_preview:Option<MigrationPreviewDto>;confirm_token:Option<String>;target_digest:String;format_version:u32(1..=5);rule_subscription_count:i64;rules_restore_mode:RstarRulesRestoreMode;warnings:Vec<String>` | 旧 v1-v4 原值/等价；v5 的 summary 取 §1；更新旧“格式 1-4”注释 |
| `RstarRestorePreviewDto` 新增字段 | `domains:Vec<RstarBackupDomain>;photos_mode:RstarBackupPhotosMode;photo_scope:RstarPhotoScope;photo_manifest_version:i64;photo_key_set_sha256:String;device_name:Option<String>;install_id:Option<String>;external_staging_dir:Option<String>;domain_selection_supported:bool;external_photo_manifest_required:bool` | 旧包仅默认全选语义：`domains=[Ledger]`、`photos_mode=Embedded`、`photo_scope=DetailsAndAvatars`、`photo_manifest_version=0`、`photo_key_set_sha256=""`、Option 全 null、两 bool=false；v5 值见 §1/§3（embedded/external_sync 两模式三字段均非空，external_staging_dir 仅 external_sync 非空） |
| `RstarV5RestoreCommitDto` | `app_info:AppInfo;epoch:i64(含 ledger 写入 db-epoch 否则 0);at_ms:i64(epoch UTC ms 否则 0);photos_generation:String(含 ledger 为提交后代名，settings/rules-only 空串);missing_photo_keys:Vec<String>(未选 photos 或外部确认缺图时列出);selected_domains:Vec<RstarBackupDomain>` | 全非空；`rules_safety_copy`（storage 结果侧）在 rules_done 同票续作/启动前滚收尾成功时为 `None`（旧规则安全副本由首次尝试创建，路径不入 journal），仅首次提交成功返回副本路径 |
| `RstarExternalAttachDto` | `matched_count:i64;missing_photo_keys:Vec<String>;photo_key_set_sha256:String(64hex)` | 全非空 |

| 枚举 | 变体顺序（FRB 编码，不得重排） | JSON/manifest 线值 |
|---|---|---|
| `RstarBackupPhotosMode` | `Embedded(0), ExternalSync(1)` | `"embedded","external_sync"` |
| `RstarPhotoScope` | `DetailsAndAvatars(0), DetailsOnly(1)` | `"details_and_avatars","details_only"` |
| `RstarBackupDomain` | `Ledger(0), Settings(1), Rules(2), Photos(3)` | `"ledger","settings","rules","photos"` |

| 错误码类别 | 码（`BridgeError.message` 前缀；v1-v4 旧路径保留原码/提示） | 行为 |
|---|---|---|
| 复用限额/规则 | `backup_too_many_photos,backup_package_too_many_entries,backup_photo_too_large,backup_db_too_large,backup_manifest_too_large,backup_compression_ratio,backup_package_overflow,rules_backup_too_large,rules_backup_too_many,rules_backup_entry_invalid,rules_backup_corrupt` | 沿用既有稳定码 |
| 容器/建包/校验 | `invalid_zip,unsupported_encryption,wrong_password,invalid_package_layout,duplicate_entry,unsafe_path,package_version_unsupported,invalid_manifest,checksum_mismatch,encryption_mode_mismatch,backup_settings_too_large,backup_photo_missing,ledger_summary_overflow,invalid_settings` | `backup_photo_missing` 仅 embedded 建包；其余整包拒/零副作用 |
| configs | `settings_invalid_category` | 已知 Ledger/Excluded 混 prefs 整包拒；未知忽略不写 |
| 选域/照片/恢复/规则 | `invalid_domain_selection,invalid_photos_mode,invalid_photo_manifest,photo_missing,restore_ticket_invalid,restore_ticket_expired,restore_journal_unsupported,rollback_incomplete,rules_reload_failed,settings_restore_no_target,MIGRATION_ERR:confirmation_required` | `photo_missing` 可重试且绝不删票并附缺失键清单；`rollback_incomplete`/删 marker 失败须阻断；非法选域/照片模式终态零副作用；`settings_restore_no_target` 仅 settings-only 提交或 `rules_done` 前滚在无活动写句柄且主库文件缺失（无可用写回目标）时返回，失败不清票据/staging（保留待目标库修复或启动恢复），不写任何实体表/配置 |

## 兼容、测试与减法说明
- DB schema 不变；v1-v4/旧 `.db` 只读/恢复兼容且默认全选；旧 App 拒绝 v5 主证据见 §1；出现 v3 journal 后旧 App 不收敛，须新 App 启动恢复。`ledger-package-v1.md` 整份 262 行冻结不改。
- 测试矩阵（Rust）：v5 两加密模式×两 photos_mode 往返；严格 schema/Float/u64/未知键/路径/限额/炸弹/旧 parser 拒 v5；ledger_summary 软删+多币种+空库+溢出；分类/14 键/三休眠键/五运行态前缀（含旧 `auto_event:` v1 样本与恢复保留）/`auto_draft:` 边界/扫描范围+动态样本；prefs 分类拒/未知忽略/upsert 保留本机；settings-only 单事务；journal v3 rules-only `prepared`/`installing` 故障注入与回滚、`committed` 收尾及空集；`settings+rules` `rules_done` 崩溃前滚成功 / staged prefs 缺失保持阻断 / 前滚事务失败保持阻断、顺序与重试；ledger 选域矩阵+本机 Settings/Excluded 写回+embedded/external_sync 未选 photos 缺图拒绝/确认+`photo_missing` 键清单+journal v2/v3+迁移确认/票据；预置 marker→v5 含 rules 成功清 marker 并 reload、删 marker 失败阻断；attach 布局/路径/畸形/缺失/失败保状态。
- Dart：config API 键扫描+动态样本；旧包/扩展名回归；v5 本地/云写入参数与 `appVersion`、`uploadLatest` external_sync 估算；无口令云上传取消不传/确认后传/读失败失败；`v5Rstar` 配对、候选估算含共享照片；下载/attach/缺图二次确认取消/确认、`photo_missing` 重试不删票、终态清理；ledger-only embedded/external_sync 缺图；settings/rules/settings+rules 刷新与迁移确认参数；含 ledger 提交后 rebase 明细 only 首轮不删（本地/云端）；错误码/文案双语；旧 v1-v4/`.db` 流程回归。
- 5 步实现（每步 `gate.sh`）：①ADR 契约 -> ②storage 容器+configs（`config_domain.rs`/`backup_v5.rs`）-> ③storage 选域恢复+journal v3+外部挂载（`restore_v5.rs`）-> ④bridge/FRB/双 ABI+lock 一次（禁止手改生成物，旧 API 薄包装与测试/夹具更新）-> ④ 后中间批不可发布；⑤Dart 管线+UI/文案（不 codegen）。软预算不等于省略故障测试。

## B3b 修订注记
- 仍是 v5 容器与严格 manifest，不新增格式版本/键；`device_name`/`install_id` 仍可空，旧 `create_rstar_backup` 包装继续写 null 以兼容 B2 入口。
- `create_rstar_backup_v5` 与 storage `write_v5_package` 增加可选设备身份参数：非 null 时必须非空且分别 ≤256/≤128 UTF-8 字节，Dart 写入真实设备名与每安装 `install_id`（本机 `backup_install_id`，永不入包）；解析侧同步拒绝空串，旧包 null 照常接受。
- 上文“范围”行保留 B2 原决策，B3b 仅按本注记扩展身份参数，不改变 B2 容器、选域与恢复契约。
