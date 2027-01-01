# ADR-0040：便携备份容器 `.rstar`（WinZip AES-256 ZIP）

- 状态：**已批准并实施 B1 容器**（2026-12-02；用户已批准 WinZip AES-256 +
  `zip` `aes-crypto` + 流式 `sha2` 依赖）
  - 2026-12-04：明文 `.rstar` 的禁令由 [ADR-0050](ADR-0050-rstar-optional-encryption.md)
    部分取代；v1 加密包格式与校验规则继续有效。
- 修订/扩展：规则与覆盖入包（`.rstar` v3 加密/v4 明文、manifest 新键、规则恢复与回滚）由 [ADR-0082](ADR-0082-auto-rule-catalog-and-overrides.md) 扩展；v1/v2 既有决策继续有效。
- 修订：流式写包、`manifest.json` 后置、容量上限与压缩比防炸弹、`configs` 排除清单与本地头像入包由 [ADR-0110](ADR-0110-backup-streaming-limits-and-exclusions.md) 修订；容器仍为 WinZip AES-256 ZIP，v1/v2 只读兼容不变。
- 相关：`02-backup-restore.md` B0/B1、B11；ADR-0019、ADR-0030、ADR-0039
- 实施：`crates/rstar-storage/src/backup_package.rs`；B1 只做写/读/验证，
  **不接恢复按钮、不替换主库**（B2 再接）

## 背景

旧备份是裸 SQLite `.db`：无加密、整库含 `configs.alipan_*` 云凭据（B11），
且无法表达照片。云上传/外发需要可独立验证的加密容器；用户明确要求
“WinZip AES-256 的 `.rstar`，不自定义加密”。

## 决策

### 容器

- 标准 **WinZip AES-256（AE-2）ZIP**；不使用 ZipCrypto、SQLCipher、普通 ZIP
  或自定义 AES 字节串。
- 条目固定：
  - `manifest.txt`（自身也加密）
  - `db.sqlite`
  - `photos/NNNNNNNN.bin`（8 位十进制序号）
- 每个条目由 ZIP 库生成**独立随机盐与认证码**；同一内容/口令两次写包
  密文不同。
- 压缩与加密分离：deflate 压缩后再 AES-256。
- 中央目录仍暴露条目名/数量/长度；**不宣称隐藏元数据**。照片条目名不含
  业务信息，原逻辑标识只写进加密 manifest。

### manifest v1（加密条目内的纯文本，逐行 `key=value`）

```text
rstar-backup
version=1
created_ms=<毫秒 UTC>
db_entry=db.sqlite
db_size=<字节>
db_sha256=<64 位小写 hex>
photo_count=<N>
photo=<entry>\t<size>\t<sha256>\t<逻辑标识>
```

- 解析严格：未知键/重复键/行尾 `\r`/非法 hex/计数不符/大小超限一律拒绝。
- 版本不匹配拒绝；未来版本不尝试降级。
- `db_entry` 固定 `db.sqlite`；照片条目名必须是 `photos/8 位数字.bin`，
  **白名单**拒绝路径逃逸与未知条目。

### 口令与密钥

- 口令由用户设置并二次确认（UI 负责），最少 8 个字符；本模块拒绝空/过短。
- ZIP 库按 WinZip AES 协议执行 PBKDF2-HMAC-SHA1（1000 次）+ AES-256-CTR +
  HMAC-SHA1 认证；**不把普通 SHA-256 当 KDF/MAC**。
- 无找回、无内置密钥、无“默认口令”。不同包不共享盐。
- 明文 `.rstar` 不生成；加密失败直接报错，**不降级为明文**。旧版客户端
  只认旧 `.db`，如需交付旧格式必须另行显式生成已脱敏 `.db`（本 ADR 不放行）。

### 凭据与内容

- 写包前：只读打开源库 → `VACUUM INTO` 私有副本 → 删除
  `configs` 中 `alipan_` 前缀全部键 → 再 `VACUUM INTO` 干净文件 →
  `integrity_check`。
- 不写日志/错误信息中的业务内容或口令；错误只带条目名/校验类别。
- 大小上限：manifest 1 MiB、DB 512 MiB、单图 64 MiB、图 1000 张、
  总计 1 GiB；超限拒绝。
- 读包先完整验证条目名/AES-256/大小/SHA-256，再原子落盘 DB；
  照片解出留给 B2 的代目录流程。

## 影响

- 新依赖：`zip =7.4.0`（`aes-crypto`+`deflate`）、`sha2 =0.10`；
  已过 workspace 门与 Android arm64-v8a/x86_64 交叉编译（B1 记录）。
- 旧 `.db` 恢复路径不变；`.rstar` 是新入口，B2 才做内容分流/整库替换。
- 备份列表/云上传需要区分 `.db` 与 `.rstar`（B3）。
- B11 的凭据隔离由写包流程保证；恢复仍不得采纳包内授权键（它们已被删）。

## 备选与否决理由

- 普通 deflate ZIP：无加密，否决。
- 自定义 AES 字节串：无法被第三方工具验证，且违反“不自创加密”，否决。
- SQLCipher 整库加密：与 ZIP 容器/照片打包不匹配，且需要另一套密钥管理，否决。
- 内置固定口令：等于没有用户密钥，且与 I0 的内置秘密红线冲突，否决。
- 明文 `.rstar` 降级：会让用户在不知情下外发未加密账单，否决。

> 修订注记：v5 见 [ADR-0112](ADR-0112-rstar-v5-container-configs-and-selective-restore.md)（v5 容器的单 ZIP 严格 JSON manifest 与分域布局见 ADR-0112；v1-v4 只读兼容保留；v5 加密仍全 AES-256 或全明文，禁止混合）。
