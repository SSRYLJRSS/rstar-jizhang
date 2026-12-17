// 属性选择器 Sheet 组（WP-18）：借贷对方（成员）/ 账本。
//
// 统一形态（§A3「选择器 Sheet」）：PickerSheet 半屏外壳 + GroupedListTile 行。
// ADR-0081：标签/商家/成员分摊选择器已退场，成员只服务借贷对方。
library;

import 'package:material_ui/material_ui.dart';

import '../../currency.dart';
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

/// 借贷对方成员选择器：单选，只列 live 同账本成员。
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
            _emptyHint(context, s.memberPickerEmpty)
          else
            for (final m in members)
              GroupedListTile(
                icon: Icons.person_outline,
                title: m.name,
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
              subtitle: b.isCurrent
                  ? s.currentBook
                  : displayCurrencyForBookDto(b).unit,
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
