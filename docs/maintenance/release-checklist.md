# v1.1.0 发布前真机自测清单

> owner 按条执行；每条都有可判定的输出。任一条不通过就停发，修完版本号递增重来。
> 前提：非 root 真机；电脑有 `adb`、`sqlite3`、`unzip`；只使用合成/测试账本数据。
>
> 逐应用、逐交互的验法与证据格式见 [`auto-verify-matrix.md`](auto-verify-matrix.md)；
> 本清单 §4/§5 的判据优先，冲突时以本清单为准。

## 0. 升级前基线（必须先做）

在真机的 **v1.0.2（versionCode 3）** 上：

```bash
adb shell dumpsys package com.cxincx.rstar_flutter | grep -E 'versionCode=|versionName='
# 记录：versionCode=3 versionName=1.0.2
```

应用内「备份」→ 立即备份 → **不加密**，把生成的 `rstar-*.rstar` 拷回电脑存为
`before.rstar`，并解出库：

```bash
mkdir -p before && unzip -o before.rstar db.sqlite -d before/
```

若已装过 v1.1.0，本清单失效：schema 7→9 不可回退，需换一台仍装 v1.0.2 的真机。

## 1. 覆盖安装

```bash
adb install -r rstar-v1.1.0.apk
adb shell dumpsys package com.cxincx.rstar_flutter | grep -E 'versionCode=|versionName='
```

判据：

- 输出 `versionCode=4`、`versionName=1.1.0`。
- 安装成功而非 `INSTALL_FAILED_UPDATE_INCOMPATIBLE`（后者说明证书不同，停发）。
- 第 2、3 条的两项授权仍在；账本数据与第 6 条的 `before` 基线一致。

## 2. 无障碍授权

```bash
adb shell settings get secure enabled_accessibility_services
```

判据：输出**包含伪装类名**
`com.google.android.accessibility.selecttospeak.SelectToSpeakService`。

注意：只 grep 本应用包名 `com.cxincx.rstar_flutter` 会误判通过——无障碍组件登记在
伪装类名下，不在应用包名下。

## 3. 通知使用权

```bash
adb shell settings get secure enabled_notification_listeners
```

判据：输出包含 `com.cxincx.rstar_flutter`（完整组件为
`com.cxincx.rstar_flutter/com.cxincx.rstar.RstarNotificationListener`）。

## 4. 自动记账与不重复

前置：自动记账总开关开启；关闭「先存草稿」（要走识别即入账）；记下明细页「全部」的
总笔数。分别用支付宝、微信和第三方（京东/淘宝/美团/抖音 任选其一）各付一笔小额。

判据（每笔都单独适用）：

- 支付后**等超过 12 秒**（跨通道抑制窗口）再看明细，总笔数**只 +1**，没有多出第二条。
- 草稿箱为 0；应用自己发的「已记账」通知不得再触发一条记录。
- 三笔合计 +3，分类/账户/金额与支付一致。

## 5. 服务存活

第 4 条之后立即执行：

```bash
adb logcat -d -v brief | grep -E 'NoSuchMethodError|FATAL EXCEPTION|JNI DETECTED ERROR'
adb shell dumpsys accessibility | grep -i -A2 selecttospeak
adb shell pidof com.cxincx.rstar_flutter
```

判据：

- logcat 无上述三类错误（尤其不能出现本包相关行）。
- `dumpsys accessibility` 能看到该服务，且不是 `disabled`/`crashed` 状态。
- `pidof` 返回非空 PID。

## 6. 对账（非 root，本机 sqlite3）

release 包在非 root 真机上读不到 `/data/data/**/ledger.db`，**不要**写裸
`adb shell sqlite3`。当前界面没有 JSON 导出；「备份 → 不加密」得到的 `db.sqlite`
就是全量库，比 JSON 更直接。升级后重新做一次不加密备份，存为 `after.rstar`：

```bash
mkdir -p after && unzip -o after.rstar db.sqlite -d after/
sqlite3 after/db.sqlite \
  "SELECT book_id, count(*), sum(amount_cents) FROM details WHERE deleted=0 GROUP BY book_id;"
sqlite3 before/db.sqlite \
  "SELECT book_id, count(*), sum(amount_cents) FROM details WHERE deleted=0 GROUP BY book_id;"
```

判据：两份结果按 `book_id` 逐行相等。v8/v9 迁移只加列、重设账户期初，不改
`details` 行；任一 book 的笔数或金额不等即停发。

## 7. 备份与恢复

```bash
# 恢复前先停进程，释放数据库连接
adb shell am force-stop com.cxincx.rstar_flutter
```

在应用内「备份」→ 恢复第 6 步的 `after.rstar`，再导出一次不加密备份存为
`restored.rstar`，同样解库并跑第 6 步的查询。

判据：`restored` 与 `after` 按 `book_id` 的 `count(*)`、`sum(amount_cents)` 完全相等；
恢复过程中无错误提示。

## 8. 收尾

- 以上全部通过后，才按 [`release.md`](release.md) 打 tag、建 Release、回读资产并比对
  `sha256`。
- 自测截图与 `adb` 输出留在 Orca/PR 证据里，不进仓库、不带真实账单。
