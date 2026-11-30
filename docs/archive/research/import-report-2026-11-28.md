# ObjectBox → WP-01 全量导入报告（脱敏）

- 日期：2026-11-28
- 执行：`cargo run -p xtask -- import --src build-cache/mdb-copy --out build/import-test.db`
- 源：真实账本 `data.mdb` 的**字节级校验副本**（build-cache/mdb-copy，复制后
  与源大小一致；原库全程只读，LMDB 仅打开副本，见 ADR-0011 §6）
- 输出：WP-01 v1 SQLite（20 表）。本报告只含计数、合计与一致性判定，不含账单内容。

## 1. 总量

- 源记录总数：2558（数据 key），正向 ToMany 关系 3089，辅助索引 key 14722，内部簿记 47。
- 导入后明细条数（含软删）：1791。

## 2. 按实体计数（总/导入/跳过）

| 实体 | 总 | 导入 | 跳过 |
|---|---|---|---|
| DetailEntity | 1791 | 1791 | 0 |
| CurrencyEntity | 50 | 50 | 0 |
| LocationEntity | 233 | 0 | 233（无表，计数） |
| ItemTypeEntity | 172 | 172 | 0 |
| Auto*MapEntity（account/type/shop/book 4 类） | 174 | 174 | 0 |
| TypeEntity | 15 | 15 | 0 |
| MemberEntity | 6 | 6 | 0 |
| TagEntity / TagGroupEntity | 5 / 2 | 5 / 2 | 0 |
| ShopGroupEntity | 1 | 1 | 0 |
| AccountBookEntity / AccountEntity | 1 / 2 | 1 / 2 | 0 |
| CycleEntity | 2 | 2 | 0 |
| BudgetGroupEntity / BudgetItemEntity | 1 / 1 | 1 / 1 | 0 |
| ConfigEntity / AppConfigEntity | 1 / 7 | 1 / 7 | 0 |
| AccountGroupEntity / AutoDraftEntity / DbFixEntity | 1 / 1 / 3 | 0 | 计数未导入 |
| ItemTypeAccountMapEntity / ItemTypeMemberMapEntity | 38 / 38 | 0 | 38 / 38（无表） |
| AutoRemarkMapEntity | 13 | 0 | 13（无表） |
| TemplateEntity / BudgetEntity / ShopEntity | 0 | — | —（源中无记录） |

合计：已导入 17 类实体 2236 行；无表计数未导入 322 行（24 个辅助实体，
见 WP-02 偏差清单）；余额重算账户 2 个。

## 3. ToMany 关系重建

- 明细↔标签（rel 5）：1260 条（源正向 2699，含反向重复；按 (明细,标签) 去重）。
- 明细↔成员（rel 1）：1791 条。
- 端点缺失丢弃：38 条（均为 ItemTypeMemberMapEntity rel 4，目标实体未导入）。

## 4. 金额对账（核心验收）

- 明细金额合计（源 FlatBuffers 侧，按掩码规则换算分）：5,534,222 分
- 明细金额合计（导入库 `SUM(amount_cents)`）：5,534,222 分 —— **完全一致**。
- 抽检：均匀抽样 10 条明细，源值与导入库逐条比对，**10/10 一致**
  （金额值在输出中脱敏为 ***，仅输出判定）。
- 本数据无负掩码行（-1/-2/-3/-4 未出现），掩码路径由合成单测覆盖。

## 5. 说明与限制

1. 币种汇率按 ×1000 整数化（四舍五入），人民币 id=0 为外键锚点。
2. CycleEntity 每期金额在混淆 JSON（pid 8 data）中未解析：amount_cents 置 0、
   data_json 原文保留（2 条）。
3. AccountEntity.iconRes 为原 App int 资源 id，以十进制文本保留。
4. 24 个辅助实体（位置/短信/搜索历史/自动备注映射/导入映射等）当前 schema 无对应表，
   仅计数；LocationEntity 与明细关联待后续工作包。
5. FormatConfig/模板 detail_json 为导入侧自建快照（本数据无模板记录，路径由单测覆盖）。
6. 导入为幂等重建：重复执行会先删除旧输出库。

## 6. 安全声明

- 原库文件（`../apk/appdata/files/objectbox/objectbox/data.mdb`）只做**文件级读取**
  复制，未以任何可写方式打开；LMDB 只打开副本。
- 本报告与命令输出均脱敏：仅计数/合计/判定，不含备注、商家、账户名等账单内容。
