// 自动记账历史记录：主设置页只保留摘要入口，这里查看并打开已保存明细。
library;

import 'package:material_ui/material_ui.dart';

import '../../design/components/app_card.dart';
import '../../design/components/empty_state.dart';
import '../../design/components/grouped_list_tile.dart';
import '../../design/components/money_text.dart';
import '../../design/components/responsive_body.dart';
import '../../design/tokens.dart';
import '../../format.dart';
import '../../l10n.dart';
import '../../rust/api.dart';

/// 已保存自动记账明细的独立历史页。
class AutoSavedPage extends StatefulWidget {
  /// 创建历史记录页。
  const AutoSavedPage({
    super.key,
    required this.saved,
    required this.onOpenSaved,
  });

  /// 已保存的自动记账明细（新→旧）。
  final List<DetailDto> saved;

  /// 打开一条明细；返回刷新后的历史列表，null 表示未取到新列表。
  final Future<List<DetailDto>?> Function(DetailDto detail) onOpenSaved;

  @override
  State<AutoSavedPage> createState() => _AutoSavedPageState();
}

class _AutoSavedPageState extends State<AutoSavedPage> {
  late List<DetailDto> _saved = List<DetailDto>.of(widget.saved);

  Future<void> _open(DetailDto detail) async {
    try {
      final refreshed = await widget.onOpenSaved(detail);
      if (!mounted || refreshed == null) return;
      setState(() => _saved = List<DetailDto>.of(refreshed));
    } catch (_) {
      // 打开明细失败时保留当前列表，由现有导航/页面负责呈现具体错误。
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return Scaffold(
      appBar: AppBar(title: Text(s.autoSavedTitle)),
      body: ResponsiveBody(
        child: _saved.isEmpty
            ? EmptyState(message: s.autoSavedEmpty)
            : ListView(
                padding: const EdgeInsets.fromLTRB(
                  Tokens.s16,
                  Tokens.s12,
                  Tokens.s16,
                  Tokens.s32,
                ),
                children: <Widget>[
                  AppCard(
                    padding: const EdgeInsets.symmetric(vertical: Tokens.s4),
                    child: Column(
                      children: <Widget>[
                        for (var i = 0; i < _saved.length; i++) ...<Widget>[
                          if (i > 0)
                            Divider(
                              height: Tokens.borderWidth,
                              thickness: Tokens.borderWidth,
                              color: Tokens.hairlineOf(context),
                            ),
                          _savedRow(context, s, _saved[i]),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
      ),
    );
  }

  Widget _savedRow(BuildContext context, RstarStrings s, DetailDto detail) {
    final subtitle =
        '${localMmddHhmm(detail.timeMs.toInt())} · ${accountText(detail)}'
        '${detail.remark.isEmpty ? '' : ' · ${detail.remark}'}';
    return GroupedListTile(
      key: ValueKey<String>('auto_saved_detail_${detail.id}'),
      icon: Icons.receipt_outlined,
      title: detail.categoryName.isEmpty
          ? s.uncategorized
          : detail.categoryName,
      subtitle: subtitle,
      trailing: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: kTrailingAmountMaxWidth(context)),
        child: MoneyText(
          detail.amountCents.toInt(),
          kind: detail.sign == '+'
              ? MoneyKind.income
              : (detail.sign == '-' ? MoneyKind.expense : MoneyKind.neutral),
          signed: true,
        ),
      ),
      showChevron: true,
      onTap: () => _open(detail),
    );
  }
}
