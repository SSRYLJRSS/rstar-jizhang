// 占位页（WP-12；WP-17 扩充；UI-10 统一视觉）：管理页组 / 功能页组 /
// 外壳未实现入口的路由落点。
//
// 标题按 [PageKey] 经 l10n 表解析（业务文案不落路由表，集中 src/l10n.dart）。
// 本页只做「入口占位 + 返回」，不承载任何业务实现（ADR-0036）：
// - 未完成入口在 release 由路由门控隐藏；若仍被打开，只显示中性说明，不承诺后续接入；
// - debug/设计走查（[kShowUnfinishedEntries]）保留「将在后续版本接入」提示，便于继续开发。
library;

import 'package:material_ui/material_ui.dart';

import '../design/components/empty_state.dart';
import '../design/tokens.dart';
import '../feature_flags.dart';
import '../l10n.dart';

/// 占位路由键（与 main.dart 路由表一一对应）。
enum PageKey {
  charts,
  accounts,
  categories,
  books,
  settings,

  /// 自动记账（WP-23 实装）。
  autoBookkeeping,

  /// 应收应付（P2）。
  receivable,

  /// 数据备份与恢复（WP-23 实装）。
  backup,

  /// 账单导入与导出（WP-23 实装）。
  importExport,

  /// 帮助与反馈（P2）。
  help,

  /// 全局搜索（WP-19 实装）。
  search,

  /// 首页设置（自定义首页，P1）。
  homeSettings,
}

/// 占位页：入口名 + 中性说明 + 返回。
///
/// [showUnfinished] 与路由门控同源（默认 [kShowUnfinishedEntries]）：
/// - true：显示「将在后续版本接入」（仅开发/走查可见）；
/// - false：只显示「当前版本暂未提供此功能」，不出现任何后续版本承诺。
class PlaceholderPage extends StatelessWidget {
  /// 创建占位页。
  const PlaceholderPage({
    super.key,
    required this.pageKey,
    this.title,
    this.showUnfinished = kShowUnfinishedEntries,
  });

  /// 占位路由键。
  final PageKey pageKey;

  /// 标题覆盖（WP-21a）：设置页的未实装二级入口（记账设置 / 应用锁 ……）直接
  /// 传入已本地化的标题，免得为每个占位二级页新增 [PageKey]；null = 按 [pageKey] 解析。
  final String? title;

  /// 是否按「未完成入口」呈现（默认跟随全局门控）。
  final bool showUnfinished;

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    final pageTitle =
        title ??
        switch (pageKey) {
          PageKey.charts => s.entryCharts,
          PageKey.accounts => s.entryAccounts,
          PageKey.categories => s.entryCategories,
          PageKey.books => s.entryBooks,
          PageKey.settings => s.drawerSettings,
          PageKey.autoBookkeeping => s.drawerAutoBookkeeping,
          PageKey.receivable => s.drawerReceivable,
          PageKey.backup => s.drawerBackup,
          PageKey.importExport => s.drawerImportExport,
          PageKey.help => s.drawerHelp,
          PageKey.search => s.searchTitle,
          PageKey.homeSettings => s.homeSettingsTitle,
        };
    return Scaffold(
      appBar: AppBar(title: Text(pageTitle)),
      body: EmptyState(
        message: showUnfinished
            ? '「$pageTitle」${s.comingSoon}'
            : s.pageNotAvailable,
        illustration: Icon(
          Icons.inbox_outlined,
          size: Tokens.iconEmpty,
          color: Theme.of(context).colorScheme.outline,
        ),
        action: OutlinedButton(
          style: OutlinedButton.styleFrom(
            minimumSize: const Size(0, Tokens.touchTarget),
          ),
          onPressed: () => Navigator.of(context).maybePop(),
          child: Text(s.backToPrev),
        ),
      ),
    );
  }
}
