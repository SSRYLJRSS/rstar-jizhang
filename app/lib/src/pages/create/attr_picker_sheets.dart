// 属性选择器 Sheet 组（WP-18）：成员（角色）/ 标签 / 商家 / 币种 / 账本。
//
// 统一形态（§A3「选择器 Sheet」）：PickerSheet 半屏外壳 + GroupedListTile 行；
// 单选点行即回传，标签为多选（顶栏 ✓ 确认）。
library;

import 'package:material_ui/material_ui.dart';

import '../../design/components/grouped_list_tile.dart';
import '../../design/components/picker_sheet.dart';
import '../../design/tokens.dart';
import '../../l10n.dart';
import '../../rust/api.dart';

/// 空列表提示（各选择器共用）。
Widget _emptyHint(BuildContext context, String label) {
  final scheme = Theme.of(context).colorScheme;
  return Padding(
    padding: const EdgeInsets.all(Tokens.s24),
    child: Column(
      children: <Widget>[
        Icon(
          Icons.inbox_outlined,
          size: Tokens.iconEmpty,
          color: scheme.outlineVariant,
        ),
        const SizedBox(height: Tokens.s12),
        Text(
          label,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: Tokens.fontBody,
            color: scheme.onSurfaceVariant,
          ),
        ),
      ],
    ),
  );
}

/// 成员（角色）选择器：单选。
abstract final class MemberPickerSheet {
  /// 打开成员选择器，返回选中成员（取消返回 null）。
  static Future<MemberDto?> show({
    required BuildContext context,
    required List<MemberDto> members,
    required int selectedId,
  }) {
    final s = stringsOf(context);
    return PickerSheet.show<MemberDto>(
      context: context,
      title: s.memberPickerTitle,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (members.isEmpty)
            _emptyHint(context, s.emptyList)
          else
            for (final m in members)
              GroupedListTile(
                icon: Icons.person_outline,
                title: m.name,
                subtitle: m.isDefault ? s.currentBook : null,
                trailing: m.id == selectedId
                    ? Icon(
                        Icons.check,
                        size: Tokens.iconMd,
                        color: Theme.of(context).colorScheme.primary,
                      )
                    : null,
                onTap: () => Navigator.of(context).pop(m),
              ),
        ],
      ),
    );
  }
}

/// 标签选择器：多选（顶栏 ✓ 确认，未选表示无标签）。
abstract final class TagPickerSheet {
  /// 打开标签选择器，返回新标签 id 列表（取消返回 null）。
  static Future<List<int>?> show({
    required BuildContext context,
    required List<TagDto> tags,
    required List<int> selectedIds,
  }) {
    final s = stringsOf(context);
    final scheme = Theme.of(context).colorScheme;
    // 选中集合在 sheet 内自行维护（关闭时才回传，避免每点一次都重建页面）
    final selected = <int>{...selectedIds};
    return PickerSheet.show<List<int>>(
      context: context,
      title: s.tagPickerTitle,
      actions: <Widget>[
        IconButton(
          icon: const Icon(Icons.check),
          tooltip: s.save,
          onPressed: () => Navigator.of(context).pop(selected.toList()),
        ),
      ],
      child: StatefulBuilder(
        builder: (BuildContext context, StateSetter setSheetState) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              if (tags.isEmpty)
                _emptyHint(context, s.emptyList)
              else
                for (final t in tags)
                  GroupedListTile(
                    icon: Icons.sell_outlined,
                    title: t.name,
                    trailing: selected.contains(t.id)
                        ? Icon(
                            Icons.check,
                            size: Tokens.iconMd,
                            color: scheme.primary,
                          )
                        : null,
                    onTap: () => setSheetState(() {
                      if (!selected.remove(t.id)) selected.add(t.id);
                    }),
                  ),
            ],
          );
        },
      ),
    );
  }
}

/// 商家选择器：单选（本轮只展示列表，新建商家由 WP-22 接入）。
abstract final class ShopPickerSheet {
  /// 打开商家选择器，返回选中商家（取消返回 null）。
  static Future<ShopDto?> show({
    required BuildContext context,
    required List<ShopDto> shops,
    required int selectedId,
  }) {
    final s = stringsOf(context);
    final scheme = Theme.of(context).colorScheme;
    return PickerSheet.show<ShopDto>(
      context: context,
      title: s.shopPickerTitle,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (shops.isEmpty)
            _emptyHint(context, s.emptyList)
          else
            for (final shop in shops)
              GroupedListTile(
                icon: Icons.storefront_outlined,
                title: shop.name,
                subtitle: shop.groupName.isEmpty ? null : shop.groupName,
                trailing: shop.id == selectedId
                    ? Icon(
                        Icons.check,
                        size: Tokens.iconMd,
                        color: scheme.primary,
                      )
                    : null,
                onTap: () => Navigator.of(context).pop(shop),
              ),
        ],
      ),
    );
  }
}

/// 币种选择器：单选（金额换算仍由 bridge 完成）。
abstract final class CurrencyPickerSheet {
  /// 打开币种选择器，返回选中币种（取消返回 null）。
  static Future<CurrencyDto?> show({
    required BuildContext context,
    required List<CurrencyDto> currencies,
    required int selectedId,
  }) {
    final s = stringsOf(context);
    final scheme = Theme.of(context).colorScheme;
    return PickerSheet.show<CurrencyDto>(
      context: context,
      title: s.currencyLabel,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          for (final c in currencies)
            GroupedListTile(
              icon: Icons.currency_exchange,
              title: c.code,
              subtitle: c.isBase ? s.baseCurrencyHint : c.name,
              trailing: c.id == selectedId
                  ? Icon(
                      Icons.check,
                      size: Tokens.iconMd,
                      color: scheme.primary,
                    )
                  : null,
              onTap: () => Navigator.of(context).pop(c),
            ),
        ],
      ),
    );
  }
}

/// 账本选择器：单选（顶栏账本名 ▾ 入口）。
abstract final class BookPickerSheet {
  /// 打开账本选择器，返回选中账本（取消返回 null）。
  static Future<BookDto?> show({
    required BuildContext context,
    required List<BookDto> books,
  }) {
    final s = stringsOf(context);
    return PickerSheet.show<BookDto>(
      context: context,
      title: s.myBooks,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          for (final b in books)
            GroupedListTile(
              icon: Icons.menu_book_outlined,
              title: b.name,
              subtitle: b.isCurrent ? s.currentBook : b.currencyCode,
              trailing: b.isCurrent
                  ? Icon(
                      Icons.check,
                      size: Tokens.iconMd,
                      color: Theme.of(context).colorScheme.primary,
                    )
                  : null,
              onTap: () => Navigator.of(context).pop(b),
            ),
        ],
      ),
    );
  }
}
