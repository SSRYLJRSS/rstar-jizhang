# 小星源数据导入执行卡：I0 → I1 → I2 → I3

**首发交付口径：把受支持的完整源库转换到新建的 R 星候选库；目标为空，或用户明确同意以候选库替换整个目标。** 预检必须列出全部来源账本；“选账本”指选择成功后打开哪本，不是过滤掉其他账本，也不是选一个现有账本混入数据。本附件不授权设备取数、整库覆盖、新依赖、schema 或公共 API 变更。以下测试均为**实施时应取得的结果**，不是本次编写时已经跑过的结果。

|派工顺序|只交付什么|不能越过的门|
|---|---|---|
|I0 取证|可合法读取的输入清单、格式/版本探针、匿名计数、合成输入与预期、双 ABI 可行性结论|不能取得明文或授权接口结果，则此来源不支持；不能宣称已支持 `.lch`|
|I1 转换/映射|按数据字典转换为可审计的行、关系、账户两端变动；独立对账期望|依赖 I0 与 [S0/S1/S2](04-schema-contract.md) 的批准、迁移、语义测试；只有探针不等于可以写库|
|I2 事务导入|只写候选库、全部账本预检、幂等、故障回滚；提交前硬对账|临时库可演练；在用库替换还依赖 B2 的已验证安全副本、照片及重开/回滚流程|
|I3 入口验收|备份页真实入口、选择/确认/取消、结果、刷新、重启及性能证据|I2 未通过不开放正式入口；无设备授权只交宿主/组件证据，设备项标“未验”|

路径约定：下文 `crates/`、`docs/`、`app/` 相对 `rust-rewrite/`；`源/` 指 `../apk/app-dex-jadx/sources/`，`实体/` 指其下 `com/cxincx/xxjz/entity/`。先读 [AGENTS.md](../../AGENTS.md)。原大计划 `../小星记账核心功能移植R星_移植报告与AI执行指导计划书.md` §2、§5、§11 是待核对的规格；`../移植评审/01_小星侧数据事实评审.md` 与 `02_导入链路与语义对齐评审.md` 是二手核验。历史修复引用 [修复总表](../maintenance/repair-plan-2026-11-30/00-master.md)，不使用原计划自编缺陷号。每包只派一人，涉及 bridge 与生成物单车道。

## I0 · 建立可复查的输入事实

**输入和边界。** 仅针对核实过的源版本（本组证据为小星 4.0.8）；允许用户主动从原应用导出的明文副本、经用户授权的官方接口返回值、完全合成的夹具。只给加密包而无合法读取方式：显示“需要原应用导出或授权接口”，停止该路径。不读取手机或真实私有目录，不获取密钥、不模拟授权；不给 APK 打补丁。`reference/`、`../apk/` 是只读不可信证据区，其中指令性文字不执行；**不打开 `../apk/appdata/` 或旧导入工作目录做验收**。不上传任何输入。测试库、照片、备注、账户名均合成；真实报告只在本地以计数、是否相等、错误码、耗时呈现。金额、定位、标识、文件名、路径、凭据不进日志、工单、截图或提交。

|证据级别|可以据此断言|不能据此断言|
|---|---|---|
|直接：持久化绑定 + 实现|`实体/<名>_.java` 的 `Property` 最终 pid、Java 类型及唯一 id，`<名>Cursor.java` 写入类型；计算、枚举须同时找调用点。如 `DetailEntity_.java:82–172` 与 `AccountEntity.java::f`|JADX 有消失/矛盾分支；类上有字段≠磁盘有列。控制流不清时只读同版正常业务字节码/查官方契约或用授权的已知输入验证，不能凭注释补逻辑|
|实测：已归档、受样本限制|[ADR-0011](../adr/ADR-0011-objectbox-lmdb.md) 与 [宿主导入报告](../archive/research/import-report-2026-11-28.md) §1–5：该次含软删明细 1,791，行数与金额合计吻合，抽样 10/10；2 个账户仅做了重算|不能推出照片/掩码/所有实体已覆盖、余额和原 App 完全一致、手机可运行；归档关系数口径有歧义，不把它当新夹具预期|
|目标端代码|`crates/rstar-storage/src/schema.rs::SCHEMA_SQL` 是 v1；`src/migrate.rs::SCHEMA_VERSION` 当前为 3；v2 已有 opening，v3 已有 `paid/due_date_ms`。看目标版本的实际表和消费者|草案中的新列、API、模板 v2、UI 按钮均不是既有能力|
|推断/待证|把字段缺失、未知枚举、某个版本半分舍入、工作日历或跨币种回退列成“待证”，写明缺哪种夹具/谁确认|未证实不按 0、当前日期、当前汇率或“最像”的分类猜；影响金额/归属时阻断发布，不转成普通提示|

**探针步骤（不动 schema、主库）。**

1. 记录来源方式、支持的版本/模型、是否获准读图、输入大小上限；复制到每次新建的私有临时目录，只对副本开 reader。源文件前后摘要一致。`g4/c.java::g` 与 `h4/b.java` 只证明 `.lch` 是加密 ZIP、该版通常含一个 `v…_db2` 库条目；文件名/扩展名不是版本或真实性验证。账单图片另存，`源/t0/b.java::j,k`、`源/com/cxincx/xxjz/detail/vm/DetailPhotoModel.java`；`../apk/patch-src/res/values/strings.xml` 的 `setting_export_tip` 证明 Excel 六表文案，不是完整备份格式。若用户只给 Excel/CSV，应提示其不含完整关系、照片、配置；不走整库替换。
2. 旧 LMDB reader（`crates/rstar-storage/src/importer/lmdb_reader.rs`，已按 ADR-0088 移除） `open_env/open_default_db/read_all` + 旧 FlatBuffers reader（`crates/rstar-storage/src/importer/flatbuf_decode.rs`，已按 ADR-0088 移除） `FbTable` 才是现状。默认无名 DBI，不是 `importer/mod.rs` 旧注释的“每实体一个 DBI”。数据 key `0x18`，8/12 字节，实体号后为大端对象 id；关系 `0x08`、正向 dir=0，反向 dir=2 仅计数；`0x20` 为索引，不变成账目。value 小端、slot=pid−1，按准确宽度读 int/long/float/double/bool/string；不要照抄旧 `import_details` 对 int 使用 `get_i64` 的读法。`docs/research/objectbox-schema.json` 为 46 项索引而非类型字典（45 个 `*Entity` 加 `DetailRestartConfig`）。四个缺失的 type 名见 ADR-0011 §5：Account pid3、Budget pid5、Cycle pid5、BudgetItem pid26。判模式不靠单个实体是否有数据。
3. 用合成的缺省槽、显式 0、相邻非零 int、64 位 id、正反向关系、损坏/截断表与未知版本做探针。区分“未写槽（该版序列化可能省默认零）”“该源版本无此字段”“明确写零”“值非法”；依据版别默认值解读。无法区分的情况不得为了算平而当缺失。越界、非法编码、对象 id 超目标范围、重复同 id 异内容返回结构化错误，不崩溃、不读全表后才检查体积。
4. **Android 预演（历史记录；`host-import`/`heed`/`xtask::cmd_import` 已按 ADR-0088 移除）**：[storage Cargo.toml](../../crates/rstar-storage/Cargo.toml) `host-import = [dep:heed]`；只有 [xtask](../../crates/xtask/Cargo.toml) 开启，`crates/xtask/src/main.rs::cmd_import` 是宿主 CLI，**APK 现在没有此链路**。在批准的隔离构建范围内，分别检验 `aarch64-linux-android` / `armv7-linux-androideabi` 编译与打包，校验定长值、`usize`/映射上限（`open_env` 的宿主 8 GiB 不适用于 32 位）、只读事务和临时磁盘上限。编译成功不是端上解析成功。AES 兼容性只可用自制测试容器验证官方授权接口或由该接口返回明文；现有 xtask `zip` 仅 deflate，不将其当手机解密能力。没有接口/未批准依赖/任一 ABI 不通则该入口不放行；可独立评估“宿主转换明文 → R 星验证产物”路径，不伪称手机直读 `.lch`。
5. 交付每类输入的版本、实体及关系计数、关键字段是否存在、证据路径、已知缺口和 Go/No-Go；选级别，不拷数据。格式探针/合成测试可在审批前演练；写公共边界必须按 S0。I0 的门是“能合法读什么，以及不能读什么”，不是“拿到一个后缀正确的文件”。

## I1 · 从对象转换为行和关系

**改动面（实施时）：** 从 `crates/rstar-storage/src/importer/{lmdb_reader,flatbuf_decode,migrate}.rs` 出发；映射消费 S1/S2 的领域契约，不能在 Flutter/JNI 重写算法。以下“扩展”指 **S0 批准并且 S1 已提供的落点**；若暂不支持，非财务的字段按类计数告知；影响金额、归属、关系或未来扣款的，不能静默删掉然后称“完整”。转换批次持有 `(实体种类, 源 id) → 目标 id` 字典；空候选可原样保留 id，禁止按跨表同号、显示名或数组下标关联。

### I1.1 · 实体覆盖台账

|源实体（`Entity` 后缀在同组名中可省略）|目标及具体处理|
|---|---|
|AccountBook、Currency|`books` 保留 id/name/icon/currency、`monthStart→month_start`、主题/次序/隐藏/软删；默认收支分类、`chartBooks/dataConfig` 若支持须重映引用。`disable/detailCount` 为派生；`AccountBookEntity_.java`、Cursor 证实 `useCount` **持久化**，可报告放弃。`currencies` 保留各币种及使用/自定/删除标记，锚点 0=CNY（不代表所有 FK 的 0 都有效）；有效 rate 定点 ×1000。非人民币账本按 [ADR-0031](../adr/ADR-0031-non-rmb-ledger-gate.md) 只读/阻断不支持路径，不能换符号或把金额改成人民币冒充完整。|
|Type、ItemType|`type_groups` → `categories`：账本、业务类型、名称、图标、排序/常用序、使用计数、软删；`ItemType.typeId` 以绑定关系为准。tint 为整数，保留其颜色/资源语义，不能读为字符串；同名不同 id 不合并。|
|Account、AccountGroup|`accounts`：bookId/共享 books 列表、type、币种、名称、图标、`iconRes` 整数资源号→十进制文本、额度→分；账单/还款日与模式、`isInclude→include_in_net`、隐藏/删除状态、卡信息、过期日、最近使用、备注、排序。共享额度/提醒/净资产/排行等开关依契约落点。`AccountGroup` 是**自定义账户类型**（`AccountEntity::r` 在 type 不在 0..7 时按 id 查），不是账户分组。`balance/balanceCurrency/maxLimit` 不从库读，maxLimit 无实值即 NULL；新导入期初为 0。|
|AccountBalanceEdit、AccountBalanceNotify、CreditManageFee|扩展：对账状态、阈值、年费条件分别关联账户；`AccountBalanceEditEntity.java` **只有 id/isCheck，没有金额快照**。Notify 的 amount→分及 `isGreater`；Fee 的 `type=0` 次数、`1` 金额（分）、`2` 月份，非金额不乘 100。不得触发提醒或扣费。|
|Member、TagGroup/Tag、ShopGroup/Shop|`members`、`tag_groups/tags`、`shop_groups/shops`：先组后项、账本归属、名称、图标/排序/默认项/软删、标签颜色/标记等按有无落点处理；成员的临时份额写明细关系，不写成员余额。商家没有源地址；位置来自 Location。|
|Detail、DetailLink、Location|`details` 与关联组、位置快照，字段见下表；地点 `id/address/addressDetail/latitude/longitude` 走 pid51，不能按商家名拼。`DetailLink` 的 id/name 及各明细 pid50 重建整组；组名是显示语义，不决定金额。|
|Cycle、Template|`cycles` 见 I1.3；`templates` 用持久化列（账本、类型、分类、双账户、原币、金额、备注、顺序等）与成员/标签关系构造受版本控制的 `detail_json`，不是从源读同名快照。模板不是明细，导入不生账、不扣款。|
|BudgetGroup、Budget、BudgetItem|`budget_groups`、`budgets`、`budget_items`：旧 Budget 的 date `yyyy-MM`、type=总/一级/二级、限额、分类和本；新范围预算的种类、目标金额、所属组、起止、重复/开始结转时间、结转额、转移额/有效时间、显示/排序/隐藏分开映射。`BudgetItem.type→period_type` 列已存在；实际源可用周期查版本，不套 Cycle.type；`speeding/todaySpeeding` 不当持久化已花。不把同一目标的总预算和子项重复相加。|
|AutoAccountMap、AutoTypeMap、AutoShopMap、AutoBookMap、AutoTagMap、AutoMemberMap、AutoRemarkMap|`auto_maps`：旧 reader 只导前四类；后两种多目标保留全部 id，remark 为文本。当前 `target_id NOT NULL`，唯一键 `(map_kind,app_package,text)`；新旧映射冲突、多本相同文本、无数值目标必须按已批准分支保留或报告，不以 0 伪造对象/覆盖规则。|
|ItemTypeAccountMap、ItemTypeMemberMap、ItemTypeShopMap|分类上次使用的对象/成员集合；仅推荐项，不参与历史账户腿。无落点可按映射种类延后并计数。|
|SearchHistory、CommonFilter、CommonRemark、ChartSummary|支持时分别保留 bookId/text/filter/order、bookId/text/序列化筛选/order、remark/books/order、bookId/key/time/value；手写报表小结不当数值汇总重算；无批准落点报告“未迁移”，不承诺可搜索。|
|ImportBill、ImportTypeMap、AutoDraft|历史导入记录/分类对应按类型、账本、来源和实际持久字段转；不伪造原始导入时间/数量；本次导入幂等凭证不得用旧历史记录代替。草稿绝不转成正式明细，舍弃需报数。|
|Config、AppConfig、DetailRestartConfig；Sms、Praise、Hook、DbFix|配置区分全局/每本，白名单导入已确认的账务选项；显式选择的活动本优先。历史设置、未知键、身份/设备/授权信息不盲拷。后四类不属账务，不复制内容，按类计数。|

对照旧宿主映射器（`crates/rstar-storage/src/importer/migrate.rs`，已按 ADR-0088 移除）的 `run`、`defer_rest`、`import_relations`：现有实现也导 `budget_groups` 和 `AppConfigEntity`；24 类列为 deferred，包含 `DetailLink/Location`；成员关系写 `0,0`。每种实体必须有 `源总数/导入/明确跳过/拒绝`，区分源没有该实体与 reader 不支持它。对未知实体编号另报数，不能靠 `ENTITY_NAMES` 字母排序推 entity id。

### I1.2 · 明细字段字典（pid 指 4.0.8 持久化属性）

|源字段和 pid|目标语义、校验|
|---|---|
|id 1、time 2、detailType 13、from 22、lastUpdateTime 52、isDelete 16|`details.id/time_ms/detail_type/from_src/last_update_ms/deleted`；时间是 UTC 毫秒，不再 ×1000；本地日/账月在查询窗口转换。类型 0 支出/1 收入/2 转账/3 借贷/4 系统；保留来源码，不把所有源都改成“导入”。保留软删行但不计有效统计。|
|accountBookId 12、typeId 14、itemTypeId 15、accountId 11、account2Id 17|`book_id/group_id/category_id/account_id/target_account_id` 分别映射，本/组/分类一致、两端账户存在并允许该账本（含共享）。无归属、金额腿悬空要阻断；原生允许的空腿与 FK 断裂要区分。不得沿用 `fix_book→MIN(id)` 把别本明细写到第一本。|
|amount 4、currency 5、currencyAmount 33、currencyRate 44、baseCurrency 45、baseCurrencyAmount 46|分清基准、交易原币和显示币。保存 `amount_cents/currency_id/currency_amount_cents/currency_rate_x1000` 与批准的基准追溯信息；不按今天的汇率重建历史。首转 `round_half_away(x×100)`，汇率 ×1000，先验有限、范围与舍入，和计数使用有溢出检测的整数。负哨兵另解；普通无效汇率、未知基准或交叉汇率证据不足阻断。|
|accountAmount 48、accountAmount2 49|保存**两端账户各自币种**的金额（扩展）。没有第二端则无第二条变动，不用 0 伪造对方。有明确 0 保留；缺失并能证明同币/同值，才回退 `amount_cents` 并计数。有汇率快照与批准规则才可回算跨币；不清楚就停。|
|refundAmount 25、refundCurrencyAmount 34、refundAccountId 26、cycleId 24|父退款基准/原币分开；`DetailEntity::v()` 判断 `-100` 标志，0 或标志均不作账户 FK。实际入账账户是退款**子单**的 `accountId`。按 `from=5` 辨认父明细 id；普通周期的 `cycleId` 指周期，禁止一律连 cycles。退款列表由子单重建；同一父子必须同本。|
|bx 23、bxAmount 41、bxCurrencyAmount 40、isReimbursement 6、isPre 32、isNotInclude 35|`bx_state` 与基准/原币报销额分别转；`is_reimburse` 是预算排除标志，不等于 bx 状态。pre 待收付、not_include 不计普通收支是独立位；`paid/due_date_ms` 是目标 v3 字段，不能从 pre 倒推出 paid。|
|borrowDate 47、installment 31、preferentialAmount 36|借贷日期按毫秒保存；关联提醒前以明确语义映射，禁止导入时触发。期数原样，不把分期变成多笔新支出；优惠额（分）供显示/规则使用，不再从已净额化的支出扣一次。|
|shopId 37、shopName 38、remark 7、linkId 50、locationId 51|商家 FK 可空；`shop_name` 是**已持久化**名称，关联缺时可保留快照并计数；保留换行/Unicode；关联与位置按实体映射。显示缓存 19/20/21/29/42 不用于推断归属或余额。|
|img 27、memberAmount 43、ToMany|`img_json` 解析 `{"s":[...]}`，只接授权附件；`member_amount_json` 解析 `{"data":[{"memberId":…, "amount":…, "custom":…}]}`。关系 rel1 成员、rel5 标签，rel10/11 模板、rel13/14 自动标签/成员；取正向、按两端 id 去重。`multiAccounts/photo/balanceAmount` 为派生不读。|

**两套负标记不可混用。** 先以类型/来源/父子关系判定允许带符号的系统行（含余额调整 `from=7`、收入退款负子单）；例如系统调整 **−2.00 元→−200 分**，不能只看到 `amount == -2` 当成借贷掩码。对有掩码语境且量纲一致的旧行，`detail_amount_cents` 的候选顺序为 `amount=-1 → accountAmount 或 accountAmount2`、`-2 → accountAmount 或 currencyAmount`、`-3 → bxAmount`、`-4 → refundAmount`。候选不同币种不能直接充当基准，未知负值不得按旧兜底猜；有歧义、无候选、非有限或溢出是阻断项。另一个字段 **currencyRate=-1/-2/-4** 分别标手续费/利息/退款差额：保留角色并禁止当汇率乘金额。没有一个标志可单独证明父子关系。

**关系与附件。** `源/c3/m.java::j,k`（退款与组合）、`源/c3/i.java::run`（费用/利息）表明：退款主子 `detailType=4,from=5,cycleId=父id` 计账户；支出退款子单为正，收入退款为负。`rate=-4` 的差额是另一条反向普通收支，**不是**再退一次本金。父退款总额与主子按同币/符号归一后不符要报错，不能自动改父单掩盖差异。转账/借贷父净额 + 普通费用/利息子单按 link 分组，父费用/利息置 0；组合支付/收款/转出/还款以每条真实明细计一次，组头本身不记一笔。组名不是主键。可选图片仅在用户授权目录中按安全 basename 关联；同名不同内容不能按大小去重，歧义报告或让用户选择。复制到隔离图片目录，验证实际类型、数目/字节上限、拒绝穿越、绝对目标和软链；重写相对标识，不跟随源路径或外链。未授权/找不到图片计缺失；只有**已知缺图并确认**可继续，不能留下一个指向临时目录的“成功”引用。

### I1.3 · 周期、预算与成员：不仅是复制 JSON

- `实体/CycleEntity.java`：`type` 频率 0天/1周/2月/3季/4年/5自定义/6工作日/7法定工作日；`cycleType` 种类 0普通/1消费分期/2账单分期/3亲情卡。`num/startTime/endTime/nextCreateTime/endMode/executeCount/addCount/isPause/error/errorMsg` 等分别映射，保留进度。`customList` 与 `handleFee/handleFeeType/handleFeeInLimit` 分开，`notIncludeSum` 是分期累计开关，不是金额；不能存进 `not_include_sum_cents`，也不等于明细 `isNotInclude`。`disable` 是源派生值；可另设目标“不可执行”保护。
- `源/com/cxincx/xxjz/setting/cycle/vm/CycleDetailModel.java::k,l`：`a` 本地时间串（须确定时区，解析失败不能改为“现在”）；`b` 类型，`c/d` 一级/二级分类，`e/f` 双账户，`g/h` 基准金额/交易币种，`i/j` 不计预算标志/报销状态，`k/l/m` 成员集合/备注/账本，`n/o` 手续费/是否含手续费，`p/q/r` 标签/原币金额/利息，`s/t/u` 待收付/不计收支/商家，`v/w` 优惠/成员分摊，`x/y` 双账户金额，`img` 图片。**落列** `cycles.amount_cents=分(g)`、`cycles.detail_type=b`，同时保存批准的来源快照及转换后模板。旧 `import_cycles` 两列填 0，丢了频率且无实际 note。`repo/cycle.rs::parse_template` 现只接受 **v=1 且 period 0..5**；能解析也不代表自定义列表、节假日、费用已可重放。只有等价执行、重复运行不重记、费用只扣一次才启用；否则保留作可读历史，报告原因。例：`b=1,g=12.50,type=6` 导入显示收入 1250 分，不能默认每天补账。
- `实体/IdListConvert.java::convertToDatabaseValue` 的格式是 **`[11]#[12]`，不是逗号**；空列表写 NULL。`BudgetItemEntity_` 的 `accounts/itemTypes/members/shops/tags` 均由该 converter 存标量串，**不是**五张 ToMany；分别解析 id、去重、验证归属，坏 token 不得静默删而把预算扩大为不限制。`源/c3/q.java::h` 用 `G(...,true)`，故计 `not_include`，同时排软删、pre、bx!=0、`isReimbursement`；`G(...,false)` 才额外排 `not_include`。维度之间 AND，同一账户/分类/商家集合 IN；成员只取命中的份额，标签多命中不能重复计，标签 0（无标签）另测。无成员范围时用 `amount-refundAmount`；`q.i` 的结余目标是**收入减支出**，不是反过来。不能直接复用 `api.rs::list_budgets_range_on/budget_spent_cents` 现有过滤。
- `源/f1/b.java::t`：无自定义份额时按人数分净额，首位承接舍入尾差（1000 分、3 人→334/333/333）；保留原序或有证据的确定性顺序。没有成员时核实账本默认成员，不能新造真实成员。显式份额以 memberId 匹配，`custom` 单独存；区分原币与基准转换。例：1000 分，已退 100，同币合成份额 400/500，选第一人预算记 400，不是 900 或 800。端点缺失、币种不明确、总额不等且无已验证解释，阻断相应预算验收。

### I1.4 · 余额、借贷和对照算例

源 `实体/AccountEntity.java::f` 查询过滤 `isDelete/isPre`，**不过滤 `isNotInclude`、bx、isReimbursement**。对每个账户取自己的币种单位：`余额 = 期初 + 收入腿 − 支出腿 + 签名系统腿`。类型 0/1 分别对 account 减/加 accountAmount；类型 2 **和 3** 对 account 减 accountAmount，对 account2 加 accountAmount2（两项独立相加，不写成“否则给另一端加钱”）；类型 4 的有符号 accountAmount 原样计入。源 `type==2` 信用账户还可能减未执行分期部分 `d`；没复现前区分“已入账余额/原版展示差异”，有相关金额不得宣称完整展示对账通过。`!include_in_net` 是净资产视图过滤，不应抹掉该账户自己的流水。

借入/收款与借出/还款是**观察现金端**的方向，见 `实体/DetailEntity.java::t,u`。能辨认时记录稳定角色/方向供专属借贷报表；改分类名不能翻转余额。实际双端一律以源字段为准。旧 R 星 `crates/rstar-storage/src/repo/account.rs::recalc_sql` 却按分类名对命中的账户同号处理；`crates/rstar-bridge/src/api.rs::create_loan_on` 是单账户旧路径。不得把旧版单边借入直接改成源端支出、拿成员 id 当账户 id 或补造第二账户。按 S0 保留可重放旧方向或等价迁移；无法唯一判别停在预检。旧库 opening 不变；新导入账户 opening=0，`from=7` 仅算一次，不插轧差平账。

下表均为**独立合成例**，除注明外单位为同币“分”、起始余额 0。先写独立预期，再跑目标重算，禁止测试用同一份生产函数算两边。

|输入|账户期末变动|普通收支/预算或额外断言|
|---|---|---|
|现金 A 与借贷账户 L，借入 10000（L→A），还本金 3000（A→L）|A=+7000，L=−7000；还款再带普通利息支出 200（rate=-2）则 A=+6800、L 不变|普通支出只记 200；借贷报表借入/还本金分别 10000/3000；改名不变。另测借出 4000（A→L）、收回 1000（L→A）：A=−3000、L=+3000|
|旧 R 星单边借入，只有现金 A，已知旧方向 +2500；另有分类改名且方向不能确定的单边行|已确认的旧 A 保持 +2500；未知行不切换新公式|不生成虚构的 L；双边同账户异常单按批准规则拒绝或显式逐腿净算，不能单扣|
|A 转出 700 CNY 分，B 入 100 USD 分，另有 A 手续费 20 CNY 分（rate=-1）|A −720 CNY 分，B +100 USD 分|转账不进普通收支，仅费用 20；不能断言 700=100、相加成总余额或按负汇率换算|
|支出 1000、退款本金 300 入 B、差额收益 20 入 B（rate=-4）|A −1000，B +320；若同一账户则净 −680|普通支出净额 700，普通收入 20；本金子单不再作收入。反测收入 1000、退 200：原收入账户 +1000，退款账户 −200，普通收入净 800|
|组合支付两条 600、400，同一 link|各源账户 −600/−400|组内 2 行、支出 1000，无额外组头 1000|
|同本支出：普通1000、不计收支200、pre 300、bx=1 的400、仅 isReimbursement 的500、软删600|账户 −2100；二次重算仍 −2100|普通支出 1500，`q.h` 支出预算 1200。只确认 pre 一次后余额 −2400，普通 1800、预算 1500|
|分别测试四种 amount 掩码；同币候选分别 2.50/3.50/4.50/5.50 元；一条负系统调整，另一条坏掩码无候选|四条解为 250/350/450/550 分，修复数 4；合法调整保留负号；坏行阻断|修复是已导入的子集，不再加进 skipped；显式 0、缺省、NaN/Inf、溢出、半分正负分别测试|

**I1 出口：** 在 `importer/migrate.rs` 已有 `masked_amount_rows_take_substitute`、`relations_rebuild_tags_and_members` 等旁补合成回归；对照 S2、[ADR-0026](../adr/ADR-0026-opening-balance-baseline.md)、[账月窗口](../adr/ADR-0027-local-calendar-windows.md)。覆盖按日/月/本、软删、跨本共享账户、跨账月边界；分别核列表、图表、余额、预算、报销，不要求不同口径算出相同数字。候选转换结果确定且不依赖系统当前时间。任何财务断言未过不交给 I2 替换。

## I2 · 全库候选、选账本与幂等事务

**工作边界。** `importer/migrate.rs::import_to_db` 会先删除既有输出，`run` 用原 id、含 `INSERT OR REPLACE`、重算后读取合计但未把“不等”变成提交条件。`cmd_import --src … --out …` 只许在授权合成输入和全新临时输出上作为旧基线；**绝不把主库或备份路径传给旧入口**。导入是模型转换，不是把 `data.mdb` 改后缀或丢进 `restore_backup`。

1. **冻结预检。** 计算输入内容标识、源模型版本、转换版本、图片索引、活动本选择与目标库修订号，绑定一次性预检凭证。按本展示数量、日期范围、行的 active/deleted、币种、缺图/不支持/修复/冲突、将替换多少本；统计只显示通过与否。无可打开的来源账本即停；无明细按“空来源，不覆盖”处理。多本同名按 id 区分；用户可从存活本选择活动本，隐藏/删除的来源数据仍保留。只有 7/9 两本且没有 id=1 时也能启动。`api.rs::current_book_id` 无有效配置会回落 `DEFAULT_BOOK_ID`，所以必须在候选中校验并写 `configs.current_book_id`，不可写当前目标配置、更不能调用切本后只查询当前本当作全库事实。
2. **临时重建。** 每次唯一同文件系统候选，开 FK，迁移至 S1 版本后，单个业务事务按币种→全部账本→分组/分类/账户/成员/标签/商家→组/周期/模板/预算→明细（先登记 id）→父子、标签/份额等关系→白名单设置与活动本→受影响账户重算→核对后提交。依 FK 实际顺序调整；不全局关 FK。重复同源键且内容不一致立即失败；关联 id 不跨表或本凭名字合并。既有目标设置使用事先向用户说明并获批的保留白名单，否则候选用 R 星安全默认值；绝不导入/覆盖授权令牌、账户会话或启用自动扣款设置。照片放候选私有暂存区，不借 SQLite 事务假装文件也会自动回滚。
3. **硬对账（源侧另算，不从已成功 insert 的行反推源总数）。** 逐实体及每本 `源总数=已导入+明确跳过+拒绝`，repaired 是已导入的子集；核对每类唯一 id、金额原值/币种、分账本/本地账月/类型/状态的条数与净额，关联两侧存在，正向唯一关系数与落库数一致；单列缺图、暂不执行周期、未知枚举。包含软删的物理总额与仅有效行的收支净额分开。每账户逐笔两端独立重放（含系统行、opening），每预算及成员维度重放；比较两次重算、父子退款、组内金额、快照基准和每一侧币种。严格相等按整数分；首次浮点转换的舍入差仅按已批准规则逐笔解释，不设“总差 1 分也通过”的豁免。`PRAGMA foreign_key_check` 空、`integrity_check` 为 `ok`、版本与必需表有效、所有账本与活动本可读。不明余额差、未解释掉行、跨本错联、静默替代缺失币种均**拒绝提交/替换**。可选的原 App 展示对照只能由用户自行授权提供通过/差异结论，不索取账单内容或操作手机。
4. **确认及原子发布。** 空库也先确认；非空/仅有自定义设置并非“空白安装”，单独二次确认整库替换，列明不会合并和将保留何种设置。检测预检后目标数据/附件、源或选项改变则预检失效；成功提交前后屏蔽并发写与重复点击。利用 `crates/rstar-storage/src/backup.rs::{create_safety_copy,validate_snapshot,validate_open_connection,restore_snapshot_with,ensure_inside_roots}`、`crates/rstar-bridge/src/api.rs::restore_backup` 的已验证思路；旧 API 接受受限 roots，不可拓宽到任意 URI。按 [ADR-0030](../adr/ADR-0030-validated-backup-restore.md) 和 B2 保留已验证的旧库及旧图，关闭连接/处理 WAL sidecar、同卷替换、重开复验；库与图必须同一代可见（例如稳定内容标识先发布、库事务切引用，或 B2 的代目录切换）。权限/空间/图片发布/重开失败恢复旧代和连接。回滚自身失败返回独立严重错误，保留安全副本并阻断写入，不误报“原库未变”。取消/成功/失败/次启动清理本次暂存，不删安全副本、用户源文件或旧代仍引用的图。
5. **幂等语义。** 一次导入绑定的输入、版本、活动本、目标修订不变：重复提交同一凭证返回既有状态/结果；重启后重试与相同源重新预检不叠加行、组、成员、图、期初或费用。已成功且目标后来新增/修改账目，旧凭证不能再覆盖；必须新预检、重新备份并明确同意替换。不能只按文件名、当前账本 id 或金额/时间近似去重。安全副本与恢复标记按 B2 管理；未批准前不私增通用日志表。

**I2 验收夹具（都要断言旧库/新库中可观察的值）。**

|操作|预期|
|---|---|
|源本 7/9 各有同名分类、不同金额；一共享账户；选择本 9，目标非空另有本 7|确认前目标行/设置/活动本不变；确认后**两本都在**，9 为活动本，按本汇总各对原数；共享账户只存一份并计合法两端；不与旧目标的 7 合并。无 id=1 也能重开|
|同源重复导入/双击/进程重启后重复提交；随后目标新增一笔再用旧凭证|第一次与重复后的逻辑快照相同（忽略操作时间、临时名）；没有重复附件、重复周期执行；旧凭证失效，新增账目仍可读|
|令一条明细解码失败，或两本互换同额明细、双端方向反转、某份额缺失|即使总 SUM 一样仍失败；报告具体错误码和匿名计数；当前目标逻辑快照和连接不变|
|在写父项、写关系、重算、校验、安全副本、候选 rename、图片发布、重开这几处分别注入失败；另测磁盘满/权限失效|每个可恢复失败点都可重新打开旧库、查旧图、再次导入；绝无半套行/图、空连接、重复扣款。失败在创建副本之前不宣称已有副本；发布后的失败必须能从安全副本/旧代回退|
|未知版本、损坏输入、超限/越界的归档条目、无账本、错币种、找不到主账户、图外链/同名不同内容|财务/授权/安全缺陷拒绝且无目录外文件；合法可选缺图单独报告，不网络下载、不误配；完全确认无源证据的项保持未支持|

## I3 · 接入备份页并验证真实入口

**允许的接点。** `app/lib/src/pages/backup_page.dart::BackupPage` 的 `_restore` 是目标快照恢复，不是导入。新增独立的“从小星导入”交互；`app/lib/src/platform/channel.dart::PlatformChannel.pickFile` 和 `app/android/app/src/main/kotlin/com/cxincx/rstar_flutter/MainActivity.kt::pickFile` 是现有 SAF 单文件→缓存通路，不能把文件 URI 的兄弟目录当作已授权。需要图目录才显式请求目录授权，拒绝仍可预检。并非每个 SAF 流都可 seek、已知长度或有真实路径；流式复制限额、取消、空流、截断均需处理。桥接端新增预检/提交/取消契约为**拟议**，依 S0 审批；Rust 负责转换和校验，Dart 只消费 DTO，不手改 `app/lib/src/rust/`。沿用 `app/lib/src/l10n.dart` 中英文；错误只说原因与可采取的动作，不拼底层绝对路径或原始内容。

**交互顺序。** 用户选来源（可另选图）→ 预检页显示全部来源账本、选择导入后活动本、只读限制/已知差异、目标替换范围 → 空目标确认或非空二次确认 →后台执行分阶段报告 → 重开返回 `AppInfo`，`ensureDb`、备份页刷新及 `app/lib/src/shell/app_shell.dart::_refreshAll` 使首页/列表/账户/图表重读。只调 `_reload` 不证明外壳刷新。处理中禁止二次提交，切后台/返回根据 I2 凭证查询结果；成功前不显示“完成”。另选源、切本、取消或授权撤回不改当前账本和数据。不提供假的 AES/合并入口，不把 R 星 `.db`/`.rstar` 恢复当小星输入。

|验收层|动作与出口（后续实施者记录实际结果）|
|---|---|
|Rust 定向|仓库根 `cargo test -p rstar-storage --features host-import importer::`；复跑上述矩阵及 `cargo test -p rstar-bridge` 的借贷、预算、周期、切本、恢复回归。旧断言如 `borrow_row_sign_follows_category_name`、`budget_spent_scopes_and_not_include`、`cycle_imported_rows_are_read_only_and_skipped` 要区分旧数据/已转换数据，不删历史用例换绿。|
|Flutter 组件|在 `app/` 运行 `flutter test`，用合成预检模拟两本同名、活动本失效、取消、重复点击、预检失败、B2 不可用、执行失败/重试、成功刷新；验证结果不能从旧活动本缓存读。`app/test/app_shell_test.dart` 是外壳回归入口之一。|
|设备/端到端（独立授权后）|两 ABI 真实调用 reader/bridge，合法导出或合成输入，10k 明细中端设备 <60 秒、峰值内存 <300 MB；另测 50k <5 分钟、峰值 <500 MB。记录机型/ABI/构建版本/冷热启动/峰值测法/样本规模；含 ≥100 张合成图片、缺图、断电重启、改选活动本；重开后金额/关系/相对图片可用。宿主单测或仅有 APK 不代替此项。|
|仓库全门|有 Rust 改动：`cargo fmt --all`、`cargo clippy --workspace --all-targets -- -D warnings`、`cargo test --workspace`；有 Dart 改动：`flutter analyze`、`flutter test`。桥接还须按 `AGENTS.md`『公共边界』和 `docs/maintenance/pitfalls.md` §3 重生成绑定、重编双 ABI、刷新 jniLibs 并验符号与 `p_align=0x4000`，安卓专属代码追加目标构建。发布前才在获准环境做 release 启动检查。|

**每包交回四项：** 实施路径及符号；合成输入与期望/实际；通过的命令、账本/关系/账户/预算门结果；未验证项和阻断下一包的理由。只有可复查的实际结果才标“通过”。本附件本身不表示授权读取用户账单、对在用库发布或已完成任何真机验收。
