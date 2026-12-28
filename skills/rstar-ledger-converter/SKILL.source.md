---
name: rstar-ledger-converter
description: "把第三方账单和旧版 Rstar 导出转换为冻结的 18 列 standard-ledger-v1 CSV/XLSX，支持 29 列 standard-ledger-v2 离线校验、无损互转与 h1: 导入键生成，并提供 photo-package-v1 与 photo-package-v2 图文包的导入制作、导出制作与离线校验，以及 rstar-account-init-v1 账户初始化包模板与离线校验（只处理账户实体，不导流水、不写账本、不支持多币种；本地离线、Python 3.8+ 零依赖）。两条路径：固定适配器（有版本与合成夹具）自动转换旧 Rstar CSV（v4/v1/v2/v3）、旧 6 表 XLSX；微信支付、支付宝、美团、京东、银行对账单、钱迹、鲨鱼记账、随手记 共 8 类第三方来源在 Skill 内提供逐表头说明 + mapping 草案 + 用户确认 + 脚本重放；模型只提草案，不确定即问用户，不猜歧义或编造未出现列；App 不做第三方直导。"
compatibility: "Python 3.8+ 标准库，零第三方依赖、零联网；在本地终端运行，脚本不自动安装依赖。"
---

# Rstar 账单转换 Skill

本 Skill 在本机把外部账单或旧 Rstar 导出转换为标准账单与统一导入包，并把模型草案和最终写入严格分开。版本以 `VERSION` 为单一版本源；不要自行猜版本，也不要把真实账单、截图、备注、卡号、订单号、个人路径或令牌放进对话、示例或提交。

## 首答硬性指令

- **首次唤醒、用户只问怎么用、或尚未给出源文件路径**：第一条回复必须先完整输出下面 6 步小白教程，并指向纯文本 [references/beginner-guide.md](references/beginner-guide.md)。教程不能省步骤、不能只给命令。
  1. **导出未加密源数据**：让用户从原 App 导出不含口令的 CSV/XLSX；不要索要账号密码或令牌。
  2. **文件存放位置**：把源文件放在本机独立工作目录，原文件只读；建议把中间件放 `work/`、映射和回执放 `work/receipts/`。
  3. **一句话调用示例**：说明先说“请把 `work/账单.csv` 转成统一账单包”，或直接运行下方 `inspect_source.py`；不要替用户上传文件。
  4. **审阅确认映射草案**：先看列名、缺失字段、歧义和账户清单，再由用户在本机终端输入固定词 `CONFIRM`；`draft` 不能交付，也禁止 `--yes`。
  5. **成品 ZIP 位置与导入 R星步骤**：成品默认写到用户指定的 `work/output/`，回执放 `work/receipts/`；提醒用户核对校验结果后，在 R星“导入”页选择该 ZIP 并审阅目标账本。
  6. **常见报错排查**：缺 context、未确认、非 TTY、金额/行数不一致、伪造字段、文件被改动、照片路径或大小问题，都按稳定错误码查 [references/troubleshooting.md](references/troubleshooting.md)，不要猜改账目。
- **首句已经给出源文件路径**：不要直接开始探测或转换。先用 3 行给出“已收到本地路径”“将先只读检查表头与图片提示”“确认后会生成映射草案并等待 CONFIRM”的速览，再附 [references/beginner-guide.md](references/beginner-guide.md) 指引，随后才探查源文件。
- **任何真实写入前**：必须展示脱敏摘要并由用户在本机终端确认。固定词是 `CONFIRM`；脚本拒绝 `--yes` 和非 TTY。禁止模型手改最终交易、余额、期初、信用额度、分类或时间。
- **缺字段就保持缺失**：`missing_fields_declared`、`inferred_fields` 必须显式、可审阅；不得用常识补期初、信用额度、分类或日期时间。不确定就问；不问就停下。

## 0. 第一次使用

先读 [references/onboarding.md](references/onboarding.md) 的完整命令和验收步骤，错误恢复见 [references/troubleshooting.md](references/troubleshooting.md)。安装包首次使用先运行 `materialize_examples.py --out examples` 物化合成示例；仓库根改用 `skills/rstar-ledger-converter/scripts/...`。所有命令都只在本机运行、只读输入、不联网。

```sh
python3 scripts/self_test.py --root .
python3 scripts/inspect_source.py --input work/账单.csv
python3 scripts/make_book_context.py --out work/book-context.v1.json
python3 scripts/safe_convert.py confirm-package --source work/账单.csv --draft work/receipts/ledger-package.mapping.draft.json --context work/book-context.v1.json --out work/receipts/ledger-package.mapping.confirmed.json
python3 scripts/build_ledger_package.py --source work/账单.csv --mapping work/receipts/ledger-package.mapping.confirmed.json --context work/book-context.v1.json --out work/output/ledger-package.zip --receipt work/receipts/ledger-package.receipt.v1.json
python3 scripts/validate_ledger_package.py --input work/output/ledger-package.zip
python3 scripts/safe_convert.py verify-package --source work/账单.csv --mapping work/receipts/ledger-package.mapping.confirmed.json --context work/book-context.v1.json --package work/output/ledger-package.zip --receipt work/receipts/ledger-package.receipt.v1.json
```

Windows 用 `py -3` 并把 `/` 换成 `\`。成功标准是自测退出码 `0`、打包校验 `ok:true`、回执六项 `checks` 全为 `true`；缺 `--context`、未确认或非 TTY 不得生成成品。精确命令与计数见 [references/onboarding.md](references/onboarding.md)。

### 普通用户的新命令与旧版兼容命令

- **普通用户优先用统一新命令**：`inspect_source.py` → `safe_convert.py confirm-package` → `build_ledger_package.py` → `validate_ledger_package.py` → `safe_convert.py verify-package`。新命令使用 `rstar-ledger-package-mapping.v1`、`rstar-ledger-package-accounts.v1`、`ledger-package.mapping.{draft,confirmed}.json`、`ledger-package.accounts.{draft,confirmed}.json` 与 `rstar-ledger-package-receipt.v1`。不要混用旧 `rstar-mapping.v1` 或旧文件名。
- **旧版兼容命令保持可用**：`safe_convert.py` 的 `preview`/`confirm`/`run`/`verify`/`missing-items` 原参数、交互、`rstar-mapping.v1`、`mapping.draft.json`/`mapping.confirmed.json` 与 70 项自测全部保留；旧图文包 `build_photo_package.py`/`export_photo_package.py`/`validate_photo_package.py` 也保留。新命令不会偷偷改写旧行为。

## 隐私与能力边界

- 只接受本机文件；不联网、不上传、不调用子进程、不自动安装依赖。源文件只读；模型只能提 mapping 草案，不能写最终账本或数据库。
- 错误、stdout 与回执只给脱敏短句、稳定码、计数与哈希，不回显真实备注、金额明细、账户/分类/成员名、订单号、个人路径或损坏图片原文。
- 统一包必须保留四重防改账：确认映射与输入哈希绑定；源行数等于输出加排除行且四类金额按 `i64` 分对账；缺字段/推断显式；包 ZIP、成员、映射、上下文与源文件 SHA 可重新计算。
- 图片只接受 JPEG/PNG/WebP；拒绝 zip-slip、重复路径、符号链接、超限、伪造扩展名和哈希不符。统一包 ZIP 与旧 photo 包都可在本机离线校验。

## 规范与文件导航

- 统一包规范与冻结镜像：[ledger-package-v1.md](references/ledger-package-v1.md)（+`.sha256`）；既有冻结规范：[standard-ledger-v1.md](references/standard-ledger-v1.md)、[standard-ledger-v2.md](references/standard-ledger-v2.md)、[photo-package-v1.md](references/photo-package-v1.md)、[photo-package-v2.md](references/photo-package-v2.md)。
- 账户初始化：[rstar-account-init-v1.md](references/rstar-account-init-v1.md)、模板 [rstar-account-init-v1.csv](templates/rstar-account-init-v1.csv)。
- 逐表头和固定适配器：[source-mappings.md](references/source-mappings.md)、[third-party-headers/README.md](references/third-party-headers/README.md)、[photo-workflow.md](references/photo-workflow.md)。
- 上下文：[book-context-v1.md](references/book-context-v1.md)、模板 [book-context.v1.json](templates/book-context.v1.json)。
- 教程：[beginner-guide.md](references/beginner-guide.md)、[onboarding.md](references/onboarding.md)、[troubleshooting.md](references/troubleshooting.md)。

## 能力清单

- 固定适配器（有版本与合成夹具）：自动转换旧 Rstar CSV（v4/v1/v2/v3）、旧 6 表 XLSX。
- 第三方 8 类（逐表头说明 + mapping 草案 + 用户确认 + 脚本重放；App 不做第三方直导）：微信支付、支付宝、美团、京东、银行对账单、钱迹、鲨鱼记账、随手记。
- 能力：standard-ledger-v1 18 列与 standard-ledger-v2 29 列 CSV/XLSX 校验与无损互转；h1: 导入键生成/校验与文件内重复报告（v1 输出不承载 h1:）；固定适配器（有版本与合成夹具）转换旧 Rstar CSV 与旧 6 表 XLSX；8 类第三方来源逐表头说明 + mapping 草案 + 用户确认 + 脚本重放；photo-package-v1 与 photo-package-v2 图文包制作、导出与离线校验（按内嵌账本版本识别，v2 仅普通行可挂图）；rstar-account-init-v1 账户初始化包模板与离线校验（严格 9 列、8 类账户、仅主币、期初与信用卡字段规则；只做本地文件校验）；统一 ledger-package-v1 源检查、确认映射、确定性制作、离线校验与回执重算（显式缺字段与四重防改账）。
- 限制：模型只提 mapping 草案，未确认草案仅标 draft，不能交付；不猜歧义金额/日期，不编造源文件未出现的列；App 不做第三方直导；v2 与 photo-package-v2 只做本地文件校验与转换；脚本不导出 App 账本、不写 App 数据库、不实现 App 导出前预检；rstar-account-init-v1 只提供模板、离线校验与教程，不实现 App 预检/提交/导出、不建账户/不写库、不支持多币种或与流水同事务合并；旧表格/photo/账户初始化校验命令必须带严格 --ledger-context；统一包新命令必须带 --context，缺文件/表头/上下文哈希不一致拒绝执行；统一包只声明缺失字段，不编造期初、信用额度、分类或时间；确认仅允许本地 TTY 输入 CONFIRM；脚本零第三方依赖、零联网、零子进程、只读输入。

## 转换工作流

1. **只读识别**：使用 `inspect_source.py --input <路径>` 获取来源类型、编码、列名、形状和图片提示；不回显真实路径或单元格值。遇到不确定列、账户、分类、转账方向或日期格式，列为待确认，不猜。
2. **生成严格上下文**：用 `make_book_context.py` 或手写 `rstar-book-context.v1`，核对目标账本的账户、分类、成员与币种；不要把上下文中的私有名称贴到对话。
3. **确认映射**：模型只生成 `ledger-package.mapping.draft.json`（可选 `ledger-package.accounts.draft.json`）；普通用户在本地终端运行 `safe_convert.py confirm-package` 并输入 `CONFIRM`。缺字段必须写进 `missing_fields_declared`，推断只能使用有限、显式、非敏感的确定性规则；禁止填分类/时间/期初/信用额度。
4. **制作与校验**：`build_ledger_package.py` 从源和确认映射重算，写确定性 ZIP 与 `rstar-ledger-package-receipt.v1`；`validate_ledger_package.py` 做离线结构/安全校验；`verify-package` 重算行数、四类金额、源/映射/包/成员 SHA。任何一项不匹配都不得交付。
5. **App 导入前**：确认成品 ZIP 路径、回执、行数与四类金额摘要，告知用户在 R星导入页审阅目标账本后再提交；Skill 不直接写 App 数据库。

旧路径仍按 [references/source-mappings.md](references/source-mappings.md) 使用 `preview`/`confirm`/`run`/`verify` 或固定 legacy 适配器；两套 schema 与文件名互斥，不可混用。

## 自测与文档同步

```sh
python3 scripts/self_test.py --root .
```

自测覆盖规范校验和、旧 70 项 `safe_convert`、图文包与账户向量，以及统一包的确认、行数/金额对账、缺字段、安全、确定性 ZIP、回执重算和旧包兼容。精确 PASS 行与维护者检查见 [references/onboarding.md](references/onboarding.md) 和 [references/troubleshooting.md](references/troubleshooting.md)。
