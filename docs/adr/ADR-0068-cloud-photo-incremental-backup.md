# ADR-0068：云盘照片增量备份与删除同步

- 状态：已批准（2026-12-11，owner 同意方案 v3；批次 1–4 已实施，真实云盘/设备验收待 owner 授权）
- 相关：ADR-0019（备份/云盘架构）、ADR-0040/0050（`.rstar` 容器与照片代）、
  ADR-0042（整组恢复日志）、ADR-0027（显式时间区间）
- 方案：`plan-alipan-photo-v3-2026-12-11.md`（批次 1 只做本地索引、显式删除日志、
  epoch 与 Rust 窄接口；不上传、不改 Flutter UI）
- 修订注记（2027-01-01，B1b2）：旧 `.db` 云恢复准备阶段若缺 meta，一次性调用
  `create_ledger_meta` 生成并上传 `R星记账备份/meta/<base>.meta.json`；已有 meta
  （含损坏）绝不覆盖，生成/上传失败回退缺 meta 警告路径；写盘前按 meta 锁定
  manifest 或保守按远端照片总量做空间预检。meta 仍不进备份列表与 prune 计数。
- 修订注记（2027-01-01，B1b2 复核修复）：无 meta 时恢复前空间预检仍保守按
  远端照片总量求和（包含未被该 `.db` 引用的照片），可能挡住照片远多于引用时
  本可完成的恢复；记录为已知取舍，后续如需可拆成下载 `.db` 前查账本大小、
  扫描后按实际引用再查，当前不改安全侧保守口径。

## 背景

云盘目前只备份轻量账本 `.db` 快照；照片只在本机 `rstar-photos/<代>/photos/`
里，换机或 `pm clear` 后无法恢复。需要把被账单引用的照片增量上传到云盘，并在用户
从账单中移除照片后同步删除云端副本。

这个需求有两个危险面：

1. **批量误删**：恢复旧账本、索引丢失、换机后，本地索引与云端/当前引用天然不一致。
   如果把「索引里有、当前账本不引用」当成删除依据，一次恢复就会把云端照片成批删掉。
2. **同名覆盖**：云盘 `create` 的 `auto_rename` 会悄悄生成 `x (1).jpg`，索引记录的
   远端名与实际不符；后续按名删除会删错或留下孤儿。

因此删除必须可追溯到一次用户明确操作，且任何换库都要让同步侧先「只上传、不删除」
地重建状态。

## 决策

1. **删除只认显式操作日志（M1）**
   - Rust 在以下入口**事务提交后**向 `<app support>/rstar-photo-sync/delete-ops.jsonl`
     追加一行：`set_detail_photos_on`、`save_detail_full` 的 `img_json` 分支、
     组合保存的首片 `img_json`、`purge_recycle_on` 的明细物理删除。
   - 只有「本次移除的键在全表（含 `deleted=1`）引用归零」才追加，`source` 限定
     `unbind | purge | file_delete`。
   - 全量扫描差异（索引有、当前不引用）**绝不生成墓碑**，只作为后续 UI 的提示；
     软删、合并、拆分保留 `img_json`，不产生墓碑，只有 `purge` 才归零。
   - 理由：索引丢失或恢复旧库后，扫描差异会把「尚未同步的旧照片」误判成删除；
     显式日志把删除责任锁定在一次用户动作上，最坏情况只是云端留孤儿。

2. **db-epoch 强制 rebase（M2/M9）**
   - Rust 在每次成功换库/导入后写 `rstar-photo-sync/db-epoch.json`
     （`epoch` 自增、`at_ms`、`reason`），覆盖 `.db` 快照恢复、`.rstar` 包恢复、
     小星导入发布，以及启动时实际执行的恢复收敛。
   - 同步开始比较 `db-epoch.epoch` 与 `index.db_epoch`；不一致即 rebase：
     丢弃 `deleted_ms < epoch.at_ms` 的未同步墓碑、按当前引用重建索引状态、
     `suppress_deletes = true`、更新 `db_epoch`。
   - rebase 后的第一轮**只上传不删除**；该轮正常结束后才清除抑制。若该轮崩溃，
     抑制保留，下一轮继续只上传（宁可多传一轮，不能误删）。
   - 理由：`.db` 恢复不换照片代也不改 `CURRENT`，如果只靠目录或索引无法识别
     「账本已回到旧版本」；epoch 是唯一可靠的换库信号。

3. **哈希与 meta 由 Rust 生成（M3）**
   - 新窄接口 `photo_snapshot_scan(db_path, photo_root)`：只读打开快照，解析
     `details.img_json` 引用键（含 `deleted=1`），返回键、引用数、本地路径、
     `sha256`、`size`、`mtime_ms`、是否缺失，以及 `legacy_absolute`、键集哈希、
     当前照片代。解析器与 `photo_count_of` 同语义：从第一个 `[` 做转义/深度扫描，
     字符串里的 `]` 不截断，反转义 `\"` 与 `\\`；**不复用** Dart `parsePhotoPaths`。
   - `create_ledger_meta(db_path, photo_root, manifest_version)` 只对**刚生成的
     快照**计算引用键、`ledger_sha256`、缺失键与键集哈希，写
     `meta/<base>.meta.json`；绝不对活库生成 meta。
   - `photo_key_set_sha256` 只对排序后的 key 集合求哈希，不掺每键哈希，避免
     「manifest 缺键就算不出摘要」。
   - 哈希复用已批准的 `sha2`（流式），不新增 Rust / pub 依赖；Dart 的手写
     one-shot SHA-256 不承担同步哈希。

4. **同名一律 `refuse`，绝不 `auto_rename`（M5）**
   - 同步产物（账本 `.db`、meta、照片）的 `create` 一律
     `check_name_mode: 'refuse'`；已存在时按路径取 `file_id`/size，校验一致后复用，
     不一致才「删旧→重传」；索引记录 `file_id` 与 `remote_name`。
   - 照片的合法键路径视为本应用所有，删旧前必须确认该键在索引中确属旧内容，
     防止 `book_id` 复用后误删。
   - 手动 `.rstar` 上传可保留 `auto_rename`（文件名带时间戳、不参与配对）。

5. **meta 不进云盘列表（M4）**
   - meta 放 `R星记账备份/meta/`；`listFiles` 只认根目录 `.db`/`.rstar`，显式过滤
     `.meta.json`；`prune` 只按 `.db`/`.rstar` 计数，并按 basename 成对删
     `meta/<base>.meta.json`。即使将来落回根目录也必须被列表与 prune 过滤。
   - 理由：meta 是账本旁的附属元数据，不是可恢复备份；把它计进份数会把用户
     真正想保留的账本提前清掉。

6. **本地索引是 Dart 唯一写者的文件**
   - `index.json`（`rstar-photo-sync/v1`）保存设备 id、`db_epoch`、照片状态与墓碑；
     写临时文件 + flush + rename，并保留 `index.json.bak`。
   - `delete-ops.jsonl` 由 Rust 追加，Dart 只消费；`db-epoch.json` 由 Rust 写。
   - SQLite schema 不新增表：索引/墓碑是同步状态而非账务数据，不参与账本事务，
     避免恢复旧库时把同步元数据一起回滚。

## 影响

- 新增 `crates/rstar-storage/src/photo_sync.rs`、`app/lib/src/cloud/photo_sync_index.dart`
  与对应单测；`crates/rstar-bridge/src/api.rs` 新增两个公开窄接口与显式删除钩子，
  需要重生成 FRB 并刷新双 ABI `jniLibs`。
- 公共边界新增：`photo_snapshot_scan` / `create_ledger_meta` 两个 bridge 函数及其 DTO。
  不改现有函数签名、不改 schema、不改 CSV/备份格式。删除日志与 epoch 文件属于新的
  内部同步协议，后续批次才上传。
- 不改真实云盘、设备与 Flutter UI；批次 2 才做网络上传与实测。
- 批次 1 的验收：rebase 后首轮不删、旧 epoch 待删队列被丢弃、只记录显式操作、
  同一内容不同文件名哈希一致、`scripts/gate.sh` 全绿。

## 备选与否决理由

- **扫描差异生成墓碑**：实现简单，但恢复旧库/索引丢失/多设备时会批量误删，否决。
- **Dart 计算同步哈希**：现有实现是一次性手写 SHA-256，非流式，且同步哈希属于
  数据正确性边界，不应由 UI 层承担；`sha2` 已批准，否决。
- **meta 与备份同目录且计数**：会把 meta 当成一份可恢复备份，导致保留清理提前
  删掉有效账本，否决。
- **同名 `auto_rename`**：索引与云端名不一致，删除会失准，否决。
- **新增 SQLite 表存索引**：索引需跨「恢复旧库」存活，放进账本会随恢复回滚，
  且 DBA 事务与同步进度耦合，否决。

> 修订注记：v5 见 [ADR-0112](ADR-0112-rstar-v5-container-configs-and-selective-restore.md)（云端新包 `external_sync` 配对、共享 v1 manifest 不变、`rebase` 固定抑制删除；无已存口令云上传须一次性明文确认，口令读取失败不降明文）。
