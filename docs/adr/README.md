# ADR 索引

> 架构决策记录。编号只增不改；推翻旧决策时新增一条并在旧条目标注「被 ADR-xxxx 取代」。
> ADR-1~8 是项目启动期的决策，已并入 ADR-0009 起的正式记录体系（早期内容见 `docs/history/CHANGELOG.md`）。
> 注：旧 ADR 正文里的「AGENTS §N」是各历史版本残留，不保证对应现行章节，按主题名理解；现行约束以根目录 `AGENTS.md` 为准。

| 编号 | 决策 | 状态 |
|---|---|---|
| [0009](ADR-0009-rusqlite.md) | 存储层用 rusqlite 0.37（bundled），单文件 `ledger.db` | 生效 |
| [0010](ADR-0010-importer-deps.md) | ObjectBox 导入器依赖 heed / flatbuffers / clap（host-only） | 被 ADR-0088 取代（owner 2026-12-19 批准生效） |
| [0011](ADR-0011-objectbox-lmdb.md) | ObjectBox LMDB 磁盘格式实测结论（解码依据） | 被 ADR-0088 取代（owner 2026-12-19 批准生效） |
| [0012](ADR-0012-eframe-android.md) | eframe/egui + NativeActivity 集成与 JNI 选型 | 被 ADR-0064 取代（代码已删除） |
| [0013](ADR-0013-ime-result.md) | IME/中文输入验证结果 | 生效 |
| [0014](ADR-0014-wp05-ui-host-preview.md) | 旧 UI 宿主预览与平台门控 | 被 ADR-0064 取代（代码已删除） |
| [0015](ADR-0015-csvio-storage-log.md) | storage 引入 log 依赖 | 生效 |
| [0016](ADR-0016-flutter-ui.md) | UI 迁移 Flutter + flutter_rust_bridge，Rust 后端零重写 | 生效（现行） |
| [0017](ADR-0017-ui-language.md) | UI 语言与设计系统（M8 重做基线） | 生效 |
| [0018](ADR-0018-schema-v2.md) | schema v2：标签颜色/商家地址/明细优惠·手续费·地址 | 已实施（由 ADR-0045/0047 的 v5/v6 落地） |
| [0019](ADR-0019-backup-cloud.md) | 备份/恢复/阿里云盘同步架构 | 生效 |
| [0020](ADR-0020-auto-overlay.md) | 自动记账确认悬浮窗用原生 View | 生效（原生 View 面板 UI 部分由 ADR-0094 取代） |
| [0021](ADR-0021-accessibility-filter.md) | 无障碍事件白名单 + 包级节流（修 ANR） | 生效 |
| [0022](ADR-0022-rename-rstar.md) | 品牌改名 R星记账 / Rstar，保留旧数据只读兼容 | 生效 |
| [0023](ADR-0023-alipan-builtin-client.md) | 阿里云盘凭据内置（终端用户零配置） | 生效 |
| [0024](ADR-0024-overlay-category-picker.md) | 悬浮窗分类「更多 + 常用替换」 | 生效（原生分类选择器与 `auto_panel/common_*` 偏好由 ADR-0094 取代） |
| [0025](ADR-0025-oauth-callback-binding.md) | 阿里云盘 OAuth 回调绑定与日志脱敏 | 接受 |
| [0026](ADR-0026-opening-balance-baseline.md) | 账户期初余额持久基线 | 接受 |
| [0027](ADR-0027-local-calendar-windows.md) | 本地日历窗口由 Flutter 计算，Rust 只按显式区间聚合 | 接受 |
| [0028](ADR-0028-unified-detail-save.md) | 账目写入统一事务命令 | 接受 |
| [0029](ADR-0029-auto-event-identity.md) | 自动记账事件身份与草稿确认幂等 | 接受 |
| [0030](ADR-0030-validated-backup-restore.md) | 可校验、可回滚的备份恢复 | 接受 |
| [0031](ADR-0031-non-rmb-ledger-gate.md) | 非人民币账本设计门与只读止血 | 提议（长期方案待定；短期止血已实施） |
| [0032](ADR-0032-cycle-host-calendar.md) | 周期账单由宿主展开本地日历序列 | 接受（2026-12-19 局部修订已批准生效 · A10） |
| [0033](ADR-0033-detail-options-persistence.md) | 记一笔选项真实持久化（paid / 还款日 / 不计入） | 接受 |
| [0034](ADR-0034-budget-total-and-chart-drilldown.md) | 预算总额口径与图表明细下钻 | 接受 |
| [0035](ADR-0035-pagination-and-member-shares.md) | 分页全量合计与成员分摊一致性 | 接受 |
| [0036](ADR-0036-release-entry-gating.md) | release 隐藏未完成入口与版本信息单一来源 | 接受（2026-12-19 局部修订已批准生效 · B04） |
| [0037](ADR-0037-ui-v5-visual-migration.md) | v5.2 全项目 UI 视觉与选择器迁移 | 已接受（第 7 条悬浮窗既有布局由 ADR-0094 面板视觉规格取代） |
| [0038](ADR-0038-auto-bookkeeping-threading.md) | 自动记账主线程只采集，解析/入库串行后台 | 生效 |
| [0039](ADR-0039-s0-field-and-legacy-contract.md) | S0 字段与存量兼容决策（借贷角色/双边金额/统计口径） | 已批准（D1/D4 仅隔离副本先行） |
| [0040](ADR-0040-rstar-backup-container.md) | 便携 `.rstar`：WinZip AES-256 ZIP + 加密 manifest | 已批准（B1 容器）；明文包条款由 0050 部分取代 |
| [0041](ADR-0041-import-preflight-candidate-publish.md) | 小星导入：冻结预检 / 同盘候选 / 硬对账 / 原子发布 | 被 ADR-0088 取代（owner 2026-12-19 批准生效；通用备份恢复由 `backup.rs` / ADR-0087 承接） |
| [0042](ADR-0042-bundle-restore-generations.md) | `.rstar` 整组恢复：照片代 + 持久日志 + 启动收敛 | 已实施（B2 storage 组件） |
| [0043](ADR-0043-xxjz-lch-device-import.md) | 小星 `.lch` 设备内导入：用户口令 + LMDB 构建补丁 | 被 ADR-0088 取代（owner 2026-12-19 批准生效） |
| [0044](ADR-0044-xxjz-legacy-password-compat.md) | 小星旧版导出包兼容解密（空口令 = 内置固定口令） | 被 ADR-0088 取代（owner 2026-12-19 批准生效） |
| [0045](ADR-0045-f1-f2-extension-fields.md) | F1/F2 扩展：优惠/手续费/组合账户/账户表单字段 | 已批准，分步实施（2026-12-19 局部修订已批准生效 · A01/A09/B05/B09） |
| [0046](ADR-0046-receivable-payable-pre.md) | 应收应付（预记）与部分确认 | 已实施 |
| [0047](ADR-0047-v6-additive-fields.md) | v6 只加不删：关联/对账/预算转移/年费/颜色地址/照片/农历/提醒 | 已实施（2026-12-19 局部修订已批准生效 · D6/D8 A16） |
| [0048](ADR-0048-v7-budget-cycle-detail-completion.md) | v7 只加不删：预算范围/拆分合并/导入批次/共享额度 | 已批准，实施中 |
| [0049](ADR-0049-import-duplicate-detection.md) | CSV 重复导入识别：账本 + 文件摘要 + 列映射 | 已实施（2026-12-19 局部修订已批准生效 · 移除映射列身份） |
| [0050](ADR-0050-rstar-optional-encryption.md) | `.rstar` 可选加密：v1 加密兼容 + v2 明文；照片代与云上传格式 | 已批准 |
| [0051](ADR-0051-detail-shop-persistence.md) | 记一笔商家字段接入保存事务（additive `shop_id`） | 已批准 |
| [0052](ADR-0052-report-title-and-presets.md) | 报表顶栏、个人/商家预设与命名视图 | 已批准 |
| [0053](ADR-0053-reminder-exact-alarm.md) | 通知与提醒合并、自定义提醒与精确闹钟 | 已批准 |
| [0054](ADR-0054-dynamic-theme-native-accent.md) | 动态主题用原生系统取色，不引入 `dynamic_color` | 已批准 |
| [0055](ADR-0055-builtin-alipan-credentials.md) | 内置阿里云盘应用凭据：构建期 resValue 注入 | 已批准 |
| [0056](ADR-0056-accessibility-service-disguise.md) | 无障碍服务同名类伪装（C1） | 已批准 |
| [0057](ADR-0057-accessibility-keepalive.md) | 无障碍服务保活：自身前台服务（C2） | 已批准 |
| [0058](ADR-0058-auto-rules-overlay.md) | 自动记账规则增量覆盖层（C3） | 已批准 |
| [0059](ADR-0059-notification-listener-fallback.md) | 通知监听兜底（C4） | 已批准 |
| [0060](ADR-0060-alipay-bill-import.md) | 支付宝账单 CSV 预设导入与行级订单号去重（schema v8） | 被 ADR-0088 取代（owner 2026-12-19 批准生效；保留 `import_row_key` 索引供自动记账） |
| [0061](ADR-0061-v9-balance-reconciliation.md) | schema v9：余额口径统一与 `paid NULL` 语义修正 | 已批准 |
| [0062](ADR-0062-category-purge-budget-cascade.md) | 分类彻底删除级联删除绑定预算 | 已批准 |
| [0063](ADR-0063-cross-app-payment-dedupe.md) | 跨 App 付款去重边界：同额提示优先，不自动删账 | 部分实施 |
| [0064](ADR-0064-remove-legacy-egui.md) | 移除旧 egui 发布线（rstar-android / java / assets-android / xtask dist） | 已实施 |
| [0065](ADR-0065-jni-auto-result-codes.md) | JNI 自动记账返回结果码（未识别/入账/草稿/判重/禁用/转账跳过） | 接受 |
| [0066](ADR-0066-quick-entry-notification.md) | 通知常驻栏「+」快速记账（无草稿、当前账本 MANUAL、RemoteViews） | 已批准（`AutoPanel` quick 原生 UI 部分由 ADR-0094 取代） |
| [0067](ADR-0067-xxjz-sheet-import.md) | 小星记账六表导入：`from_src=6`、只新建账本、batch+book 撤销、UTC+8、照片前缀 | 局部被 ADR-0088 取代（owner 2026-12-19 批准生效；仅六表导入，照片云同步保持有效） |
| [0068](ADR-0068-cloud-photo-incremental-backup.md) | 云盘照片增量备份与删除同步：显式操作日志、db-epoch rebase、Rust 哈希/meta、`refuse` 同名、meta 不进云盘列表 | 已批准（批次 1–4 已实施，真机/真账号验收待授权） |
| [0069](ADR-0069-notification-entry-split.md) | 通知栏总开关与自动记账拆分：关入口卡片消失、五态卡片、持久暂停、磁贴已取消（关开关提示省电白名单）、28dp 图标、`auto_prefs` 排除系统备份 | 已批准 |
| [0070](ADR-0070-backup-password-keystore.md) | 备份密码持久化：Android Keystore 包裹 + SharedPreferences 密文；自动备份加密、包含加密包 | 已批准（实现已落地，真机验收待授权） |
| [0071](ADR-0071-account-reorder.md) | 账户拖动排序：桥接 `reorder_accounts` 只重分配组内 `sort`，整批校验同账本/存在/未删/不重复 | 生效（已实施，`afc48fb`） |
| [0072](ADR-0072-category-reorder.md) | 分类拖动排序：桥接 `reorder_categories` / `reorder_groups`，同父全量覆盖、整批拒绝、0..N 重编号；新建查重与队尾排序 | 已批准（底层已实施，前端接线另批） |
| [0073](ADR-0073-panel-category-create.md) | 悬浮面板内新建分类：`QuickEntry` JNI 复用 `insert_group_on` / `insert_category_on`，返回 id/错误码 | 已批准（JNI 已实施；原生面板接线 UI 由 ADR-0094 取代） |
| [0074](ADR-0074-update-checkpoints.md) | 更新检查点：09:00/16:00 本地检查、漏检补最近一个、失败不推进、F6 详情失败仍提示、根级弹窗与自动开关 | 已批准（已实施） |
| [0075](ADR-0075-cross-book-transfer-v2.md) | 跨账本转移 v2：自动建字典、组合整组随迁、照片复制（缺失跳过）、`TRANSFER_ERR:<code>:` 错误前缀与只读组合预览接口 | 已批准（Rust 侧已实施） |
| [0076](ADR-0076-member-tag-shop-retirement-plan-b.md) | 成员/标签/商家入口停用（方案 B）：隐藏 UI、停写默认分摊、真实分摊转移谓词、退款删除守卫与错误映射 | 已实施（owner 2026-12-15 拍板） |
| [0077](ADR-0077-multi-currency-ledger.md) | 多币种账本与汇率：Plan B、高精度 e8 汇率、schema v11、旧非 RMB 审计门与旧导入 | 提议（Stage 1 已实施；2026-12-19 §12 局部修订已批准生效，互引 ADR-0088；§13 中 `AutoPanel` 旧 UI 注记由 ADR-0094 取代） |
| [0078](ADR-0078-panel-note-photo.md) | 原生快速/自动面板备注与照片（方案 A）：staging + Rust 确定性落盘/同事务 `img_json`、透明取图 Activity、孤儿回收、存草稿丢弃确认 | 已批准（已实施；原生 UI/编辑部分由 ADR-0094 取代） |
| [0079](ADR-0079-p3-screenshot-ocr.md) | P3 截图 OCR：磁贴触发无障碍截屏、PP-OCRv5 ncnn、专用 `OcrResultCode` 0–10、`nativeConfirmDraft` 返回 int、币种无关与 C6 主币一致性、OCR 草稿侧键、常量规则切片与隐私 | 已批准（owner 2026-12-16 批准实施，含许可风险接受；Phase 1 已落盘；`AutoPanel` 确认失败 toast/`ocr_confirm_*` 旧 UI 由 ADR-0094 取代） |
| [0081](ADR-0081-schema-v12-cleanup-member-loan-only.md) | schema v12 清理式迁移（删标签/商家/旧分摊字段，成员仅服务借贷对方）、storage 打开闸门与跨 crate 迁移事务契约、迁移预检/确认/公告、三路旧备份 token 恢复、借贷必选与开放编辑、CSV v4 14 列/XLSX 10 列 | 已批准（2026-12-19 §9.1/§12/§13 局部修订已批准生效） |
| [0082](ADR-0082-auto-rule-catalog-and-overrides.md) | 自动记账规则目录/用户覆盖/订阅运行时/动态白名单与 `.rstar` v3/v4 规则备份恢复 | 已接受（owner 2026-12-17 确认公共边界；§3.1 的 `set_auto_settings_on`/`set_auto_app_enabled_on` 5 项过滤与 `AutoConfig::app_disabled` 5 项禁用约定被 ADR-0106 部分取代） |
| [0083](ADR-0083-single-currency-ledger-display.md) | 单币种账本方向与纯数字显示层收敛：主币=书币种、仅首页 Hero 胶囊、UI 写入 identity、旧外币明细/模板 legacy、跨账本对比/搜索、0 位范围与已知限制（修订 ADR-0077 §7 展示/轮盘口径） | 已接受（2026-12-19 §3/§7.3/§8 局部修订已批准生效；仅 `AutoPanel` 0 位显示限制条文由 ADR-0094 取代） |
| [0084](ADR-0084-rule-pack-v1-freeze-version-binding-and-format-errors.md) | 规则包 v1 冻结与校验收紧、删除第三方 JSON5 专有探针并归并格式错误、`versionName`+`versionCode` 三模式贯通与多版本规则组、作者 Skill/零依赖工具/共享向量唯一源 | 已接受（owner 2026-12-18 批准公共边界；Skill 源结构与二进制夹具约定被 ADR-0105 取代） |
| [0085](ADR-0085-fx-default-on-consent.md) | 联网汇率默认开启与首次隐私同意：`enabled` 复合语义（已同意且未显式关闭）、启动同意/拒绝落盘与保留 URL/顺序、设置页手动开启写回、共享不可绕过弹窗（修订 ADR-0077 §10.4） | 已接受（owner 2026-12-19 确认 Q1 与推荐口径） |
| [0086](ADR-0086-schema-v13-refund-parent-id.md) | schema v13 物理拆列 `details.refund_parent_id`（无自引用 FK、孤儿保留、`MigrationExpectation` v12→v13、全仓版本门与读门→写门锁序） | 已批准 / 生效（owner 2026-12-19，待 Batch 1 实现） |
| [0087](ADR-0087-db-rescue-contract.md) | 数据库损坏候选与恢复阻塞人工救援契约（真实 `.ledger.db.rollback-*`、排除 `.restore-rollback-*`、`RESCUE_ERR:`、4 救援 API 与失败回滚） | 已批准 / 生效（owner 2026-12-19，待 Batch 2/3 实现） |
| [0088](ADR-0088-standard-tabular-import-and-legacy-removal.md) | 删除旧导入器并统一为 18 列标准单表 CSV/XLSX 导入导出契约（Q1 方案 A、`ImportReportDto.total`、历史 `xxjz-*` 只读保留、`test-floor` 例外、Conversion Skill 隐私边界） | 已落地（owner 2026-12-19 批准） |
| [0089](ADR-0089-bridge-contract-cleanup-and-batch-apis.md) | Bridge 契约清理、错误前缀注册表（8 前缀）、`AccountSaveInput` 显式三态、29 个零调用 API 删除、9 规则 API `BridgeError`、回收站多 scope All-or-Nothing 批量 API | 已批准 / 生效（owner 2026-12-19，待 Batch 2 实现） |
| [0090](ADR-0090-category-inspection-and-cleanup.md) | 分类检查共享 resolver、`inspect_categories` / `soft_delete_category_items` 契约、问题枚举与重复 key 编码、只读 scope 报告、关联明细笔数与子类预览字段、IMMEDIATE 批量软删与组级联 `deleted=0`、默认种子与复制不变量、分类页检查 Sheet（懒加载、智能保留、关闭后通知） | 已批准 / 生效（owner 2026-12-21 批准 C 级 74-1；owner 2026 批准 Q3 方案 A 修订） |
| [0091](ADR-0091-network-gate-network-control.md) | 统一联网总开关「联网控制」与 `network_enabled`：`NetworkGate` 三态/fail-closed、`_afterDbReady` 先 attach 再发布就绪、Q1-C 恢复三段（保留本机关闭/采用备份并提示）、更新/订阅执行中翻转守卫、`network_disabled` 唯一错误码、外链与阿里云盘授权都拦、静态审计白名单与 76a–76f / #75 发布列车 | 提议（owner 2026-12-21 已拍板 Q1-C / Q2-A / Q3 不补跑 / Q4 不硬杀 / Q75-1 A；待确认公共边界） |
| [0092](ADR-0092-standard-photo-ledger-package.md) | 带图片标准账单包 `photo-package-v1` 导入+导出契约：固定包结构/`photos.csv`/导出 manifest 与三类跳过/限额、全部导入与导出 DTO/API、会话/锁/补图撤销/错误码与 l10n 冻结文案 | 已批准 / 生效（owner 2026-12-21 拍板 Q79；79-A 公共 API/DTO 评审通过） |
| [0093](ADR-0093-flutter-overlay-time-picker.md) | 自动记账悬浮窗与草稿编辑接入共享 Flutter 时间滚轮：唯一原生 scrim + 透明 FlutterTextureView、惰性复用 engine、纯 Java 状态机与通道生命周期、route 层唯一退场门与预创建 controller、JNI `_at` 分钟/审计时间契约、`auto_confirm_draft` 新 `occurredAtMs` FRB 契约 | 已批准 / 生效（owner 2026-12-21 批准 73-1 / 73-3 C 级公共边界；已实施）；部分被 ADR-0094 取代（自动/快速面板时间 overlay 传输，共享滚轮/时间契约保留） |
| [0094](ADR-0094-unify-record-panel-ui.md) | 自动记账与快速记账悬浮面板统一为 Flutter：无障碍 overlay 单窗口 + 原生 scrim/加载/错误壳 + 透明 `FlutterView(FlutterTextureView)`、共用 `RecordPanelApp/Page` 与首页抽出共享组件/独立操作栏、`RecordPanelHost`/`RecordPanelState`/`SaveOperation` 与三释放路径、`rstar/record_panel` 通道与 `nativePanelData` 内部 JSON 升版、分类预解析与首页常用规则、SPIKE-1 阻塞门、不做静默原生回退、回滚与数据前/后向冒烟 | 已接受（Accepted，owner 2026-12-22 在 Orca item 89 批准按最终方案开工；实施按 89-1..89-7） |
| [0095](ADR-0095-standard-ledger-v2-and-export-preflight.md) | 标准账本 v2（`standard-ledger-v2`）与旧版拒绝、默认导出及导出前预检：精确 29 列（行角色/行键/父行键/组合组键/借贷方向/对方金额/到期还款日/手续费含金额/导入键/是否报销）、退款重建与批次归属、默认 v1 与整文件 v2 触发、导出前只读预检五类问题矩阵与 `EXPORT_ERR:` 稳定码 | 已接受（Accepted，owner 2026-12-22 拍板 Q3 选项 A 批准入库；实施按 Item 93 后续卡；Item 93-P2-9 已落地 `photo-package-v2` 的 Storage/Skill/规范，Skill 版本 1.3.0；Skill 源结构与二进制夹具约定被 ADR-0105 取代） |
| [0096](ADR-0096-import-row-skip-and-batch-undo.md) | 导入预检确认后的坏行跳过与批次撤销修订：只读预检/逐项确认跳过、引用组整组闭合与 `skip_group_incomplete`、计数守恒、批次与整批撤销兼容、旧接口整单原子不变 | 已接受（Accepted，owner 2026-12-22 拍板 Q4 选项 B 批准入库；实施按 Item 93 后续卡） |
| [0097](ADR-0097-account-init-package.md) | 账户初始化包 `rstar-account-init-v1`：严格 CSV 9 列、同名已有账户保持不动且不叠加期初、幂等 upsert、预览/确认接口、导出前同名存活账户阻断、v1 仅顺序流程 | 已接受（Accepted，owner 2026-12-22 拍板 Q5 选项 A 批准入库；93-P2-7 已落 Storage+Bridge API/DTO/FRB/导出，说明见 [`rstar-account-init-v1.md`](../import/rstar-account-init-v1.md)；Skill/UI 归 93-P2-8/11；Skill 源结构约定被 ADR-0105 取代） |
| [0098](ADR-0098-import-missing-items-confirm-and-create.md) | 导入预检缺失项确认后自动新建（账户/分类/成员）：`missing_items` 逐项映射/默认属性新建、同一事务先建后导、幂等与重名消歧、跨父组同名小类冲突、计数守恒、撤销批次保留新建项 | 已接受（Accepted，owner 2026-12-22 拍板 Q2 选项 A 批准入库；实施按 Item 93 后续卡） |
| [0099](ADR-0099-official-rule-mirror-fallback.md) | 官方规则多镜像链、双通道发布与版本化联网同意：四白名单 URL 顺序/canonical `officialUrl`/4 镜像身份、GET+固定 UA/Accept、取最高合法版本/分叉失败/阻止降级/旧版 `up_to_date`、撤回代次复检与回滚、状态文件与三态停止语义、UI 分层披露、单一源生成流水线与 77-A 审计/门禁 | 已接受（owner 2026-12-21 拍板 Q77-1/Q77-2；77-A 实施；第三类 A1/A2/A3 待 owner 确认后再执行 77-C） |
| [0100](ADR-0100-rule-source-priority-overlay.md) | 规则来源优先覆盖层与多来源/官方迁移/归档恢复：不冻结 v1 的 `source_priority.json` 精确+最长前缀偏好、运行时候选重排/禁用不切换、不进备份、多来源两层 UI 与冲突提示、duplicate/official 身份与重复边界、官方白名单迁移、最多 3 份归档与允许降级恢复（默认暂挂自动更新） | 已接受（覆盖层方案二；77-B 实施） |
| [0101](ADR-0101-remove-builtin-rules.md) | 删除内置规则实现并保留系统兼容层：删内置解析/OCR/目录元数据与 convenience API，保留 v1/v2 引擎、`Ruleset` 兼容层、O6 覆盖与系统胶水；OCR 冻结优先级 `NoText → UnsupportedPackage → ListPage → NoRule`；无规则 UI、纯 v2 审计、边界扫描与原生门禁、升级/回滚口径 | 已接受（owner 2026-12-21 拍板 Q77-2 方案 A；2026-12-27 确认 ADR 与测试下限例外并授权测试完成后合并 `main`，不发布 Release；A/B/C/D/E 实施于 `SSRYLJRSS/v2-7`，`rules-feed-v2`/`--remote`/正式签名 release 延后） |
| [0102](ADR-0102-rule-pack-v2.md) | 规则包 v2（`rule-pack-v2`）与官方 v2 单轨源：`schema:2`/`minEngine:2`、11 原语族 + 冻结内核、V2-S 方案 A（索引扫描/节点切片/页级 `emit`/`steps≤192`/`selectors≤64`）、`emit.sourcePolicy`、`stop` 三态与不可关闭闸门、单轨 4 条 v2 URL/consent 从 1 起/无迁移 API/仅 v2 归档、O3① 随包种子与 O4 发布硬门禁 | 已接受（owner 2026-12-25 批准 r2 O1 及 r3 定调；V2-0 定稿） |
| [0103](ADR-0103-rule-pack-v2-runtime-clarifications.md) | 规则包 v2 运行期澄清：`extract.kind:"standaloneAmount"`（事项 108 选项 1）、`a11y.extraActivities` 与 `in`/`notIn` 动态 `values.source`、OCR 专用声明序、两阶段闸门与 v1/builtin 隔离、additive OCR 诊断（不改 `OcrParsed`）、`ocr:<Variant>` 令牌与 13 变体成对聚合、`category_overrides` 适用范围 | 已接受（owner 2026-12-25 事项 108 确认选项 1，事件 `e2735`/`e2736`；V2-2 I0 落地）；部分被 ADR-0104 修订/取代 |
| [0104](ADR-0104-rule-pack-v2-golden-alignment.md) | 规则包 v2 golden 对齐：单一 `a11y` 后置硬闸门与 `parse_other` hints、白名单账户 hint、OCR 版本前探针、过滤后序列变量 `anchor.at`、`intCmp` 同型、唯一 `OrderedLines` 几何与 `COORD_CLAMP`、2.0 未发版无兼容包袱 | 已接受（owner 2026-12-26 批准；V2-5F1 落地） |
| [0105](ADR-0105-skillhub-github-import-text-only-skills.md) | SkillHub GitHub 导入合规：主仓源 `SKILL.source.md`/包与独立仓根 `SKILL.md`、10 个二进制改 base64 文本物化、共享 checker、冻结 `docs/rules/README.md` 一行导航链接与摘要例外、CI base-gate 一次性迁移例外 | 已接受（owner 2026-12-27 事项 78 `e2955` 批准；覆盖 `release.md` §5.11 旧二进制夹具约定及 ADR-0084/0095/0097 的 Skill 结构描述） |
| [0106](ADR-0106-auto-disabled-apps-universal-switch.md) | 全应用独立自动记账总开关：`auto_disabled_apps` 归一化、集合清理与三通道门禁（10 canonical + 第三方包/前缀、256 上限、ON/OFF 最小覆盖与 canonical 隔离、两个 Bridge API 与 FRB/双 ABI） | 已批准 / 生效（owner 2026-12-27 批准公共边界） |
| [0107](ADR-0107-unified-ledger-package.md) | 统一账单导入导出包 `ledger-package-v1` 与转换 Skill 2.0.0 契约：单入口按类型分流、6 步校验与固定错误码、`kind="import"` 零 NULL 容错与 `export` 严格隔离、导出阻断、账户同事务与旧 API 保留、四重防改账与同步节奏 | 已批准 / 生效（owner 2026-12-27 批准公共边界与规划 v2 方向，含保留旧图片 API） |
| [0108](ADR-0108-rule-pack-v2-single-runtime-and-p1-package-guard.md) | App 停止 v1 规则运行时、顶层 `schema` 优先、全 App P1 包名护栏、100/512 上限与历史 v1 资产冻结隔离 | 已接受（owner 2026-12-29 确认规划 v16） |
| [0109](ADR-0109-pending-reimburse-suspended-balance.md) | 待报销支出彻底挂账（Q2 方案 B）：`detail_type=0 AND bx_state=1` 不扣余额/不进账本，确认报销或改回普通时同事务按 `recalc_sql` 重算；退款与待报销双向互斥；v1.91 存量经幂等 `reconcile_pending_reimburse_balances` 首开/恢复对账（不改期初、不升 schema）；「去记一笔」直达待报销入口（修订 ADR-0039 D3 余额条款） | 已接受（owner 拍板 Q2 方案 B；已实施） |
| [0110](ADR-0110-backup-streaming-limits-and-exclusions.md) | `.rstar` 备份流式写包（路径输入/64 KiB 缓冲/`manifest.json` 后置与按名定位）与扩限（20,000 图/20,200 条目/分域上限/压缩比防炸弹）、`configs` 凭据/隐私/运行态排除与恢复保留本机值、本地 `.rstar` 含成员头像而共享 `photos/` v1 不变、同秒文件名 `-N` 不覆盖 | 已批准 / 生效（owner 2027-01-01 拍板备份升级方案，本批实施） |
| [0111](ADR-0111-floating-panel-layout-and-ime.md) | 悬浮记账面板 3/5 整屏高度滚动布局、系统数字键盘与两按钮收口：整屏 60% 高度钳制与固定头尾滚动骨架、取消自绘键盘改系统数字键盘与固定 2 位小数、全 API `SOFT_INPUT_ADJUST_NOTHING` 单路 IME/insets、自动/快速统一「取消」「保存」两按钮（`saveDraftClose` 仅协议兼容）、5 档极矮降级（取代/修订 ADR-0094 决策 2、6） | 已接受（Accepted，owner 2027-01-01 已确认方向；第 0 批落盘，代码实施按第 1/2a/2b/3 批推进） |
| [0113](ADR-0113-notification-card-ocr-entry.md) | 常驻通知卡片新增独立「截图识别」按钮（复用磁贴 `AutoOcrTriggerActivity` 链路、与「+」同灰色系 32dp/28dp 可见块、不可用只置灰不绑定点击）、标题前状态圆点、三份卡片布局适配，以及前台服务存活期间约 60 秒同 id `notify` 刷新与平台实测限制（0112 为另一条线预留） | 已批准 / 生效（owner 已批准方案 A demo-02；2027-01-01 实施） |
| [0112](ADR-0112-rstar-v5-container-configs-and-selective-restore.md) | `.rstar` v5 分域容器、`configs` 三分类与选域恢复：单 ZIP 严格 JSON manifest、全 AES-256/全明文、分域路径与限额；Settings/Ledger/Excluded 唯一状态机、精确 14 个 `ui_report_*`、upsert 恢复；选域恢复与 journal v3 无换库规则日志、`external_sync` 配对共享 `photos/` + v1 manifest、冻结函数/DTO/枚举/错误码与五步交付 | 已接受 / 生效（B2 契约经两轮评审与 r4 双 APPROVE；第 ① 步 ADR 落盘，代码实施按五步交付） |
| [0114](ADR-0114-notice-gate-receive-transfer-in-exemption.md) | 通知闸门强收款定向豁免与官方规则 v5（4 App）收敛：保留 NOTIF_DENY_STATUS 全部 28 词（仅「转入」在命中新增 NOTIF_RECEIVE_STRONG 时定向豁免，其余 27 词任何情况绝不豁免；命中强收款词时同时豁免营销闸门）、Rust/Python 双端与 210 条模拟向量对齐、v2 规范 4 处与 FROZEN 5 项解冻刷新、官方源收敛为 4 App/15 场景/41 规则（实测 186,202 B）与微信 codes.max 3239 拆组、历史 golden 归档与双 ABI 重编 | 已批准（2027-01-01 owner 批准） |

## 新增 ADR 的最小格式

```md
# ADR-00xx：标题
- 状态：提议 / 生效 / 被取代
- 背景：为什么要做这个决定（问题、约束）
## 决策
## 影响（迁移、兼容、测试）
## 备选与否决理由
```
