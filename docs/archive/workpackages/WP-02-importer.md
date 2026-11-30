# WP-02 ObjectBox 导入器（PC CLI）

## 目标
把用户原 App 的 ObjectBox `data.mdb`（LMDB）完整导入新 SQLite 库。PC 端先跑通，将来同一代码编译进 App。

## 硬性安全规则
- 只操作**副本**：先复制 data.mdb/lock.mdb 到临时目录（脚本在 xtask 里做，复制后校验大小），原文件绝不写。
- 输出中不得出现真实账单内容（脱敏：金额/备注用 `***` 占位）。

## 要做的事
1. 新增依赖（写 ADR-0010）：`heed = "0.21"`（LMDB 只读）、`flatbuffers = "25"`、`clap = "4"`（CLI）。feature `host-import` 门控在 xxjz-storage。
2. `importer/lmdb_reader.rs`：只读打开副本目录；枚举命名 dbi（实体名已知：`docs/research/objectbox-schema.json` 46 实体 + 属性表）；**首日实验任务**：确认 LMDB key 编码（预期 u64 id）与值 FlatBuffers 布局，把结论写进 `docs/adr/ADR-0011-objectbox-lmdb.md`（含实测字节证据，不得猜测）。
3. `importer/flatbuf_decode.rs`：按属性表解码各实体为中间结构（IntermediateBill/Account/Category/...）。
4. `importer/migrate.rs`：中间结构 → WP-01 schema（double→i64 分 round；Date→毫秒；ToOne FK 直取；ToMany 从关系数据重建；删除标记保留）。
5. `xtask import --src <mdb目录> --out <sqlite路径>`：全量导入 + 汇总报告（各实体条数、跳过条数、金额合计对比）。
6. 校验脚本：导入前后条数一致；随机抽 10 条明细金额与原始 FlatBuffer 值一致（打码输出）。

## 验收
- 对 `F:\vibecode\jizhang\apk\appdata\files\objectbox\objectbox` 的**副本**完成全量导入，报告各实体条数（导出到 `docs/research/import-report-<日期>.md`，内容脱敏）。
- 三件套全绿；clippy 零违规。

## 失败预案
若 heed 打不开（版本/特性不兼容）：记录原因 → 改走 CSV 兜底路线（解析原 App 导出 CSV 的列格式，从 `reference/jadx` 导入导出相关类确认列名），本 WP 交付物改为 CSV 导入器 + 障碍报告。
