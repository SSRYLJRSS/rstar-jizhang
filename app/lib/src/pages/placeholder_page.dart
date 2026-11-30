// 占位页（WP-12；WP-17 扩充）：管理页组 / 功能页组 / 外壳未实现入口的路由落点。
//
// 标题按 [PageKey] 经 l10n 表解析（业务文案不落路由表，集中 src/l10n.dart）。
// WP-17 起抽屉与外壳顶栏的 P1/P2 入口也指向本页（入口必须在、但不崩溃）。
library;

import 'package:material_ui/material_ui.dart';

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

/// 占位页：入口名 + 「将在后续版本接入」提示。
class PlaceholderPage extends StatelessWidget {
  const PlaceholderPage({super.key, required this.pageKey, this.title});

  final PageKey pageKey;

  /// 标题覆盖（WP-21a）：设置页的未实装二级入口（记账设置 / 应用锁 ……）直接
  /// 传入已本地化的标题，免得为每个占位二级页新增 [PageKey]；null = 按 [pageKey] 解析。
  final String? title;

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
      body: Center(child: Text('「$pageTitle」${s.comingSoon}')),
    );
  }
}
