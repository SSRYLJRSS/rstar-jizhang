# 证据采集与测试设备清理

本页说明如何在不接触真实账单 / 真实数据的前提下，为 R星记账规则包 v1 采集结构化证据。规范语义见
[rule-pack-v1.md](../../../docs/rules/rule-pack-v1.md)；操作流程见
[authoring-tutorial.md](authoring-tutorial.md)。

## 基本原则

- **只用测试设备与合成数据**：使用专用测试机/模拟器与你自己安装的合成测试应用（包名示例
  `com.example.demo.*`），页面文本、商户、金额、订单号、账户、时间都用合成值。
- **不碰真实数据**：不对真实支付/银行/记账 App 的真实账单页面取证；不读取、不导出、不提交真实账单、
  原始截图、真实订单号、账号、凭据、令牌、个人路径。不要用“打码”代替合成——规则与 fixture 一律写合成文本。
- **不改原 App / 不清用户数据**：不安装覆盖、不清数据、不改库；对非自有的应用只做最小只读观察，且仅限
  合成页面场景；测试结束不要清用户真实设备上的数据。
- **最小取证、用完即删**：只采集规则需要的字段（文本、activity、versionName/versionCode、通知标题/正文、
  OCR 行文本与坐标），不保存整屏截图到仓库；取证后删除 `/sdcard/window.xml` 与本地临时文件。

## 版本证据（versionName / versionCode）

在测试设备执行 `adb shell dumpsys package <你安装的合成包名>`，读取 `versionName=` 与 `versionCode=`。
合成示例：

```text
Packages:
  Package [com.example.demo.pay] (a1b2c3d4):
    versionCode=100 minSdk=24 targetSdk=34
    versionName=8.0.50
    codePath=/data/app/~~synthetic==/com.example.demo.pay-synthetic==/base.apk
```

- 记录 `name = "8.0.50"`、`code = 100`，写入模拟 fixture 的 `versionName` / `versionCode`。
- 未知版本 fixture：`versionName` 用 `""` 或全空白，`versionCode` 用 `-1`（运行时归一为无证据）。
- 版本证据规则：`versionName` 经 ASCII trim 后非空才算有 name 证据；`versionCode >= 0` 才算有 code 证据。
  约束组需要某种证据但缺失时不参与自动匹配；未知版本只会匹配通用组（无 `version` 的规则）。
- 同一合成应用可安装两个版本（例如 `8.0.50` / `100` 与 `8.1.0` / `300`）来验证多版本组与手动选择，但只
  在测试设备上进行。

## a11y（无障碍页面文本）

1. 在测试设备打开合成应用的合成页面（如“支付成功”页面，文本用合成值：`支付成功`、`金额`、`12.34`、
   `商户`、`示例商户`）。
2. 读取页面节点文本与顺序。可用合成页面自己的调试输出，或只读导出当前窗口结构（测试设备）：
   - `adb shell uiautomator dump /sdcard/window.xml`（仅限合成页面）
   - `adb pull /sdcard/window.xml <本地临时目录>/window.xml`
   - 从 XML 的 `text` 属性提取文本，按屏幕从上到下 / 从左到右排序，同时记录含包名的 `activity`（或从
     `adb shell dumpsys window` 的当前焦点窗口读取合成应用 activity）。
3. 去掉与规则无关的系统 UI / 状态栏文本；只保留页面业务文本，用于 fixtures 的 `texts`（数组顺序就是匹配
   顺序，`a11y` 保持原序）。规则里的 `activityIds` 使用合成 activity 字符串。
4. 若页面含 `label：value` 或“标签行 + 值行”形态，记录每行完整文本（不要擅自 trim 中间空格），便于验证
   label/pair 的 `nextLine`/`sameLine`/`nextText` 行为。
5. 清理：`adb shell rm -f /sdcard/window.xml`，删除本地拉取的 XML 与临时目录。

## notice（通知）

1. 使用合成测试应用在测试设备发送合成通知（标题/正文均用合成文本，例如标题 `示例收款`、正文
   `收款到账 金额 88.00`），不要从真实支付通知取证。
2. 记录标题为 `texts[0]`，其余正文文本按运行时约定合并（fixture `texts` 中第一项是标题，后续项会被以
   单个 ASCII 空格连接成正文；空标题允许，保留 `texts[0] = ""`）。
3. 注意通知内容闸门：状态类/拒绝类词与营销类词会拒绝普通订阅通知（见规范 §4.9 与 `rule-pack-v1.md`），
   用合成通知覆盖“正常支付成功”“拒绝状态”“纯营销”“支付词覆盖营销尾巴”等分支即可。
4. 清理：在通知栏清除测试通知，删除本地记录的临时文本。

## ocr（截图文本行与坐标）

1. 在测试设备对合成页面截图（只截合成应用页面），用你本地的合成 OCR 流程或手工标注得到文本行及坐标：
   `text`、`left`、`top`、`right`、`bottom`、`confPermille`。坐标用同一坐标系且保持整数；运行时按
   `(top, left)` 稳定排序后取文本序列。
2. 在 fixture 的 `lines` 中写入这些行（`ocr` 模式只读 `lines`，不读 `texts`）；例如：

   ```json
   "lines": [
     {"text": "账单详情", "left": 10, "top": 10, "right": 200, "bottom": 40, "confPermille": 990},
     {"text": "金额", "left": 10, "top": 50, "right": 80, "bottom": 80, "confPermille": 990},
     {"text": "45.60", "left": 10, "top": 90, "right": 120, "bottom": 120, "confPermille": 990}
   ]
   ```

3. 验证识别顺序：当 `top` 相同或文本行乱序时，模拟器仍按 `(top, left)` 稳定排序；可构造同坐标的行验证
   保持相对顺序。
4. 列表页拦截：含“账单列表/全部账单/筛选/本月账单/搜索”或 `transactions`/`filter` 且含至少两行金额特征
   的 `lines` 会被判定为列表页（`list_page`），不要在列表页规则上纠结。
5. 币种：`ocr` 规则默认 `CNY`；非 CNY 账本须显式写 `emit.currency`。非法 ISO/空白 → `ocr_invalid_currency`；
   合法但不等于账本主币 → `ocr_currency_mismatch`（见 [troubleshooting.md](troubleshooting.md)）。
6. 清理：删除测试截图、OCR 原始输出与本地临时 JSON；不要把截图提交到仓库。

## 隐私与提交前检查

- 仓库/文档/对话/第三方服务中不得出现真实账单、原始截图、真实商户/订单号/账户、真实令牌、个人路径。
  规则与 fixture 全部使用合成数据，包名使用 `com.example.*`、域名使用 `*.example.invalid`。
- 规则包元数据 `updateUrl` / `checkUpdateUrl` / `supportUri` 不要带查询串中的 token 或签名；日志与错误只保留
  脱敏 URL（scheme+host+path，隐藏 query/fragment 与疑似 token 段）。
- v4 明文备份包含规则覆盖、订阅及 `sourceUrl` / `updateBaseUrl` 等 URL，任何拿到文件的人可读；备份不携带
  token，但仍需向用户明确提醒。不要把真实备份文件或其片段贴进 issue/对话/提交。
- 只写合成示例到 `templates/` 或你自己的私有草稿；不要把规范、示例或测试向量复制进 `skills/`（打包器会
  从仓库唯一源逐字节复制）。

## 清理清单（取证后逐项勾选）

- [ ] 测试设备：`adb shell rm -f /sdcard/window.xml`；删除测试截图与临时 OCR 输出。
- [ ] 本地：删除 `adb pull` 拉取的 XML、截图、OCR 输出、临时 pack / fixture / overrides JSON、临时解压 zip
      目录与测试脚本生成的中间文件。
- [ ] 测试设备：如为本次测试创建的合成账号/合成测试应用，可按测试设备维护流程卸载或清空其测试数据（不要
      触碰用户真实应用的账本或数据）。
- [ ] 确认规则、fixture、日志与提交中没有真实文本、真实订单号、真实商户、凭据/令牌、本机绝对路径或截图。
- [ ] 确认 `docs/rules/rule-pack-v1.md` 字节未改动（只通过打包器复制规范）；需要变更规范语义时走 ADR 流程，
      不要在技能或工具里私自改规范。
