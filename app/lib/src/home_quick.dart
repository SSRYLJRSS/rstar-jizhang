// 首页快捷入口目录：路由 → 图标 / 短标签。
//
// 首页渲染与「首页设置」候选池共用同一份目录，避免出现「设置页能选、
// 首页却不显示」的断链；未知路由回退到通用图标并原样展示路由。
library;

import 'package:material_ui/material_ui.dart';

import 'l10n.dart';

/// 路由对应图标。
IconData homeQuickIcon(String route) => switch (route) {
  '/list' => Icons.receipt_long_outlined,
  '/charts' => Icons.pie_chart_outline,
  '/accounts' => Icons.account_balance_wallet_outlined,
  '/categories' => Icons.category_outlined,
  '/books' => Icons.menu_book_outlined,
  '/settings' => Icons.settings_outlined,
  '/search' => Icons.search,
  '/calendar' => Icons.calendar_month_outlined,
  '/budgets' => Icons.savings_outlined,
  '/cycles' => Icons.autorenew,
  '/reimburse' => Icons.receipt_outlined,
  '/receivable' => Icons.swap_horiz,
  '/tags-shops' => Icons.sell_outlined,
  '/members' => Icons.group_outlined,
  '/links' => Icons.link,
  '/backup' => Icons.backup_outlined,
  '/import-export' => Icons.import_export,
  '/cloud' => Icons.cloud_outlined,
  '/recycle' => Icons.delete_outline,
  '/auto-bookkeeping' => Icons.bolt_outlined,
  '/home-settings' => Icons.dashboard_customize_outlined,
  '/create-settings' => Icons.tune,
  _ => Icons.apps,
};

/// 路由对应短标签（底部快捷条只有一格宽度，尽量 2–4 个字）。
String homeQuickLabel(RstarStrings s, String route) => switch (route) {
  '/list' => s.entryDetails,
  '/charts' => s.entryCharts,
  '/accounts' => s.entryAccounts,
  '/categories' => s.entryCategories,
  '/books' => s.entryBooks,
  '/settings' => s.entrySettings,
  '/search' => s.quickSearch,
  '/calendar' => s.quickCalendar,
  '/budgets' => s.quickBudget,
  '/cycles' => s.quickCycle,
  '/reimburse' => s.quickReimburse,
  '/receivable' => s.quickReceivable,
  '/tags-shops' => s.quickTagsShops,
  '/members' => s.quickMembers,
  '/links' => s.quickLinks,
  '/backup' => s.quickBackup,
  '/import-export' => s.quickImportExport,
  '/cloud' => s.quickCloud,
  '/recycle' => s.quickRecycle,
  '/auto-bookkeeping' => s.quickAutoBookkeeping,
  '/home-settings' => s.quickHomeSettings,
  '/create-settings' => s.quickCreateSettings,
  _ => route,
};
