// 自动记账设置页的数据与写入边界（UI-11）。
//
// 页面只依赖 [AutoBookkeepingGateway]：真实实现走 bridge + 平台通道；
// 测试注入合成数据，不加载原生库、不触碰生成绑定。
library;

import '../../calendar.dart';
import '../../db.dart';
import '../../platform/channel.dart';
import '../../rust/api.dart';

/// 自动记账设置页一次加载得到的全部事实。
class AutoPageData {
  /// 创建页面快照。
  const AutoPageData({
    required this.settings,
    required this.apps,
    required this.saved,
    required this.drafts,
    required this.books,
    required this.accounts,
    required this.accessibilityEnabled,
    this.notificationListenerEnabled = false,
    this.notificationListenerConnected = false,
    required this.entryEnabled,
    required this.paused,
    required this.notificationPermissionGranted,
    required this.keepaliveChannelEnabled,
  });

  /// 设置（含今日/本月/累计计数）。
  final AutoSettingsDto settings;

  /// 内置应用（与 Rust `AUTO_APPS` 同源）的逐项开关状态。
  final List<AutoAppDto> apps;

  /// 已保存的自动记账明细（新→旧）。
  final List<DetailDto> saved;

  /// 待确认草稿（新→旧）。
  final List<AutoDraftDto> drafts;

  /// 可选的默认账本。
  final List<BookDto> books;

  /// 目标账本下的可选账户。
  final List<AccountDto> accounts;

  /// 系统无障碍服务当前是否已启用（独立于应用内总开关）。
  final bool accessibilityEnabled;

  /// 系统「通知使用权限」是否已授予（通知监听兜底通道，独立于无障碍）。
  final bool notificationListenerEnabled;

  /// 已授权的通知监听服务是否已实际连接（系统勾选 ≠ 已绑定）。
  final bool notificationListenerConnected;

  /// 通知栏总开关（入口）是否开启；缺失按开。
  final bool entryEnabled;

  /// 自动记账是否已暂停（只挡新识别，不影响草稿确认与手工记账）。
  final bool paused;

  /// Android 13+ 通知权限是否已授予。
  final bool notificationPermissionGranted;

  /// 「自动记账」卡片渠道是否未被系统关闭。
  final bool keepaliveChannelEnabled;
}

/// 自动记账设置页的数据源与写入接口。
abstract class AutoBookkeepingGateway {
  /// 读取页面全部事实。
  Future<AutoPageData> load();

  /// 整组写回设置（bridge 侧校验账本/账户归属）。
  Future<void> saveSettings({
    required bool enabled,
    required bool notify,
    required int bookId,
    required int defaultAccountId,
    required List<String> disabledApps,
    required bool draftMode,
  });

  /// 单应用开关。
  Future<void> setAppEnabled({required String key, required bool enabled});

  /// 确认草稿入库。
  Future<void> confirmDraft(AutoDraftDto draft);

  /// 丢弃草稿。
  Future<void> discardDraft(AutoDraftDto draft);

  /// 重新读取系统无障碍服务状态。
  Future<bool> isAccessibilityEnabled();

  /// 打开系统无障碍设置页。
  Future<bool> openAccessibilitySettings();

  /// 直达本应用的无障碍服务详情页（默认退回总列表，测试桩无需实现）。
  Future<bool> openAccessibilityServiceDetails() => openAccessibilitySettings();

  /// 服务是否已实际连接（默认 true，避免旧测试桩误报未运行）。
  Future<bool> isAccessibilityRunning() async => true;

  /// 确保通知权限（Android 13+）；拒绝不影响记账，只影响「已记账」通知。
  Future<bool> ensureNotificationPermission();

  /// 系统「通知使用权限」是否已授予（通知监听兜底；测试桩默认 false）。
  Future<bool> isNotificationListenerEnabled() async => false;

  /// 已授权的通知监听服务是否已实际连接（测试桩默认 false）。
  Future<bool> isNotificationListenerConnected() async => false;

  /// 打开系统「通知使用权限」列表（测试桩默认 false）。
  Future<bool> openNotificationListenerSettings() async => false;

  /// 写通知栏总开关（入口）；轻量路径，不触发整页重载。
  Future<void> setEntryEnabled(bool enabled);

  /// 暂停/恢复自动记账。
  Future<void> setPaused(bool paused);

  /// 清除暂停（自动开关从关到开、恢复后）。
  Future<void> clearPause();

  /// 同步卡片显示镜像（-1 未知 / 0 关 / 1 开）。
  Future<void> setAutoEnabledMirror(int value);

  /// 首次使用申请通知权限（`notif_asked` 防重复弹）；返回是否已授予。
  Future<bool> requestNotificationPermissionOnce() async => false;

  /// 跳系统本应用通知设置。
  Future<bool> openNotificationSettings() async => false;

  /// Android 13+ 请求添加磁贴。
  Future<bool> requestAddTile() async => false;

  /// 让无障碍服务弹出预览面板；返回是否真的展示。
  Future<bool> previewPanel();
}

/// 真实实现：bridge 与 Android 平台通道。
class BridgeAutoBookkeepingGateway implements AutoBookkeepingGateway {
  /// 创建 bridge 网关。
  const BridgeAutoBookkeepingGateway();

  @override
  Future<AutoPageData> load() async {
    final info = await ensureDb();
    final now = DateTime.now();
    // 先取生效账本 id（含配置回落），再按该账本的月起算日算本地账单月窗口，
    // 保证自动“本月”与首页账单月完全一致（RP-02/B6）。
    final probe = await autoSettings(
      nowMs: now.millisecondsSinceEpoch,
      utcOffsetMs: now.timeZoneOffset.inMilliseconds,
    );
    final books = await listBooks();
    var monthStart = info.monthStart;
    for (final b in books) {
      if (b.id.toInt() == probe.bookId.toInt()) {
        monthStart = b.monthStart.toInt();
        break;
      }
    }
    final windows = LocalWindows(now, monthStart);
    final settings = await autoSettingsWindow(
      dayStartMs: windows.day.startMs,
      dayEndMs: windows.day.endMs,
      monthStartMs: windows.month.startMs,
      monthEndMs: windows.month.endMs,
    );
    final apps = await autoApps();
    final saved = await listAutoDetails(bookId: settings.bookId, limit: 50);
    final drafts = await autoDrafts();
    final accounts = await listAccounts(bookId: settings.bookId);
    // 三个系统事实并行读取：无障碍授权、通知使用权、监听器是否已实际绑定。
    final auth = await Future.wait<bool>(<Future<bool>>[
      PlatformChannel.isAccessibilityEnabled(),
      PlatformChannel.isNotificationListenerEnabled(),
      PlatformChannel.isNotificationListenerConnected(),
    ]);
    // 单一事实源在 Rust：这里只把真实开关同步成卡片显示镜像，并清掉「自动关但
    // 暂停仍 true」的残留。平台不可用时镜像保持未知，卡片不会谎称运行中。
    await PlatformChannel.setAutoEnabledMirror(settings.enabled ? 1 : 0);
    if (!settings.enabled) await PlatformChannel.clearAutoPause();
    final native = await PlatformChannel.autoNativeState();
    return AutoPageData(
      settings: settings,
      apps: apps,
      saved: saved,
      drafts: drafts,
      books: books,
      accounts: accounts,
      accessibilityEnabled: auth[0],
      notificationListenerEnabled: auth[1],
      notificationListenerConnected: auth[2],
      entryEnabled: native?.entryEnabled ?? true,
      paused: native?.paused ?? false,
      notificationPermissionGranted:
          native?.notificationPermissionGranted ?? true,
      keepaliveChannelEnabled: native?.keepaliveChannelEnabled ?? true,
    );
  }

  @override
  Future<void> saveSettings({
    required bool enabled,
    required bool notify,
    required int bookId,
    required int defaultAccountId,
    required List<String> disabledApps,
    required bool draftMode,
  }) => setAutoSettings(
    enabled: enabled,
    notify: notify,
    bookId: bookId,
    defaultAccountId: defaultAccountId,
    disabledApps: disabledApps,
    draftMode: draftMode,
  );

  @override
  Future<void> setAppEnabled({required String key, required bool enabled}) =>
      setAutoAppEnabled(key: key, enabled: enabled);

  @override
  Future<void> confirmDraft(AutoDraftDto draft) => autoConfirmDraft(
    draftId: draft.id,
    kind: draft.kind,
    amountCents: draft.amountCents,
    categoryId: 0,
    accountId: 0,
    targetAccountId: 0,
    remark: draft.note,
    nowMs: DateTime.now().millisecondsSinceEpoch,
    langTag: 'zh',
  );

  @override
  Future<void> discardDraft(AutoDraftDto draft) =>
      autoDiscardDraft(draftId: draft.id);

  @override
  Future<bool> isAccessibilityEnabled() =>
      PlatformChannel.isAccessibilityEnabled();

  @override
  Future<bool> openAccessibilitySettings() =>
      PlatformChannel.openAccessibilitySettings();

  @override
  Future<bool> openAccessibilityServiceDetails() =>
      PlatformChannel.openAccessibilityServiceDetails();

  @override
  Future<bool> isAccessibilityRunning() =>
      PlatformChannel.isAccessibilityRunning();

  @override
  Future<bool> ensureNotificationPermission() =>
      PlatformChannel.ensureNotificationPermission();

  @override
  Future<bool> isNotificationListenerEnabled() =>
      PlatformChannel.isNotificationListenerEnabled();

  @override
  Future<bool> isNotificationListenerConnected() =>
      PlatformChannel.isNotificationListenerConnected();

  @override
  Future<bool> openNotificationListenerSettings() =>
      PlatformChannel.openNotificationListenerSettings();

  @override
  Future<void> setEntryEnabled(bool enabled) async {
    await PlatformChannel.setAutoEntryEnabled(enabled);
  }

  @override
  Future<void> setPaused(bool paused) async {
    await PlatformChannel.setAutoPaused(paused);
  }

  @override
  Future<void> clearPause() async {
    await PlatformChannel.clearAutoPause();
  }

  @override
  Future<void> setAutoEnabledMirror(int value) async {
    await PlatformChannel.setAutoEnabledMirror(value);
  }

  @override
  Future<bool> requestNotificationPermissionOnce() =>
      PlatformChannel.requestNotificationPermissionOnce();

  @override
  Future<bool> openNotificationSettings() =>
      PlatformChannel.openNotificationSettings();

  @override
  Future<bool> requestAddTile() => PlatformChannel.requestAddTile();

  @override
  Future<bool> previewPanel() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final draftId = await autoPreviewPanel(nowMs: now);
    return PlatformChannel.showPreviewPanel(draftId);
  }
}
