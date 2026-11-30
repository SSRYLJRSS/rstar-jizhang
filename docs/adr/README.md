# ADR 索引

> 架构决策记录。编号只增不改；推翻旧决策时新增一条并在旧条目标注「被 ADR-xxxx 取代」。
> ADR-1~8 是项目启动期的决策，已并入 ADR-0009 起的正式记录体系（早期内容见 `docs/history/CHANGELOG.md`）。
> 注：旧 ADR 正文里的「AGENTS §N」指当时版本的章节号，现行约束以根目录 `AGENTS.md` 为准。

| 编号 | 决策 | 状态 |
|---|---|---|
| [0009](ADR-0009-rusqlite.md) | 存储层用 rusqlite 0.37（bundled），单文件 `ledger.db` | 生效 |
| [0010](ADR-0010-importer-deps.md) | ObjectBox 导入器依赖 heed / flatbuffers / clap（host-only） | 生效 |
| [0011](ADR-0011-objectbox-lmdb.md) | ObjectBox LMDB 磁盘格式实测结论（解码依据） | 生效 |
| [0012](ADR-0012-eframe-android.md) | eframe/egui + NativeActivity 集成与 JNI 选型 | 被 0016 取代（代码为 legacy） |
| [0013](ADR-0013-ime-result.md) | IME/中文输入验证结果 | 生效 |
| [0014](ADR-0014-wp05-ui-host-preview.md) | 旧 UI 宿主预览与平台门控 | 随旧 UI legacy |
| [0015](ADR-0015-csvio-storage-log.md) | storage 引入 log 依赖 | 生效 |
| [0016](ADR-0016-flutter-ui.md) | UI 迁移 Flutter + flutter_rust_bridge，Rust 后端零重写 | 生效（现行） |
| [0017](ADR-0017-ui-language.md) | UI 语言与设计系统（M8 重做基线） | 生效 |
| [0018](ADR-0018-schema-v2.md) | schema v2：标签颜色/商家地址/明细优惠·手续费·地址 | 提议（待实施） |
| [0019](ADR-0019-backup-cloud.md) | 备份/恢复/阿里云盘同步架构 | 生效 |
| [0020](ADR-0020-auto-overlay.md) | 自动记账确认悬浮窗用原生 View | 生效 |
| [0021](ADR-0021-accessibility-filter.md) | 无障碍事件白名单 + 包级节流（修 ANR） | 生效 |
| [0022](ADR-0022-rename-rstar.md) | 品牌改名 R星记账 / Rstar，保留旧数据只读兼容 | 生效 |
| [0023](ADR-0023-alipan-builtin-client.md) | 阿里云盘凭据内置（终端用户零配置） | 生效 |
| [0024](ADR-0024-overlay-category-picker.md) | 悬浮窗分类「更多 + 常用替换」 | 生效 |

## 新增 ADR 的最小格式

```md
# ADR-00xx：标题
- 状态：提议 / 生效 / 被取代
- 背景：为什么要做这个决定（问题、约束）
## 决策
## 影响（迁移、兼容、测试）
## 备选与否决理由
```
