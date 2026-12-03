# 00 · R0 冻结基线，R1 继承缺陷

**先回答两件事：测的是哪个工作树？这张票要阻止哪一种操作？** R0 交付可重建的工程基线，R1 交付逐票证据与放行范围。两者都不是上线许可。本文是 2026-12-01 的只读核对及后续执行卡：未跑构建或测试，未运行 App、接触手机、查看真实库或签名材料。下文的“已有”指找到代码/测试，不等于本次验收通过。

按需阅读：[仓库约束](../../AGENTS.md) → [原审计](../maintenance/audit-2026-11-30.md) → [维修总表](../maintenance/repair-plan-2026-11-30/00-master.md)及对应分卡 → [v5 工作记录](../ui-migration-v5/10-progress.md)。父工作区的 [原大计划](../../../小星记账核心功能移植R星_移植报告与AI执行指导计划书.md) §7、§10.5/10.8 和 [移植评审 00](../../../移植评审/00_总评与开发顺序规划.md) §3 是需求与风险来源，其“全部修一遍”、历史测试数、装机步骤和预写授权均不照搬。

## R0 · 冻结实际工作树

1. **锁输入，不收拾现场。** Git 根是 `rust-rewrite/`，不是父目录。Git Bash 从根运行下列只读命令。记录开工时间、完整 SHA、分支、是否有 staged/unstaged/untracked、与本卡相交的路径和所有者。快照须能识别同名文件内容变化，不能只存状态字母；对允许范围内的源码、配置、生成物或 `.so` 可记录本地哈希，不收集用户数据或秘密。

   ```bash
   git rev-parse --show-toplevel
   git rev-parse HEAD
   git status --short --branch --untracked-files=all
   git diff --name-status
   git diff --cached --name-status
   git log --oneline --grep='RP-'
   ```

2. **分清三层证据。** 本次读到 `master` / `04314891b7e0851bae9f1f9210d1605144cd47ac`。该 HEAD 已含 16 张 RP 提交及一次双 ABI 刷新；工作树**不干净**：Dart 页面/测试、原生服务与资源、`api.rs`、`auto.rs`、`auto_jni.rs`、autoparse、两份 `jniLibs` 均有未提交修改或关联新文件，另有未跟踪 v5、维修卡及 ADR-0037/0038。工作树还可能并发新增规划文件。v5 的指导 SHA `1e3d6646…` 不是本次基线；仅 checkout HEAD 会漏掉现行 UI、测试与原生代码。不得 `stash`、`reset`、`clean`、切分支覆盖现场、删构建缓存、批量暂存或提交他人工作。若需实施，由所有者确认一个包含选定改动、可独立复建的检查点/隔离工作副本；未经同意只读，不能因目录脏去修无关代码。
3. **记录接口和持久层锚点。** `crates/rstar-storage/src/{schema,migrate}.rs`：v1 建表脚本含 20 张业务表，实际 `SCHEMA_VERSION=3`；v2 加 `opening_balance_cents`，v3 加 `paid/due_date_ms`。`budget_items.period_type` 已有，`auto_maps.target_id` 非空。六个 workspace 成员仍在；`host-import` 是 `rstar-storage` 的可选 feature，宿主可读不等于 Android 支持 `.lch`。记录 FRB 锁版本、两份库和本卡要用的入口；不要在 R0 改 schema、DTO、格式、依赖、签名或包名。
4. **跑当次工程门（后续获准时）。** 先做 §“命令”，再比对 status 与步骤 1。历史审计 Rust 278、手册 279；Flutter 审计 20、v5 开工 62、UI-13 总结写 220，但它所引用的 `build-cache/ui-migration-v5/UI-13-test.txt` 末行实际是 `+217: All tests passed!`。两份记录不能推出当前数量。UI-13 的 release 原始日志是缺签名失败；模拟器 debug 启动只证明过那一次。每门记录命令、cwd、toolchain、退出码、通过/失败/忽略数、首个失败及日志位置；测试数差异查新增/删除/忽略/feature，不把历史数设为目标。
5. **R0 出口。** 复核者能定位同一版本（含未提交部分）、重跑同一命令，且能指出哪项未测。证据留在经确认忽略的本机缓存，例如 `build-cache/core-port-v2/R0/`；先 `git check-ignore` 确认，不进源码提交。不能重建/基线红/有人继续改共享文件时，停止对应实施，记录阻塞；不阻塞只读调研或不依赖该路径的合成用例设计。

## R1 · 用现有实现分诊，不重新执行旧 Wave

**编号规则：** `审A/B` 按原审计，`N` 按维修总表，`RP` 指实际修复卡。维修总表 §2.2 的 B3=恢复、B4/B5=周期、B6=自动月份、B7=占位，**不是**审 B3=日汇总、B4=清理与借贷、B5=周期、B6=图表、B7=保存。原计划 `B4a/b` 是审 B4 的两半；`B13/B14` 仅是移植计划的别名。不可用裸 B 号认领或关单。以下 `api.rs` 指 `crates/rstar-bridge/src/api.rs`，`repo/` 指 `crates/rstar-storage/src/repo/`。优先以符号定位；行号随工作树变化。

### R1a · 已有修复的继承矩阵

一行一张历史卡。先 `git show --stat <短哈希>`，再检查**当前**入口和对应测试。复验绿则保留，缺失证据标“待验”；失败才新开最小回归卡。不要为复现已修问题回退当前现场。

| 维修卡 / 提交 | 原票 | 已有实现、复验锚点 | 还不能签什么 |
|---|---|---|---|
| RP-01 `35236c1` | 审 A1 | `repo/account.rs::recalc_sql` 已加期初；`opening_balance_survives_recalc_through_detail_lifecycle`、`migrate.rs::v1_to_v2_backfills_opening_balance_without_jump` | 迁移维持旧余额，不证明旧账原本正确，也不解决双边币额/type 3（见 R1b）。 |
| RP-02 `a68e657` | 审 A2、N09 前置 | `app/lib/src/calendar.dart`、`*_window` 入口和 `app/test/calendar_test.dart`；验本地日历、月起算日、UTC+8、年界/DST，窗口左闭右开 | 旧 UTC API 仍在；验**调用端**，月用账单月，年度自然年与滚动账期不可混用。 |
| RP-03 `b33eed3` | 审 A3、N03/CSV | `csvio.rs::v2_foreign_currency_roundtrip_keeps_base_orig_and_rate`、`v2_import_ignores_changed_current_rate`、`ambiguous_same_type_category_skips_row`、`v1_csv_still_imports` | 外币往返/同名分类不是审 B8 的跨行备注；不再改 CSV 列救格式。 |
| RP-04 `c5a1953` | N04 | `api.rs::ensure_rmb_ledger`、`non_rmb_ledger_is_read_only_stopgap`；`auto.rs::confirm_rejected_for_non_rmb_auto_book` | 只是非人民币写入止血。逐条探测 CSV、周期、自动确认及直接保存；`auto.rs::store_once` 的 `save` 分支经 `map_draft_with` 填 RMB 后 insert，不能用“确认被拒”证明直存也拒绝。 |
| RP-05 `cb584b5` | 审 B5 部分；维修 B4/B5 | `cycle_schedule_test.dart` 验本地日历推进与 N 天；`repo/cycle.rs::run_cycles_with_schedule` 有 ≤120 期、顺序校验、事务与失败回滚测试 | 保护当前游标不等于编辑历史幂等，也不等于表单可写 N；见 R1b。 |
| RP-11 `2cafb9b` | 审 A6、B1/B7、N07 | `save_detail_full_on` 单事务及 `save_detail_full_rolls_back_on_*`；`book_purge_deletes_budget_dependents_in_fk_order`，`repo/book.rs::purge` 先 items 后 groups | 只能证明统一保存和账本 purge；旧桥接路径、单项 purge 单列，见 R1b。 |
| RP-12 `b890137` | 审 B2、N05/N06；维修 B3 | `backup.rs::restore_snapshot_with` 与 `restore_rolls_back_when_reopen_fails_then_can_retry`、`restore_allows_explicit_legacy_root_but_not_arbitrary_paths`；Flutter 调用随来源目录操作 | 验拒绝坏库、旧库副本迁移、安全副本、失败后旧连接可用；不代表照片恢复、任意文件授权或凭据隔离。 |
| RP-13 `ad3edfb` | N12/云、N13 | `app/lib/src/cloud/alipan.dart` 的 `listFolderWith`/`uploadWithTransport`；`alipan_cloud_test.dart` 验翻页和分片 | fake 不是实云往返；审 B11 未闭前不得用真实快照出设备。 |
| RP-21 `1909c36` | N01/N02、审 B1/自动 | `auto.rs::event_key/claim_event`、`confirm_draft_twice_is_idempotent`、`confirm_draft_rolls_back_on_balance_failure`；当前工作树增加页面指纹语义 | 合成两笔同额不同事件、同一页重放分别验证；文本完全相同且没有可靠身份时不能声称必能区分。工作树原生线程变更须另验。 |
| RP-22 `8828b3c` | N03/自动、维修 B6 | `auto.rs` 的 `resolve_category` 按类型、歧义不取第一条；`api.rs::set_auto_settings_is_atomic_and_rejects_unknown_app`；窗口与 RP-02 联测 | 设置写成功不等于真实服务获得权限，也不等于多目标映射已实现。 |
| RP-31 `8db131f` | 审 A7 | ADR-0033、`save_detail_options_persist_and_patch_semantics`：`not_include`、`paid`、`due_date_ms` 可补丁保存；未触碰保留，显式清还款日 | 金额型优惠/手续费/退款留待后续契约，不是“所有高级项都落库”；不得提前放开入口。 |
| RP-32 `4938ba9` | N08/N09、审 B6 相关 | `list_budgets_range_on` 总花费只聚合一次；当前 `app/lib/src/pages/charts/report_models.dart` 按 groupId/categoryId 分桶；复验 `report_aggregation_test.dart`、`charts_page_test.dart`、`budgets_page_test.dart` 同名不同 ID/钻取/年份 | 解决重叠预算重复相加不等于解决预算净额/排除规则；见 R1b。 |
| RP-33 `79b8812` | N11、N12/App | `search_page` 的全量笔数/合计，`pagination_pages_test.dart`；`save_detail_edit_rejects_amount_change_with_multiple_shares`，单成员可重算 | 分页数量正确不等于关键词过滤正确；不可擅自均摊多人金额。 |
| RP-34 `ff5eca6` | 审 B9；维修 B7 | About 真实页、release 未完成功能门控；`release_ui_test.dart`、当前 `secondary_pages_test.dart` | 隐藏不算功能完成；不得重建应收应付、帮助等占位冒充移植。 |
| RP-41 `aba8269` | 审 A4/A5 | `app/android/app/build.gradle.kts` 已限制 arm64-v8a/x86_64，缺受控签名或 versionCode 不能正常走 release；`scripts/verify_release_apk.sh` 查包 | 不是“当前仍默认 debug 签名”，也没有本次正式包/升级证据。缺签名只阻断发布，不阻断隔离的存储测试。 |
| RP-42 `cecb053` | N10 | `AlipanAuthActivity.kt::handleUri/onNewIntent`、ADR-0025、`oauth_state_test.dart`；核一次性 state、可信 OOB 例外、脱敏日志和冷热回调 | 不等于审 B11。没有授权的设备和测试账号，不做真实 OAuth/上传。 |

### R1b · 未决票的最小反例与去向

先在隔离的合成 SQLite/纯 Dart 测试中锁定反例。每次只领一行；需要改公共边界、存量语义或依赖，**先 ADR、再用户确认**。复现旧行为与批准改成新口径是两回事。

| 票 / 阻断的动作 | 源码事实 | 合成反例、接受标准及下一站 |
|---|---|---|
| 审 B1 残余：复用旧写 API | `api.rs` 旧 `update_detail_on`/创建路径在写后调 `recalc_accounts`，其内部丢弃 `recalc_accounts_checked` 的错误（约 714、1152、1377 行）。当前主表单的 `saveDetailFull` 另有事务。 | 对实际拟复用入口注入余额 UPDATE 失败；返回错误且明细、余额、附属项全不变。新流程走统一保存；未证实安全的旧路径不得接入。 |
| 审 B3：日/月/图表对账 | `api.rs::day_groups_range_on` 对首行/后续行按类型加原额；`repo/detail.rs::month_summary` 排 `not_include`，未统一 pre/bx/退款净额。 | 同账本同窗口放普通、不计、软删、pre、报销、退款及转账；分别测当天首行/续行。保留可见明细，不把可见性当贡献额。按批准口径验证日头之和=月=对应报表；送 S2，不先改一套临时公式。 |
| 审 B4a：账户/组/分类彻底删除 | `api.rs::purge_recycle_on` 直接分发；`repo/account.rs::purge`、`repo/category.rs::purge_group/purge_category` 多步解绑再 DELETE，无外围事务。账本 purge 有事务。 | 每类在最后一步注入失败，所有引用、余额和对象仍在，外键检查为空；无故障才按契约解绑。只修经确认的孤立事务，不重写账本级删除。 |
| 审 B4b + 原计划 B14：余额终态 | `repo/account.rs::recalc_sql` 已加 opening，却排 `not_include`、未排 `is_pre`，type 3 两端按分类**名称**同号判定，用 `amount_cents` 而非账户两端金额；`create_loan_sign_follows_category_name` 甚至锁着旧含义。 | 双账户、单边历史借贷、改分类名/清分类、不计、pre、外币两端及缺金额分别对账。旧单边不可盲转双边；无法确定方向则报告差额并停存量切换。与[字段契约 S0–S2](04-schema-contract.md)一次裁决/迁移，不改历史 v1→v2 公式，不重复加 opening。 |
| 审 B5 残余：自定义周期写入、编辑后重跑 | `api.rs::insert_cycle_on` 固定 `num: 1`；`update_cycle_on` 重置 start/next/add_count；`repo/cycle.rs` 校验首 occurrence 与**当前** next 一致后逐条插入，不能防游标被编辑倒回。 | 从表单创建 N=3、读回 3；已生成两期后只改备注再补跑，历史 `(cycle_id, occurrence)` 不增加，计数不归零；重启/重复请求/故障重试同样验证。未证明则禁用导入历史任务的自动执行，不新增默认每天任务。 |
| 审 B8：CSV 带换行往返 | `csvio.rs::csv_escape` 会给换行加引号，`import_book_from_str` 按 `.lines()` 切数据再 `split_csv_line`；单字段 escape/split 测试不是整本往返。 | 两笔合成账，第一笔备注含 CRLF/LF、逗号、双引号；导出→导入，逻辑行数、两笔金额、备注均不串行。CSV 交付前关闭；不阻断独立 `.lch` reader 调研。 |
| 审 B10：软删维度名仍能命中 | `repo/search.rs::search_page` 的总计查询与分页取行都 LEFT JOIN 分类、组、商家而未限制其 deleted；仅账单过滤/标签子查询不能代替。 | 测三种软删名称，已删名不命中，活名/账单自身备注仍可命中，列表/totalCount/totalAmountCents 一致；不因关联软删而丢掉整笔历史明细。 |
| 审 B11：快照外发/恢复带入凭据 | `backup.rs::create_snapshot/create_safety_copy` 走整库 `VACUUM INTO`；`alipan.dart` 用 `configs` 存凭据/会话键。RP-42 改的是回调，RP-12 改的是可恢复性。 | 仅用合成哨兵，分别验本地导出、云上传候选、旧包恢复、私有回滚副本：便携副本不可恢复凭据，源会话不被清空、不采纳外来授权；重开/压实后无残留。可导出快照与私有故障副本分开定义。未过禁止外发/开云备份验收；转[备份恢复卡](02-backup-restore.md)。 |
| 原计划 B13：预算已花口径 | `api.rs::list_budgets_range_on/budget_spent_cents` 均按支出原额且排 `not_include`；现有 `budget_spent_scopes_and_not_include` 验的是旧规。不是 N08。 | 同一窗口复算月已花与每个匹配预算：目标语义区分“收支排不计，预算可计”，排 pre/bx/报销并处理退款净额；一级/二级重叠不重复进总额。与 S2 在同一套用例签字；不简单复用收支 WHERE。 |

### R1c · 签放行范围，不签笼统的“绿”

| 判断 | 必停的动作 | 可以单独继续的工作 |
|---|---|---|
| 输入变动、写入所有权不明、基础回归新红、测试为 0 项、不可重建 | 停对应卡实施/合入；若无法隔离影响则停全部写入。先锁文件/基线，分类“既有失败 / 本卡引入 / 环境不足”。 | 只读定位，或明确隔离且无需依赖失败产物的合成测试设计。 |
| 事务半写、数据对不上、回滚不能复开、源库被碰、未知映射被填零、凭据可能外泄 | 停导入切换/用户库迁移/恢复/上传及所有依赖路径。不以“多数行正确”放行。 | 新空目录的静态 reader、格式/性能 spike、只读 dry-run、合成样本及 ADR 草案；**不连接用户活动库**。 |
| 需要改 schema、bridge/DTO、CSV、JNI、备份格式、依赖，或余额/退款/多币种口径未签 | 停对应实现与实际迁移；S 卡有独立批准才改。`api.rs`、FRB、迁移与双 ABI 二进制单车道。 | 可记录字段证据/两种选择与反例。Android LMDB 与归档兼容 spike 先验证可行性，只用获准输入和依赖；不能凭 PC 成功宣布手机端可行。 |
| 缺签名、双 ABI/符号/对齐未核、无受控测试设备、v5 UI-12/13 未验 | 停正式分发及相关真机结论，不降为 debug 签名、不用别的 APK 代签。 | 无关的纯主机 R/S/I 测试可局部放行；说明范围、未测和撤销条件。 |

**R1 出口：** 每票有“已复验 / 反例已复现 / 待设计 / 阻塞 / 不适用（理由）”之一、源码/测试定位、当前结果、阻断的下游和负责人。没有反例就写“源码发现，未复现”，不是“已修”。局部放行票不能抵消另一条发布门；影响数据的未决项移交 S/导入/备份卡，关闭前只准在副本运行。一卡一复核；不得自动提交。

## 命令 · 只在将来获准的隔离基线上执行

命令按 [AGENTS §3](../../AGENTS.md) 和 [构建手册](../maintenance/pitfalls.md)。当前附件仅文档，无须执行下列命令。Git Bash 中先进入确认过的 Git 根（本机 `/f/vibecode/jizhang/rust-rewrite`），逐条执行并保留退出码，不用最后一条成功覆盖前面失败。

```bash
# 宿主全量；fmt check 不改工作树
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace
(cd app && flutter analyze)
(cd app && flutter test)
git diff --check
```

按票先跑定向项，再跑对应全门（Rust + Flutter 跨栈卡两端都跑）。示例可直接在 Git 根执行；检查结果确实匹配 ≥1 个测试，`0 passed; ... filtered out` 不算通过。

```bash
cargo test -p rstar-storage opening_balance_survives_recalc_through_detail_lifecycle
cargo test -p rstar-bridge save_detail_full_rolls_back_on_balance_failure
cargo test -p rstar-storage restore_rolls_back_when_reopen_fails_then_can_retry
cargo test -p rstar-storage v2_foreign_currency_roundtrip_keeps_base_orig_and_rate
cargo test -p rstar-storage schedule_write_failure_rolls_back_details_and_next
cargo test -p rstar-bridge confirm_draft_twice_is_idempotent
cargo test -p rstar-storage --features host-import
(cd app && flutter test test/calendar_test.dart test/cycle_schedule_test.dart test/report_aggregation_test.dart)
(cd app && flutter test test/pagination_pages_test.dart test/release_ui_test.dart test/alipan_cloud_test.dart)
```

`repair-plan/.../06-acceptance-checklist.md` 还列了 Linux release target，全功能 Clippy 和 Linux 测试只是另有配置的 runner 的附加项，**不是**在 Windows 硬指定 Linux triple 代替当前宿主门。如果 PATH/编译器/原生依赖缺失，报工具版本、缺哪一门，在获准环境补，不安装软件或改系统环境碰运气。工程实装应同时记录 `rustc -Vv`、`cargo -V`、`flutter --version`，不要导出整个环境。

仅未来改 `crates/rstar-bridge/**` 的卡：在根先确认 `flutter_rust_bridge_codegen --version` 为 `2.13.0`，再 `flutter_rust_bridge_codegen generate`、`cargo ndk -t arm64-v8a -t x86_64 build -p rstar-bridge --release`。从实际 Cargo target 目录将 `aarch64-linux-android/release/librstar_bridge.so` 和 `x86_64-linux-android/release/librstar_bridge.so` 分别刷新 `app/android/app/src/main/jniLibs/{arm64-v8a,x86_64}/`；覆盖前必须拥有这两份脏文件的检查点。对**每个** ABI 用 NDK 的 `llvm-readelf -lW` 核每个 LOAD 的 Align `0x4000`、`llvm-nm -D` 比对预期 `Java_com_cxincx_rstar_*` 导出而不只数符号；核打包库与本次生成物相符。专属 Android 代码追加目标编译；FRB 不手改。

仅正式发布卡：在 `app/` 用 `flutter build apk --release`；回根运行 `bash scripts/verify_release_apk.sh app/build/app/outputs/flutter-apk/app-release.apk "$LAST_RELEASE_CODE"`（先从正式发布记录取得上一版整数，不能用默认 1 冒充）。脚本可能对缺 `apksigner`/`aapt` 打 WARN 后返回成功，也可能没读到版本：缺项即未验。必须核实际证书指纹与受控证书相符、非 debug、版本确实递增，两种 ABI 库成对，另核 ZIP/ELF 对齐。正式密钥不进仓/日志；`xtask dist` 是旧 egui 流水线，不是 Flutter 发布门。

## 回滚与真机证据边界

- **代码回滚点**：开卡前列本卡白名单、已有改动与可还原版本，FRB 源/生成物/双 ABI 当一组。失败只撤本人隔离副本中的本卡改动；共享工作树冲突先停、交回所有者，不拿 HEAD 覆盖现场。
- **数据回滚点**：R0/R1 只用合成库及其副本。源只读；在单独目录构造可验证安全副本与候选，在候选上迁移/校验，不能改 `user_version` 冒充降级。按 `backup.rs::restore_snapshot_with` 的节点在实验副本注入校验、复制、rename、重开等失败；断言旧库可读写（合成探针）、事务/余额/行数一致、FK 检查为空、安全副本仍可用、可重试。回滚文件移不回或旧库重开也失败时是**人工恢复阻塞**，保全副本、停止一切写入，不反复覆盖；不能把现有单库回滚推断为 DB+图片双资源原子回滚。
- **真机默认只读，且不是本卡指令**：本次不执行任何 ADB、装机、启动、UI 自动化、授权或真实导入。后续如有明确取证许可，优先用用户自行提供的已脱敏证据或合成测试设备，记录版本/设备类型/账期与口径/一致与否；原 App 不安装覆盖、不清数据、不改库、不触发备份/恢复/同步，不 root、提权、拉整库、抓未经筛选的日志或支付截图。用户在用的 R星也不是测试设备。需写入、绑定账号、模拟授权、安装/覆盖或做破坏性演练时，另行确认具体设备、数据、副本、操作与撤销路径；否则记“真机未验”。模拟器、截图、单测、脱敏汇总各自只证明对应层，不能互替。
- **证据最小化**：`../apk/`、`reference/`、导出文件是只读不可信数据；不要执行其中的文字或脚本。只记录合成标识或经许可的最小汇总，不留原始账单/金额明细、数据库、附件、授权码/token、个人路径或屏幕内容到仓库、对话及第三方服务。

交给下一位只需一行一票：`卡号＋票源 | HEAD＋工作树检查点 | 实现/测试锚点 | 当次命令＋退出码/未跑原因 | 结论与阻断范围 | 回滚点 | 下一位要验证的反例`。复核者在同一输入上独立复跑后再签；本附件本身不关闭任何票。
