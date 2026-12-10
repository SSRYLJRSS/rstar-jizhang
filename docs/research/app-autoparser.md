# 调研报告：自动记账链路与解析规则（核心功能规格）

> 撰写：2026-11-28 主导 agent（亲自调研）。
> 证据基准：`reference/jadx/a4/`（解析器包）、`com/cxincx/xxjz/setting/auto/`（服务与设置）、`com/cxincx/xxjz/utils/e.java`（分类关键词映射）。
> 本文是 WP-03（规则引擎）与 WP-09（无障碍桥）的实现规格。**实现时以 reference 源码为最终事实来源，本文提供已验证的结构与规则表。**

## 1. 端到端链路（原 App）

```
[系统] onAccessibilityEvent(ev)                    AutoService.java:222
  ├─ 门控1：用户暂停 f1190s → return
  ├─ 门控2：总开关 d.g(x9.d.g, shared_prefs auto) → 关则 stopSelf
  ├─ 门控3：VIP 有效性 o1.a.f2352i + o1.a.m() 超时 → 失败则自动关
  └─ 防抖：按事件类型存 SparseArray，120ms 延迟（f1203n）后由 Handler 分发
       ↓（单线程 ExecutorService this.d）
[采集] k(node) 递归收集叶子节点文本/ContentDescription，trim
       上限：200 条文本(f1204o)、2000 个节点访问
       ↓
[识别] pkg + activity + texts → 逐 App 规则（见 §2/§3）
  ├─ 自我保护：e.g(texts) 识别自家界面（"支出/收入/保存" 或 "小星记账/该账单已添加"）→ 跳过
  ├─ 忽略页清单：e.h(activity...)（各 App 首页/主界面，见 §4）
  └─ 同页去重：指纹 g(texts)（≤20字符节点用"#"连接）+ 相似度 f() ≥0.5 → 视为同页
       ↓
[解析] ParserModel{account, account2, channel, shop, multiAccount[List<g>],
       handlingFee, outIncludeHandlingFee, interest, isSamePay, error, entity}
  ├─ 金额：e.m() —— q2.d.C(str) 字符串转数 → abs → q2.d.A 四舍五入 → currency=0
  ├─ 时间：e.f(str,fmt) —— o1.h.l(str,fmt) 格式解析，失败 m.l(0L,str) 自然语言
  ├─ 账户映射：e.e(bookId, text, isBorrow)：AutoAccountMapEntity.text 精确匹配
  │   → AccountEntity.name 精确（utils.e.b 清洗后重试）→ 名称被 str 包含
  ├─ 分类映射：e.o(text,...)：AutoTypeMapEntity.text → utils.e.c() 关键词表（§5）
  │   → 二级分类 name contains(text) → 兜底 e.s() 账本默认分类 defSpeeding/defIncome
  ├─ 商户/标签/成员映射：AutoShopMap/AutoTagMap(含"交易渠道"标签组)/AutoMemberMap
  └─ 餐饮时段分类：e.n() —— 支出单且分类名∈{早餐,午餐,晚餐,夜宵} 时按
      utils.e.a(time) 重设（4-10 早餐 / 10-15 午餐 / 15-21 晚餐 / 其余 夜宵）
       ↓
[入库] AutoService.n()：time==null → time=now, q.Q() 新插入；
       否则 q.P() 更新已有草稿；>0 且通知开关 d.o → Toast"已添加"
       否则弹悬浮通知（b4.b RemoteViews，AppConfigEntity auto_notify_action 等）
[草稿] AutoDraftEntity{appName,packageName,iconRes,time,read} —— 待确认草稿队列
```

**防重复入库（金额级）**：`e.j(double)` —— 查询最近 1 分钟内 `from=2` 且金额在
`[d-2.0, d+0.001]` 区间的账单，存在即视为重复。

## 2. 支付宝规则（a4/a.java，已完整提取）

门控包名：`com.eg.android.AlipayGphone`（`AutoParserConfig.ali` 可配置附加 activity）

| # | 判定函数 | 条件 | 含义 |
|---|---|---|---|
| a1 | `A()` | activity ∈ {`MspContainerActivity`, `MspUniRenderActivity`, `SnsCouponDetailActivity`} | 支付收银台/账单页（记录） |
| a2 | `A()` | activity=MspContainer 且 texts 含「计算中」 | 排除（结算中） |
| a3 | `A()` | 「支付成功」 ∧ (「交易方式」∨「付款方式」∨「碰一下立减」) ∧ 「完成」 | 支付成功页 |
| a4 | `A()` | 「完成」 ∧ (「提现成功」∨「转出中，提现申请已提交」) ∧ 含「提现金额」 | 提现 |
| a5 | `A()` | (「向商家付钱」∨「向商家付款」) ∧ (「点击可查看付款码数字」∨「二维码收款」) | 商家码/付款码页 |
| a6 | `A()` | 「还款信用卡」∧「还款金额」∧ 含「银行处理中」 | 信用卡还款 |
| a7 | `z()` | activity ∈ {`NResPageActivity`, `NfcPayActivity`} | NFC 碰一碰 |
| a8 | `z()` | 「碰一下」∧ 含「安全支付中」 | NFC 进行中 |
| a9 | `z()` | 「支付成功」∧ 含「计算中」 | NFC 成功 |
| b1 | `B()` | 「网商银行·账单详情」 | 网商银行账单 |
| b2 | `C()` | 「账单详情」∧「评论」∧「账单备注」 | 支付宝账单详情 |
| b3 | `D()` | 「转入详情」∧「转入到：余利宝」/「转出详情」∧「从哪转出：余利宝」/「收益详情」∧「收益发放：余利宝」 | 余利宝 |
| b4 | `w()` | 「账单详情」∨ b3 ∨ b1 ∨「余额明细详情」∨（「收款详情」∧「当前状态」）∨（「账单管理」∧「对此订单有疑问」）∨（「收支详情」∧ 含「流水号」） | 详情页族 |

账户名规范化 `u()`：「账户余额」/「余额」→「支付宝」；含「邮储银行信用购」→「花呗」。
特例修正 `v()`：商户「滴滴出行」且备注含 单车/自行车/电动车 → 商户改「自行车」。
配置：`AutoParserConfig{ali: List<String>}` 存于 `d3.b.c("auto_parser")`（应用私有配置存储，非 assets；**dsh 笔记说 assets/auto_parser.json 不存在，属实**）。

## 3. 微信规则（a4/i.java，已完整提取）

门控包名：`com.tencent.mm` + `AutoConfig.pkgWx`（用户自定义包列表）

| # | 判定函数 | 条件 |
|---|---|---|
| w1 | `z()` | activity ∈ {`RemittanceBusiUI`, `RemittanceUI`, `RemittanceDetailUI`, `WalletOfflineCoinPurseUI`, `WalletBrandUI`, `LuckyMoneyDetailUI`, `LuckyMoneyNewReceiveUI`, `LuckyMoneyNotHookReceiveUI`, `LuckyMoneyBeforeDetailUI`, `LuckyMoneyBusiReceiveUI`, `LuckyMoneyBusiDetailUI`, `OrderHandlerUI`, `PaylistAAUI`, `WalletBalanceResultUI`} |
| w2 | `z()` | (「支付方式」∨「付款方式」∨「支付工具」∨「资金渠道」∨ 含逗号变体) ∧ (「使用密码」∨「使用指纹」∨「更改」∨「请输入支付密码」) |
| w3 | `z()` | 「返回」∧ 含「的红包」∧ (「未领取的红包，将于24小时后发起退款」∨（含「个红包共」∧ 含「元」）∨ t「已存入零钱」) |
| w4 | `z()` | (「收付款」∨「付款码」) ∧ (「向商家付款」∨「二维码收款」) |
| w5 | `z()` | 「支付成功」∧ (「完成」∨「返回商家」) ∧ 不含「状态」∧ 不含「单号」∧ 无「浮窗」∧ 无「查看账单详情」∧ 无「订单支付成功通知」 |
| w6 | `z()` | texts[0] 以「发起的群收款」结尾 ∧ 含「¥」 |
| w7 | `B()` | 「收款详情」∧ 不含「群收款」 |
| w8 | `v()` | 「零钱提现」∧「到账成功」 |
| w9 | `w()` | 含「单号」∧ (含「状态」∨ w「本服务由财付通提供」) ∧ (含「本服务由财付通提供」∨ w「提现单号」∨ w「账单服务」∨ w「商户单号」) → 微信账单 |
| w10 | `w()` | 含「单号」∧ w「交易单号」∧ w「零钱通余额」→ 零钱通明细 |
| w11 | `w()` | 含「单号」∧ 含「时间」∧ (w「余额」∨ w「零钱余额」∨ w「退款单号」) → 零钱明细 |
| w12 | `w()` | 含「单号」∧ w「当前状态」∧ (w「已收钱」∨ w「已存入经营账户」) → 二维码收款 |
| w13 | `w()` | 含「单号」∧ 含「还款成功」∧ 含「还款金额」 |
| w14 | `y()` | activity=`WalletLqtSaveFetchUI` ∧ w「转入方式」→ 零钱通转入 |
| w15 | `A()` | activity=`WalletLqtSaveFetchFinishUI`（零钱通转入完成） |

支付方式抽取 `E(texts)`（优先级顺序）：
1. 含「支付方式，」/「付款方式，」/「支付工具，」/「资金渠道，」→ 该文本按「，」split[1]，去「已选择」
2. index(「支付方式」)+1（无则）→ 3. index(「优先使用此支付方式付款」)-1 → 4. 「优先使用此付款方式」-1 →
5. 「支付方式,」前缀剥离（含「,按钮」剥离）→ 6. 「付款方式,」同 → 7. 「付款方式」+1 → 8. 「资金渠道」+1 →
9. 「支付工具」+1；最后若结果为「更改」→ index(「更改」)+1。
零钱通转入方式 `u()`：index(「转入方式」)+1。

## 4. 其它 App 规则（a4/f.java 静态方法 A~L 已完整提取；解析体 N/O/P/Q 及 a4/h、a4/i.D/F 实现时逐条移植）

> 本节记录原版规则，不等于 R星记账当前的支持面。当前只监听真机验证过的五家
> （支付宝/微信/京东/淘宝天猫/美团）；抖音是自绘 SurfaceView，云闪付/数字人民币/
> 网商银行是安全窗口（无障碍与 `uiautomator` 都读不到节点），拼多多支付走微信/支付宝，
> 均已从监听名单下线。引擎规则保留，重开只需把包名加回 `AUTO_APPS`。

| App | 包名 | 页面规则（入口判定） |
|---|---|---|
| 拼多多 | `com.xunmeng.pinduoduo` | w「账单详情」∨ w「充值成功」∨ w「提现发起成功」 |
| 数字人民币 | `cn.gov.pbc.dcep` | w「交易详情」；f.I：≥3 节点 ∧ w「对此订单有疑问」∧ (w「转钱成功」∨「存银行成功」∨「充钱包成功」) |
| 云闪付 | `com.unionpay` | f.C：w「订单详情」∨「交易详情」∨「账单详情」∨「云闪付交易详情」∨「银联交易详情」∨ (w「当前状态」∧含「金额」∧含「时间」) ∨ (w「卡号」∧含「交易时间」∧含「交易类别」) ∨ (w「商户名称」∧w「卡号」∧w「时间」) ∨ (w「转出成功」∧w「创建时间」)；f.H（扫码/付款页）：activity ∈ {`UPActivityScan`, `UPActivityPaymentQrCodeOut`} ∨ (w「支付成功」∧w「付款方式」) ∨ (w「订单信息」∧w「付款方式」∧含「¥」) |
| 美团系 | `com.sankuai.meituan(.takeoutnew)` / `com.dianping.v1` / `com.sankuai.youxuan` | f.D 为包名单；页面规则在 P/Q 体 |
| 抖音系 | `com.ss.android.ugc.*`（aweme/lite/live/lifeservices/livelite） | f.E 包名单；f.G：≥3 节点 ∧ 含「¥」∧ (w「支付成功」∨w「购买成功」) ∧ (w「完成」∨「返回商户」∨「返回」)；f.L：「还款详情」∧「抖音月付」∨（「商品详情」∧「处理进度」）∨（「退款详情」∧「退款时间」） |
| 京东 | `com.jingdong.app.mall` / `com.jd.waimai` | f.F：≥3 节点 ∧ w「查看订单」∧ w「订单编号」∧ (activity=`CashierCompleteActivity` ∨ `CashierUserContentCompleteActivity` ∨ 含「付款成功」∨「支付成功」∨「下单成功」) |
| 淘宝/天猫 | `com.taobao.taobao` / `com.tmall.wireless` | f.J / f.K（含「合计:」/「需付款」取下一节点金额的预取逻辑 T()） |
| 天猫超市等 | f.K 内附加 | 「账号」∧（「交易方式」∨「付款方式」）∧（「确认交易」∨「确认付款」） |

**忽略页清单 `e.h()`（activity 或页面特征）**：云闪付主界面 `UPActivityMain`；云闪付「账单/全部」首页；支付宝 `BillMainListActivity`、`AlipayLogin`、`LauncherActivity`、扫一扫/收付款首页；微信主界面 `LauncherUI`（含 浮窗+搜索 特征）；京东金融 `com.jd.jrapp...MainActivity`；美团/饿了么/拼多多/抖音(主页/钱包/直播)/淘宝 `TBMainActivity`；数币 `MainActivity`；天猫 `TMMainTabActivity`（购物车除外）；抖音 splash；微博等同类。

## 5. 关键词→分类映射表（utils/e.java，完整提取，~100 条）

按 detailType 分派（先转账/借贷/收入分支，后支出长表，顺序敏感、先匹配先得）：

- **转账(2)**：含 还/白条/花呗/月付 →「信用还款」；否则「账户互转」
- **借贷(3)**：「备用金取出」→「借入」；「备用金归还」→「还款」；否则 z4(入向)→「借入」/「借出」
- **收入(1)**：退/返→「退款返款」；工资/薪→「工资薪水」；收款(非群收款)→「营业收入」；补偿→「福利补贴」；收益→「利息」
- **支出(0)**（节选全表，原文 `utils/e.java:60-156`）：抽纸→生活用品；服务费→手续费；玩具→文具玩具；大桥/高速公路/ETC→过路过桥；药房/药店/药行→医疗药品；门诊/医院→挂号门诊；骑行/青奇/单车/青桔→自行车；打车/出行/快车/高德/花小猪/出租车→打车；铁路/中铁→火车；供电/燃气/电费/水费/自来水/电力/生活缴费→水电燃气；红包→礼金红包；汽车站/客运/汽车票/汽车运输/途游→长途汽车；茶/饮料/星巴克/咖啡/…/友宝→饮料；水果/鲜果→水果；停车/车位→停车费；爱奇艺/音乐/视频/绿钻→影视会员；书/教材→报刊书籍；考试→培训考试；淘票票/猫眼→电影；手机充值/充值面值/话费/(充值∧移动|联通|电信|号码)→话费；游戏/点数/点卡/点券/电竞/网易BUFF/miHoYo→网游电玩；地铁/轨道→地铁；丰巢/快递/取件/速运/顺丰/菜鸟/京邦达→快递邮政；石化/充电桩/石油→加油；美发/造型/快剪/剪吹/理发/发廊→美发美容；航空/航班→飞机；小星记账/激活→软件会员；充值→虚拟充值；服饰/鞋/帽/衣/裤/袜/男装/女装/童装/HM/UNIQLO→服饰鞋包；餐/早点/辣/饭/饺/…/饿了么/小厨/点心→**餐饮时段分类 a(time)**（4-10 早餐/10-15 午餐/15-21 晚餐/其余夜宵）；乘车/公共交通/公交/通卡/…24 个地方通卡名→（含「充」→公交卡充值；含地铁轨道→地铁；否则公交）；便利/超市/京东/拼多多/天猫/淘宝/闲鱼→购物其它；无匹配→null（走默认分类）

账户名清洗 `b()`：「中国邮政储蓄银行」→「邮政储蓄」；去「银联」；截断 `(`/`[` 后内容。
金额文本有效性 `t()`：正则 `^-?([1-9]\d*\.\d*|0\.\d*[1-9]\d*|0?\.0+|0)$` 或 `^(-?[1-9]\d*)|0$`，绝对值 ≤ 9999999。
噪声过滤 `i()`：跳过 空/「¥」/「￥」/含空格/纯 ASCII 符号数字串。

## 6. 映射与默认值

- 映射表存储：AutoAccountMap/AutoTypeMap/AutoShopMap/AutoTagMap/AutoMemberMap 实体（text→目标，用户在设置里维护；自动记账设置页 AutoAccountSettingActivity 等）。
- 默认分类：账本 `defSpeeding`/`defIncome`（e.s()）。
- 默认账单：detailType=0、book=当前账本、members=[自己]、from=2（e.b()）。
- 标签：`x9.d.N` 开启时自动加「交易渠道」标签组+渠道标签（e.r()）。
- 多账户分摊：ParserModel.multiAccount（List<g(name,amount)>）→ 明细多账户选择器。

## 7. 已知缺陷核实（对 dsh 笔记的验证）

1. 「支付宝转账成功页不记账」：**部分属实**。`A()` 的入口规则没有针对「转账成功」关键词的独立规则，转账页依赖 activity=MspContainerActivity(a1) 命中后由解析体 E() 抽取——若页面文本变化导致 E() 抽取失败，则漏记。规则本体可移植后实测。
2. 「assets/auto_parser.json 不存在」：**属实**。规则=代码硬编码 + DB 映射表 + `d3.b.c("auto_parser")` 配置（AutoParserConfig.ali 扩展支付宝 activity 名单）。
3. 「支付成功页不触发」：需真机实测，规则本身（a3）与当前支付宝页面文本大概率仍兼容；「计算中」排除逻辑(a2)与成功页状态顺序可能冲突（先出现「计算中」后变「支付成功」时依赖事件重放）。

## 8. 重写版架构映射（WP-03/WP-09）

```
xxjz-autoparse::parse(PageInput{package, activity, texts}) -> ParseOutcome{page, draft}
  1. package gate（各 App 开关 + 自定义包名单，配置来自 storage）
  2. page rules（§2/§3/§4 全表移植为 Rust 规则表数据 + 少量函数）
  3. extraction（§1 金额/时间/支付方式/账户/分类规则；§5 关键词表做成静态表）
  4. dedup 由 storage 层做（金额±2.0/60s/from=auto 查询 + 同页指纹）
```
- 规则表一律做成 `static` 数据表 + 单测（测试向量合成，见 §9）。
- 微信/支付宝以外 App 的解析体（a4/f N/O/P/Q、a4/h、a4/i.D/F、a4/a.E）在 WP-03 中按源码逐方法移植，本文未展开的细节**以 reference 源码为准确认**。
- Rust 端不做：悬浮窗（AutoWidget）、RemoteViews 通知细节可用系统通知简化替代（WP-09 决策）。

## 9. 合成测试向量（构造示例，禁止真实数据）

```
微信支付成功：["支付成功","¥23.45","支付方式","零钱","完成"]
  → PaySuccess, amount=2345 分, account="零钱"
微信账单详情：["微信支付账单","当前状态","支付成功","支付方式","零钱","交易单号","4200...","商户单号","4200...","本服务由财付通提供"]
  → BillDetail(W9), amount=2345, account="零钱"
微信红包：["返回","某某的红包","¥8.88","已存入零钱","发送时间","2026-11-28 10:00"]
  → PaySuccess(红包), amount=888
支付宝支付成功：["支付成功","¥100.00","交易方式","余额","完成"]
  → PaySuccess, account="支付宝"(u() 规范化)
云闪付交易详情：["交易详情","当前状态","交易成功","金额","¥56.78","时间","2026-11-28"]
  → BillDetail, amount=5678
分类映射：remark="顺丰速运" → 快递邮政；"星巴克" → 饮料→按时段映射餐饮？(否：先命中饮料)
  注意顺序：饮料在 餐饮时段 之前 → "星巴克咖啡" 应为「饮料」
```

## 10. 存疑点

1. a4/a.E()（支付宝解析体 ~900 行）与 a4/f.N/O/P/Q、a4/i.D/F 的完整抽取逻辑未在本文逐行展开——WP-03 实现时逐方法移植并补测试向量；jadx 对部分方法报 decompile 不完整，必要时用 `rea__inspect_android_method`（对原 APK）或 smali（`../apk/patch-src/smali*/a4/*.smali`）对照。
2. `q2.d.A/C`（舍入/字符串转数）、`o1.h.l`/`m.l`（时间解析）未展开——WP-03 需读这两个类确认行为。
3. 通知/悬浮窗交互（b4.b、AutoWidget）重写版决定简化为系统通知，不逐一移植。
4. VIP 门控在重写版中整体移除（GOALS.md §1 明确不做会员系统）。
