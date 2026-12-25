# 07 设置与管理页 规格（P0/P1）

> **当前实现基准（Batch 3 收口）**：本文件描述已落地行为，对应 `app/lib/src/pages/{settings_page,theme_settings_page,reminder_page,books_page,categories_page,links_page,members_page,budgets_page,budget_items_view,cycles_page,calendar_page,reimburse_page,recycle_page,backup_page,import_export_page,auto_bookkeeping_page,home_settings_page}.dart`、`home_prefs.dart`、`holiday_service.dart`、`cycle_runner.dart`、`cycles.dart` 与 `app/test/wp12a_*` / `wp12b_*`。原版设想中未实现的条目已标注，不当作可用功能。首页/明细/账户/报表细节分别见 [03-spec-shell-home.md](03-spec-shell-home.md)、[05-spec-list-search.md](05-spec-list-search.md)、[06-spec-account-report.md](06-spec-account-report.md)。

统一形态：一级设置首页保留**大标题页**（返回箭头 + 正文 32sp 大标题）；其余二级子页统一紧凑顶栏（`AppBar(title: ...)`）+ 正文 16dp 外边距 + 分组标题卡片列表。
行 = 左侧图标 + 主标题 + 副标题 + 右侧值/开关/chevron。设置首屏不再保留原版 8 张固定卡片，而是按当前功能分为「账本与记账 / 报表 / 通用」三组。

## 1. 设置（`/settings`，抽屉「设置」进入）

### 1.1 设置首屏入口（release 实际显示）

| 分组 | 行 | 副标题 | 进入 / 行为 |
|---|---|---|---|
| 账本与记账 | 账本管理 | 账本的名称、图标与排序 | `/books` |
| 账本与记账 | 分类管理 | 分类组与二级分类的增删改、排序与图标 | `/categories` |
| 账本与记账 | 关联 | 把多笔明细关联成一组，便于合并查看与批量操作 | `/links` |
| 账本与记账 | 成员管理 | 管理借贷往来对象（对方） | `/members` |
| 账本与记账 | 记账默认项 | 默认账单类型 | `/create-settings` |
| 报表 | 自定义报表 | 选择报表卡片与默认视图 | `/report-custom` |
| 通用 | 主题与显示 | 界面外观、功能显示等选项 | `ThemeSettingsPage` |
| 通用 | 语言 | 跟随系统 / 简体中文 / 英文（副标题显示当前选择） | 底部弹层选择，写 `configs.app_language` |
| 通用 | 通知与提醒 | 记账提醒、还款提醒 | `/reminder` |
| 通用 | 节假日数据联网（开关卡片） | 关闭态：「已关闭联网：仅使用已缓存的年度节假日数据，零外联」；开启态：「关闭时仅使用本机缓存，不发起任何网络请求」 | 开关，详见 §1.10 |
| 通用 | 关于 | 应用信息与隐私说明（有新版本/上次检查结果时显示更新摘要） | `AboutPage` |

- 原版「标签/商家」已按 ADR-0081 退场，不提供入口；成员管理只服务借贷对方（§3）。
- **未实装占位行**：`报表与统计`、`应用锁`、`扩展功能` 仅在 debug/开发构建以 `kShowUnfinishedEntries` 显示并落占位页；release 不显示（不暴露占位页/假按钮）。
- 行统一为圆角卡片 + 右侧 chevron；节假日联网是开关行（无 chevron）；进入子页返回后首屏状态不缓存旧值。

### 1.2 主题与显示（`ThemeSettingsPage`）

实际分组与行（改动先写 configs、成功后由 `ThemeController` 广播，根 `MaterialApp` 即时生效；写失败弹 SnackBar 且不静默丢改动）：

- **主题外观**：动态主题开关；深色模式（跟随系统 / 浅色 / 深色）；主题色（默认品牌蓝 + 令牌调色板）；收支配色（默认「支出红、收入绿」/ 互换「红涨绿跌」）；字体大小（5 档固定字号可拖动滑块：超小 / 小 / 中 / 大 / 超大，默认中；另附「跟随系统」开关，开启时滑块禁用并明确显示跟随系统）。
- **首页导航**：自定义首页（跳 `/home-settings`，见 §1.9）；主页导航顺序（拖动调整 首页 / 账户 / 报表 顺序）。
- **数据展示**：明细列表样式（卡片 / 紧凑，列表页实时监听）；隐藏系统明细开关（自动生成的系统行只在明细列表隐藏，不删除、不影响统计）。

> 原版设想中的「金额字体」「底部导航栏开关」当前未在页面提供，不视为已实现入口。

**字体大小口径（B02）**：configs 键为 `font_scale_mode`，默认 `fixed_m`（1.00）。五档固定字号为 `fixed_xs`（0.80，超小 / Extra small）/ `fixed_s`（0.90，小 / Small）/ `fixed_m`（1.00，中 / Medium）/ `fixed_l`（1.10，大 / Large）/ `fixed_xl`（1.20，超大 / Extra large），主题与显示页用 5 停止点可拖动滑块（`divisions: 4`）选择；拖动时实时显示档位标签，松手才落库（失败用 `userError` 提示并回滚）。另保留显式 `system`（跟随系统）开关：开启时滑块禁用、副标题说明跟随系统且固定档不生效，根级 `MediaQuery.withClampedTextScaling` 钳制系统倍率 0.85–2.0；关闭回到上一固定档或 `fixed_m`，副标题改为说明使用上方固定档位字号。固定档直接替换系统 `textScaler` 为独立 `TextScaler.linear`，绝不与系统无障碍倍率相乘叠加（系统 2.0x 下仍为对应固定倍率）。迁移与新键规范化为严格幂等、运行时不再读取旧键：旧键 `font_scale` 仅在新键缺失或为空时迁移一次，`small → fixed_m`（旧小字号略加大成为中新档）、`large → fixed_l`、`standard`/非法/缺失 → `fixed_m`，先写新键再立即清空旧键（清旧键失败 best-effort）；已存在的新键绝不重跑旧键迁移，WP-14 遗留值 `fixed_small → fixed_m`、`fixed_large → fixed_l` 读取时规范化并回写（重复读取幂等），`system` 保持 `system`，非法值回落 `fixed_m`。

**应用语言口径（B03）**：设置首屏「通用」分组内「语言」入口打开底部弹层选择 `system`（跟随系统，默认）/ `zh`（简体中文）/ `en`（英文），写入 `configs.app_language` 并由 `ThemeController` 广播根 `MaterialApp` 即时生效，离开再返回或重启后保持；非法配置值回落 `system`。`system` 按系统首选语言解析 `zh` / `en`，不支持语言回退中文。Android 13+（API 33，`Build.VERSION_CODES.TIRAMISU`）经平台通道 `setApplicationLanguage` 调用 `android.app.LocaleManager.setApplicationLocales` 同步原生通知/无障碍资源语言（`system` 清空应用级覆盖）；Android 13 以下不引入 AppCompat，原生侧安全返回 `false`，此时原生通知跟随系统语言，Flutter 界面与 Rust 悬浮面板（WP-07 读取同一 `configs.app_language`）仍跟随此处选择。弹层底部如实说明该版本边界。`app/android/app/src/main/res/values-en/strings.xml` 提供英文原生资源，键集与 `values/strings.xml` 一致。

### 1.3 记账设置：记账默认项（`/create-settings`）

实际读写项（集中在 `create_settings_page.dart`，configs 键）：

- 默认账单类型：支出 / 收入 / 转账 / 借贷（`create_default_kind`）。
- 默认账户：**按当前账本独立保存**（`create_default_account_<bookId>`）；页面提示「默认账户按当前账本单独保存，切换账本互不影响」。旧全局键 `create_default_account` 仅在账户属于当前账本时沿用并迁移到按账本键；加载/保存失败分别提示 `defaultAccountLoadFailed` / `defaultAccountSaveFailed` 并回退旧值。
- 再记重置：再记一笔时是否清空金额（`create_reset_amount`，默认开）。
- 常用分类数量：4..12（默认 8，`create_common_category_count`）。
- 常用备注：文本增删列表（`create_common_remarks` JSON）；重复/空输入不添加，保存失败回退列表。

> 原版「记账设置」中的报销设置、关联设置、币种管理、语音默认备注不在本页：关联与币种已有独立入口/账本页管理（§2、§3），语音默认备注未实现。

### 1.4 报表与统计 / 自定义报表

- 自定义报表入口 `/report-custom`：只读写展示偏好（开关写入成功后才显示新状态，失败恢复原值并在页面内提示；保存命名视图、删除视图；视图列表失败不影响页面主流程）。选项细节见报表页规格 06。
- 旧的「报表与统计」占位行仅 debug 显示；「每月起始日」不再单列设置页，改在账本编辑表单设置（§2.1）。

### 1.5 通知与提醒（`/reminder`，`/notifications` 同页）

页面结构自上而下（`ReminderPage` + `ReminderPlanner`）：

- **通知权限提示**：启动/回前台刷新权限状态；未授予时顶部 errorContainer 卡片显示标题「通知权限」、说明「通知权限已被拒绝，提醒将无法弹出，请前往系统设置开启」+「去设置开启」按钮，打开系统通知设置。Android 13+ 运行时权限为 `POST_NOTIFICATIONS`（平台通道 `ensureNotificationPermission` / `notificationState` 查询/申请）。
- **精确闹钟提示**：`canScheduleExactAlarms` 不可用时显示「精确提醒权限」卡（说明提醒可能延后几分钟），「去允许」打开系统设置并回刷新；无权限时按 ADR-0053 降级为不精确闹钟。
- **每日记账提醒**：开关「开启每日提醒」（副标题「每天固定时间提醒记账」）+「提醒时间」行（默认 20:00，点击打开时间选择器）。开启时调用平台 `scheduleDailyReminder` 并写 `daily_reminder_hour/minute`；权限被拒（返回 false）时显示拒绝反馈（SnackBar +「去设置开启」）并同步 `_notifOk=false`；关闭调用 `cancelDailyReminder`；成功 toast「已设置每天提醒 / 已关闭每日提醒」；异常回退状态并提示 `reminderSaveFailed`。
- **还款 / 卡到期提醒**：开关「信用卡还款日提醒」「卡有效期提醒」，各自带时间行（默认均为 09:00）。开启前先检查/申请通知权限（被拒仍写配置并同步计划、显示拒绝提示）；开关或时间变更写入 `remind_repay` / `remind_expiry` 与对应 hour/minute 后调用 `ReminderPlanner.sync`，失败回退开关并提示 `reminderSaveFailed`。
- **自定义提醒**：「自定义提醒」标题行带新增按钮（空态文案「暂无自定义提醒」）。新增弹窗为独立 StatefulWidget：名称必填（`enterName` 内联错误，最长 40）、时间（默认 09:00）、「响铃（闹钟式提醒）」开关；保存后先检查通知权限，再写 `custom_reminders` JSON 并同步计划，失败回退列表。列表行显示「每天重复 · HH:mm · 响铃（闹钟式提醒）」（可选）与删除按钮；删除前确认「删除自定义提醒？」/「确定删除提醒「名称」？删除后将不再触发」，确认后保存并同步，失败回退。
- **计划与生命周期**：`ReminderPlanner.sync` 读取信用卡（`kind==2`）的还款日与到期日、自定义每日提醒，生成 `ScheduledReminder` 交平台 AlarmManager；还款日按本地日历取下一次并夹到月末，到期日早于当前则不排；自定义提醒默认每天重复，`alarm=true` 时携带响铃标记。页面调用 `sync(rethrowErrors: true)` 并在 UI 提示错误；外壳启动/回前台调用默认 `rethrowErrors=false` 仅记录日志不崩。页面实现 `WidgetsBindingObserver`，回到前台时 `_refreshPermissions` 重读精确闹钟与通知权限状态。
- **加载失败态**：错误文案 `reminderLoadFailed` + 重试按钮。

### 1.6 应用锁（未实现）

原版规划（指纹/手势/未解锁快捷记账/返回键立即上锁等）当前未实现；仅 debug 构建在设置页显示占位入口（`settingsLockTitle`），release 不显示。不得在 release 暴露为可用功能。

### 1.7 扩展功能（未实现）

原版规划（桌面小组件/快捷方式/URL Scheme/接口文档等）当前未实现；仅 debug 构建显示占位入口（`settingsMoreTitle`），release 不显示。

### 1.8 关于（`AboutPage`）

- 展示应用名、版本名/构建号、包名、开源许可（Flutter 许可页）、Material 图标许可（Apache 2.0）与本地数据说明；版本号唯一来源为原生 PackageManager，读取失败显示「版本信息不可用」。
- 提供手动检查更新与自动检查开关：检查只查询版本，不应用内下载/安装；有新版本/跳过版本/检查失败分别反馈，并可在浏览器打开 Release 页；打开失败给出可复制链接，不假装成功。
- 设置页「关于」行副标题默认「应用信息与隐私说明」，有更新结果时显示新版本或上次检查摘要。

### 1.9 首页设置（`/home-settings`）与 B07 迁移提示

首页布局本体见 [03-spec-shell-home.md](03-spec-shell-home.md)，设置页/主题页可进入本页维护展示偏好：

- **展示偏好**（`home_prefs.dart`，写 configs）：预算卡开关 `home_show_budget`；最近记录天数 1..5（默认 3）；最近记录条数 1..50（默认 6，与天数同时生效）；卡片顺序（最近/预算/快捷入口可拖动）；快捷入口可拖动并可隐藏/添加。
- **快捷入口 v2（B07）**：默认 5 项为 `/list`、`/calendar`、`/budgets`、`/categories`、`/auto-bookkeeping`（原设置入口改由左上角抽屉进入）；候选池共 20 个路由；**最多 5 个**（`kHomeQuickMax=5`），标题显示「最多显示 5 个快捷入口」，已满 5/5 时未选 chip 置灰/半透明，点击提示「已达 5 个上限，请先移除一个快捷入口」并拒绝添加。
- **老库一次性迁移提示**：`home_quick_migrated_v2` 为 `pending` 时继续显示提示；缺失/未置位时，`home_quick_entries` 为旧默认则切到新默认 5 项并写 `home_quick_migrated_v2=pending`，首页显示可关闭提示卡「首页快捷入口已升级，原设置入口可从左上角抽屉进入，也可在自定义首页加回」（关闭提示写 `home_quick_migrated_v2=1`）。键缺失/为空且未自定义（不含 `home_quick_customized=1`）时，若当月有流水或遍历全部真实账本 id 探测到历史流水（`hasAnyHistoryDetail`，禁止传 `bookId=0`）则视为老库并迁移；否则按全新安装静默写 `1` 不弹提示。自定义配置（非旧默认）或用户显式清空（`''` / `[]`）不迁移；探测失败不写 `1` 留待下次重判。
- **首页回收站计数口径（与 03 一致）**：提示卡只在 > 0 时出现，计数为 6 个 UI 页签（对应 8 个内部 tab）明细 + 账户 + 分类（一级 + 二级）+ 账本 + 预算（预算组 + 预算）+ 周期的总和。
- 首页空月仍保留「全部明细」入口；今日卡/日分组头点击统一进 `/list`。

### 1.10 节假日数据联网（A16 隐私开关）

- **入口与文案**：设置首屏通用分组内的开关卡片，标题「节假日数据联网」；关闭态副标题「已关闭联网：仅使用已缓存的年度节假日数据，零外联」，开启态副标题「关闭时仅使用本机缓存，不发起任何网络请求」。
- **默认关闭**：配置键 `holiday_online_enabled`（`'1'` 才开启；缺失/其它按关闭），默认 `'0'`。
- **开启同意流程**：打开开关先弹同意框：标题「开启节假日数据联网？」，正文「开启后将向 timor.tech 请求公开年度节假日安排（仅发送年份，不含任何账单或个人数据），用于法定工作日周期与日历休班标记。可随时关闭。」；按钮「取消」/「同意并开启」。同意后才写 `'1'`，写入失败提示 `msgSaveFailed` 并保持原状态；关闭不弹框直接写 `'0'`。
- **缓存优先与零联网**：`HolidayService.loadYearDataCached` 只读本地 `holiday_<year>` 缓存；`loadYearData` 先读缓存，缓存有效时无论开关开启与否均零联网；缓存缺失且开关关闭时直接返回 `available=false`，绝不发起网络；无静态内置表，绝不把周一至周五冒充法定工作日。打开开关且缓存缺失时才请求 `https://timor.tech/api/holiday/year/<year>`（8s 全流程超时、诚实 UA `Rstar/<version> (Android)`，绝不伪造浏览器 UA），成功解析后写回缓存。
- **仅 403 触发换源评审**：`HolidayService` 收到 HTTP 403 时只记录日志并降级不可用，**不自行换源**；按 ADR-0047 D8，仅运行期复验出现 403 才上报 owner 申请切换已批准的公开静态 JSON 源。其他失败/断网/超时同样降级为不可用，不伪造数据。
- **覆盖键**：节假日覆盖统一归一为本地日期 `YYYY-MM-DD`（`true` 放假 / `false` 调休补班），解析兼容 `date` 字段与 `MM-DD` 补全年份，避免跨年周期撞键。消费方见 §5.1（周期补跑）与 §5.3（日历）。

## 2. 账本管理（P0 基础版）

### 2.1 账本管理（`/books`）

- **账本卡网格（2 列）**：每卡 = 令牌色渐变封面 + `books.icon`（emoji/短文本，空则默认书本图标）+ 当前账本角标「● 当前账本」+ 账本名 + 「共 N 笔明细」（用 `searchDetailsPage(limit:1).totalCount` 取精确数）+「编辑」文字按钮；旧非人民币待审计账本显示只读提示。点卡片切换当前账本（`switchBook`），当前账本禁删（UI 不显示删除 + bridge 双保险）。
- **顶栏动作**：复制模板到当前账本（从其他账本选择来源，成功提示复制数量）；新建账本（`+`）。
- **账本表单（`BookFormSheet`，PickerSheet）**：字段顺序 名称 → 币种 → 月起算日 → 封面；新建名称必填（空名内联 `bookNameRequired`，不使用 SnackBar）；新建可选币种，编辑态币种只读展示（`updateBook` 无币种参数）；月起算日滑块 1..31（默认 1）；封面由 8 档令牌底色（configs `book_covers`）与图标候选（空/emoji，写 `books.icon`）组成。保存失败保留输入并内联显示错误；编辑态且非当前账本提供软删（确认后 `softDeleteBook`）。
- **币种区**（同一页面下方）：CNY 基准币只读；其余币种可新增/编辑元数据（符号、代码、小数位等）与删除，显示汇率、来源、日期与过期标记；手动汇率与清除手动走十进制原文接口（避免 ×1000 精度丢失）。
- **联网汇率设置区**：展示联网汇率设置（同意版本门控、自托管地址、源顺序只读、最近同步时间、刷新/同步目录、离线引导）；本模块当前在账本管理页内真实读写，无占位按钮。

### 2.2 分类管理（`/categories`）

- 入口也可带 `initialDetailType`（0 支出 / 1 收入 / 2 转账 / 3 借贷 / 4 系统）从记账页定位分档；默认支出。顶部 **5 档胶囊页签**：支出 / 收入 / 转账 / 借贷 / 系统。
- **顶部搜索框**：跨当前分档全部一级组与二级分类按名称模糊搜索（不区分大小写），结果行显示「大类 / 小类」，点击打开分类编辑表单；无结果给「没有匹配分类」+「清除搜索」。
- **双列结构**：
  - 左列一级组（120dp，选中直角浅底 + 主色竖条 + 加粗）：短按选中、双击改名、长按约 300ms 拖动排序；拖动先本地乐观更新再整批 `reorderGroups`（一次调用/一个事务，失败恢复原树并提示）。
  - 右列当前组：组头只显示「N 个分类」；二级分类行 48dp（40dp 圆标 + 名称 + 行尾 `⋮`）；**单击行直接打开分类编辑表单**（名称 + 图标 + 颜色），长按约 300ms 组内拖动排序并整批 `reorderCategories`（失败回滚）；行尾 `⋮` 留「属性 / 删除」。
  - 顶栏 `⋮`：对当前选中一级组提供「重命名大类」「删除」（`categoryGroupRename`），无可选组时禁用；空组居中提示「还没有分类」+「新建二级分类」按钮。
  - 顶部搜索框右侧 `+` 菜单：新建一级组 / 新建二级分类。
- **表单校验**：一级组名称必填（内联 `categoryGroupNameRequired`）且同档查重（`duplicateCategoryName`），空/重名不提交；二级分类名称必填（`enterName`）与同档查重，图标支持自动（按分类名匹配）/候选表，颜色为令牌调色板；未改图标时原样回写原始 icon 文本，避免把种子名固化为下标。
- **样式与删除**：分类图标/颜色真实落分类表（`listCategoryStyles` / Dart `setCategoryStyle`（bridge fn `set_category_style`）），首次进入把旧 configs `category_styles` 迁移并清空旧键；删除均走软删（一级组级联软删组下二级，回收站可恢复），删除前确认并提示历史明细保留、分类不再可选。切换分档有加载代次保护（旧档慢响应不覆盖新档）；加载失败显示 `categoryLoadFailed` + 重试。

## 3. 关联与成员（原标签 / 角色 / 商家收口）

- **标签、商家**：按 ADR-0081 已退场，release 不提供管理页与入口（原版 `rv_group + rv_item` 管理页描述为历史规格）。
- **成员管理（`/members`，借贷对方）**：列表 = 头像 + 名称 +（默认成员时显示默认标记）；新建/编辑对话框只编辑名称（必填内联 `memberNameEmpty`，不提供默认勾选框；新建传 `isDefault:false`，编辑保留原标记）；支持头像拍摄/相册替换与移除、任意成员软删（确认后 `softDeleteMember`）；加载/保存失败分别提示 `memberLoadFailed` / `memberSaveFailed`，空态 `membersEmpty`。成员只用于借贷往来对方，不再承担「角色」分摊。
- **关联（`/links`）**：关联分组列表（名称、笔数、收支净额）+ 空态引导与「去明细」；新建分组（命名对话框 → 成功后询问「查看明细/关闭」）、改名、删除（确认后 `deleteDetailLink`）；点击分组打开组内明细弹层（查看并可移出明细）；明细列表页批量「加入关联」可新建或选择已有分组。

## 4. 预算（`/budgets`，P0）

顶部胶囊页签：**月**（月度预算）/ **周期预算**（`s.budgetItemPeriodic`）；FAB 文案随页签为「新建预算」/「新建预算项」。

### 4.1 月度预算

- **窗口与翻月**：账单月窗口由 `CalendarWindows.billingMonthAt(月份锚点, monthStart)` 显式算好；AppBar 在月度页签提供「上个月 / 下个月」按钮（`budgetPrevMonth` / `budgetNextMonth`）与当前月份文本，`_shiftMonth` 按本地日历 `shiftBillingMonth` 计算相邻账单月后重载；月数据来自 `listBudgetsWindow(bookId, monthStartMs, monthEndMs, monthText)`，本月已支出只用 Rust `monthSpentCents`（不把各行相加）。
- **页面卡**：剩余 Hero 卡 + 总预算/已支出/日均三列 + 带「今天」刻度的进度条 + 分类预算行（只展示一级/二级预算，总预算行不在列表重复）；无总预算时显示事实卡 +「设置预算」；超支沿用 Rust `overspent`（`spent > limit`），UI 用风险色与文字提示、不拦截。
- **详情页**：周期区间 + 剩余大数（超支显示超出额）+ 今日额度（剩余 / 剩余天数，展示层推导）+ 剩余百分比 + 含今天刻度的进度条 + 编辑/报表按钮 + 总预算/已支出双卡（含日均）+ 顶栏删除（软删确认，回收站可找回）；加载失败提示 `budgetLoadFailed` + 重试；编辑后返回/重载刷新详情；预算缺失时停止转圈显示说明与返回按钮。
- **新建/编辑预算表单（`_BudgetFormSheet`）**：绑定档位（总预算 / 一级 / 二级）胶囊；限额用紧凑键盘输入；一级/二级需选对应品类（缺选提示 `msgSelectCategory`）；金额 ≤ 0 内联报错 `budgetAmountMustPositive` 且保留弹层与输入，不静默回退；保存成功返回 `true` 重载。
- **预算组管理**见 §4.2（周期预算内）。

### 4.2 周期预算与预算组

- **列表**：`listBudgetItems` + `listBudgetGroups` 加载；按组展示（组头右侧编辑/删除按钮），无组归入「未分组」；已删组但预算项仍引用旧 id 时按未分组兜底不丢行；空态「还没有周期预算」+「新建预算项」。底部「转移」（预算项不足 2 时提示 `budgetTransferPick`）与「新建预算组」。
- **自动结转**：加载时对 `isCarryOver` 且 `detailType==0`、`nextCarryOverMs <= now` 的项按持久化 `nextCarryOverMs` 幂等键计算上一周期结转（额 + 已结转 - 已转移 - 上期支出）并调用 `applyBudgetCarry`，失败不阻断页面，下一轮重试。
- **预算项表单**：目标（支出预算 / 收入目标 / 结余目标）；名称必填（`budgetItemNameRequired`）；周期（月 / 年 / 周 / 日 / 自定义），自定义周期天数仅接受 1..3650 正整数（非法内联 `budgetCustomDaysInvalid` 并保留输入）；金额非法/≤0 内联 `budgetAmountMustPositive`；分组选择（含未分组）；范围（分类/账户选择器）；结转开关仅对支出预算可用；首页展示开关。保存/删除失败提示错误。
- **预算组**：新建/编辑弹窗「新建预算组 / 编辑预算组」，名称必填内联 `budgetGroupNameRequired`；删除确认文案「确定删除预算组「名称」？组内预算项将变为未分组」；预算组图标在弹窗与分组头均有文字 tooltip。周期预算项编辑自定义周期会回填 `_periodNumText`，非法天数不静默回退。

## 5. 周期记账、日历与节假日缓存（P1）

### 5.1 周期任务页（`/cycles`）

- 页签胶囊：**全部 / 周期 / 分期 / 亲情卡**（按 `cycleType` 0/1/3 过滤；父级「全部」含所有）；FAB 文案随页签为「创建任务 / 新建分期 / 新建亲情卡」；空态只给说明，不重复创建按钮。
- **加载与补跑**：进入页先出列表再后台补跑到期周期（首帧不被补跑/节假日请求卡住）；新建/编辑（含分期、亲情卡）保存后与下拉刷新、横幅动作带 `runDue:true`；删除（`_confirmDelete`）及启停/移动/重试/提前执行等普通动作仅调用 `_reload()` 重载列表，不触发补跑。到期序列由 Dart `cycles.dart` 按本地日历展开（月/季/年日越界夹到月末，DST 用本地日历推进），再交 Rust `runCyclesWithSchedule` 校验落库，Rust 推进 `next_create_ms` 保持幂等；亲情卡每期按差额调 `runFamilyCycle`；导入历史行/暂停/错误标记行不参与补跑。
- **任务卡**：名称（导入历史行显示「需重建」）、状态徽标（已启用 / 已暂停 / 需重建 / 错误）、金额（收入绿/支出红）、下次执行（`MM-dd HH:mm` 或「已暂停」/「未设置」）、周期摘要（周期 + 自定义天数 + 工作日规则 + 分期序号 + 结束进度/结束日）、账户、启停开关。操作：闪电「提前执行一期」（确认框「提前执行周期？」→「立即执行」，法定工作日需当前年及次年的节假日数据可用，否则提示 `workdayUnavailable`）、更多菜单（上移/下移/错误重试）、编辑、删除。导入历史行只读（禁开关/编辑/执行/移动）。
- **删除**：确认框正文「删除后可在回收站找回」，提供「删除」（仅周期，历史明细保留）与「连同已生成账单删除」两种动作，走 `deleteCycleV2(deleteDetails: ...)`；删除账单时显示生成数提示。
- **缺节假日缓存横幅（A16 / CT-06）**：仅 `CyclesPage` 渲染；`configs.cycle_holiday_skipped_hint` 非空（逗号分隔年份）时显示警告横幅「法定工作日周期因缺少 YYYY 年度节假日缓存已暂停，点击开启或查看」+「开启或查看」按钮。点击：在线开关已开则直接重跑；未开则先弹 §1.10 同意框，同意写 `holiday_online_enabled=1` 后重跑/补齐缓存。补跑成功且无缺缓存时自动清空提示键；若原为缺缓存且本次补跑生成 > 0 条则提示「节假日缓存已恢复，已补跑 N 笔到期周期」；无待补跑周期的缓存恢复也会清旧横幅。
- **周期补跑离线规则**：进页/后台 `cycle_runner` 始终只读本地节假日缓存（零联网，无论开关开启与否）；仅对活跃、非导入、非暂停、非 `isError` 且 `workday=2`（法定工作日）的周期收集 `[startYear..now.year]` 所需缓存；缓存缺失的年份跳过执行、不推进 `next_create_ms`、不清历史并写入跳过提示；缓存可用时即使开关关闭也本地推进（`cycle_runner` 与首页启动/回前台复用）。

### 5.2 周期表单（新建 / 编辑 / 分期 / 亲情卡）

- 字段：名称、备注、收支类型（支出/收入，周期不支持转账）、每期金额（紧凑键盘）、账户、周期单位（每天/周/月/季/年/自定义）、自定义间隔天数、工作日规则（不限制/周一至周五/法定工作日，仅每天可选）、结束模式（永不/结束日期/执行次数）、首次执行日期、结束日期、执行次数、分类、家庭目标（亲情卡）。
- **内联校验**（弹层内不使用底层 SnackBar；错误统一写入表单 banner，名称/自定义间隔/执行次数同时显示在对应字段下方，金额/未选账户/结束日期类/`workdayUnavailable` 仅显示在表单 banner；保留输入）：名称为空 `cycleNameRequired`；金额 ≤ 0 `cycleAmountMustPositive`；未选账户 `msgSelectAccount`；自定义间隔非 1..3650 整数 `cycleCustomDaysInvalid`；结束日期早于开始日 `cycleEndDateBeforeStart`（未选结束日 `cycleEndDate`）；执行次数非正整数 `cycleExecuteCount`；法定工作日缺失缓存 `workdayUnavailable`；分期期数非法 `cycleInstallmentPeriodsInvalid`（分期表单名称/总金额/期数同时字段内联与 banner，未选账户仅 banner）。
- **跨年节假日与保存预对齐（A10）**：工作日=法定时按首次执行日期所在年与次年加载节假日（遵守 §1.10 开关）；仅当新建或调度字段（工作日/间隔/结束日期/结束次数/类型）确有变更时才调用 `alignFirstRunForSave` 预对齐首次执行日并重写 `startMs`；**编辑存量脏周期且仅改名称/备注/金额时原样回传原 `startMs`**，避免后端因调度参数变更重置 `add_count`。新建/修改法定工作日为每天且非“不限制”时，缺少次年缓存会阻断保存；非每天或非法定工作日不要求次年缓存。
- **分期**：新建生成 N 个一次性周期行（尾差归最后一期）；**亲情卡**：设定目标余额，每期只补目标与当前余额差额。

### 5.3 日历（`/calendar`）

- AppBar 标题为账单月标签（`CalendarWindows.monthLabel`）；动作：上一月 / 下一月 / 回到今天。网格按**账单月窗口**展开（月起算日非 1 时不是自然月 1 号起），格子含农历/节气短标签（`tyme` 离线计算）、日期数字、当日支出热力（相对本月最大日支出比例，仅展示）、今日/选中描边。
- 节假日休班：覆盖来自 `holiday_<year>` 的 `YYYY-MM-DD` 键，休息日格显示「 休」（error 色）、调休补班显示「 班」（primary 色），高热力深底（ratio > 0.6）改用 `onPrimary` 保证对比度；文案统一走 l10n 键（页面不硬编码「休/班」后缀）。
- 首屏只读本地节假日缓存（零阻塞、零联网）；仅当 `holiday_online_enabled` 打开且窗口涉及年份缓存缺失时后台补拉并更新（遵守开关，`_loadGen` 防切月竞态），失败只 debug 记录。月合计卡显示收入/支出/结余；选中日下方显示日期头 + 当日支出合计 + 明细行（空态「当天没有记录」）；点击明细进编辑 `/create`（返回保存后刷新），FAB「补记一笔」进 `/create` 并返回刷新；加载失败 `calendarLoadFailed` + 重试。

### 5.4 存量脏周期对齐边界（A10）

- `cycles.dart` 提供纯函数 `planDirtyCycleAlign` / `planDirtyCycleAlignments`：仅对存活的每天周期（工作日规则非 0，法定工作日需有对应年份缓存）计算对齐后的 `next_create_ms`，保持 `addCount` 与历史明细不变；`CycleAlignPlan` 仅描述计算结果，不写库。
- **当前未接入 UI 与持久化**：`cycleAlignAction` 等文案键已预登记，但页面没有「一键对齐」入口；原因见 `cycles.dart` 注释——持久化需要后端仅更新 `next_create_ms` 且保留 `add_count` 的窄接口（`saveCycleV2` 在调度参数变更时会重置 `add_count=0`，禁止用于存量修复）。本规格不把存量对齐写成已可用操作。

## 6. 报销管理（`/reimburse`，P1）

- 双页签「待报销 / 已报销」；顶栏标题「报销管理」。待报销走 `listWaitReimbursePage` 分页取数（`totalCents`），已报销走 `searchDetailsPage`（`SearchFilterDto.bxState=2`）取数（`matchedNetCents`）；每页 200，滚动到底追加并去重，下拉刷新，加载下一页失败保留已加载行并显示重试；整页失败显示 `bxLoadFailed` + 重试。
- **合计卡**：待报销卡取 `totalCents`，**不显示/不宣称「已扣退款」**；已报销卡严格取 `matchedNetCents` 并标注「已报销净额（已扣退款）」。卡内命中数 > 0 时显示「共 N 笔」；金额用中性色，流程徽标（待报销/已报销）自带文字不只用颜色。
- **行交互**：行展示分类圆标/名称（未分类兜底）、`MM-dd HH:mm · 账户 · 备注`、状态徽标与金额；点击行进入编辑 `/create`，返回后刷新列表；操作按钮待报销「标记已报销」、已报销「取消报销」（状态由 `nextBxState` 计算，再 `setBxState` 写入，只改状态不动余额；`nextBxState` 与 `setBxState` 同 try/catch，失败提示 `bxUpdateFailed` 且页面不崩）。
- **空态**：待报销「暂无待报销」+「去记一笔」（进入 `/create` 返回刷新）；已报销「暂无已报销」+ 有待报销时「查看待报销」（切到待报销页签），否则「去记一笔」。
- 与 05 §3.2 口径一致。

## 7. 回收站（`/recycle`，P0；WP-11a 扩展）

- **入口**：抽屉「回收站」；首页提示卡在回收站总数 > 0 时显示「回收站有 N 项」（计数 = 明细 + 账户 + 分类一级 + 分类二级 + 账本 + 预算组 + 预算 + 周期的总和，即 6 个 UI 页签 / 8 个内部 tab 总和）。紧凑顶栏标题「回收站」+ 六档计数入口（账本 / 账户 / 明细 / 分类 / 预算 / 周期）+ 6 档胶囊页签：**明细 / 账户 / 分类 / 账本 / 预算 / 周期**（分类页签合并一级+二级，预算页签合并预算组+预算）。
- **数据**：`listRecycle(bookId)` 一次取全，Dart 按 6 档渲染；分类档与预算档在页内分两段（含说明「含一级大类与二级小类」「含预算组与预算项」）；加载失败错误 + 重试；下拉刷新。
- **单项操作**：恢复走 `_execRestoreBatch(scope=0)` 单目标（无额外确认弹窗，也不出现 `recycleComboRestoreHint`）；成功时若 `extraComboMembers>0` toast `recycleBatchRestored(affected, extra)`，否则 `recycleBatchRestoredSimple(affected)`；失败走 `_showBatchFailureDialog`（整批回滚文案，原因可映射 `recycleRefundParentDeletedHint` 等）。彻底删除确认「确认彻底删除？」明确不可恢复后 `purgeRecycle(tab, id)`；失败同样走 `_showBatchFailureDialog`。
- **批量（多选态）**：行前勾选/长按进入多选；`PopScope` 返回先退出多选；底栏「已选 N 项 + 批量恢复 + 批量彻底删除」（均为 `scope=0`）；分类/预算页签批量交 `restoreRecycleBatch` / `purgeRecycleBatch`；批量恢复含明细时弹确认，正文带 `recycleComboRestoreHint`「该明细属于组合账单，将整组一并恢复」；成功提示 `recycleBatchRestored(affected, extra)`（含受影响数与连带组合分片数，无额外分片则 `recycleBatchRestoredSimple`）；**严格 All-or-Nothing**：任一项失败整批回滚，弹窗 `recycleBatchFailedAllRolledBack(reason)` 说明未改动任何数据。
- **清空**：顶栏 `⋮` 菜单「清空当前页签」（`scope=1`，分类传内部 tab `[2,3]`、预算传 `[5,6]`，确认标题/正文带页签名与数量）与「清空全回收站」（`scope=2`，二次确认明确当前账本全部回收项数与全局已删账本数，不可恢复）；操作后刷新列表。
- 单项/批量恢复与彻底删除后均重载 `listRecycle`，选择集按存活行收敛。

## 8. 备份 / 导入导出（P1）

### 8.1 备份与恢复（`/backup`）

- 页面为本地备份卡（显示本机备份目录 `snap.dir`、备份密码状态与设置/查看/清除、立即备份、自动备份开关/频率/保留份数、备份记录与恢复）、云端（阿里云盘）入口、从文件恢复（`.rstar` / 旧版 `.db`）。原版的 WebDAV / 坚果云与「本地路径卡片」描述已不适用：当前使用本机备份目录 + 阿里云盘，且升级说明常驻（旧版拒收新备份等）。
- **立即备份**：有备份密码时可选「加密备份」或「不加密」；无密码时走「不加密」二次确认；自动备份需要先设密码（否则跳过，不生成明文包）。成功/失败均刷新并提示；备份记录支持恢复、另存为、删除（本地/云端各自确认）。
- **恢复**：`.rstar` 先预检（加密包输入口令、`inspectRstarBackup` 返回 ticket/迁移预览/规则与订阅摘要），确认后 `confirmRstarRestore` 提交换库，取消时 `cancelRstarRestore`；旧 `.db` 快照走单事务恢复并保持本机规则；恢复前创建安全副本；恢复成功按恢复前云端登录态提示「云端登录态已保留」或「请重新连接」。
- **A14 SAF 另存三态**：另存备份/记录区分「成功 / 用户取消 / 平台失败」：`saveBackupFileAs` 收到 `true` → 成功（toast `exportSavedFile(name)`）；`false` → 取消（toast `exportCancelled`「已取消保存」）；`PlatformException` / `MissingPluginException` → 失败（toast `backupSaveFailed`「另存备份失败，请重试」）。取消不误报失败。
- **临时副本清理（`rstar-import-*.db`）**：从文件恢复 `.db` 时先复制为私有备份目录下的 `rstar-import-<ms>.db`；恢复成功后先清理该临时副本再刷新列表（避免列表短暂出现已删文件），`finally` 在取消/失败/完成路径都清理；SAF 选文件产生的缓存副本（`cacheCopy`）在 `finally` 删除，真实路径文件不删；清理失败不影响恢复结果。云端恢复的下载副本 `dest` 在 `_restoreCloud` 的 `finally` 删除；恢复临时目录 `<support>/rstar-restore-temp` 不随单次恢复删除，其超过 1 小时的残留由启动时 `CloudRestoreTemp.cleanStale()` 清理（`backup_service.dart` 启动检查时触发）。
- 以上清理与三态为代码与单测口径（`cleanupTempBackupFile` / `saveBackupFileAs` 单测覆盖）；真机 SAF 返回语义取决于系统，不由文档臆测。

### 8.2 导入与导出（`/import-export`）

- 顶部 `导入 / 导出` 分段按钮；导入段依次为「导入来源」卡、「标准表列（18 列）」可展开详情与「Skill 下载 / 使用」卡。导入来源保留「导入标准账单（CSV / XLSX）」「导入账户初始化清单（`rstar-account-init-v1`，`docs/import/rstar-account-init-v1.md`）」与「导入带图片的账单包（ZIP）」（`photo-package-v1`，`docs/import/photo-package-v1.md`），入口副标题限一行，旧账单转换提示压成来源卡内一条短说明；18 列字段清单与不随标准表往返的内容收进可展开详情，默认不铺开。标准表支持 v1 18 列 / v2 29 列 CSV/XLSX（`docs/import/standard-ledger-v1.md`、`standard-ledger-v2.md`）及 Q2/Q4 预检确认流（`docs/import/import-preflight-and-skip.md`、`import-missing-items.md`），文件选择支持 `.csv` / `.xlsx`；旧账单与旧导出经离线转换 Skill 转标准表后再导入。旧批次 `importCsv`/`importXlsx` 整单原子语义不变；页面入口统一走预检/确认。导入批次列表最近 20 条，历史 `xxjz-*` 批次只读不可撤销并标注，普通批次可撤销（确认后 `undoImportBatch`）；仅 `cacheCopy=true` 的缓存副本在取消/成功/拒绝/异常/离开页面时清理，`cacheCopy=false` 的用户源文件不删除。导出段在标准 CSV/XLSX、旧图片 ZIP 与图文包 ZIP 旁提供「导出账户初始化清单」入口。
- **标准表导入预检与确认（93-P2-10）**：选文件后原地展示只读预检（不写库/不建批次）：显示「将导入到：<当前账本名>」、未勾选的目标账本确认框、文件名、v1/v2 标签、精确四计数（总行数/可直接导入/待确认缺项/问题行）、重复批次警告（`duplicateBatchId>0`）与未勾选「仍要再导入一次」、可复制的脱敏预检报告。确认前提交按钮禁用，取消/离开零写入。重复确认后才把 `allowDuplicate=true` 传给提交，未勾选时传 `null`。
  - **Q4 坏行与整组**：`issues` 按行号升序显示本地化错误短句，详情可展开查看脱敏 `reason`（不显示稳定码）；普通坏行默认未勾选，可逐行勾选跳过。`groups.hasInvalidLine=true` 的退款组/组合组只显示一个组级复选框（无逐成员复选框），勾选即把 `group.lines` 全部加入 `skippedLines`，并提示组内其余行（含仅缺项行）随整组跳过；纯缺项行不可单独跳过。提交仅在全部坏行/必跳整组都被覆盖后启用；未覆盖时显示固定提示「请取消导入或确认跳过全部坏行/整组」。`issuesTruncated=true` 时显示固定提示「待审阅/待跳过行数超过 200，请修复源文件、拆分文件或整张拒绝导入」并禁用确认/跳过（即使 `issues` 仅 1 条，例如 201 成员组只有 1 条坏行），仍允许取消。
  - **Q2 缺失项**：`missingItems` 按类型分组展示（中文标签、名称、小类账单类型与归属大类）；每项必须显式选「映射到现有」或「按默认属性新建」，默认都未选；未处理完禁用提交并提示。映射候选单选且只显示名称/类型等可读信息、不显示 id；无候选禁用映射；歧义项禁用新建并要求选候选；币种只允许映射并显示提示（无候选需先去币种管理补建）；新建名可编辑且默认 `item.name`（trim 非空）；账户新建提供 0..7 类型（默认 0）、可选图标与默认期初 0/主币种/排末尾提示；小类 `nameConflict`/`conflictingParentGroups` 非空时显示冲突警告与涉及大类，必须改用与原名不同的新建名（或映射），同批同类型新建小类同名内联报错；支持单条重置。`missingItemsTruncated=true` 时显示固定提示「需要处理的缺失项超过 200，请先处理或整张拒绝导入」并禁用提交。
  - **提交与报告**：`needsMappingRows>0 || missingItems.isNotEmpty` 调用 `importCommitWithPlan`（按 `missingItems` 原顺序组装完整 `itemResolutions`：`existingId=0` 非映射、`createName=''` 映射、`createAccountType=0` 非账户或未选、`createIcon=''` 非账户），否则调用 `importCommitSkipping`；两者都传 `expectedSourceSha256` 与升序去重 `skippedLines`（含已勾选整组全部行）。提交中显示进度并禁用全部操作防重复。成功显示总行数/成功导入/已跳过、批次 id 与可选本次新建（账户/大类/小类/成员）计数，刷新批次列表、toast 并收起预检、清理缓存副本；结果可复制脱敏报告。提交返回拒绝报告（`batchId<=0` 或 `imported<=0`）或抛错时显示本地化短 error 与「未写入任何数据」提示、不弹成功 toast、不出现结果卡，提供关闭/重新预检/复制错误；拒绝/异常同样清理缓存副本。预检/提交异常含 `CSV_ERR:`/`XLSX_ERR:standard_ledger_version_unsupported` 或未知 `*_version_unsupported` 时显示固定短句「此文件需要新版 Rstar，请升级后再导入」，不显示原始码、堆栈或路径。
- **账户初始化清单审阅/确认/导出（93-P2-11）**：导入来源新增「导入账户初始化清单」，选文件后只读 `accountInitPreflight`，确认前不调 `accountInitCommit`、不写库/config/批次/指纹；导入来源在预检/审阅期间禁用标准导入、图文包与清理入口。
  - **审阅内容**：顶部显著显示「将应用到：<preflight.bookName>」与默认未勾选的「我已确认应用到当前账本」；显示文件名与 `total/createCount/keepCount/updateCandidateCount/invalidRows` 五项精确计数（0 也保留标签）。`items` 用固定高度虚拟滚动列表（支持最多 2000 行，不溢出）逐项展示行号、名称、`accountKindName` 类型短标签（0 现金…7 借款负债）、图标（空不显示占位）、币种码、期初与信用卡额度（整数分格式化，0 额度显示「无」）、账单日/还款日（0 显示「无」，否则 1..31）、是否计入净资产与动作标签（新建/保持不动/可更新）。`openingIgnored=true` 的已有账户显著提示「已有账户：期初不修改」。仅 `UpdateCandidate` 行显示默认未勾选的「更新此账户属性」复选框；`Create`/`KeepExisting` 不显示该复选框；提交名单按 `items` 顺序取 trim 后名称去重，只含已勾选且有效的已有账户。
  - **错误与顺序边界**：`invalidRows>0` 显示固定提示「清单有错误，修正源文件后重新导入」及脱敏 `issues`（行号+本地化短句、可展开 `reason`，最多 200 条；不提供跳过复选框）并禁用提交；`total<=0` 或 `items` 为空时显示无账户提示并禁用提交。页面显示顺序流程提示「先导入账户初始化清单，再导入标准流水；账户清单单独提交，不会和流水合并在一起」，不出现同事务合并/联动撤销承诺，不提供撤销账户初始化按钮。确认按钮仅在目标已确认且 `invalidRows==0`、`total>0`、列表非空时可用；提交中显示进度并禁用操作。取消/离开零写入、不调提交；仅 `cacheCopy=true` 清理缓存副本，用户源文件不删。
  - **提交与结果**：确认调用 `accountInitCommit(path, expectedSourceSha256: preflight.sourceSha256, updateExistingNames: 勾选名单)`；成功显示「新建 X，更新 Y，保持不动 Z」与清单总数并 toast 成功、关闭审阅、清理缓存副本，不调用批次刷新、不写导入批次、不提供撤销。返回 `AccountInitReportDto` 且 `invalidRows>0` 按失败零写入处理（展示本地化 issues ≤200、无成功 toast/结果卡、可关闭或重新预检）；抛错 `preflight_stale` 显示「文件已变化，请重新预检后再确认」+ 重新预检按钮，`update_selection_invalid`、`invalid_header`/`invalid_utf8`/`too_many_rows`/`invalid_csv`/`io`、`FX_ERR:currency_invalid`、各 `account_*` 行码与未知码均映射本地化短句，`*_version_unsupported` 显示「此文件需要新版 Rstar，请升级后再导入」，不显示原始码/路径/异常原文。
  - **导出账户初始化清单**：导出段新增入口，调用 `accountInitExport(dir, 当前openDb.bookId)`（注入 `accountInitExportFn`/`backupDirFn`/`saveFileAsFn` 可测），经读取当前账本与现有备份目录后清理临时文件，建议文件名 `rstar-account-init-v1.csv`；保存成功 toast「已导出 N 个账户」，取消保存 toast `exportCancelled` 且清理临时文件；`account_export_duplicate_name` 字面码显示「有同名存活账户，请先到账户管理改名或合并后再导出」，零文件、不调用保存；其它错误本地化兜底（`accountInitExportFailed`）且不回显原始异常/路径。
  - **回归**：`app/test/account_init_ui_test.dart`（合成数据/注入网关：只读预检与取消零写入、五项计数/items/openingIgnored/仅 UpdateCandidate 可选、trim/去重/顺序与精确实参、提交中防重、成功结果/无批次/无撤销/缓存清理、拒绝报告、stale/selection/行码/FX/版本/未知码映射、导出成功/取消/同名阻断/其他错误、2000 行与 360x640 小屏）与 `app/test/l10n_test.dart` 新 key 中英成对/短语断言。
- **Skill 下载卡**：集中常量位于 `app/lib/src/skill_links.dart`，展示规则 Skill `1.0.0` 与账单转换 Skill `1.4.0`（版本由 `skill_links_test.dart` 与 `skills/*/VERSION` 单一来源校验同步）两个入口，每项各有 GitHub、SkillHub 两个复制按钮（只写入剪贴板，不打开链接、不联网、不新增权限）；成功/失败均轻提示。GitHub 常量（`kRuleAuthorSkillGithubUrl` / `kLedgerConverterSkillGithubUrl`）指向已实测 HTTP 200 的 GitHub Release 页面（`rstar-rule-author-v1.0.0` / `rstar-ledger-converter-v1.4.0`，页内含功能说明、校验值、快速上手链接与 ZIP / `SHA256SUMS` 资产）；SkillHub 常量在 owner 同步并回传核验前保持 `null`，按钮禁用并显示「链接准备中」，不复制占位或假链接。当前页无独立「快速上手教程」入口，不新造入口。
- **图文包导入**：选 ZIP 后先只读 `photoImportProbe` 并在确认页展示包内图片数/解压总量、照片卷可用空间与所需空间（`total_uncompressed_bytes + 8 MiB + 32 MiB`；跨卷另查缓存卷），以及匹配到的既有批次（源文件名/导入时间/总行数）。`source_file_name` 取 `PickedFile.name`（为空才回落路径 basename），不使用 SAF 缓存副本名。补图冲突（`conflict_rows > 0 || invalid_img_rows > 0`）在确认页先显示冻结文案 `photoSupplementConflict`（N=`conflict_rows`、M=`invalid_img_rows` 总数，两计数可重叠；不展示异常行号/逐行异常），禁用补图主操作并提供取消/作为新账单导入；有效冲突行只列 `conflict_items`（最多 200 条），仅 `conflict_rows > 200` 标「仅列前 200 行」。begin 竞争复检命中冲突时用通用兜底 `photoSupplementConflictFallback`，不伪造 N/M。`New+allowDuplicate=false` 返回重复（`CSV_ERR/XLSX_ERR:duplicate:<id>`）时展示既有批次信息，主操作进入 `SupplementExisting`，保留取消与显式作为新账单导入；`supplement_batch_not_found` 说明补图要求原账单文件字节完全一致。
- **图文包导入进度/取消/审计**：begin 后每 200ms 轮询 `photoImportPoll` 显示图片/流水进度；`Running` 可取消，`Canceling` 禁用并显示「正在取消…」，`Finalizing` 禁用并显示「正在完成写入，不能取消」；`cancel()` 返回 `false` 后立即 `poll`，按即时状态显示「正在取消…/正在完成/已完成/失败/已取消」，只有 `Canceled` 才显示取消成功且不误报写入。probe 加载可取消，迟到结果不弹确认页也不调 begin；页面退出对活跃导入/导出调用 cancel；缓存副本在终态后清理。结果卡展示导入/跳过/issue（`CSV_ERR:/XLSX_ERR:` 继续走既有映射）与补图目标元信息、受影响行数、图片挂接/新写/复用；补图成功可撤销，确认框写明冻结后果，撤销后展示 affected_rows/removed_keys/removed_files。批次列表每行可打开补图记录审计（`list_photo_supplements`，含已撤销记录的时间/行数/源文件名/状态），支持再次确认后撤销；重复撤销/不存在/跨账本/人工改动保护均走本地化映射。另有「清理导入残留图片」入口调用 `cleanup_photo_import_orphans`。
- **导出**：保留标准 18 列 CSV、单表 XLSX（工作表 `账单`）、旧「导出图片 ZIP」与新增「导出带图片的账单包（ZIP）」入口；导出段使用「导出内容」分组标题，入口副标题均限一行。旧照片 ZIP 保持原语义并注明「仅图片和清单，不含账单或行对应关系」。标准表与图文包导出范围选择弹层：**本月 / 今年 / 全部 / 自定义**：
  - **本月（A14）**：按当前账本 `monthStart` 计算账单月窗口 `exportBillingMonthWindow(now, monthStart)`（不是固定自然月），副标题显示本地起止日「当前账单月：YYYY-MM-DD 至 YYYY-MM-DD」（截止取右开边界 −1ms 的本地日期）。
  - 今年为本地自然年 `[year-01-01, next-year-01-01)`；全部为 0/0；自定为本地日期闭区间转 `[start 0点, end+1天 0点)`。
- **CSV/XLSX 导出流程**：导出到临时文件 → `runExportWithTempCleanup` 确保成功/取消/异常所有路径都删除临时文件 → 通过 SAF `saveFileAs` 另存；结果三态：`true` → `exportCsvDone(rows)`；`false` → `exportCancelled`「已取消保存」；`null`/平台异常 → `backupSaveFailed`「另存备份失败，请重试」。导出异常在页面显示错误卡（含重试）并 toast「操作失败：…」（`importExportFailed`）。照片 ZIP 同样在 `finally` 清理临时 zip，取消提示 `exportCancelled`。
- **v2 导出提示与导出预检阻塞（93-P2-11）**：CSV/XLSX `saved==true` 后读取 `CsvExportDto`/`ExportFileDto` 加法字段，在导出段持久显示提示卡（非瞬态 toast，可复制/关闭）：`needsV2==true` 显著显示「此文件需新版 Rstar」并列出全部 `v2Reasons` 本地化原因（`v2_trigger_refund`/`refund_diff`/`target_amount`/`combo`/`due_date`/`fee_included`/`import_key`/`is_reimburse` 用既有 l10n，`v2_trigger_loan_role` 用 `exportWarningLoanRoleCustom`，未知码用通用短句、不显示原始码）；`issues` 按 `code` 映射 warning 短句（`export_transfer_category_ignored`/`export_category_missing`/`export_import_key_plaintext_omitted`/`export_refund_group_out_of_scope`/`v2_trigger_loan_role`，未知码通用短句）并显示「影响 N 行/组」，不展示 `reason` 原文/原始码/路径；`issuesTruncated==true` 显示「还有更多提示未显示」，`reimportable==false` 显示「此文件可能无法完整重导」；同时展示文件名/格式版本。无 `needsV2` 且无 warning/截断/不可重导时保持既有简洁成功 toast；保存取消不显示提示并清理临时文件；导出期间禁用重复触发。`exportCsv`/`exportXlsx` 抛 `EXPORT_ERR:<code>`（多码 `; ` 拼接取首个稳定码，含 8 个既有 blocking 码与未知码）时走 `format.dart exportErrorText`/`userError` 本地化显示错误卡与 toast，不调用 SAF 保存、不留临时文件、不出现成功 toast/提示卡；`PHOTO_EXPORT_ERR:` 仍走既有图文包映射，不被 `EXPORT_ERR:` 误伤。回归见 `app/test/export_notice_ui_test.dart`（CSV/XLSX、保存取消、≥5 blocking 码+未知、`PHOTO_EXPORT_ERR`、360x640 小屏）。
- **图文包导出流程**：先 `photoExportProbe(book_id, utc_offset_ms, exported_at_ms)`（`exported_at_ms` 取当前 UTC 毫秒并保存回显值）；0 行业务流水提示「无业务流水可导出」，不确认、不调用 begin、不写文件；超限只显示 `export_limit_exceeded` 固定上限文案，不展示实际 N/M。确认页列出导出范围、行数、引用/可放入图片、三类跳过与空间（App 按实际写临时包的临时目录计算 `available_bytes = storageFreeBytes(tempDir)`，与 `required_export_bytes` 比较，严格小于报 `insufficient_space`，等于通过；不是 SAF 目标卷，目标卷由系统保存失败时提示）及冻结隐私文案；确认后 `photoExportBegin` 必须传同一 `exported_at_ms`，确认页/调用实参/probe 回显不一致时在 begin 前报 `exported_at_mismatch`。导出进度/取消与导入共用状态映射（`Running`/`Canceling`/`Finalizing`/`Done`/`Failed`/`Canceled`；`cancel()==false` 后立即 poll 按即时状态显示，仅 `Canceled` 报取消成功）。
- **导出结果、缺图报告与 SAF**：三类跳过（缺图/不可打包/记录损坏）先于成功状态展示，明细按「导出的第 N 条流水 · 第 K 张 · 文件名 · 原因」渲染，K 优先 `source_order`、再取 `source_index + 1`；整行 `img_json` 语法损坏时整体替换位置片段为「位置未知（图片记录损坏）」，不拼成「第 位置未知… 张」，不显示原始 key/内部字段/reason 码/稳定码。成功主文案区分空账本不导出、零图「账单已导出（这本账没有图片）」、全跳过「账单已导出，图片 0 张，有 X 张未放入（查看原因）」与正常/部分包含；有跳过时先看原因且不显示纯成功勾。结果通过 SAF `saveFileAs` 另存临时 ZIP，成功、用户取消、保存失败三态分开提示；取消保存不等于导出取消，保留临时 ZIP 供「再选位置/重新导出」，成功保存、离开页面、重新导出或取消/失败时清理临时 ZIP 与 `.part`。确认页与结果页均展示隐私说明（App 不自动上传；选网盘/同步文件夹可能由该服务上传或备份，仅本机请选本地文件夹）。

## 9. 自动记账（`/auto-bookkeeping`，A07 / B10 / WP-12b）

- **入口与结构**：抽屉「自动记账」进入；紧凑顶栏标题「自动记账」；加载失败卡 + 重试。顺序（`AutoBookkeepingView`）：目标账本软删横幅（条件）、非人民币只读警告（条件）、开关卡（应用内总开关 / 通知栏总开关 / 自动记账状态与暂停恢复）、通知警告卡（无通知权限或运行渠道关闭）、系统授权与诊断（无障碍服务、通知监听兜底、诊断入口、预览悬浮窗）、自动记账规则管理入口、自动入账统计、记账设置（默认账本 / 默认账户 / 先存草稿 / 记账后通知）、草稿箱、支持的应用、已保存的明细、隐私说明。从系统设置返回自动刷新授权/连接状态。
- **草稿箱（B10）**：`autoDrafts` 加载；空态「暂无待确认草稿」；非空显示 `N 条待确认`；行显示分类/时间/账户（存在目标账户即 `targetName` 非空时显示 `→ 目标账户`）/备注/金额与三按钮：
  - 「编辑并确认」：打开独立底部表单，可选类型（支出/收入/转账）、金额（校验 >0 内联 `amountMustBePositive`）、账户、转账目标账户（同账户提示 `msgSameAccounts`）、备注；提交走 `autoConfirmDraft`（生产）或注入回调，成功 toast「已入账」；失败提示 `autoActionFailed` 并保留草稿。
  - 「保存」：直接 `confirmDraft` 确认入账，成功 toast「已入账」；失败提示 `autoActionFailed`。
  - 「删除」：先确认「丢弃此草稿？」/「丢弃后该条自动记账草稿将被删除且无法恢复」/ 按钮「丢弃」，确认后 `discardDraft`，失败提示且保留草稿。
- **目标账本软删横幅（A07）**：当 `settings.targetBookDeleted` 为真时在页面顶部（错误卡之后）显示 `autoTargetBookDeletedBanner`「当前默认入账账本已被删除，请在重新选择前暂停自动记账入库」（有旧账本名时附加「（名称）」）+「重新选择账本」按钮；点击打开账本选择器列出 `data.books`，选择后写入新 `bookId` 并把 `defaultAccountId` 重置为 0（未设置，按支付页识别），保存失败保留原状态并提示。
- **目标与开关**：默认账户 0 表示「未设置（按支付页识别）」，不自动回落到第一个账户；草稿模式开关（「先存草稿，确认后入账」/ 副标题「识别到支付后弹窗确认；关闭则识别即入账」）；记账后通知开关；应用逐个开关；总开关保存后同步原生镜像与清除暂停；通知权限首进按原生 `notif_asked` 只申请一次；暂停只停止新识别，已有草稿仍可确认。
- **规则库入口**：页面「系统授权与诊断」下方卡片「自动记账规则管理」（`autoRulesEntry`）打开真实 `AutoRulesPage`（不是占位页）：底部两页签「应用 / 订阅」+ IndexedStack；应用页签按已安装/未检测分区展示规则场景、支持按应用开关、查看规则详情与版本约束覆盖；订阅页签管理订阅入口；加载失败给出错误与重试，返回自动记账页后刷新（可能重新开启被关闭的应用）。隐私说明明确自动记账只在本机读取支付页面文字/通知标题正文写入本机账本、不上传账本内容。
- **官方规则订阅卡（77-A）**：订阅页在总开关横幅之后显示「官方规则订阅」卡（真实订阅网关上；测试替身/旧页签不渲染）。卡内显示当前版本/「未安装官方规则，需联网同意下载官方规则后才能自动记账」/首次导入待完成说明、最近成功时间、本地化日常短句失败说明 + 检查更新/重试按钮、全局「自动更新规则订阅」开关与每订阅自动更新开关、更新记录（默认收起，按时间倒序，最多 20 条）、「查看来源与隐私细节」折叠区（4 条镜像 URL 与顺序、缓存约 12 小时、仅 GET、固定 `User-Agent`/`Accept`、不带版本/设备/账户/标识头、私有目录存储、`sourceHost`/`visitedHosts` 与稳定错误码诊断）。官方订阅不在普通列表中重复渲染，主文案不显示 host、稳定码或内部 ID；失败不弹全局 toast。
- **版本化联网同意（77-A）**：首次或说明版本升级时在启动/恢复后弹一次日常语言说明（4 个下载服务、约每 24 小时检查一次、第三方可见 IP/请求时间/固定 App 标识、不读取账单/账户/截图也不发送、离线可用、三种停止方式），技术细节只在可展开「查看来源与隐私细节」；同意覆盖官方源自动导入/更新与已添加第三方 HTTPS 订阅的自动更新（第三方逐项可关）。同意前零网络；拒绝记录版本且本版本不再自动弹，卡内保留手动同意入口；总开关关闭时不弹窗、不请求、不推进尝试/失败状态。
- **三种停止语义与组合态（77-A）**：关闭自动更新只停定时检查（手动检查仍可用）；关闭全局「联网控制」暂停全部联网但不撤回同意（显示「联网总开关已关闭，规则检查已暂停，不会发起请求或推进重试」+ 真实「去联网控制」入口，重开不立刻补跑）；「撤回规则联网同意」停止一切规则联网、保留 last-good 离线可用，显示「已撤回同意，规则不联网更新」「撤回后不再发起新请求；已发出的响应不会被采用」与「重新同意并开启」及「只恢复规则联网同意、不自动打开总开关/自动更新开关」旁注。总开关关闭优先于撤回：暂停横幅为主文案，同时保留撤回说明与重新同意按钮。
- **多来源两层选择（77-B）**：规则详情页在忽略版本卡之后、版本组卡之前显示「规则来源」卡（覆盖该 App 的有效订阅候选 + 「自动（按订阅顺序）」）；候选显示包名/作者/版本/启用、停用或无效/当前已安装版本是否适用。选择写入本机 `source_priority.json` 并只影响尝试顺序、不改版本组选择；当前已安装版本有 ≥2 个可用候选时显示冲突提示；之前选择失效/不适用时显示已回退自动顺序（不报错，仍按后续来源尝试）；偏好文件损坏/超限/非法时显示非阻断告警并按自动顺序；保存失败提示且保留原选择。内部规则包标识只在可展开的「查看来源内部标识」显示；来源卡说明偏好只保存在本机、不进备份，换机或恢复备份后按自动顺序尝试。运行时首选命中后，若场景/方式被禁用仍按既有规则阻断，不切换到下一来源。
- **订阅重复与官方身份（77-B）**：导入前预检并本地化提示：第三方订阅同 id 跨来源（文件↔链接或链接换 URL）拒绝；官方规则标识配合文件或非白名单链接提示官方来源冲突并先删除旧订阅；官方标识 + 白名单镜像链接视为同一官方源，按既有重复更新确认后强制更新。重复/冲突不发起导入或写盘。
- **官方来源迁移与归档恢复（77-B）**：官方订阅当前来源属于白名单但不是 canonical 官方地址时，官方卡显示迁移提示与「切换来源」动作，确认后迁移并重新检查官方链；迁移被拒显示本地化短句且不改旧 URL；旧来源不在白名单时仅显示失效提示、无迁移按钮。官方卡可展开「历史版本」（最多 3 个降序归档，显示版本/应用数/规则数）；恢复先确认「当前版本 → 目标版本」并说明会默认暂停官方自动更新、之后再次开启会自动回到远端最新版；恢复后显示已恢复版本、更新记录标为 restored 并显示暂挂提示，可用既有官方自动更新开关重新开启；归档损坏/不存在显示本地化短句且状态不变、不暴露内部标识或稳定码。

## 10. bridge 需求

| 页面 / 能力 | 现状 | 缺口 / 备注 |
|---|---|---|
| 设置项 / 主题 / 偏好读写 | ✅ `getConfig` / `setConfig` 覆盖主题、提醒、节假日开关、首页偏好、常用筛选、搜索历史、自动备份配置等 | 无 |
| 账本 | ✅ `listBooks` / `insertBook` / `updateBook` / `switchBook` / `softDeleteBook` / `updateBookIcon` | 封面为令牌色块 + `books.icon` emoji；无独立封面图片上传 |
| 币种 / 汇率 | ✅ `listCurrencies` / `saveCurrency` / `deleteCurrency`、手动汇率清/设、联网汇率设置 API | 无 |
| 分类 | ✅ `listCategoryTree` / 组与分类 CRUD / `reorderGroups` / `reorderCategories` / `softDeleteGroup` / `softDeleteCategory` / `listCategoryStyles` / `setCategoryStyle`（bridge fn `set_category_style`） | 无 |
| 标签 / 商家 | —（ADR-0081 已退场） | 无入口；历史数据保留策略以 ADR 为准 |
| 成员 | ✅ `listMembers` / `insertMember` / `updateMember` / `softDeleteMember` / `setMemberAvatar` | 无默认勾选 UI；仅借贷对方 |
| 关联 | ✅ `listDetailLinks` / `createDetailLink` / `renameDetailLink` / `deleteDetailLink` / `listLinkDetails` / `removeDetailsFromLink` / `addDetailsToLink` | 无 |
| 预算 | ✅ 月度 `listBudgetsWindow` / 月度预算 CRUD / 转移、周期预算项与预算组 CRUD / `budgetItemStats` / `applyBudgetCarry` | 今日额度由展示层用剩余/剩余天数推导（非 Rust 独立口径） |
| 周期 | ✅ 周期列表/保存 `saveCycleV2`/删除 `deleteCycleV2`/启停 `setCycleEnabled`/移动/重试/提前执行 `executeCycleEarly`/批量推进 `runCyclesWithSchedule`/亲情卡 `runFamilyCycle`/分期 `saveInstallmentPlan` | 存量脏周期「仅更新 next_create_ms 且保留 add_count」的纳窄接口未提供，页面无一键对齐入口 |
| 日历 | ✅ `dayGroupsWindow` 按账单月窗口取数；节假日缓存读写走 configs | 节假日网络请求在 Dart `HolidayService`，不新增 bridge |
| 报销 | ✅ `listWaitReimbursePage`、`searchDetailsPage(bxState=2)` 的 `matchedNetCents`、`nextBxState`、`setBxState` | 无独立 `bx_confirm` 接口 |
| 回收站 | ✅ `listRecycle`、`restoreRecycleBatch` / `purgeRecycleBatch`（scope 0/1/2，All-or-Nothing）、`purgeRecycle` | 无 |
| 备份 / 导入导出 | ✅ `.rstar` 预检/确认/取消/恢复、旧 `.db` 恢复、`exportCsv` / `exportXlsx` / `exportPhotosZip`、`importCsv` / `importXlsx` / `listImportBatches` / `undoImportBatch`；标准表预检/确认 `importPreflight` / `importCommitSkipping` / `importCommitWithPlan`（Bridge `import_preflight` / `import_commit_skipping` / `import_commit_with_plan`）；账户初始化 `accountInitPreflight` / `accountInitCommit` / `accountInitExport`（Bridge `account_init_preflight` / `account_init_commit` / `account_init_export`）；上述与 `exportCsvFn`/`exportXlsxFn`/`backupDirFn`/`pickFileFn` 等网关可注入测试回调，默认仍走真实 bridge/BackupService/PlatformChannel；图文包 `photoImportProbe/Begin/Poll/Cancel`、`photoExportProbe/Begin/Poll/Cancel`、补图撤销/审计/孤儿清理与 `storageFreeBytes`；SAF 经平台通道 | 无（v2 导出原因/警告提示、导出预检阻塞、版本拒绝与账户初始化审阅/确认/导出 UI 已由 93-P2-11 落地；真机截图因无设备未执行） |
| 自动记账 | ✅ `autoSettings` / `autoSettingsWindow` / `autoApps` / `autoDrafts` / `listAutoDetails` / `autoConfirmDraft` / 草稿确认/丢弃与规则目录、订阅、原生状态通道 | 无 |

## 11. 验收（当前关键回归）

1. **设置首屏**：release 下显示 §1.1 实际入口分组，不出现「报表与统计 / 应用锁 / 扩展功能」占位行；关于行能显示版本信息与更新摘要；主题与显示各项改动即时生效并持久化。
2. **A16 节假日隐私**：默认关；关闭时 `HolidayService.loadYearData` / `loadYearDataCached` 零网络（有缓存读缓存，无缓存不可用）；打开先出现披露 `timor.tech` 的同意框，同意后写 `holiday_online_enabled=1`；403 只降级不自动换源；缓存命中时即使开关开启零联网。
3. **通知与提醒**：每日提醒开关/时间选择立即排程并持久化；通知权限中被拒时显示拒绝提示与「去设置开启」；从系统设置回前台刷新权限警示（通知/精确闹钟）；还款/卡到期开关与时间写配置并同步；自定义提醒名称必填校验、固定「每天重复」时间行与响铃开关、删除前确认框、失败回退；加载失败有重试。
4. **周期与日历**：缺节假日缓存时周期页显示横幅并跳过执行（不推进、不删历史、写提示键）；开启联网/缓存恢复并补跑后提示自动清除（含无待补跑时清旧横幅）；跨年 `YYYY-MM-DD` 键不冲突；编辑存量脏周期仅改名/备注保留原 `startMs`，改调度字段才预对齐；新建/改法定工作日缺次年缓存阻断保存；表单非法输入保留并在正确字段内联报错（名称/金额/间隔/结束日/分期期数）；日历首屏离线零外联、开启联网后补缓存、休/班后缀正确、编辑/补记返回刷新。
5. **预算**：月度预算可翻上/下月且按 `month_start` 窗口；预算详情编辑/删除/报表/重试可用；新建预算金额 0 内联报错并保留弹层；周期预算分组头编辑/删除可达、删除组预算项归未分组；自定义周期非法天数内联报错不回退；预算组空名内联。
6. **分类与账本**：分类顶栏 `⋮` 重命名一级组可打开（空名内联），二级行单击打开编辑；拖动排序失败回滚；切档竞态旧响应不覆盖；加载失败可重试；账本空名内联 `bookNameRequired`；月起算日设置与账本切换生效。
7. **首页 B07 与回收站**：老库缺键/旧默认仅触发一次迁移提示，关闭写 `migrated_v2=1` 不再弹；全新安装静默；自定义/显式清空不动；探测失败不误置 1；快捷入口 5/5 满时置灰并提示上限；回收站提示计数等于 6 UI 页签（8 内部 tab）总和；首页空月「全部明细」与今日卡跳 `/list`。
8. **备份与导入导出**：导出「本月」按账本 `monthStart` 计算账单月窗口，副标题起止日期正确（如 `month_start=15` 跨月）；CSV/XLSX 临时文件在成功/取消/异常路径均清理；SAF 成功/取消/失败三态提示正确（取消不误报失败）；恢复文件后的 `rstar-import-*.db` 与 SAF 缓存副本在所有路径清理；标准表导入预检只读不写库、展示目标账本「将导入到：<账本名>」+ 未勾选确认 + 文件名 + v1/v2 + 四计数、重复批次警告与未勾选「仍要再导入一次」、可复制脱敏预检报告/错误；Q4 坏行升序本地化短句 + 可展开脱敏原因、普通坏行默认未勾选、必跳整组单组复选框无成员独立复选框且整组全部行入 `skippedLines`（含仅缺项成员随组跳过提示，纯缺项行不可跳）、未覆盖全部坏行/整组时禁用提交并显示固定提示、`issuesTruncated` 固定提示禁用确认/跳过（含 `issues.length==1` 的 201 成员组）且允许取消；Q2 缺项逐项显式映射/新建默认未选、币种仅映射+提示、无候选禁用映射、歧义禁建、候选单选不显示 id、新建名默认 `item.name` 可编辑且 trim 非空、账户 0..7 类型默认 0 + 可选图标 + 默认属性提示、跨父组同名小类冲突警告与必须改名、同批同名小类拦截、重置与 `missingItemsTruncated` 固定提示；`importCommitWithPlan`/`importCommitSkipping` 精确分发与实参（`allowDuplicate` `null`/`true`、`expectedSourceSha256`、完整有序 `itemResolutions` 字段、升序去重 `skippedLines`）、提交中防重与进度、成功报告（批次 id/新建计数/刷新批次/toast/收起预检）与拒绝/抛错零写入本地化提示（无成功 toast、可关闭/重新预检/复制错误）；仅 `cacheCopy=true` 清理缓存副本、`cacheCopy=false` 保留用户原文件；账户初始化导入只读预检不写库/不调提交、展示「将应用到：<账本名>」+ 未勾选目标确认 + 文件名 + 五计数、虚拟滚动 items 全字段（行号/名称/类型/图标空不占位/币种/分格式化期初与额度/账单日还款日/计入净资产/动作）、`openingIgnored` 显著「已有账户：期初不修改」、仅 `UpdateCandidate` 有默认未勾选更新复选框且提交名按 items 顺序 trim 去重、`invalidRows>0` 显示「清单有错误，修正源文件后重新导入」与脱敏可展开 issues 且无跳过勾选/禁用提交、空清单禁用并提示、顺序提示且无同事务合并/撤销承诺、`accountInitCommit(path, expectedSourceSha256, updateExistingNames)` 精确提交、提交中防重进度、成功「新建 X，更新 Y，保持不动 Z」+总数+toast+清理但无批次/无批次刷新/无撤销、返回 `invalidRows>0` 报告按失败零写入无成功 toast/结果、`preflight_stale`/`update_selection_invalid`/文件/行/FX/版本拒绝/未知码本地化不回显原始码路径；导出账户初始化清单用当前账本 id + 备份目录 + SAF `rstar-account-init-v1.csv`，成功 toast 账户数、取消保存清理临时文件、`account_export_duplicate_name` 显示「有同名存活账户，请先到账户管理改名或合并后再导出」且零保存零文件；CSV/XLSX 导出成功在有 `needsV2` 时持久显示「此文件需新版 Rstar」+全部本地化原因（未知码兜底无原始码）、warnings 映射+「影响 N 行/组」+`issuesTruncated`「还有更多提示未显示」+`reimportable=false`「此文件可能无法完整重导」且可复制/关闭，无提示只保留简洁成功 toast、保存取消不弹提示，`EXPORT_ERR:` 8 个 blocking 码与未知码本地化、零 SAF 保存/零临时文件/无成功提示，`PHOTO_EXPORT_ERR:` 不误伤，标准导入 `CSV_ERR:/XLSX_ERR:standard_ledger_version_unsupported` 与账户初始化版本拒绝显示「此文件需要新版 Rstar，请升级后再导入」；确认真实重复导入、批次撤销、旧批次只读与图文包确认/冲突 200 与 201 截断、补图撤销审计、导入/导出空间边界、导出 0 行/超限/三类跳过/整行损坏位置、取消即时映射、SAF 隐私与临时文件清理符合 §8.2；360x640 小屏确认页/导出提示/账户清单滚动无溢出；本次无连接设备，真机截图未执行。
9. **回收站**：6 档页签计数正确（分类 2+3、预算 5+6）；多选恢复/彻底删除与清空当前页签/全回收站 scope 参数正确；任一失败整批回滚并提示；组合分片提示与退款父单提示正确。
10. **报销**：待报销合计 = `totalCents` 不标已扣退款；已报销合计 = `matchedNetCents` 且标「已报销净额（已扣退款）」；状态推进失败提示不崩；行点击/空态动作返回后刷新。
11. **自动记账**：目标账本软删显示横幅并可重选账本（重选后默认账户归 0）；草稿「删除」必弹确认，「编辑并确认」校验金额/同账户并提交，确认/丢弃失败保留草稿；「自动记账规则管理」打开真实规则页（应用/订阅页签）而非占位页；返回后刷新状态。
