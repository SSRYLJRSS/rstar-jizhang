# ADR-0047：v6 只加不删扩展（关联 / 对账 / 预算转移 / 年费 / 颜色地址 / 照片）

- 状态：已实施；2026-12-19 局部修订草案（D6 退款拆列见 [ADR-0086](ADR-0086-schema-v13-refund-parent-id.md)、D8 节假日默认关与诚实 UA 见下，待 owner 书面批准 M-GATE）
- 日期：2026-12-03
- 关联：ADR-0045（v5 优惠/手续费/组合）、ADR-0046（应收应付预记）

## 背景

小星记账还有一批功能缺少承载列：多笔明细关联、账户对账差额、预算转移、
信用卡年费、标签颜色、商家/明细地址、账单照片。用户已授权**一次 v6 只加不删**
迁移，并要求本轮尽量把功能移植完整；旧数据映射后续单独做。

## 决策

### D1 Schema（`SCHEMA_VERSION = 6`）

只 `CREATE TABLE` / `ADD COLUMN`，历史行全部走默认值或 NULL，不重写金额与关系：

| 对象 | 变更 | 语义 |
|---|---|---|
| `detail_links` | 新表 `id/book_id/name/deleted` | 命名关联分组 |
| `details.link_id` | 可空 + 部分索引 | 指向关联；删除关联时解绑 |
| `details.checked` | `0/1` 默认 0 | 已核对标记，不影响金额 |
| `details.address` | 可空 TEXT | 消费地址/经纬度文本 |
| `accounts.checked` | `0/1` 默认 0 | 账户已核对 |
| `budget_items.transfer_amount_cents` | 默认 0 | 正=转出、负=转入；不改原预算额 |
| `tags.color` | 可空 TEXT | `#RGB/#RRGGBB/#AARRGGBB` |
| `shops.address` | 可空 TEXT | 商家地址 |
| `credit_fees` | 新表 | 每账户至多一条未删规则；`type` 0 固定金额 / 1 刷次数免 |

`img_json` 沿用既有列，不新增照片表：值为 `{"s":["rstar-photos/book_<id>/<name>"]}`，
存**相对路径**，备份包按 `rstar-photos/` 根目录打包（Rust 恢复流程已支持）。

### D2 关联

- `DetailLinkRepo`：建/改名/软删/加入/移除/成员列表/汇总；全部只改 `link_id`。
- 加入关联校验同一账本、明细未删除；重复加入幂等；跨账本整体回滚。
- 删除关联把成员 `link_id` 置 NULL，明细本身保留。

### D3 账户对账

`reconcile_account(account_id, actual_balance_cents, now_ms)`：
1. 以 `recalc_balance` 得账面余额；
2. 差额 ≠ 0 时插入系统明细（`detail_type=4`、`from_src=7`、`not_include=1`、
   备注「对账差额」），再重算余额；
3. 差额为 0 不落单；
4. 同一事务把 `accounts.checked` 置 1。

系统行不进入普通收支（`not_include`），只影响账户余额；`from_src=7` 对齐原版
「漏记款/对账差额」来源。

### D4 预算转移

`transfer_budget(from, to, amount, now)` 只调整两项的 `transfer_amount_cents`
（转出 +、转入 −），不改 `amount_cents`；可用额 = 预算额 + 结转 − 已转出。
同账本、不同项、金额 > 0 校验，单事务。

### D5 年费

`credit_fees` 每账户一条未删规则；保存时先软删旧规则再插入，避免部分唯一索引冲突。
只保存规则，不自动生成账单；只有 `accounts.type=2`（信用卡）可设。

### D6 退款差额

`RefundSaveInput.difference_cents` > 0 时生成一条与原单**同类型**、`from_src=5`、
`cycle_id=父单` 的补差明细；不进入退款累计（`refund_sum` 只统计系统行），
父单统计仍按 `amount - refund`。每个父单至多一条差额：编辑覆盖、删除退款时一并软删。
*(2026-12-19 修订草案 · A01：已拟由 [ADR-0086](ADR-0086-schema-v13-refund-parent-id.md) 在 schema v13 将父引用从 `cycle_id` 物理拆列为 `details.refund_parent_id`，无自引用 FK，待 M-GATE 批准。)*

### D7 照片与位置（新依赖）

- `image_picker`：相册/相机选图，复制到应用私有 `rstar-photos/book_<id>/`，
  数据库存相对路径；拍摄/选择失败不落半条路径。
- `geolocator`：仅前台取经纬度，写入 `details.address`；不引入反向地理编码服务，
  地址显示为 `lat, lng`，用户可再手改。
- 权限：`ACCESS_COARSE/FINE_LOCATION`；不申请后台定位。

### D8 农历/节假日

- 农历/节气：`tyme`（MIT、纯 Dart、离线）在日历格内显示；初一显示月名、节气当天显示节气名。
- 法定节假日/调休：`https://timor.tech/api/holiday/year/<year>`，带浏览器 UA；
  成功结果按 `configs.holiday_<year>` 缓存，失败静默降级（只显示公历+农历）。
- **不做**「普通工作日/法定调休」周期账单：现有周期引擎只有日/周/月/季/年/自定义，
  加工作日规则需要再动引擎与调度语义，另立子卡。
- **2026-12-19 修订草案（A16 / UX-05a / UX-05b，待 M-GATE 批准）**：
  - **默认关显式隐私开关**：新增共享配置键 `configs.holiday_online_enabled`（`'0'`/`'1'`，默认 `'0'` 关闭），保留既有 `configs.holiday_<year>` 缓存；开关入口与同意说明落 `settings_page.dart`（标注请求域名与用途）；**无静态节假日内置表**，关闭时零联网、仅读既有缓存。
  - **统一跳过条件与提示清除**：后台 `cycle_runner` 仅在 `workday == 2`（法定工作日）且**该年节假日缓存不可用**时跳过执行（缓存可用时即使开关关闭也零联网正常推进 `next_create_ms`）；跳过时绝不推进 `next_create_ms`、绝不清历史，并写 `configs.cycle_holiday_skipped_hint`（横幅唯一归属 `CyclesPage`）；开关开启且缓存恢复并成功补跑后自动清除提示标记。
  - **去伪造浏览器 UA 与实测记录（Q2 条件项）**：移除伪造 Chrome UA，改用诚实 UA `Rstar/<version> (Android)`（`HolidayService._fetch` 全流程 8s 总超时）。**2026-12-19 只读实测复核**（执行时间 `2026-12-19T16:46:21+08:00`）：以 UA `Rstar/1.0 (Android)` 请求 `https://timor.tech/api/holiday/year/2026` 返回 **HTTP 200**、正文 **3258 字节**、合法 JSON（`code = 0`）。当前保留 `timor.tech`，无需换源；**Q2 仅为条件触发项**：仅当后续运行期复验出现 HTTP 403 时，才触发向 owner 申请切换可达、HTTPS、许可明确、零追踪的公开静态 JSON 源，不得自行换源。

### D9 每日提醒（最小版）

Android `AlarmManager.setInexactRepeating` 每 24 小时一次，时间存
`SharedPreferences`；开机/应用升级由 `DailyReminderReceiver` 恢复。
开关与时间在设置页，配置键 `daily_reminder_hour/minute`。
不做重复规则、免打扰、按账本提醒等完整提醒系统。

## 兼容与不做

- 既有表名/列名/DTO 字段和公开 bridge 函数不变；新增字段均为追加。
- 组合支付（`save_detail_combo`）暂不写地址/照片：组合是 N 条普通明细，
  没有单一主行可挂；UI 在组合模式下仍显示入口但保存只落到普通单。
- 旧 `.lch` 解密路径继续不使用。
