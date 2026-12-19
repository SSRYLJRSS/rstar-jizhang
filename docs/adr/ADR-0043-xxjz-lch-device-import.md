# ADR-0043：小星 `.lch` 设备内导入（用户口令）与 LMDB 构建补丁

- 状态：**拟被 [ADR-0088](ADR-0088-standard-tabular-import-and-legacy-removal.md) 取代**（Superseded by ADR-0088 草案，待 owner 书面批准 M-GATE 后于 WP-06 移除 `.lch` 设备内导入与 `vendor/lmdb-master-sys/`；原状态：已实施 I3，决策 1 曾被 ADR-0044 取代）
- 相关：`01-source-import.md` I3、ADR-0010、ADR-0011、ADR-0041、ADR-0042、ADR-0044
- 实施：`crates/rstar-storage/src/importer/{source_package,session}.rs`、
  `crates/rstar-bridge/src/api.rs`、`app/lib/src/pages/xxjz_import_page.dart`、
  `vendor/lmdb-master-sys/`

## 背景

小星 v4.0.8 的 `.lch` 实测是标准 ZIP + WinZip AES-256，单个条目
`v4.0.8_db2`，内容为 ObjectBox 的 LMDB `data.mdb`（ADR-0011 已实测解码）。

云端的 `config` 只有 `{id,name,time}`，是快速同步指针，不是密钥；`我的密钥`
是原版 VIP 激活数据。原版导出/导入代码使用应用内置固定口令，**不存在**
“每个用户一串、保存在云盘的解密密钥”。因此 R星不能假装从云端下载用户密钥，
也不能把内置口令写进代码、文档、日志或提交。

产品目标仍是让用户在自己的设备上完成迁移；这要求 Android 侧也能读 LMDB，
而原 `host-import` 只在宿主构建启用，且 `lmdb-master-sys 0.2.6` 的 build.rs
用宿主 `#[cfg(target_os = "windows")]` 判断平台，交叉编译 Android 时错误注入
`-ladvapi32`，导致最终链接失败。

## 决策

1. **口令只来自用户输入。**（**被 ADR-0044 取代**：空口令时回退旧版
   兼容口令；显式输入仍按用户口令处理。）导入入口要求用户输入自己的导出
   文件口令；Rust 不内置、不推导、不回退任何口令。口令只在本次解密调用中
   存在，不落盘、不写日志/报告/回执。
2. **设备内读取。** 以 `host-import` 特性把 ObjectBox 读取器编进 Android
   bridge；只读打开私有暂存副本，绝不写用户源文件或 LMDB。
3. **包边界。** 只接受单个 `*_db2` 或 `data.mdb` 普通文件条目；归档/展开
   各限 2 GiB、条目数 16；解出文件用固定受控名，不用归档内名字拼路径；
   失败删除半截暂存。
4. **两阶段会话。** `inspect_xxjz_import` 解包/读取/预检并签发 30 分钟一次性
   票据；`reprepare_xxjz_import` 用同一暂存切换活动本（不再要口令）；
   `commit_xxjz_import` 重读暂存，核对文件 SHA-256 与输入摘要后才构建候选并
   走 I2 的硬对账/安全副本/原子替换/回执；`cancel_xxjz_import` 删除暂存。
   同一时间只保留一个来源会话，另选来源/离开页面会释放旧暂存。
5. **照片明确不支持。** `.lch` 只含账本数据库；旧版“图片备份”是另一套专有
   格式。导入时明确提示“图片暂不导入，现有照片保留”，不宣称详情可看图。
6. **云端只读运输。** 登录后只读列出旧「小星记账备份」目录内的 `.lch`，
   下载到应用私有缓存（限额、大小校验）后走同一 inspect/commit；不读取
   `config` 当密钥，不删除/改写云端文件，不把旧目录读取失败伪装成成功。
7. **空库才写种子。** `open_db` 改为仅当 `books` 为空时写默认账本/分类。
   原判据“id=1 是否存在”会在导入来源没有账本 1（如 7/9）后的下次启动插入
   一个额外「日常账本」，破坏整库替换；恢复 `.rstar` 同受益。
8. **构建补丁。** `vendor/lmdb-master-sys` 原样保留 0.2.6（含 LMDB C 源码与
   许可证），仅把 build.rs 改为读取 `CARGO_CFG_TARGET_OS`；版本、特性、
   对外 API 与 C 源码不变。`[patch.crates-io]` 指向该目录。

## 影响

- 新增 bridge DTO：`XxjzBookDto`/`XxjzPreviewDto`/`XxjzCommitDto` 与四个函数；
  FRB 生成物已重生成。
- 导入会整库替换（不合并）：空库也确认；非空库二次确认并保留安全副本。
- 导入成功后当前账本取预检所选；其它来源账本全部保留。
- 旧 `.db`/`.rstar` 恢复路径不变；`.lch` 不复用恢复入口。
- 用户若不知道旧应用口令，设备内导入无法进行；不提供内置口令旁路。

## 备选与否决理由

- **内置固定口令**：用户明确禁止，且会把第三方密钥写进产品；否决。
- **从云端 `config`/`我的密钥`取密钥**：实测不是密钥，属伪实现；否决。
- **只做宿主转换**：无法满足用户自己登录云盘、在手机上恢复的目标；否决。
- **纯 Rust 重写 LMDB 读取**：需重复实现关键 B+tree 解码，正确性风险高于
  修正一个 build.rs；否决。

## 测试与证据

- `cargo test -p rstar-storage --features host-import importer::`：38 通过。
  含合成 AES-256 `.lch` → LMDB → 预检 → 候选 → 发布全链路、错口令、超大
  展开、篡改暂存、切换活动本、暂存清理。
- `cargo test --workspace`：136 storage / 101 bridge / 84 autoparse / 30 android
  / 6 core，全通过（importer 用例需显式 feature，单列如上）。
- `cargo fmt --check`、`cargo clippy --workspace --all-targets -D warnings` 通过。
- `flutter analyze` 无问题；`flutter test` 230 通过；新增导入页组件用例 7 个。
- 双 ABI release 构建通过；jniLibs 已刷新；`LOAD Align=0x4000`；两 ABI 各
  5 个 `Java_com_cxincx_*` 符号。
- `flutter build apk --debug --target-platform android-arm64` 通过。
- Android x86_64 模拟器端到端（合成 `.lch`，用户口令）：导入页预检显示
  3 条明细/2 个账本 → 确认 → 结果“已导入 3 条明细、2 个账本” → 强停重启；
  私有库实测 `books=[7,9]`、`details=3/sum=4200`、活动本 7、
  `integrity_check=ok`、`foreign_key_check` 零行；安全副本与回执存在、
  暂存已清空。重启后仍只有 2 个账本（验证空库种子修复）。
- 未做：用户真实 `.lch`（口令未知）、**真机**导入（未覆盖用户现有安装）、
  云端真实账号下载、断电/磁盘满演练、10k/50k 性能。
