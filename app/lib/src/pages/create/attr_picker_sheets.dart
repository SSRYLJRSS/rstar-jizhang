// 属性选择器 Sheet 组（WP-18）：成员（角色）/ 标签 / 商家 / 币种 / 账本。
//
// 统一形态（§A3「选择器 Sheet」）：PickerSheet 半屏外壳 + GroupedListTile 行；
// 单选点行即回传，标签为多选（顶栏 ✓ 确认）。
library;

import 'package:material_ui/material_ui.dart';

import '../../amount.dart';
import '../../currency.dart';
import '../../design/components/money_text.dart';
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
///
/// 已停用：记账页不再显示标签入口；保留实现供旧数据兼容/恢复。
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

/// 成员分摊（F1-01）：多成员逐人金额，合计必须等于账单金额。
///
/// 返回 `null` = 取消（调用方保持原分摊）；返回空列表 = 不设分摊。
/// 金额单位分；单人分摊等价于「整笔记在该成员名下」。
///
/// 已停用：支出/收入不再显示成员分摊入口；保留实现供旧数据兼容。
abstract final class MemberSplitSheet {
  /// 打开分摊编辑器。
  static Future<List<MemberShareDto>?> show({
    required BuildContext context,
    required List<MemberDto> members,
    required int totalCents,
    required List<MemberShareDto> initial,
  }) {
    final s = stringsOf(context);
    final currency = CurrencyScope.maybeCurrencyOf(context);
    final decimals = currency?.decimals ?? 2;
    final scheme = Theme.of(context).colorScheme;
    final selected = <int>{for (final x in initial) x.memberId};
    final controllers = <int, TextEditingController>{};
    for (final m in members) {
      String text = '';
      for (final x in initial) {
        if (x.memberId == m.id && x.amountCents > 0) {
          text = moneyTextOf(
            x.amountCents,
            currency: currency,
            showUnit: false,
          );
          break;
        }
      }
      controllers[m.id] = TextEditingController(text: text);
    }
    // 无历史分摊：默认选中默认成员并填整笔金额（与原版单人角色语义一致）。
    if (selected.isEmpty && members.isNotEmpty) {
      final def = members.firstWhere(
        (m) => m.isDefault,
        orElse: () => members.first,
      );
      selected.add(def.id);
      controllers[def.id]!.text = moneyTextOf(
        totalCents,
        currency: currency,
        showUnit: false,
      );
    }
    String? error;

    /// 金额文本 → 分；空 = 0；非法返回 null。
    int? parseYuan(String raw) {
      final t = raw.trim();
      if (t.isEmpty) return 0;
      return tryParseAmountText(t, decimals: decimals);
    }

    final future = PickerSheet.show<List<MemberShareDto>>(
      context: context,
      title: s.memberSplitTitle,
      child: StatefulBuilder(
        builder: (BuildContext context, StateSetter setSheetState) {
          var sum = 0;
          var invalid = false;
          for (final m in members) {
            if (!selected.contains(m.id)) continue;
            final cents = parseYuan(controllers[m.id]!.text);
            if (cents == null) {
              invalid = true;
            } else {
              sum += cents;
            }
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: Tokens.s16,
                  vertical: Tokens.s8,
                ),
                child: Row(
                  children: <Widget>[
                    Text(
                      '${s.splitShareTotal} ${moneyTextOf(sum, currency: currency)}',
                      style: TextStyle(
                        fontSize: Tokens.fontLabel,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              if (members.isEmpty) _emptyHint(context, s.emptyList),
              for (final m in members)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: Tokens.s16,
                    vertical: Tokens.s4,
                  ),
                  child: Row(
                    children: <Widget>[
                      Checkbox(
                        value: selected.contains(m.id),
                        onChanged: (bool? on) => setSheetState(() {
                          if (on ?? false) {
                            selected.add(m.id);
                          } else {
                            selected.remove(m.id);
                          }
                        }),
                      ),
                      Expanded(
                        child: Text(
                          m.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: Tokens.fontBody),
                        ),
                      ),
                      SizedBox(
                        width: 120,
                        child: TextField(
                          controller: controllers[m.id],
                          enabled: selected.contains(m.id),
                          textAlign: TextAlign.end,
                          keyboardType: TextInputType.numberWithOptions(
                            decimal: decimals == 2,
                          ),
                          decoration: InputDecoration(
                            isDense: true,
                            suffixText: currency?.unit ?? '',
                            hintText: decimals == 0 ? '0' : '0.00',
                          ),
                          onChanged: (_) => setSheetState(() {}),
                        ),
                      ),
                    ],
                  ),
                ),
              if (error != null)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: Tokens.s16,
                    vertical: Tokens.s4,
                  ),
                  child: Text(
                    error!,
                    style: TextStyle(
                      fontSize: Tokens.fontLabel,
                      color: scheme.error,
                    ),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.all(Tokens.s16),
                child: Row(
                  children: <Widget>[
                    TextButton(
                      onPressed: () => setSheetState(() {
                        if (members.isEmpty) return;
                        final base = totalCents ~/ members.length;
                        final rest = totalCents % members.length;
                        selected
                          ..clear()
                          ..addAll(members.map((m) => m.id));
                        for (var i = 0; i < members.length; i++) {
                          controllers[members[i].id]!.text = moneyTextOf(
                            base + (i == 0 ? rest : 0),
                            currency: currency,
                            showUnit: false,
                          );
                        }
                        error = null;
                      }),
                      child: Text(s.splitEvenly),
                    ),
                    const Spacer(),
                    TextButton(
                      onPressed: () => Navigator.of(context).pop(),
                      child: Text(s.cancel),
                    ),
                    FilledButton(
                      onPressed: () {
                        if (selected.isEmpty) {
                          setSheetState(() => error = s.msgSelectMemberShare);
                          return;
                        }
                        if (invalid || sum != totalCents) {
                          setSheetState(() => error = s.msgSplitSumMismatch);
                          return;
                        }
                        final out = <MemberShareDto>[
                          for (final m in members)
                            if (selected.contains(m.id))
                              MemberShareDto(
                                memberId: m.id,
                                amountCents:
                                    parseYuan(controllers[m.id]!.text) ?? 0,
                                isCustom: true,
                              ),
                        ];
                        Navigator.of(context).pop(out);
                      },
                      child: Text(s.save),
                    ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
    return future.whenComplete(() {
      for (final c in controllers.values) {
        c.dispose();
      }
    });
  }
}

/// 商家选择器：单选（本轮只展示列表，新建商家由 WP-22 接入）。
///
/// 已停用：记账页不再显示商家入口；保留实现供旧数据兼容/恢复。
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
