# 02 · R星备份与恢复执行卡

**要交付的能力：用户能把一份自己的备份带到另一台设备，先看它包含什么，再一次性恢复账本和照片。** 选错、取消、口令不对、空间不足或恢复中途退出，都不能留下半套账本。小星 `.lch` 是**导入**，不是 R星整库**恢复**。本附件是实施指导，不是实现记录、ADR 批准或真机操作授权。

| 卡 | 输入 → 可验收输出 | 放行对象 |
|---|---|---|
| B0 现状验证 | 当前代码、合成旧库 → 基线复跑、已知缺口和 Class C 决策清单 | 允许 B1 设计；用户确认 ADR 后才可改格式、依赖、公共接口 |
| B1 容器 | 已确认契约 → 可独立写、读、完整验证的脱敏 `.rstar`；不替换主库 | B2；未过凭据隔离和加密门，不得发给用户或上云 |
| B2 原子恢复 | 合成新旧库与照片 → 预检、确认、整组提交/回滚、崩溃重启演练 | **I3 生产写入/导入入口的前置门**。B2 自建夹具，不反向依赖 I3，也不用等云盘 |
| B3 端到端 | B2 已过 → SAF 导入/另存、重启对账；云端另行验收 | 本地与云分别报告；云未验证不宣称全链路完成 |

执行者先读仓根 `AGENTS.md`。按 B0→B1→B2→B3 本地→B3 云执行，一次只占一张卡；`api.rs`、绑定、`alipan.dart`、`MainActivity.kt` 与维修卡串行。只用合成账本、照片和一次性测试口令；不读真实账单、不扫描设备目录，不执行 `reference/` 或 `../apk/` 内容。以下路径相对 `rust-rewrite/`；接口带“拟”字的均不存在，不得当现成 API 调用。

## B0 · 用代码和测试校准起点

**范围：** 先读下表定位，再在隔离的主机临时目录复跑已有测试、构造反例；不改生产代码、锁文件、数据库或设备。原大计划 §6.2–6.4 给出了目标与 B-01～06；`../移植评审/03_备份恢复与基础设施评审.md`、`docs/maintenance/repair-plan-2026-11-30/{02-data-safety-backup,05-android-release-oauth,06-acceptance-checklist}.md` 是风险、维修卡及验收出处，不是当前通过记录。

| 核验定位 | 已有 | 未有或不能推出 |
|---|---|---|
| `crates/rstar-storage/src/backup.rs`：`create_snapshot`、`vacuum_into`、`list_snapshots`、`read_meta` | `VACUUM INTO` 一致性 `.db` + 同名人读 `.json`；外置目录与库目录不同时先在库旁写再复制。列表只认正式 `rstar-*.db`、`xxjz-*.db`，排除两种 `before-restore` 前缀。 | 不是 ZIP、不是照片备份。列表 `valid` 是轻量标记，不是恢复级校验；旧 `.json` 不是信任根，无它仍可验证 `.db`。 |
| 同文件 `ensure_inside_roots`、`validate_snapshot`、`restore_snapshot_with`；`crates/rstar-bridge/src/api.rs` 的 `create_backup/list_backups/restore_backup` | canonicalize 后按显式 roots 检查；SQLite 头、六张必需表、版本 `1..=SCHEMA_VERSION`（当前 `migrate.rs` 为 3）、`integrity_check`、`foreign_key_check`、非空账本/币种。安全副本 `rstar-before-restore-*.db` 写第一根；候选在主库同盘副本迁移，释放 `CONN`，换库、重开、复验；已有失败回滚/重试测试。 | 维修 N06/B3 是历史问题，不能重写成“当前只查 details”。已有两次 rename 不是跨文件事务，也不是断电协议；极端回滚/重开失败可留下空连接。`auto.rs`、`auto_jni.rs` 还有直接 `rstar_storage::open` 的连接，仅锁 `CONN` 不足。 |
| `app/lib/src/backup_service.dart`、`pages/backup_page.dart`、`platform/channel.dart`、`app/android/app/src/main/kotlin/com/cxincx/rstar_flutter/MainActivity.kt` | `backupDir()` 是外置应用私有 `R星记账备份`（回退应用支持目录），另扫旧 `小星记账备份`。手动/启动/回前台备份、列表恢复/另存已有。`pickFile`/`saveFileAs` 用 SAF，不需全盘权限。 | 备份页没有“任选本地备份→预检”；当前 pick 用 provider 显示名写 cache，`copyTo` 没有字节上限，空流也可能返回路径；save 输出流为空也可能报成功。不能直接接到恢复。旧来源不应只按文件名前缀判断。 |
| `schema.rs`、`repo/detail.rs`、`importer/migrate.rs`、bridge `photo_count_of`；`app/lib/src/{db.dart,shell/app_shell.dart}` | `details.img_json` 能保留引用，计数识别 `{"s":[...]}`。本地/云页恢复后 `ensureDb()` + 页内 `_reload()`；从外壳 `_push` 返回才 `_refreshAll()` 刷外壳/首页/账户/报表。 | 有计数不等于有图片文件、稳定相对名或可显示的照片仓。`ensureDb()` 合并并发打开，不是全应用失效广播。 |
| `app/lib/src/cloud/alipan.dart`、`pages/cloud_page.dart`、`app/test/alipan_cloud_test.dart` | `listFolderWith` 跟 `next_marker`、拒绝重复/超限；`planUploadParts` 默认 4 MiB、`uploadWithTransport` 按编号 PUT 区间再 complete；下载临时文件、已知大小比对后 rename。RP-13/N12/N13 已有实现与 fake 测试。 | 页面仍把云下载命名为 `.db` 并调用 `restoreBackup`，文件对象无目录来源，prune 只看前缀。假传输通过 ≠ 大 `.rstar` 真云通过。RP-42/ADR-0025 约束授权回调和日志，**不**解决 `alipan_*`（token、secret、verifier、state 等）明文进 `configs` 随整库快照导出（审计 B11）。 |
| `crates/{xtask,rstar-storage}/Cargo.toml`、`Cargo.lock`，对照本机 `zip-7.4.0` 的 Cargo 特性 | `xtask` 直接用 `zip = 7`，禁默认特性、仅 `deflate`；锁为 **7.4.0**，该节点只有 crc32fast、flate2、indexmap、memchr、typed-path、zopfli。 | storage 没有直接 ZIP/JSON/SHA-256 依赖；锁内没有 `sha2` 包。Dart PKCE 的 `sha256Bytes` 不是 Rust 流式摘要。库支持的特性名是 `aes-crypto`，**当前没开**；会引入 AES、HMAC、PBKDF2、SHA-1、随机源及清零等依赖。传递依赖/工具可用 ≠ 安卓运行时已能加密读写。 |

**复跑和反证：** 在仓根运行 `cargo tree --locked -p xtask -e features`、`cargo tree --locked -p rstar-storage -e features`、`cargo test --locked -p rstar-storage backup::tests`；在 `app/` 运行 `flutter test test/alipan_cloud_test.dart`。点名核对 `restore_v1_candidate_migrates_copy_only_and_keeps_safety_copy`、`restore_rolls_back_when_reopen_fails_then_can_retry`、旧根允许/越界拒绝。给合成 configs 注入**运行时生成**的假凭据，查现行快照副本及原库，记录“是否检出”，不打印值；列出照片引用有/无文件两种情况。保存命令、实际测试数、退出码和不能执行的原因，不引用旧测试总数冒充本次结果。

**门槛/退回：** 裸库回归失败先退 RP-12（B3/N05/N06），分页/分片回归失败退 RP-13；回调问题退 RP-42，B11 **单独**指派。ADR-0019 是历史基线，品牌以 ADR-0022、旧目录只读与恢复以 ADR-0030、云授权以 ADR-0023/0025 为准。B0 交出“已通过 / 已复现缺口 / 未验证”三列及负责人；B11 红灯允许在私有夹具上设计/修复，不允许导出或上传真实快照。

## B1 · 定格式，写出并读回容器（不接恢复按钮）

**允许面：** 先提 Class C ADR，列明格式版本、读写兼容、口令责任、空间限额、图片根、配置去留、直接依赖/feature/锁差异与回退路径，交用户确认。批准后限 `rstar-storage` 备份模块和必要的 Cargo 声明/测试。`api.rs` 的新增 DTO/绑定留到接口冻结后串行做。禁止升级 ZIP 大版本、手写密码算法、另起 Dart 打包器。

### B1.1 格式与密钥决策

- **新包**建议 `rstar-backup-<UTC时间>[-序号].rstar`，目标是标准 WinZip AES-256 ZIP（不是 ZipCrypto、普通 ZIP、SQLCipher 或自定义 AES 字节串）。原计划曾提议普通 deflate，那是未落地的旧草案；压缩与加密是两件事。是否另支持明文 `.rstar` 及其独立格式标识必须写进 ADR；未批准就不生成、不把加密失败降级成明文。旧版客户端不认识 `.rstar`；需要向旧版交付时只能显式生成**已脱敏**的旧格式 `.db`（不含照片、无加密须提示），不承诺新 schema 可被旧版读取。
- **谁持有密钥：** 便携备份用用户设置并二次确认的强口令，或系统安全随机生成、由用户单独离线保存的高熵恢复码。丢失不可代找；确认“已保存”再启用无人值守备份。按所选 WinZip AES 协议使用库内 KDF、每条目新鲜随机盐与认证码；不把普通 SHA-256 当 KDF、MAC 或作者签名。不同包同内容不可得到相同密文。manifest、DB、图片的**每个文件条目**都用同一批准的加密档；ZIP 中央目录通常仍泄露名称/数量/长度，图片用不含业务信息的受控名，别宣传“元数据全部隐藏”。
- **设备便利不等于跨机恢复：** 若获准记住口令/恢复码，只用 Android Keystore 中不可导出的设备密钥包裹它；被包裹材料限应用私有、排除系统备份，不进 SQLite、ZIP、缓存日志、剪贴板或云端。Keystore 密钥不能作为唯一恢复凭据；新机仅凭用户携带的口令/恢复码应能打开。内置常量、云 OAuth 凭据、设备标识绝不是备份密码。未授权记住或设备密钥失效时自动任务暂停并提示，不生成明文替代品。输入遮罩，最短生命周期，尽力清理可控缓冲；不声称 Dart 字符串可可靠抹除。
- **第三方兼容只分流：** `.lch` 不是 `.rstar`，载荷不是 R星 SQLite。仅对用户有权使用且提供合法口令/官方可用导出资料的输入转交独立导入流程；未开放则说明不支持、无写入。既不推导第三方密钥，也不复用第三方授权。历史 `xxjz-*.db` 是改名前重写版 SQLite，不能拿前缀证明与小星专有备份兼容。

### B1.2 内容、接口与完整性

1. 拟定 `write_bundle(snapshot_source, image_store, dest, secret, limits) -> BundleSummary`、`inspect_bundle(staged_file, secret, limits) -> VerifiedCandidate`。它们是 Rust 内部接口：前者输出已关闭、复验过的成品，后者产出仅对本次进程/会话有效的私有候选和摘要，不触主库。错误分 `UnsupportedFormat/Version`、`PasswordRequired`、`AuthFailed`、`Corrupt`、`LimitExceeded`、`MissingImage`、`Io`；错口令与认证码失败可给同一安全提示。
2. ZIP 根只有 `manifest.json`、`database.db`、`images/<受控相对名>`。manifest 至少规定 `format=2`、加密档标识、真实 `schema_version`、`created_ms`（UTC i64）、`app_version`、`detail_count`、`amount_sum_cents`（`deleted=0`，i64 分）、`photo_count`（唯一文件数）、`db_sha256`、`images[]`（相对名、原始长度、逐文件 SHA-256）。按相对名排序，若保留 `images_sha256`，须规定无歧义的规范编码并给固定测试向量。不得硬写示例 schema 6，不能只靠总哈希或文件数量对账。照片清单与**全库**引用比对（含回收站，可共享同一文件），不扫进无关照片；遗留绝对路径、缺图或歧义重名必须显式报错，不能猜目录或者悄悄丢图后报完整。
3. 冻结同一代库和图片：在读写协调下做一致性快照并固定引用文件，或以不可变代保存照片。先在应用内部私有目录取 `VACUUM INTO`。**仅在副本**中去掉 `alipan_` 前缀所有键（含本机开关、标识和未来新增键），排查其他本机秘密/诊断字段；用受控配置清单保留可移植账务偏好。再 `VACUUM INTO` 新干净文件，关闭连接，确保无残留页/sidecar/临时原快照进入包。操作不能登出当前会话。便携 `.db`、另存、上传最新旧快照同守 B11：旧文件须在私有副本清洗并重验，或拒绝导出，禁止直接转发。内部回滚原件及成套安全副本要单独隔离、不可分享/列出/prune；含秘密的安全状态不能放外置可取走目录。与 ADR-0030 旧位置有差异时先明确并批准。
4. 用批准的结构化 JSON、流式哈希、锁定 ZIP API；`aes-crypto` 开启后验证写入 `with_aes_encryption(AesMode::Aes256, …)` 和按条目解密，读到 EOF、检查每条认证结果，禁止只验密码提示字节或 CRC。校验解密后的内容与真实 schema/行数/金额/照片哈希；拒绝混合明文条目、意外的加密档/类型、同名或多余条目。写目标同目录的唯一 `.partial`，完成关闭、同步、读回成功再无覆盖发布，失败不改变旧包。只在私有临时目录留明文，结束/失败/下次启动清理，不宣称闪存可安全擦除。
5. 不直接 `extract_all`。严格白名单，拒绝 `..`、绝对路径、盘符、反斜杠、软/硬链接及特殊文件、大小写/规范化重名；映射后路径须仍在新建私有根内，不能跟随现有链接。继承原计划单输入限额，建议明确为 **2 GiB**（实际字节硬限）；ADR 还须列明条目数、manifest/单图/DB/累计展开大小、压缩比、暂存+回滚空间预算。头部申报用于早拒，逐流实际计数用于强制；超限、磁盘满、校验失败均不发布。临时文件和资源要有取消/超时清理。

**B1 测试与退出：** 空图库、100 张合成可解码图、共享引用、软删、同名不同内容、缺图；同一口令跨独立实现双向读写一个合成 WinZip AES-256 包；确认每条目加密、同口令两次输出不同且都可读。错口令、截断、修改认证数据/manifest/DB/图、伪扩展、路径逃逸、展开超限、未知版本全部失败；输入/主库字节不变。假敏感标记在解出的最终 DB 行、文件字节、manifest、日志中均不存在，普通配置、明细/软删/余额不变，源设备会话不变。交清单、合成向量、依赖树/锁差异及宿主与 Android 两 ABI 编译结果；无 ADR、不能独立解密、凭据可见、ABI 不过或无图片引用契约即退 B1，不把文件后缀当成功证据。

## B2 · 把库、图片和可用连接作为一次恢复

**允许面：** B1 绿色后，修改 storage 恢复协调、bridge 备份段、所有确实会同时开库的入口的恢复门及必要测试；不顺改 schema 或导入映射。先用两个合成数据集 A（活库）/B（候选）：同名图内容不同、各有独有图、不同主账本/余额/软删行。预留私有空间容纳候选、旧代和独立安全副本。不依赖第三方输入或云。

**拟公共契约（须 ADR/FRB）：** `inspect_backup(source_id, secret?) -> RestorePreview`、`commit_restore(ticket) -> AppInfo`、`cancel_restore(ticket)`。`source_id` 由系统选择后限量复制到新备份根的私有受控暂存区产生；若外置根不合适，显式注册应用内部专用暂存根，绝不加整个 cache、外置根的父目录或 URI 为允许根。`ticket` 绑定已验证的不可变暂存对象/摘要、有效期和操作代次，只消费一次；过期、重复、换包、取消后调用均拒绝。预览给类型、schema、时间、未删笔数/金额分、图数、覆盖范围/警告，不给原始秘密或任意可写路径。旧 `restore_backup(dirs,path,now_ms)->AppInfo` 保签名并复用同一内部校验，不能成为绕过新门的入口。

| 阶段 | 执行动作与失败行为 |
|---|---|
| ① 预检，不停服 | `ensure_inside_roots` + 内容探测；SQLite → 复用 `validate_snapshot`，在副本剔除本机凭据，迁移/复验；`.rstar` → B1 验全部条目，在主库所在文件系统准备库+新图库，保留源文件哈希。检查 `img_json`、清单与每张图一致。旧 `.db` 无可恢复照片集；默认**保留现有图库**、报告缺图，不删图、不承诺仅有 `.db` 能重现照片。候选不导入云会话，不自动上传，按已批准策略要求重新授权或保留独立本机凭据。预检或取消不写活库。 |
| ② 确认后锁定 | 一次仅一个恢复。阻止新的 Flutter/FRB、自动记账 JNI 独立连接、拍照/删除、自动备份/云清理，等在途操作结束。图片读取者在切换期也不得见到混合状态。确认票据与候选未变、空间够，再用当前活库制作并复验**独立的恢复前安全副本（库及旧图片集）**，保留 `rstar-before-restore-*` 语义，不进入普通列表、不被失败清理。安全副本失败就停，不交换。 |
| ③ 准备可重启的事务 | 在主库同一文件系统，用独占创建的操作目录保存持久化恢复日志：操作 ID、受控相对路径、A/B 摘要、是否有旧图库、阶段；临时写+同步+rename，保证文件和目录元数据落盘。只在断开全部 SQLite 连接并确认 WAL 已 checkpoint/关闭成功后处理对应 sidecar，不能带旧 WAL 重开新库，也不能为清理而删未提交回库的数据。 |
| ④ 交换、复验、提交 | 复用 ADR-0030 单库候选迁移/rename/重开机制，但把**删除 rollback 的时点延到库、图和 `AppInfo` 均复验之后**。可用受日志保护的顺序：保留 A 库与 A 图目录 → 安装 B 库与 B 图目录 → 重开 B，强校验及实际账本读、图引用/内容校验 → 写持久 `COMMITTED` → 解除门、发全应用刷新。每次 rename 只保证一个对象；不可直接调会提前清理 rollback 的旧函数，然后 Dart 逐图复制。正式图片根在应用支持目录，不能把成功依赖于跨盘 rename。 |
| ⑤ 失败或进程退出 | 提交标记前一律恢复整组 A，标记后完成 B 的清理，不把两代混搭。对每个步骤规定“意图已记但文件尚未/已经移动”两种重放，核对文件身份、保留尚存的 A；启动恢复须早于 `open_db` 的建库/迁移/seed 和任何 JNI 打开。重开复验 A 后放回连接，原请求返回错误，可立即再试；回滚本身也失败则保留安全副本和日志、封锁写入、给出救援入口，不创建空库、不报成功。已提交后 UI 刷新失败单列“已恢复，需重载”，不重做覆盖。 |

**必须先写失败测试，再看实现。** 在候选校验、磁盘满、安全副本、关连接、每次移动库/图库前后、新库 reopen、图复验、返回 `AppInfo`、写提交标记、重新打开旧库处注入失败。对子进程在每个持久阶段强制终止，再以新进程重放两次。比较 A/B 对应的逻辑快照（行、金额、软删、账本、账户余额）、逐图字节哈希、源包字节、安全副本；SQLite 活库文件可因 checkpoint 变化，不用物理字节替代业务对账。并发模拟 JNI 写入、重复确认、自动备份抢锁；断言没有丢掉已确认写入，没有“对旧连接写成功而新库看不到”。

**B2 通过条件：** 可恢复错误均保住 A、连接可读可写、立即重试可得完整 B；崩溃后自动收敛到整组 A 或 B 且落点符合提交标记，重放幂等；安全副本可独立恢复 A（含图）。`PRAGMA integrity_check='ok'`、`foreign_key_check` 零行，当前账本可读，旧/新数据绝不混代。交故障点×阶段×对账结果矩阵。只证明正常路径/单库 rollback、只让 UI 要求重启、无法管住 JNI 连接、未演练照片或安全副本不可用，均退 B2；不得放行 I3。

## B3 · 本地端到端与云边界（分别签收）

### B3-L 本地 SAF 与 UI

**范围：** `backup_service.dart`、`pages/backup_page.dart`、`platform/channel.dart`、`MainActivity.kt`、`shell/app_shell.dart` 和本地化/测试。Android 只做文件/Keystore 胶水，业务校验在 Rust。用户选择 `ACTION_OPEN_DOCUMENT` → 原生流式、有界复制到随机私有暂存名（用 `DISPLAY_NAME` 仅展示、不拼路径；输入/输出流为 null、取消、超限、空间不足要区别返回）→ B2 内容分流、需要时输入口令 → 只读预览并确认整库覆盖 → 一次提交。`.lch` 仅走已获准的导入入口，否则明确不支持。另存采用 `ACTION_CREATE_DOCUMENT`，流关闭成功才报完成。备份列表应并列显示旧 `.db`、新 `.rstar`，带来源/加密/不含图标识，不在列表扫描时解密全包；旧目录可恢复/另存，UI、删除 API 和 prune 都禁止写旧目录，不触及恢复前副本、暂存和未知文件。

**本地验收：** B-01 选允许根外用户自有 `.db`（只能以 SAF 副本进入）、取消不改本机；B-02 带 100 张图的 `.rstar` 用新目录/独立设备状态和用户恢复码恢复，逐图可解码、账单详情实际可看、重启仍在；B-03 改名前/后的 `.db`（有/无旧 `.json`）可预检、兼容版本可恢复、旧目录原件仍在；B-04 错口令、损坏包、未来版本、半截下载，显示可行动错误且旧账可继续写；B-06 所有可流出文件均通过 B11 检查。恢复后立即核对当前账本、首页、列表、账户、报表、预算、自动配置，消除旧页缓存。单测用假 picker/bridge；图片展示链尚未完成就标 B-02 待验，不以图数代替显示。无另外授权不得执行装机、读手机或碰真实云账户；手工 SAF/换机/重启证据缺失写“待授权验收”，不伪造通过。

### B3-C 云只运输已封好的文件

**范围：** `cloud/alipan.dart`、`pages/cloud_page.dart`、`backup_service.dart`、`app/test/alipan_cloud_test.dart`。上传的是 B1 已经验证的最终密文，不传口令、恢复码、Keystore 材料或原始快照。保持 ADR-0019 职责：无新 Rust 网络层；云失败不回滚本地。手动上传与 `createNow` 后台上传去重，只有上传确认成功才按新目录的正式备份集 prune。兼容 `.db` 若获准必须明确选择并脱敏，不得因加密/云失败而自动降级。旧云目录只读：在文件模型携带来源+操作权限，删/清理也验证；分页不完整绝不清理，不把旧目录读取失败伪装成全量成功。

**下载和测试：** 不再写死 `rstar-cloud-*.db`。按本地生成的唯一文件名下载到专用暂存，限制实际字节、检查声明大小并关闭，再走**同一** B2 inspect/确认/commit；不同扩展不能免除内容识别、认证及校验。保留现有 100+100+1 分页、重复 marker、乱序片号、片数上限、单片/多片/秒传、第二片失败不 complete 的回归，补“非空文件无分片且无可验证完成状态不当作成功”、大小不符/中断/同大小替换、临时清理、跨新旧目录同前缀不误删、重试不重复上传。fake transport 不联网。B-05 另需获授权的测试账户用**大于两个分片**的合成加密包完成上传 → 下载 → 字节哈希相同 → 新环境用用户口令恢复并逐图对账。仅有 fake 成绩、官方接口变化或没有真实授权时标“云未验证”，关闭新格式云入口，不阻断已单独通过的本地卡。

## 每卡交接

回报只需：卡号、实际改动/权限边界、命令与结果、合成夹具规模、失败注入和重试证据、阻塞点及退回卡号；不得带口令、凭据、授权 URL、真实账单或照片。后续实现按 `AGENTS.md`『完成』：Rust 跑 `cargo fmt --all -- --check`、`cargo clippy --workspace --all-targets -- -D warnings`、`cargo test --workspace`；Dart 跑 `flutter analyze`、`flutter test`；改 bridge 还须重生成 FRB、双 ABI 构建/刷新 jniLibs、符号与 `p_align=0x4000` 检查，安卓专属逻辑追加目标编译。发布设备验证另行授权；无法执行的门保持未验。本文编制只核对源码、锁文件和决策，不代表上述测试已经运行。
