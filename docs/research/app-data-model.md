# 调研报告：原 App 数据层与 ObjectBox 存储格式

> 撰写：2026-11-28 主导 agent（亲自调研）。
> 证据基准：`reference/jadx` 反编译源码 + `../apk/appdata` 真实数据只读探测。
> 完整的实体 id/property id 解码表已导出：[objectbox-schema.json](objectbox-schema.json)。

## 1. 存储总览

| 存储 | 位置 | 内容 |
|---|---|---|
| **ObjectBox (LMDB)** | `files/objectbox/objectbox/data.mdb` + `lock.mdb` | 全部业务数据（46 个实体） |
| SharedPreferences | `shared_prefs/*.xml` | 页面状态、少量配置 |
| MMKV (`cc.db`) | `databases/cc.db` | 混淆配置缓存（与账本数据无关） |

**无加密**：`c3/h.java:1569` 处 `new BoxStore(bVar)` 未传入任何加密参数，data.mdb 内字符串明文可读（已实测）。目录结构：`getFilesDir()/objectbox/`（builder）+ `objectbox/`（LMDB 子目录，故双层）。

## 2. 实体字典（46 个 @Entity）

**entity id 与每个属性的 property id 全表**：见 [objectbox-schema.json](objectbox-schema.json)（由反编译产物 `com/cxincx/xxjz/entity/*_.java` 的 `new Property<>(_, ord, PROP_ID, type, "name", ...)` 提取；`__ENTITY_ID` 在各 `*_` 类头部）。ObjectBox 的 FlatBuffers 值中每个字段按 property id 编码——这就是导入器的解码依据。

核心实体（字段定义原文见 `reference/jadx/com/cxincx/xxjz/entity/*.java`）：

### DetailEntity（账单，entity_id=6，44 个属性）
- 金额系列全部是 **double**：`amount`(基准币种金额)、`currencyAmount`(原币种金额)、`baseCurrencyAmount`(=amount)、`accountAmount`/`accountAmount2`(两个账户币种金额，转账用)、`refundAmount`/`refundCurrencyAmount`、`bxAmount`/`bxCurrencyAmount`(报销)、`preferentialAmount`(优惠)、`balanceAmount`
- `currency`/`baseCurrency`/`refundAccountId`：int 币种 id（0=人民币）；`currencyRate` float
- `time`: Date（账单发生时间，毫秒）；`lastUpdateTime`: long 毫秒；`borrowDate`: Date（借款日）
- `detailType` int：**0 支出 / 1 收入 / 2 转账 / 3 借贷 / 4 系统**
- `from` int（账单来源）：0 手动 / 1 语音 / 2 **自动记账** / 3 周期 / 4 导入 / 5 退款 / 6 模板 / 7 账户变动 / 8 方案
- `bx` int（报销状态）：0 无 / 1 等待 / 2 完成
- `isDelete`(软删)、`isReimbursement`、`isPre`(预付?)、`isNotInclude`(不计收支)、`sameImport`、`installment`(期数)、`cycleId`
- 冗余显示字段（入库前由 `B()` 计算）：`amountDisplay`/`amountRawDisplay`/`itemTypeName`/`typeName`/`tagName`/`shopName`
- 关系：`ToOne` account、account2(转账对方)、itemType(分类)、type(一级分类)、shop、accountBook、link、location；`ToMany` tags、members
- `img`: JSON 字符串（DetailPhotoModel）；`memberAmount`: JSON（成员分摊）
- 金额掩码常量：MASK_TRANSFER_AMOUNT=-1 / BORROW=-2 / BX=-3 / REFUND=-4（衍生行的 amount 取负掩码语义）
- 基类 `o`：仅 equals/hashCode 按 id 判等。

### TypeEntity（一级分类，id=8属性）：bookId, detailType, icon, name, order, tint, items(ToMany 二级)
### ItemTypeEntity（二级分类，id=13）：bookId, detailType, icon, name, order, tint, commonlyOrder, useCount, type(ToOne)
### AccountEntity（账户，id=3，29 属性）
- `type`：**0 现金 / 1 储蓄卡 / 2 信用卡 / 3 净资产 / 4 投资 / 5 储值卡 / 6 虚拟 / 7 借款负债**
- `balance`/`balanceCurrency` double；汇总缓存 `sumIncome`/`sumSpeeding`/`sumRepay`(+Currency 后缀) double
- 信用卡：`billingDate`/`repayDate`(int 日)、`repayDayType`(0 固定日 / 1 延后)、`limit`/`maxLimit`、`installment`、`repayMark`、`showCreditFeeMark`、`notifyType`(0/1/2/3=不/本/本+3天/本+7天)
- 多账本：`bookId` + `books`(List<Long>)；`shareId`；`isInclude`(计入净资产)、`isRecordNetAssets`、`isNotRanking`
- `hideType`(0/1=余额为零隐藏)、`isHide`、`deleteState`(0 正常 / 1 已删 / 2 删除不显示)、`expireDate`、`expireShowOnly`、`canDelete`、`cardNum`、`otherInfo`、`icon`+`iconRes`、`remark`、`order`、`recentUseData`
### AccountBookEntity（账本，id=2）：name, icon, currency, **monthStart**(int 起始日), theme, order, disable, isHide, isDelete, detailCount, useCount, defIncome/defSpeeding(ToOne 默认分类), chartBooks(List<Long>)
### CurrencyEntity（币种，id=31）：id(0=人民币), code, name, rate(float 对人民币), use, auto, custom, order；硬编码 `RMB = (0,"人民币","CNY",1.0f)`
### CycleEntity（周期账单，id=21，22 属性）：amount/data(JSON), cycleType/recentType, startTime/endTime/nextCreateTime, num, type, endMode, executeCount, addCount, accountId, bookId, handleFee(+Type), isPause/disable/error/errorMsg, notIncludeSum, order
### TemplateEntity（模板账单，id=32，21 属性）、BudgetEntity(id=4)/BudgetItemEntity(id=28,24属性)/BudgetGroupEntity(id=56)
### TagEntity(id=26)/TagGroupEntity(id=42)、ShopEntity(id=36)/ShopGroupEntity(id=45)、MemberEntity(id=7，含 amount/isCustomAmount 分摊)
### 自动记账专用：AutoAccountMapEntity(text→account，按支付方式文本映射账户)、AutoTypeMapEntity(text→itemType)、AutoShopMap/AutoTagMap/AutoMemberMap/AutoBookMap、AutoDraftEntity(appName/packageName/iconRes/time/read，自动记账暂存队列)
### 其他：ConfigEntity(35 属性，全局设置：monthStart/weekStart/currency/accountSort/accountStyle/各类列表排序与颜色缓存/smsFilter/voiceMapData/hideBudget…)、AppConfigEntity、ImportBillEntity/ImportTypeMapEntity(导入映射)、SmsEntity(短信解析)、SearchHistoryEntity、CommonRemarkEntity/CommonFilterEntity、DetailLinkEntity/LocationEntity/PraiseEntity/HookEntity/DbFixEntity/ChartSummaryEntity/DetailRestartConfig/AccountBalanceEditEntity/AccountBalanceNotifyEntity/CreditManageFeeEntity

## 3. 金额/时间约定（原 App 事实）

- **金额一律 double**（原 App 的事实，不是我们的选择）：`amount` 存基准币种值，`currencyAmount` 存原币种值；四舍五入用 `q2.d.A(double)`；显示格式化 `utils.b.a/b/d/g`。
- **时间**：`Date time`（毫秒，发生时间）；`lastUpdateTime` 毫秒；月归属用 `AccountBookEntity.monthStart`（起始日 int，1=自然月）+ `ConfigEntity.weekStart`。
- **账单月**计算：`DetailEntity.s(Date)`：若 day≥monthStart 则属当月，否则前一个月（见其实现）。
- 我们的重写版用 **i64 分**（ADR-8），导入时 `round(double * 100)`，并在报告中记录精度差异风险（原 App double 运算可能有 1e-10 级误差，四舍五入后一致）。

## 4. 余额与统计计算（原 App 事实）

- AccountEntity 有**缓存汇总字段**（sumIncome/sumSpeeding/sumRepay），在账单增删改时增量维护；`balance` 是当前余额缓存。
- 转账影响：account 减少 accountAmount、account2 增加 accountAmount2（各自币种）。
- 借贷类型（detailType=3）通过 ItemTypeEntity 名称区分「借入/借出/收款/还款」（`DetailEntity.t()/u()`）。
- 重写版方案：**从明细实时重算余额与月度统计**（SQL 聚合），不保留缓存字段，避免增量维护 bug；余额字段只在导入时校验用。

## 5. 默认数据（部分确认）

- `c3/h.java` 中建账本时创建默认一级分类（如 `y(bookId, true)` 创建「借贷」大类及借入/借出/收款/还款等二级）；完整默认分类清单在 c3.h 的建账逻辑里，WP-01 实现默认数据时再逐行提取（函数体较长，此处未全录）。
- 币种默认人民币 id=0；`ConfigEntity` 默认 monthStart=1、weekStart=0、currency=-1。

## 6. ObjectBox → Rust 导入器可行性（关键结论）

1. **可行**：LMDB 命名库（dbi）以实体名命名（data.mdb 内可见 `DetailEntity`/`AccountEntity`/… 字符串，已实测）。
2. **无加密**、值是 FlatBuffers、字段按 property id 编码，解码表已齐（objectbox-schema.json）。
3. 未知点（WP-02 首日实验）：key 格式（预计 u64 大端/小端变体）、ObjectBox 版本与 heed 的 LMDB 特性兼容性（map_size/meta 页）、关系表存放在哪个 dbi（ObjectBox 关系存储在 `XEntity_rel_` 类似命名或主库内——实验确认）。
4. **实验规程（硬性）**：先把 `data.mdb`+`lock.mdb` **复制**到临时目录再实验；原文件只读。首选 `heed`（`max_dbs` 开大、`rdonly`）；失败则 CSV 兜底（原 App 自带导出）。
5. 导入映射：double→i64 分（round）；Date→毫秒 i64；ToOne FK 列（accountId 等 property）直接可用；ToMany 关系（tags/members）在关系 dbi 中。

## 7. 给 Rust 实现的 schema 草案（WP-01 定稿输入）

```sql
books(id, name, icon, currency_id, month_start, theme, sort, disabled, hidden, deleted)
currencies(id=0 为人民币, code, name, rate_x1000 int, use, auto, custom, sort)
type_groups(id, book_id, detail_type, icon, name, color, sort, deleted)          -- 原 TypeEntity
categories(id, book_id, detail_type, group_id, icon, name, color, sort,
           common_sort, use_count, deleted)                                      -- 原 ItemTypeEntity
accounts(id, book_id, books_json, type, name, icon, icon_res, currency_id,
         balance_cents, limit_cents, max_limit_cents, billing_date, repay_date,
         repay_day_type, include_in_net, hide_type, delete_state, card_num,
         other_info, remark, sort, expire_date, recent_used_at, deleted, ...)
details(id, book_id, detail_type, from_src, kind_time_ms, amount_cents,
        currency_id, currency_amount_cents, currency_rate_x1000,
        group_id, category_id, account_id, target_account_id,
        shop_id, shop_name, remark, img_json, member_amount_json,
        refund_account_id, refund_amount_cents, bx_state, is_reimburse,
        not_include, is_pre, installment, cycle_id, borrow_date,
        last_update_ms, deleted)                                                  -- 原 DetailEntity
detail_tags(detail_id, tag_id)、detail_members(detail_id, member_id, amount_cents, is_custom)
tags(id, book_id, group_id, name, ...)/tag_groups、shops/shop_groups、members
cycles(...)、templates(...)、budget_groups/budgets/budget_items(...)
auto_maps(id, app_package?, text, target_type, target_id)                        -- 合并 Auto*MapEntity
configs(key TEXT PK, value TEXT)                                                  -- 替代 ConfigEntity+SP
```
原则：去掉原 App 的冗余显示字段（amountDisplay 等，渲染时算）；去掉缓存汇总；金额统一 i64 分；时间统一毫秒 UTC；保留原概念命名（Bill→details 保持 detailType 语义）。

## 8. 存疑点

1. LMDB key 编码格式未确认（WP-02 首日实验）。
2. `c3.h` 建账默认分类完整清单未提取（WP-01 做）。
3. `q2.d.A(double)` 的舍入规则（银行家/四舍五入）未确认——影响导入对账一致性（WP-01 提取该函数确认）。
4. ConfigEntity 35 个属性中混淆缩写（ic/rc/cc/pc…）的具体含义未逐一确认——多数是列表排序/颜色缓存，导入可忽略；如需保留用户设置再逐一确认。
5. ToMany 关系的存储位置与 key 规则未确认（WP-02 实验）。
