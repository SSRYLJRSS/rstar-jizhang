// 自动记账诊断页的数据边界（B1a）。
//
// 页面只依赖 [AutoDiagnosticsGateway]：真实实现读 bridge（最近账单/草稿、应用
// 列表）+ 平台通道（系统状态/按包统计/日志导出）；测试注入合成数据，不加载
// 原生库、不触碰生成绑定，也不联网。
//
// 本页只展示可观测性事实，不改变判重/解析/入库逻辑。
library;

import '../../db.dart';
import '../../format.dart';
import '../../platform/channel.dart';
import '../../rust/api.dart';

/// 诊断页一次加载得到的全部事实。
class AutoDiagnosticsData {
  /// 创建快照。
  const AutoDiagnosticsData({
    required this.accessibilityEnabled,
    required this.accessibilityRunning,
    required this.accessibilityTool,
    required this.notificationEnabled,
    required this.notificationConnected,
    required this.keepaliveAttempted,
    required this.keepaliveStarted,
    required this.reconnectCount,
    required this.apps,
    required this.bills,
  });

  /// 系统无障碍授权是否已勾选本应用。
  final bool accessibilityEnabled;

  /// 无障碍服务是否已实际连接。
  final bool accessibilityRunning;

  /// 系统是否把服务当作 accessibility tool；null = 系统不提供该信息。
  final bool? accessibilityTool;

  /// 系统「通知使用权限」是否已授予。
  final bool notificationEnabled;

  /// 通知监听服务是否已实际连接。
  final bool notificationConnected;

  /// 是否尝试过前台保活。
  final bool keepaliveAttempted;

  /// 最近一次前台保活是否成功。
  final bool keepaliveStarted;

  /// 服务被系统重新连接的次数。
  final int reconnectCount;

  /// 与 `AUTO_APPS` 同序的应用行（含每包事件汇总）。
  final List<AutoAppDiagnostics> apps;

  /// 最近的自动账单与草稿（新→旧，最多 10 条）。
  final List<AutoBillRow> bills;
}

/// 单个内置应用的事件汇总。
class AutoAppDiagnostics {
  /// 创建应用行。
  const AutoAppDiagnostics({
    required this.key,
    required this.eventCount,
    this.lastEventMs,
    this.lastResult,
  });

  /// 稳定 key（与 Rust `AUTO_APPS` 一致）。
  final String key;

  /// 该应用下所有包名的事件总数。
  final int eventCount;

  /// 最后一次事件时间（毫秒 UTC）；null = 没有事件。
  final int? lastEventMs;

  /// 最后一次处置结果码（0..5）；null = 没有事件或尚未返回结果。
  final int? lastResult;
}

/// 一条自动账单或草稿（只保留展示字段，不含备注/原文）。
class AutoBillRow {
  /// 创建行。
  const AutoBillRow({
    required this.timeMs,
    required this.amountCents,
    required this.sign,
    required this.accountName,
    required this.categoryName,
    required this.isDraft,
  });

  /// 交易时间（毫秒 UTC）。
  final int timeMs;

  /// 金额（分，正数）。
  final int amountCents;

  /// 方向符号（支出 `-`、收入 `+`、转账空串）。
  final String sign;

  /// 账户名（转账为 `转出 → 转入`）。
  final String accountName;

  /// 分类名（可能为空）。
  final String categoryName;

  /// true = 待确认草稿；false = 已入账。
  final bool isDraft;
}

/// 诊断页的数据源与操作接口。
abstract class AutoDiagnosticsGateway {
  /// 读取诊断页全部事实。
  Future<AutoDiagnosticsData> load();

  /// 打开本应用的无障碍服务设置（复用现有通道）。
  Future<bool> openAccessibilitySettings();

  /// 打开系统「通知使用权限」设置。
  Future<bool> openNotificationListenerSettings();

  /// 把原生诊断日志复制到 cache。
  Future<DiagExportResult> exportLog();

  /// 让用户选另存位置并写入 [path]。
  Future<bool> saveFileAs(String path, String name);
}

/// 真实实现：bridge + Android 平台通道。
class BridgeAutoDiagnosticsGateway implements AutoDiagnosticsGateway {
  /// 创建网关。
  const BridgeAutoDiagnosticsGateway();

  @override
  Future<AutoDiagnosticsData> load() async {
    await ensureDb();
    final now = DateTime.now();
    // 只取生效账本的最近自动明细；月份窗口不影响本页展示。
    final settings = await autoSettings(
      nowMs: now.millisecondsSinceEpoch,
      utcOffsetMs: now.timeZoneOffset.inMilliseconds,
    );
    final apps = await autoApps();
    final saved = await listAutoDetails(bookId: settings.bookId, limit: 10);
    final drafts = await autoDrafts();
    final snapshot = await PlatformChannel.autoDiagnostics();

    final stats = <String, AutoPackageStats>{
      for (final item in snapshot?.packages ?? const <AutoPackageStats>[])
        item.pkg: item,
    };

    final bills = <AutoBillRow>[
      for (final d in saved)
        AutoBillRow(
          timeMs: d.timeMs.toInt(),
          amountCents: d.amountCents.toInt(),
          sign: d.sign,
          accountName: accountText(d),
          categoryName: d.categoryName,
          isDraft: false,
        ),
      for (final d in drafts)
        AutoBillRow(
          timeMs: d.timeMs.toInt(),
          amountCents: d.amountCents.toInt(),
          sign: switch (d.kind.toInt()) {
            1 => '+',
            2 => '',
            _ => '-',
          },
          accountName: d.targetName.isEmpty
              ? d.accountName
              : '${d.accountName} → ${d.targetName}',
          categoryName: d.categoryName,
          isDraft: true,
        ),
    ]..sort((AutoBillRow a, AutoBillRow b) => b.timeMs.compareTo(a.timeMs));

    return AutoDiagnosticsData(
      accessibilityEnabled: snapshot?.accessibilityEnabled ?? false,
      accessibilityRunning: snapshot?.accessibilityRunning ?? false,
      accessibilityTool: snapshot?.accessibilityTool,
      notificationEnabled: snapshot?.notificationEnabled ?? false,
      notificationConnected: snapshot?.notificationConnected ?? false,
      keepaliveAttempted: snapshot?.keepaliveAttempted ?? false,
      keepaliveStarted: snapshot?.keepaliveStarted ?? false,
      reconnectCount: snapshot?.reconnectCount ?? 0,
      apps: <AutoAppDiagnostics>[for (final app in apps) _combine(app, stats)],
      bills: bills.take(10).toList(growable: false),
    );
  }

  /// 把一个应用的所有包名统计合并成一行；最后结果取最近一次事件所在的包。
  AutoAppDiagnostics _combine(
    AutoAppDto app,
    Map<String, AutoPackageStats> stats,
  ) {
    var count = 0;
    int? lastMs;
    int? lastResult;
    for (final spec in app.pkgs) {
      for (final entry in stats.entries) {
        if (!_pkgMatches(spec, entry.key)) continue;
        final item = entry.value;
        count += item.count;
        if (lastMs == null || item.lastEventMs > lastMs) {
          lastMs = item.lastEventMs;
          lastResult = item.lastResult < 0 ? null : item.lastResult;
        }
      }
    }
    return AutoAppDiagnostics(
      key: app.key,
      eventCount: count,
      lastEventMs: lastMs,
      lastResult: lastResult,
    );
  }

  /// 精确包名或前缀族（Rust `AUTO_APPS` 以 `.` 结尾表示前缀）。
  bool _pkgMatches(String spec, String pkg) =>
      spec.endsWith('.') ? pkg.startsWith(spec) : pkg == spec;

  @override
  Future<bool> openAccessibilitySettings() =>
      PlatformChannel.openAccessibilityServiceDetails();

  @override
  Future<bool> openNotificationListenerSettings() =>
      PlatformChannel.openNotificationListenerSettings();

  @override
  Future<DiagExportResult> exportLog() => PlatformChannel.exportDiagLog();

  @override
  Future<bool> saveFileAs(String path, String name) =>
      PlatformChannel.saveFileAs(path, name);
}
