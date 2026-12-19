# ADR-0010：WP-02 导入器新增依赖 heed / flatbuffers / clap

- 日期：2026-11-28
- 状态：**拟被 [ADR-0088](ADR-0088-standard-tabular-import-and-legacy-removal.md) 取代**（Superseded by ADR-0088 草案，待 owner 书面批准 M-GATE 后于 WP-06 移除 `heed`/`flatbuffers`/`clap` 与 `host-import`）
- 决策：
  - `xxjz-storage` 新增 feature `host-import`，门控依赖：
    - `heed = "0.21"`（LMDB 只读绑定，读 ObjectBox `data.mdb` 副本）。
  - `flatbuffers = "25"` 仅作 dev-dependency：在单测中用其底层 builder API
    构造规范 FlatBuffers 缓冲区，与自研最小解码器互验。
  - `xtask` 新增依赖 `clap = { version = "4", default-features = false, features = ["std", "derive", "help"] }`（`import --src --out` CLI 参数解析）。
- 理由：
  - WP-02 导入器必须以只读方式打开 LMDB 副本并遍历默认库；heed 是 Rust 生态最
    成熟的 LMDB 绑定（bundled C 源码，交叉编译零配置），与 GOALS.md「PC 先跑通、
    同一代码进 App」一致；
  - ObjectBox 值是 FlatBuffers 表，但 flatbuffers crate 无公开的「按 vtable 槽位
    通用读取」API（其读取入口 `get_root` 需要生成代码的 Follow 实现）；
    实测后按 ADR-0010 预案回填：crate 内自研约百行 schema-less 解码器
    （`importer/flatbuf_decode.rs`），crate 只用于测试期构造缓冲区；
  - clap 为 xtask 子命令参数提供声明式解析；关默认特性（color/suggest 等）控制体积。
- 影响：
  - PC 端构建（host-import 开启时）多出 LMDB 组件；Android 端默认不开启该 feature，不进 APK。
  - heed 打开环境需 `unsafe`（内存映射），在 importer 模块按块 `#[allow(unsafe_code)]` 并注释：只读、仅对副本操作。

