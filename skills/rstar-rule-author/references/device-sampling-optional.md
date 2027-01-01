# R星开发者通道真机采集速查

主流程第 3 步用本页：让用户在自己的手机上打开 R星记账，进入「设置 → 通用 → 关于上方『开发者选项』」
开启「真机采样通道」（默认关；开总开关即常驻回环服务，不需要每次手点悬浮胶囊），再由电脑通过本机
`adb forward` 访问 R星回环采集端口。**本机处理、不收集不上传**：不修改手机上的 App、账本或系统设置，
不安装软件、不创建模拟器或测试 App；采完立即清理原始临时物和通道缓存，并在写入规则/fixture 前完成脱敏。
Skill 自带脚本不调用 adb，文件名保留历史叫法。主流程正文不含 adb 字样，本页的命令只在用户明确同意后使用。

> **同意前置（全页适用）**：**用户未明确同意前，本页的 adb 命令一句都不提、一条都不用。**触发条件只有两个：
> 用户把 R星「开发者选项」页显示的连接命令（以页面实际端口为准，默认 `18765`，被占用时顺延到
> `18766..18796`）原样复制贴给 Agent，或用户明确回复同意。满足后**仅执行一次按页面实际端口的只读
> `adb forward tcp:<端口> tcp:<端口>`**，同会话后续只读采集（`curl` 本机回环）不再重复问；**严禁**
> `adb shell input`、`uiautomator`、`screencap`、`push`、`pm`、`dumpsys` 等任何其它手机操作或推送命令。
> 用户未同意时改用粘贴脱敏文本或 `make_fixture.py` 合成样本，并如实告知需要用户自己开权限。

## 1. 连机与包名识别（只读）

先请用户**自己**准备好手机：数据线连电脑、手机打开「开发者选项 → USB 调试」、弹窗点「允许」。这一步只做
人话引导，Agent 不代开、不点屏。到「同意前置」满足（用户贴出连接命令或明确同意）后再执行：

```sh
adb devices
```

看到 `<序列号> device` 即可。`unauthorized` 让用户重新确认手机上的授权弹窗；列表为空就检查数据线、
USB 模式与驱动。无需 Root、无需模拟器。

用户只说软件名时，先按常见包名查；同意后才可用以下命令列出或查询包名（均只读）：

```sh
adb shell pm list packages
adb shell dumpsys activity activities | grep mResumedActivity
adb shell dumpsys window | grep mCurrentFocus
adb shell dumpsys package <包名>
```

- 让用户打开该 App，取 `mResumedActivity` / `mCurrentFocus` 对应组件名里 `/` 前的包名，任一行有效即可
  （Windows PowerShell 把 `grep` 换成 `Select-String`，或直接看输出全文）。
- `dumpsys package` 用于确认 `versionName` / `versionCode`，供规则的版本条件参考；无版本差异时不加 `version`。

## 2. 打开 R星开发者通道

1. 在用户手机上安装并打开 R星记账；进入「设置 → 通用 → 关于上方『开发者选项』」。
2. 打开「真机采样通道」总开关（默认关；重启 App 或无障碍断开自动关），确认页面显示「当前端口」。
3. 确认权限状态里的「无障碍服务」为运行中；没有运行就点「去开启」并在系统设置里启用。
4. 需要采通知时，打开「持续监测通知」子开关，并确认「通知使用权」已开启。
5. 需要采 OCR 时，确认「本机 OCR」显示可用；仅 Android 12+ 且 arm64 设备可用。

通道开启且无障碍服务运行时，手机侧会出现悬浮胶囊。通道只监听 `127.0.0.1`，无 Token、不联网、不落盘，
事件只保留最近 20 条内存队列；关闭开关、重启 App 或无障碍断开会清空缓存与队列。**不持久化**：开关关掉、
重启 App 或无障碍断开都会自动清空且不会自动重连，下次要重新开开关；电脑侧常驻拉取若开了后台循环轮询，
采完务必关开关，避免后台轮询耗电。

## 3. 端口转发与连通性

仅在「同意前置」满足后执行**一次**，端口按「开发者选项」页显示的「当前端口」：

```sh
adb forward tcp:18765 tcp:18765
curl -sS http://127.0.0.1:18765/
```

根路径返回服务名、实际端口与可用端点。若设备上的 `18765` 被占用，R星会依次尝试后续端口（最多 32 个，
即 `18765..18796`），并在开发者选项显示实际端口；按实际端口转发，例如：

```sh
adb forward tcp:18766 tcp:18766
```

若电脑本机端口被占用，可把本机端口换成别的值，转发到设备实际端口，例如
`adb forward tcp:18766 tcp:18765`，再请求 `http://127.0.0.1:18766/`。`adb forward --list` 查看现有转发，
`adb forward --remove tcp:<端口>` 移除。**同会话只问一次、只转发一次**，之后只读采集直接请求回环即可。

通道开不了或连不上时，按顺序检查：开发者选项总开关是否开启、无障碍/通知权限是否开启、用户是否允许了
USB 调试、转发端口是否指向实际端口、请求的端口是否与开发者选项一致。**不要把采集流程退回 adb 截图或
系统界面 dump 模拟**（`screencap`/`uiautomator` 一律禁止）。

## 4. 胶囊操作与三种采集方式

### 常驻采样通道 vs 手点胶囊

| 场景 | 是否常驻 | 对缓存与事件队列的影响 | 说明 |
|---|---|---|---|
| 开总开关 + 电脑 `POST /capture` | 是（回环服务常驻） | 只刷新 `sLatest` 快照，`publish=false` **不推入 `/events`** | 不用手点胶囊，电脑可随时拉 a11y/ocr |
| 手点悬浮胶囊（单击 a11y / 长按 OCR） | 是 | 同时写 `sLatest` 并 `publishEvent` 推入 `/events` | 用户手点只是另一种触发方式；通知自动入队 |
| 开「持续监测通知」 | 是 | 目标 App 的新通知自动推入 `/events` | 队列仅 20 条，满了顶掉旧事件，要及时拉 |

- 用户总以为「必须手点胶囊才会发数据」：说明开开关后电脑就能主动拉取，手点只是用户侧的一种触发方式。
- `GET /latest?depth=N`：当请求深度大于缓存 `depthUsed`（或缓存不是 a11y）时会**触发一次 a11y 重采**并
  更新缓存，**不是纯读**；需要旧快照原样时不要带更大的 `depth`。
- 通知队列有界：`/events` 事件队列只保留最近 20 条，NDJSON 流队列 64 条，满后静默丢最旧的；高频通知
  会冲掉支付通知，采通知后要尽快拉取。
- OCR 返回的 `activity` 可能滞后：它读的是上次窗口切换事件的缓存，WebView/小程序切页可能仍是旧值，**不要**
  用 OCR 返回的 `activity` 写 OCR 规则条件（OCR 规则本就不读 activity）。

采集到的完整 JSON 先原样保存到本机 `work/raw/`，不要上传或写入规则。macOS / Linux：

```sh
mkdir -p work/raw
```

Windows PowerShell：

```powershell
New-Item -ItemType Directory -Force work/raw | Out-Null
```

### a11y（默认方式，全量可读 JSON）

用户把目标 App 切到前台，单击悬浮胶囊，或由电脑触发（常驻通道，无需手点）：

```sh
curl -sS -X POST http://127.0.0.1:18765/capture -o work/raw/capture-a11y.json
```

Windows PowerShell 用 `curl.exe` 调用系统 curl：

```powershell
curl.exe -sS -X POST http://127.0.0.1:18765/capture -o work/raw/capture-a11y.json
```

- 默认深度 `24`（覆盖线上普通页 12 层与微信红包页 24 层）；可带 `?depth=1..64` 调深，越界会钳制到
  `[1, 64]`。
- 默认最多 400 个有效节点，可带 `?maxNodes=1..800`；遍历有 800ms 软限时。
- 返回 `nodes[]`（每个节点的 `depth/text/contentDescription/hint/viewId/className/bounds/visible`）与
  `rstarTexts[]`（按 R星线上规则得到的扁平文本），以及顶层
  `package/activity/versionName/versionCode/capturedAtMs/hour/utcOffsetMs` 和 `meta`。
- `GET /latest` 返回最近一次缓存快照；`GET /latest?depth=40` 在缓存不是 a11y 或请求深度大于缓存
  `depthUsed` 时，按新深度重新采一次并更新缓存（见上「重采」说明）。
- a11y 失败或采不到预期文字时**逐页试探**：每个页面单独从 `?depth=40` 试到 `?depth=64`，不要用一页的深度
  推断所有页面。

深度重试示例：

```sh
curl -sS -X POST "http://127.0.0.1:18765/capture?depth=40" -o work/raw/capture-a11y-d40.json
curl -sS -X POST "http://127.0.0.1:18765/capture?depth=64&maxNodes=800" -o work/raw/capture-a11y-d64.json
```

### notice（通知旁路）

先开启「持续监测通知」并确认通知使用权；让目标 App 触发一条新通知，**尽快**取事件队列（20 条满了会顶掉
旧事件）：

```sh
curl -sS http://127.0.0.1:18765/events -o work/raw/events.json
```

返回 `{ok, schema, count, events:[...]}`，队列最多 20 条。每个事件对象（`events[]` 元素）的字段层级如下，
其中 `rstarTexts` 与 `notification` 同级、位于事件顶层：

```json
{
  "ok": true,
  "schema": 1,
  "seq": 1,
  "mode": "notice",
  "capturedAtMs": 1767320400000,
  "package": "com.example.pay",
  "activity": "",
  "versionName": "1.0.0",
  "versionCode": 100,
  "hour": 12,
  "utcOffsetMs": 28800000,
  "rstarTexts": ["支付成功", "¥12.34"],
  "notification": {
    "key": "0|com.example.pay|1|null|...",
    "postedAtMs": 1767320400000,
    "title": "支付成功",
    "text": "¥12.34",
    "bigText": "",
    "subText": "",
    "textLines": [],
    "body": "¥12.34"
  },
  "meta": {"watched": false}
}
```

需要持续跟新事件时可用 `GET /events?stream=1` 或请求头 `Accept: application/x-ndjson`（NDJSON 流）；
流上带 `?depth=40` 会在流存活期间把胶囊单击的默认深度临时设为该值，断流或关开关后恢复 `24`。通知规则
配方与 `notification_gate` 拒绝词见 [v2-authoring-guide.md](v2-authoring-guide.md) 与
[troubleshooting.md](troubleshooting.md)。

**注意：`/capture` 只接受 `mode=a11y|ocr`；通知不走 `/capture?mode=notice`，传该值会返回
`bad_mode`。**

### ocr（本机截图识别）

长按悬浮胶囊，或由电脑触发（常驻通道）：

```sh
curl -sS -X POST "http://127.0.0.1:18765/capture?mode=ocr" -o work/raw/capture-ocr.json
```

成功返回 `lines:[{text,left,top,right,bottom,confPermille}]`、`imageWidth/imageHeight` 与
`meta:{captureMs,ocrMs,watched}`。仅 Android 12+ 且 arm64 可用；胶囊会在截屏前隐藏，识别完成后恢复。
OCR 手动触发**不与自动通知重复**：同一笔若通知规则已覆盖，不要再叠一条 OCR 规则。返回的 `activity`
可能滞后，不要据此写 OCR 规则条件。不可用时返回 `{ok:false,schema:1,error,message}`，按错误码处理：

| 错误码 | 含义与对人话术 |
|---|---|
| `api_below_31` | 系统低于 Android 12；告诉用户「本机暂不支持 OCR（需要 Android 12 或更高版本）」，不要退回 adb 截图 |
| `no_arm64` | 设备不是 arm64；告诉用户「本机暂不支持 OCR（需要 arm64 设备）」，不要退回 adb 截图 |
| `engine_unavailable` | OCR 引擎不可用；告诉用户「本机暂不支持 OCR」，不要退回 adb 截图 |
| `secure_window` | 当前页面禁止截屏；告诉用户该页无法 OCR |
| `keyguard_locked` | 手机锁屏；请用户解锁后重试 |
| `busy` | 正在处理上一次识别；稍后重试 |
| `service_disconnected` | 无障碍服务未连接；回到开发者选项检查权限与开关 |
| `capture_failed` | 截屏或识别失败；可重试，持续失败时如实告知 |

## 5. 判读 `meta`、截断重试与错误

a11y 返回的 `meta` 字段：

| 字段 | 判读 |
|---|---|
| `rootKind` | `active_window` / `application_window` / `none` |
| `depthUsed` | 本次实际请求深度（默认 24，范围 1..64） |
| `maxDepth` | 通道硬上限 `64` |
| `maxDepthReached` | 完整 `nodes[]` 遍历实际到达的最大深度（不是线上文本截断信号） |
| `rstarDepthLimit` | 线上 `rstarTexts[]` 采集使用的深度上限：普通页 12，微信红包页 24 |
| `rstarTruncated` | 线上 `rstarTexts[]` 是否被 80 条上限或 `rstarDepthLimit` 截断（线上截断信号） |
| `truncated` | 完整节点遍历是否被深度、节点数或时间预算截断 |
| `nodesTruncated` | 是否达到 `maxNodes` 节点上限 |
| `reason` | `ok` / `depth_limit` / `node_limit` / `time_budget` / `empty_tree` / `self_or_system_ui` |
| `watched` | 当前包是否在 R星监听集合中（供规则参考） |

当前 Card 1 JSON 没有 `rstarMaxDepthReached` 字段，不要编造或依赖它。`rstarDepthLimit` 只是线上
`rstarTexts[]` 采集的深度上限；`maxDepthReached` 属于完整 `nodes[]` 遍历，深层空容器也会让它超过
`rstarDepthLimit`，因此不能把 `maxDepthReached` 和 `rstarDepthLimit` 直接比较来判断线上截断。

判读顺序：

1. `meta.truncated=true`，或 `reason` 为 `depth_limit`/`node_limit`/`time_budget`，或返回内容里找不到预期
   文字：先用 `?depth=40` 重试，再用 `?depth=64`；若 `reason=node_limit` 同时加 `maxNodes=800`。
2. 重试后仍采不全，就用大白话告诉用户「页面太深或节点太多，这次没采全」，不要假装已经采到完整内容。
3. 线上 `rstarTexts[]` 的截断只看 `rstarTruncated`（来自 `AccessibilityTexts.collect`，在文本达到 80 条
   上限或节点到达 `rstarDepthLimit` 仍有子节点时为 true）。若 `rstarTruncated=true`，说明页面超出 R星
   线上读取深度；可改用 `notice`/`ocr` 采集，或在交付时明确标注限制。
4. `ok:false` 时先看 `error` 与 `message`，按上表或以下错误处理，不要静默吞掉。

常见 HTTP/通道错误：`bad_mode`（`/capture` 的 mode 只能是 `a11y` 或 `ocr`）、`method_not_allowed`（`/capture`
只支持 POST，`/latest`、`/events` 只支持 GET）、`no_snapshot`（还没有缓存，先触发一次采集）、`not_found`、
`bad_request`、`service_disconnected`、`timeout`。`time_budget` 是遍历达到 800ms 软限时主动收尾，
应提醒用户页面过大或系统繁忙，可稍后重试并检查是否仍被截断。

## 6. 脱敏转成 `.case.json`

1. **先留原始物**：把完整 JSON 原样保存到本机 `work/raw/`（上文的 `-o` 已保存）；不要在脱敏前覆盖原文件，
   也不要把原始 JSON 或真实文本上传、粘贴到云端或写进对话/报告/提交。
2. **按方式映射到 fixture**：
   - `a11y`：`fixture.mode="a11y"`，`fixture.texts` 取脱敏后的 `rstarTexts`（或按 `nodes` 顺序提取的文字），
     `lines` 为空数组；`nodes` 的节点/文本结构用于核对规则顺序。
   - `notice`：`fixture.mode="notice"`，`fixture.texts` 取事件顶层的 `rstarTexts`（与 `notification`
     同级，已含标题与正文行；也可从 `notification.title`/`body` 整理后脱敏），`lines` 为空数组；
     `activity` 没有时写空字符串。
   - `ocr`：`fixture.mode="ocr"`，`fixture.lines` 取脱敏后的 `lines[]`，保留每条
     `left/top/right/bottom/confPermille` 坐标与置信度结构，`texts` 为空数组。
3. **脱敏与固定时间**：真实金额、商户、姓名、账号、订单号、通知标题/正文、令牌、真实时间戳一律替换为
   占位值（如 `¥12.34`、`示例商户`、`ORDER-EXAMPLE-0001`、`用户示例`）；`package`/`activity`/
   `versionName`/`versionCode` 保留目标 App 的规则匹配信息（自造样本用 `com.example.*`），`nowMs` 用固定
   合成时间戳（如 `1767320400000`），`hour` 用 `12`，`utcOffsetMs` 用 `28800000`，并补
   `ledgerCurrency: "CNY"`。保留文本顺序、节点结构和 OCR 坐标。
4. **写成 `.case.json`**：最小形状如下（`expect` 可先省略，跑出结果后再补期望）：

```json
{
  "id": "devbridge-synthetic-a11y",
  "template": "v2-minimal-custom-app.json",
  "fixture": {
    "mode": "a11y",
    "package": "com.example.pay",
    "activity": "com.example.pay.PayResultActivity",
    "versionName": "1.0.0",
    "versionCode": 100,
    "nowMs": 1767320400000,
    "hour": 12,
    "utcOffsetMs": 28800000,
    "ledgerCurrency": "CNY",
    "texts": ["支付成功", "¥12.34", "示例商户"],
    "lines": []
  },
  "overrides": {}
}
```

5. **模拟校验**：

```sh
python3 scripts/simulate_rule_pack.py --pack work/pack.v2.json --fixture work/fixtures/pay-success.a11y.case.json --summary
python3 scripts/simulate_rule_pack.py --pack work/pack.v2.json --batch work/fixtures/ --check-expect --summary
```

先确认正例命中、反例不命中，再把实际期望写进 `expect` 后用 `--check-expect` 回归；命令与退出码说明见
Skill 主流程第 4 步与 [troubleshooting.md](troubleshooting.md)。

暂未连机时，可让用户粘贴脱敏文本或用 `make_fixture.py` 生成合成样例，交付时标「待真机验证」。

## 7. 清理清单

采完与真机测试结束后立即执行并告知用户已清理：

1. 关闭 R星「开发者选项 → 真机采样通道」（或重启 App / 断开无障碍），清空内存缓存与事件队列，移除胶囊；
   常驻通道关开关后不再跑后台轮询。
2. 移除端口转发（仅当先前按同意前置建立过转发）：`adb forward --remove tcp:18765`（若使用顺延端口，换成实际端口）。
3. 删除电脑侧临时测试包与本地 `work/raw/` 下的原始 JSON、通知文本与任何临时截图。
4. 引导用户**在 App 内先删临时测试规则、再删测试账单**（顺序反了会留下无规则可删的测试账目）；Agent
   不远程删规则或账单。
5. 只保留脱敏后的最小 `.case.json` fixture；不要把任何真实页面文本、截图、商户、订单号、账户或令牌写入
   规则、示例、对话、报告或提交。
6. 若 Agent 接入云端模型，提醒用户不要把未脱敏的真实账单或截图直接发给云端。
