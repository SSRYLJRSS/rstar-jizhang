# ADR-0011：ObjectBox data.mdb 磁盘格式实测结论（WP-02 解码依据）

- 日期：2026-11-28
- 状态：**拟被 [ADR-0088](ADR-0088-standard-tabular-import-and-legacy-removal.md) 取代**（Superseded by ADR-0088 草案，待 owner 书面批准 M-GATE 后于 WP-06 随 `crates/rstar-storage/src/importer/` 整目录删除；原状态：已实施，仅作历史格式考古留存）
- 背景：WP-02 要求把小星记账 ObjectBox 库（LMDB + FlatBuffers）导入 WP-01 SQLite schema。
  调研报告 objectbox-schema.json 提供 46 实体的 entity_id 与 property id 表，但**不含类型信息**，
  且有 4 个属性缺失（见 §6）。本文记录全部实测格式结论，供后续工作包复查。

## 1. LMDB 容器层

- ObjectBox **不使用按实体命名的 DBI**。全部实体数据、ToMany 关系、辅助索引都在
  **默认（无名）DBI** 中；文件里出现的实体名字符串只是模型 blob 的一部分。
  （ heed 以 `env.open_database::<Bytes,Bytes>(&ro, None)` 打开；命名探测无结果即此因。）
- key 按首字节分类（实测 2558 条数据 + 3089 正向关系 + 14722 辅助 key + 47 其他）：
  - `0x18` = 数据记录。key = `[0x18][00][00][entity_id<<2][id 大端]`；
    id 为 u32 时 key 长 8，id ≥ 2^32 时 key 长 12、id 为 u64 大端
    （实测例：CycleEntity 时间戳 id 1779704010656 = 0x19E5EA017A0）。
  - `0x08` = ToMany 关系，key 长 12：`[0x08][00][00][(rel_id<<2)|dir][A u32 BE][B u32 BE]`，
    value 为空。dir=0 正向（A=源，B=目标），dir=2 反向索引（A=目标，B=源），内容与正向重复。
  - `0x20` = 辅助索引（key 长 16），导入不需要，仅计数。
  - 其余 = 模型 blob / 序列号等内部簿记（47 条）。
- LMDB 页格式为 ObjectBox fork：页头 `[pgno u64][pad u16][flags u16 @0xA][cnt u16 @0xC][upper u16 @0xE]`，
  指针数组 u16 @0x10 起；节点 `[u32 vsize][u16 flags][u16 ksize][key][value]`
  （flags 0x02=leaf，0x01=branch）。应用层无需解析页（heed 已处理），仅列作证据。

## 2. 值编码：标准小端 FlatBuffers 表

- 每条数据记录的 value 是一个完整 FlatBuffers 缓冲：
  `[u32 root_offset][table: i32 vtable_soffset + 字段数据]`；
  vtable = `[u16 vt_size][u16 table_size][u16 slot0][u16 slot1]…`，槽偏移相对表起点。
- **vtable 槽位 = property id − 1**（pid 1=id 列占槽 0）。
- 字段等于默认值（0/false/空）时**整体省略**，读取返回 None，语义同默认值。
- 字符串字段：字段位置存 **u32 偏移，相对字段位置**，指向字符串对象
  `[u32 len][UTF-8 bytes][结尾 NUL]`。
  实测例（TypeEntity id 8，64 字节）：槽 1（pid 2 name）字段 @28 = u32 24 →
  字符串对象 @52 = `06 00 00 00` + 「餐饮」6 字节 + NUL。
  （初版把该 u32 当内联长度读 → 全部字符串乱码/越界，已修正。）
- 标量字段内联小端：long=8B、int=4B、short=2B、bool=1B、double=8B、float=4B。
  实测例（DetailEntity id 279，112 字节）：槽 1（pid 2 time）字段 @88 =
  `FE 60 62 F7 9C 01 00 00` = 1773676945662 ms ✓；槽 3（pid 4 amount）@48 =
  f64 12.34 ✓；槽 6（pid 7 remark）@44 = u32 56 → @100 = 「备注A」。
- **flatbuffers crate 互验要点**：builder 的 `push_slot` 第一个参数是 vtable
  **字节偏移** = `4 + 2×槽号`（= `2×pid + 2`），不是槽号；传错即写出畸形表
  （单测 ValueBuilder 以 `pid*2+2` 构造，与自研解码器互验通过）。

## 3. 属性类型以原实体类为准（JSON 无类型信息）

- objectbox-schema.json 只有 pid/名字，无类型。**类型必须以 `*_Cursor.java` /
  实体类为准**（jadx 反编译产物，只读参考）。实测纠正一处：
  - AccountEntity **pid 15 iconRes 是 `int` 资源 id**（`AccountEntity.java` L53
    `public int iconRes`），不是字符串。把它当字符串读会在真实数据上越界报错
    （实测例：槽 14 字段 @152 = 500）。导入侧以十进制文本存入 `accounts.icon_res`。
- 其余导入侧读为字符串的 pid 与 `Property<…>(…, String.class, …)` 元数据逐一核对一致：
  books(pid30 books IdListConvert)、pid23 cardNum、pid24 icon、pid29 otherInfo、pid7 remark；
  DetailEntity pid7 remark、pid27 img、pid43 memberAmount（`MemberAmountEntity$DataConvert` 存 String）；
  CycleEntity pid8 data（混淆 JSON）、pid29 errorMsg；BudgetEntity pid2 date("yyyy-MM")；
  TemplateEntity pid3 name/pid11 remark；全部实体 name/icon/text/key/value 等。

## 4. ToMany 关系 id 注册表（实体绑定类写死的全局 id）

- rel 1 = DetailEntity.members（正向 3719 条，去重后目标成员 2 个）
- rel 4 = ItemTypeMemberMapEntity.members
- rel 5 = DetailEntity.tags（正向 2699 条，涉及 1261 个明细；导入重建 1260 条，1 条端点缺失）
- rel 10/11 = TemplateEntity members/tags；rel 13 = AutoTagMapEntity.tags；
  rel 14 = AutoMemberMapEntity.members；rel 15 = TagGroupEntity.tags。
  这些关系的目标实体多数被跳过或可从 ToOne 列派生（TypeEntity.items 经 itemId、
  DetailLinkEntity.list 经 toDetailId），导入只重建 rel 1/rel 5，其余计数入 dropped。
- 交叉验证：rel5 反向计数 = 正向计数；明细「有标签」数 1260 与重建条数一致。

## 5. schema JSON 缺失的 4 个 "type" 属性

属性名 "type" 在 JSON 生成脚本里被当常量引用（`CreditNotifyWorker.TYPE`）而漏掉，
以下 pid 在 JSON 中无名字，但槽位读取已按语义修正：

| 实体 | pid | 语义 | 导入侧处理 |
|---|---|---|---|
| AccountEntity | 3 | 账户类型（0现金/1储蓄卡/…） | accounts.type |
| BudgetEntity | 5 | 预算类型（0总/1一级/2二级） | budgets.type |
| CycleEntity | 5 | 周期单位（0日/1周/2月） | 无对应列，记报告说明 |
| BudgetItemEntity | 26 | 周期类型（0月/1年/2周/3日） | budget_items.period_type |

## 6. heed 使用要点（WP-02 落地）

- 即使以只读事务打开，LMDB 打开环境时也可能写 `lock.mdb`（读槽注册）。
  **因此绝不直接对原库目录 `EnvOpenOptions::open`**：xtask 先把 data.mdb/lock.mdb
  复制到 `build/import-work/` 并校验字节数一致，全部 LMDB 操作只针对该副本。
- `EnvOpenOptions::open` 是 unsafe（内存映射）：`importer/lmdb_reader.rs` 按块
  `#[allow(unsafe_code)]` 并注释安全边界（只读、仅副本、无并发写）。
- map_size 设 8 GB 上限（LMDB 惰性映射，不占实际内存）。

## 7. 遗留与说明

- CycleEntity 的每期金额在 pid 8 data（混淆 JSON）内，未解析：cycles.amount_cents 置 0，
  data_json 原文保留，待后续工作包解析混淆格式。
- DetailEntity 冗余显示字段（pid 19/20/21/29/38/42 amountDisplay 等）不导入（WP-01 §7 决策）。
- 0x20 辅助索引 key（14722 条）未解码——为各表的二级索引，重建数据后无用途。
- 金额抽检与合计对账机制见 `importer::migrate::decode_detail_amount` 与 xtask 脱敏输出。
