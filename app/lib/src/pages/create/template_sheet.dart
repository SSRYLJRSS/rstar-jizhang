// 模板选择器（F1-06）：列出账本模板，点行应用；支持改名/软删/从当前明细提取。
//
// 数据加载与写库由页面注入回调（页面仍只依赖 CreateDataSource），
// 本组件只维护 sheet 内的临时列表与交互状态。
// 单币种口径（ADR-0083）：模板金额按当前账本主币展示；旧外币模板不显示原值、
// 不可改名，只提示按当前账本重新保存（仍可删除）。外层必须显式传入
// [mainCurrency]，不在 sheet 内隐式读作用域或退回 CNY。
library;

import 'package:material_ui/material_ui.dart';

import '../../currency.dart';
import '../../design/components/money_text.dart';
import '../../design/components/picker_sheet.dart';
import '../../design/tokens.dart';
import '../../format.dart';
import '../../l10n.dart';
import '../../rust/api.dart';

/// 旧外币模板判定：非 identity（0）且不等于当前账本主币 id。
///
/// identity 与当前主币 id 的模板都按主币金额解释；跨账本复制到异币种账本的
/// 模板（currencyId 指向原主币）自然成为 legacy。旧 `currency_audit=1` 只读账本
/// 的 mainCurrency.id 为名义原币 id，判定按只读语义保留。
bool isLegacyForeignTemplate(TemplateDto t, CurrencyInfo mainCurrency) =>
    t.currencyId != 0 && t.currencyId != mainCurrency.id;

/// 模板选择 / 管理 Sheet。
abstract final class TemplatePickerSheet {
  /// 打开模板面板。
  ///
  /// 返回被点选的模板（应用）；关闭返回 null。
  ///
  /// [mainCurrency] 为当前账本主币（decimals 决定主币模板金额格式，也用于
  /// 判定旧外币模板）；模板金额一律按主币展示，不按模板自身币种解析。
  static Future<TemplateDto?> show({
    required BuildContext context,
    required List<TemplateDto> templates,
    required CurrencyInfo mainCurrency,
    required Future<void> Function(int id) onDelete,
    required Future<void> Function(TemplateDto updated, String name) onRename,
    required Future<List<TemplateDto>> Function() reload,
    Future<void> Function(String name)? onCreateFromDetail,
  }) {
    final s = stringsOf(context);
    final scheme = Theme.of(context).colorScheme;
    var list = <TemplateDto>[...templates];

    String kindLabel(int type) => switch (type) {
      1 => s.kindIncome,
      2 => s.kindTransfer,
      3 => s.kindLoan,
      _ => s.kindExpense,
    };

    Future<void> refresh(
      BuildContext sheetContext,
      StateSetter setSheetState,
    ) async {
      try {
        final next = await reload();
        if (!sheetContext.mounted) return;
        setSheetState(() => list = <TemplateDto>[...next]);
      } catch (e) {
        if (sheetContext.mounted) {
          _snack(sheetContext, userError(e, s, fallback: s.templateLoadFailed));
        }
      }
    }

    Future<void> rename(
      BuildContext sheetContext,
      StateSetter setSheetState,
      TemplateDto t,
    ) async {
      final name = await _NameDialog.show(
        context: sheetContext,
        title: s.templateName,
        initial: t.name,
        cancelLabel: s.cancel,
        saveLabel: s.save,
      );
      if (name == null || name.isEmpty || !sheetContext.mounted) return;
      try {
        await onRename(t, name);
        if (!sheetContext.mounted) return;
        await refresh(sheetContext, setSheetState);
      } catch (e) {
        if (sheetContext.mounted) {
          _snack(sheetContext, userError(e, s, fallback: s.msgSaveFailed));
        }
      }
    }

    Future<void> remove(
      BuildContext sheetContext,
      StateSetter setSheetState,
      TemplateDto t,
    ) async {
      final ok = await showDialog<bool>(
        context: sheetContext,
        builder: (dialogContext) => AlertDialog(
          title: Text(s.delete),
          content: Text(t.name),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(s.cancel),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(s.delete),
            ),
          ],
        ),
      );
      if (ok != true || !sheetContext.mounted) return;
      try {
        await onDelete(t.id);
        if (!sheetContext.mounted) return;
        await refresh(sheetContext, setSheetState);
      } catch (e) {
        if (sheetContext.mounted) {
          _snack(sheetContext, userError(e, s, fallback: s.msgDeleteFailed));
        }
      }
    }

    Future<void> saveCurrent(
      BuildContext sheetContext,
      StateSetter setSheetState,
    ) async {
      final name = await _NameDialog.show(
        context: sheetContext,
        title: s.templateName,
        initial: '',
        cancelLabel: s.cancel,
        saveLabel: s.save,
      );
      if (name == null || !sheetContext.mounted) return;
      if (name.isEmpty) {
        _snack(sheetContext, s.msgTemplateNameRequired);
        return;
      }
      try {
        await onCreateFromDetail!(name);
        if (!sheetContext.mounted) return;
        await refresh(sheetContext, setSheetState);
      } catch (e) {
        if (sheetContext.mounted) {
          _snack(sheetContext, userError(e, s, fallback: s.msgSaveFailed));
        }
      }
    }

    return PickerSheet.show<TemplateDto>(
      context: context,
      title: s.templates,
      child: StatefulBuilder(
        builder: (BuildContext sheetContext, StateSetter setSheetState) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              if (list.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(Tokens.s24),
                  child: Text(
                    s.msgNoTemplates,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: Tokens.fontBody,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                )
              else
                for (final t in list)
                  _templateTile(
                    context: sheetContext,
                    s: s,
                    t: t,
                    mainCurrency: mainCurrency,
                    kindLabel: kindLabel,
                    setSheetState: setSheetState,
                    onRename: rename,
                    onRemove: remove,
                  ),
              if (onCreateFromDetail != null)
                Padding(
                  padding: const EdgeInsets.all(Tokens.s16),
                  child: OutlinedButton.icon(
                    onPressed: () => saveCurrent(sheetContext, setSheetState),
                    icon: const Icon(Icons.add, size: Tokens.iconMd),
                    label: Text(s.saveAsTemplate),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }

  static void _snack(BuildContext context, String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  static Widget _templateTile({
    required BuildContext context,
    required RstarStrings s,
    required TemplateDto t,
    required CurrencyInfo mainCurrency,
    required String Function(int type) kindLabel,
    required StateSetter setSheetState,
    required Future<void> Function(BuildContext, StateSetter, TemplateDto)
    onRename,
    required Future<void> Function(BuildContext, StateSetter, TemplateDto)
    onRemove,
  }) {
    final legacy = isLegacyForeignTemplate(t, mainCurrency);
    return ListTile(
      leading: const Icon(Icons.receipt_long_outlined),
      title: Text(t.name),
      subtitle: Text(
        legacy
            ? s.legacyForeignTemplateHint
            : '${kindLabel(t.detailType)} · '
                  '${moneyTextOf(t.amountCents, currency: mainCurrency)}'
                  '${t.remark.isEmpty ? '' : ' · ${t.remark}'}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          IconButton(
            icon: const Icon(Icons.edit_outlined),
            tooltip: s.rename,
            onPressed: legacy
                ? null
                : () => onRename(context, setSheetState, t),
          ),
          IconButton(
            icon: const Icon(Icons.delete_outline),
            tooltip: s.delete,
            onPressed: () => onRemove(context, setSheetState, t),
          ),
        ],
      ),
      onTap: () => Navigator.of(context).pop(t),
    );
  }
}

/// 模板名输入框（自持 controller，route 退出时才 dispose）。
class _NameDialog extends StatefulWidget {
  const _NameDialog({
    required this.title,
    required this.initial,
    required this.cancelLabel,
    required this.saveLabel,
  });

  final String title;
  final String initial;
  final String cancelLabel;
  final String saveLabel;

  static Future<String?> show({
    required BuildContext context,
    required String title,
    required String initial,
    required String cancelLabel,
    required String saveLabel,
  }) => showDialog<String>(
    context: context,
    builder: (_) => _NameDialog(
      title: title,
      initial: initial,
      cancelLabel: cancelLabel,
      saveLabel: saveLabel,
    ),
  );

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initial,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: TextField(
        controller: _controller,
        autofocus: true,
        decoration: InputDecoration(hintText: widget.title),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(widget.cancelLabel),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(_controller.text.trim()),
          child: Text(widget.saveLabel),
        ),
      ],
    );
  }
}
