// 模板选择器（F1-06）：列出账本模板，点行应用；支持改名/软删/从当前明细提取。
//
// 数据加载与写库由页面注入回调（页面仍只依赖 CreateDataSource），
// 本组件只维护 sheet 内的临时列表与交互状态。
library;

import 'package:material_ui/material_ui.dart';

import '../../currency.dart';
import '../../design/components/money_text.dart';
import '../../design/components/picker_sheet.dart';
import '../../design/tokens.dart';
import '../../l10n.dart';
import '../../rust/api.dart';

/// 模板选择 / 管理 Sheet。
abstract final class TemplatePickerSheet {
  /// 打开模板面板。
  ///
  /// 返回被点选的模板（应用）；关闭返回 null。
  ///
  /// [currencyFor] 按模板自身币种解析展示信息（`currencyId == 0` 为账本主币）；
  /// 模板金额是模板币种（原币）金额，不能用当前账本作用域币种格式化。
  static Future<TemplateDto?> show({
    required BuildContext context,
    required List<TemplateDto> templates,
    required CurrencyInfo Function(TemplateDto) currencyFor,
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

    Future<void> refresh(StateSetter setSheetState) async {
      final next = await reload();
      setSheetState(() => list = <TemplateDto>[...next]);
    }

    Future<void> rename(
      BuildContext context,
      StateSetter setSheetState,
      TemplateDto t,
    ) async {
      final name = await _NameDialog.show(
        context: context,
        title: s.templateName,
        initial: t.name,
        cancelLabel: s.cancel,
        saveLabel: s.save,
      );
      if (name == null || name.isEmpty) return;
      await onRename(t, name);
      await refresh(setSheetState);
    }

    Future<void> remove(
      BuildContext context,
      StateSetter setSheetState,
      TemplateDto t,
    ) async {
      final ok = await showDialog<bool>(
        context: context,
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
      if (ok != true) return;
      await onDelete(t.id);
      await refresh(setSheetState);
    }

    Future<void> saveCurrent(
      BuildContext context,
      StateSetter setSheetState,
    ) async {
      final name = await _NameDialog.show(
        context: context,
        title: s.templateName,
        initial: '',
        cancelLabel: s.cancel,
        saveLabel: s.save,
      );
      if (name == null) return;
      if (name.isEmpty) {
        if (context.mounted) {
          ScaffoldMessenger.of(context)
            ..hideCurrentSnackBar()
            ..showSnackBar(SnackBar(content: Text(s.msgTemplateNameRequired)));
        }
        return;
      }
      await onCreateFromDetail!(name);
      await refresh(setSheetState);
    }

    return PickerSheet.show<TemplateDto>(
      context: context,
      title: s.templates,
      child: StatefulBuilder(
        builder: (BuildContext context, StateSetter setSheetState) {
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
                  ListTile(
                    leading: const Icon(Icons.receipt_long_outlined),
                    title: Text(t.name),
                    subtitle: Text(
                      '${kindLabel(t.detailType)} · ${moneyTextOf(t.amountCents, currency: currencyFor(t))}'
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
                          onPressed: () => rename(context, setSheetState, t),
                        ),
                        IconButton(
                          icon: const Icon(Icons.delete_outline),
                          tooltip: s.delete,
                          onPressed: () => remove(context, setSheetState, t),
                        ),
                      ],
                    ),
                    onTap: () => Navigator.of(context).pop(t),
                  ),
              if (onCreateFromDetail != null)
                Padding(
                  padding: const EdgeInsets.all(Tokens.s16),
                  child: OutlinedButton.icon(
                    onPressed: () => saveCurrent(context, setSheetState),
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
