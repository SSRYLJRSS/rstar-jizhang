# ADR-0009：xxjz-storage 引入 rusqlite 0.37（bundled）

- 日期：2026-11-28
- 决策：`xxjz-storage` 依赖 `rusqlite = { version = "0.37", features = ["bundled"] }`。
- 理由：WP-01 存储层需要 SQLite（ADR-2 已定：rusqlite bundled 单文件 `ledger.db`）；
  `bundled` 特性内嵌 SQLite 源码，免系统依赖、Android 交叉编译零额外配置。
- 影响：体积增大约 1~2 MB；与 GOALS.md ADR-2 一致，无新决策偏离。
