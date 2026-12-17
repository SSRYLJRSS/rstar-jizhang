// 组件陈列页（WP-16）：debug-only `/design` 路由，逐项展示设计系统组件。
//
// 用途：验收截图（浅色 / 深色各一张）与回归自查；页面右上角可切换主题。
// 注意：本页文案是**设计样张**（标题、示例分类名等），不是业务界面；
// 正式页面（WP-17 起）的全部用户文案仍须经 `src/l10n.dart` 传入。
library;

import 'package:material_ui/material_ui.dart';

import '../currency.dart';
import '../l10n.dart';
import 'components/app_card.dart';
import 'components/budget_progress.dart';
import 'components/category_avatar.dart';
import 'components/cover_card.dart';
import 'components/currency_amount_block.dart';
import 'components/currency_pill.dart';
import 'components/day_group_card.dart';
import 'components/detail_row.dart';
import 'components/empty_state.dart';
import 'components/grouped_list_tile.dart';
import 'components/key_pad.dart';
import 'components/money_text.dart';
import 'components/picker_sheet.dart';
import 'components/pill_tabs.dart';
import 'components/section_header.dart';
import 'components/stat_tile.dart';
import 'theme.dart';
import 'tokens.dart';

/// 设计系统陈列页。
class DesignGalleryPage extends StatefulWidget {
  // 币种陈列样张（合成币种，不来自真实账本）。
  static const CurrencyInfo _galleryUsd = CurrencyInfo(
    id: 1,
    code: 'USD',
    symbol: r'$',
    decimals: 2,
  );
  static const CurrencyInfo _galleryJpy = CurrencyInfo(
    id: 3,
    code: 'JPY',
    symbol: '',
    decimals: 0,
  );
  static const CurrencyInfo _galleryUnknown = CurrencyInfo(
    id: 99,
    code: 'ZZZ',
    symbol: '',
    decimals: 2,
  );

  /// 创建设计系统陈列页。
  const DesignGalleryPage({super.key, this.initialDark = false});

  /// 初始是否深色（截图脚本可直接指定）。
  final bool initialDark;

  @override
  State<DesignGalleryPage> createState() => _DesignGalleryPageState();
}

class _DesignGalleryPageState extends State<DesignGalleryPage> {
  late bool _dark = widget.initialDark;
  int _tab = 0;
  String _amount = '0';

  @override
  Widget build(BuildContext context) {
    return Theme(
      data: _dark ? buildDarkTheme() : buildLightTheme(),
      child: Builder(
        builder: (context) {
          final scheme = Theme.of(context).colorScheme;
          final s = stringsOf(context);
          return Scaffold(
            appBar: AppBar(
              title: const Text('设计系统陈列'),
              actions: <Widget>[
                IconButton(
                  tooltip: _dark ? '切换为浅色' : '切换为深色',
                  icon: Icon(
                    _dark
                        ? Icons.light_mode_outlined
                        : Icons.dark_mode_outlined,
                  ),
                  onPressed: () => setState(() => _dark = !_dark),
                ),
              ],
            ),
            body: ListView(
              padding: const EdgeInsets.symmetric(
                horizontal: Tokens.s8,
                vertical: Tokens.s8,
              ),
              children: <Widget>[
                _section('Tokens 令牌', <Widget>[
                  _tokenRow(context, scheme),
                  const SizedBox(height: Tokens.s8),
                  AppCard(
                    child: Text(
                      '间距 ${Tokens.s4.toInt()}/${Tokens.s8.toInt()}/'
                      '${Tokens.s12.toInt()}/${Tokens.s16.toInt()}/'
                      '${Tokens.s20.toInt()}/${Tokens.s24.toInt()}/'
                      '${Tokens.s32.toInt()} · '
                      '圆角 ${Tokens.r8.toInt()}/${Tokens.r12.toInt()}/'
                      '${Tokens.r16.toInt()}/${Tokens.r20.toInt()}/'
                      '${Tokens.r28.toInt()} · '
                      '字号 ${Tokens.fontDisplay.toInt()}/'
                      '${Tokens.fontHeadline.toInt()}/${Tokens.fontTitle.toInt()}/'
                      '${Tokens.fontBody.toInt()}/${Tokens.fontLabel.toInt()}/'
                      '${Tokens.fontCaption.toInt()}',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                ]),
                _section('AppCard 卡片', <Widget>[
                  AppCard(
                    child: Text(
                      'filled（默认）',
                      style: Theme.of(context).textTheme.bodyLarge,
                    ),
                  ),
                  const SizedBox(height: Tokens.s8),
                  AppCard(
                    variant: AppCardVariant.outlined,
                    child: Text(
                      'outlined（描边）',
                      style: Theme.of(context).textTheme.bodyLarge,
                    ),
                  ),
                  const SizedBox(height: Tokens.s8),
                  AppCard(
                    variant: AppCardVariant.elevated,
                    onTap: () => _flash('elevated 卡片被点击'),
                    child: Text(
                      'elevated（浅色阴影 / 深色不投影）',
                      style: Theme.of(context).textTheme.bodyLarge,
                    ),
                  ),
                ]),
                _section('MoneyText 金额', <Widget>[
                  _themePair(
                    (context) => Wrap(
                      spacing: Tokens.s16,
                      runSpacing: Tokens.s8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        const MoneyText(0, size: MoneySize.title),
                        const MoneyText(1234, size: MoneySize.title),
                        const MoneyText(-123456, size: MoneySize.title),
                        const MoneyText(
                          8800,
                          kind: MoneyKind.income,
                          size: MoneySize.title,
                          signed: true,
                        ),
                        const MoneyText(
                          667,
                          kind: MoneyKind.expense,
                          size: MoneySize.title,
                          signed: true,
                        ),
                      ],
                    ),
                  ),
                ]),
                _section('CurrencyPill 币种胶囊', <Widget>[
                  _themePair(
                    (context) => Wrap(
                      spacing: Tokens.s8,
                      runSpacing: Tokens.s8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: const <Widget>[
                        CurrencyPill('CNY', tier: CurrencyPillTier.balance),
                        CurrencyPill('USD', tier: CurrencyPillTier.row),
                        CurrencyPill('JPY', tier: CurrencyPillTier.small),
                        CurrencyPill(
                          'CNY',
                          tier: CurrencyPillTier.small,
                          muted: true,
                        ),
                        CurrencyPill('ZZZ'),
                        CurrencyPill('', tier: CurrencyPillTier.small),
                      ],
                    ),
                  ),
                ]),
                _section('CurrencyAmountBlock 金额块', <Widget>[
                  _themePair(
                    (context) => Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        AppCard(
                          padding: const EdgeInsets.symmetric(
                            horizontal: Tokens.s12,
                            vertical: Tokens.s8,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: <Widget>[
                              Row(
                                children: const <Widget>[
                                  Expanded(child: Text('行尾胶囊（主币）')),
                                  CurrencyAmountBlock(
                                    cents: 854,
                                    currency: CurrencyInfo.cny,
                                    kind: MoneyKind.expense,
                                    explicitSign: '-',
                                  ),
                                ],
                              ),
                              const SizedBox(height: Tokens.s8),
                              Row(
                                children: const <Widget>[
                                  Expanded(child: Text('两行折算（外币）')),
                                  CurrencyAmountBlock(
                                    cents: 1200,
                                    currency: DesignGalleryPage._galleryUsd,
                                    kind: MoneyKind.expense,
                                    explicitSign: '-',
                                    convertedCents: 8640,
                                    convertedCurrency: CurrencyInfo.cny,
                                  ),
                                ],
                              ),
                              const SizedBox(height: Tokens.s8),
                              Row(
                                children: const <Widget>[
                                  Expanded(child: Text('0 位（JPY）')),
                                  CurrencyAmountBlock(
                                    cents: 12400,
                                    currency: DesignGalleryPage._galleryJpy,
                                    kind: MoneyKind.expense,
                                    explicitSign: '-',
                                  ),
                                ],
                              ),
                              const SizedBox(height: Tokens.s8),
                              Row(
                                children: const <Widget>[
                                  Expanded(child: Text('未知代码')),
                                  CurrencyAmountBlock(
                                    cents: 500,
                                    currency: DesignGalleryPage._galleryUnknown,
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: Tokens.s8),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: const <Widget>[
                            Text('无 trailing'),
                            CurrencyAmountBlock(
                              cents: 123456,
                              currency: CurrencyInfo.cny,
                              maxWidth: 160,
                            ),
                          ],
                        ),
                        const SizedBox(height: Tokens.s8),
                        const Align(
                          alignment: Alignment.centerLeft,
                          child: CurrencyAmountBlock(
                            cents: 8800,
                            currency: CurrencyInfo.cny,
                            kind: MoneyKind.income,
                            explicitSign: '+',
                            maxWidth: 160,
                          ),
                        ),
                        const SizedBox(height: Tokens.s8),
                        const Align(
                          alignment: Alignment.centerLeft,
                          child: CurrencyAmountBlock.pending(maxWidth: 160),
                        ),
                        const SizedBox(height: Tokens.s8),
                        const CardCurrencyHeader(
                          label: '本月结余（卡头）',
                          code: 'CNY',
                          tier: CurrencyPillTier.balance,
                        ),
                        const SizedBox(height: Tokens.s8),
                        Row(
                          children: const <Widget>[
                            Expanded(child: Text('记账旧格式对照')),
                            MoneyText(
                              12345,
                              currency: DesignGalleryPage._galleryUsd,
                            ),
                          ],
                        ),
                        const SizedBox(height: Tokens.s8),
                        Row(
                          children: const <Widget>[
                            Expanded(child: Text('3A-1 金额块')),
                            CurrencyAmountBlock(
                              cents: 12345,
                              currency: DesignGalleryPage._galleryUsd,
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ]),
                _section('CategoryAvatar 分类圆标', <Widget>[
                  Wrap(
                    spacing: Tokens.s16,
                    runSpacing: Tokens.s12,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      CategoryAvatar(
                        icon: Icons.free_breakfast_outlined,
                        color: Tokens.categoryPalette[0],
                        size: Tokens.avatarSm,
                      ),
                      CategoryAvatar(
                        icon: Icons.free_breakfast_outlined,
                        color: Tokens.categoryPalette[0],
                        size: Tokens.avatarMd,
                      ),
                      CategoryAvatar(
                        icon: Icons.free_breakfast_outlined,
                        color: Tokens.categoryPalette[0],
                        size: Tokens.avatarLg,
                      ),
                      CategoryAvatar(
                        icon: Icons.payments_outlined,
                        color: Tokens.categoryPalette[2],
                        size: Tokens.avatarMd,
                        shape: AvatarShape.circle,
                      ),
                      CategoryAvatar(
                        icon: Icons.directions_bus_outlined,
                        color: Tokens.categoryPalette[1],
                        size: Tokens.avatarMd,
                      ),
                      CategoryAvatar(
                        icon: Icons.restaurant_outlined,
                        color: Tokens.categoryPalette[3],
                        size: Tokens.avatarMd,
                      ),
                    ],
                  ),
                ]),
                _section('SectionHeader 分组标题', <Widget>[
                  SectionHeader(
                    '数据（小写分组标题）',
                    trailing: Text(
                      '全部 ›',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: Theme.of(context).colorScheme.primary,
                      ),
                    ),
                  ),
                ]),
                _section('GroupedListTile 分组行', <Widget>[
                  AppCard(
                    padding: EdgeInsets.zero,
                    child: Column(
                      children: <Widget>[
                        GroupedListTile(
                          icon: Icons.receipt_long_outlined,
                          title: '账单管理',
                          subtitle: '导出、导入与对账',
                          trailing: Text(
                            '15 笔',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                          onTap: () => _flash('点击了带值行'),
                        ),
                        const Divider(height: Tokens.dividerThickness),
                        GroupedListTile(
                          icon: Icons.notifications_outlined,
                          title: '自动备份',
                          subtitle: '每天 02:00',
                          trailing: Switch(
                            value: true,
                            onChanged: (_) => _flash('切换开关'),
                          ),
                        ),
                        const Divider(height: Tokens.dividerThickness),
                        GroupedListTile(
                          icon: Icons.account_balance_wallet_outlined,
                          title: '账本设置',
                          showChevron: true,
                          onTap: () => _flash('点击了 chevron 行'),
                        ),
                      ],
                    ),
                  ),
                ]),
                _section('PillTabs 胶囊页签', <Widget>[
                  AppCard(
                    padding: const EdgeInsets.symmetric(vertical: Tokens.s12),
                    child: PillTabs(
                      items: const <String>['支出', '收入', '转账'],
                      selectedIndex: _tab,
                      onChanged: (index) => setState(() => _tab = index),
                    ),
                  ),
                ]),
                _section('DayGroupCard 日分组卡', <Widget>[
                  CurrencyScope(
                    currency: CurrencyInfo.cny,
                    legacyAuditReadOnly: false,
                    child: DayGroupCard(
                      dateLabel: '11-29 周日',
                      incomeCents: 880000,
                      expenseCents: 667,
                      onHeaderTap: () => _flash('点击日期头'),
                      children: <Widget>[
                        DetailRow(
                          avatar: CategoryAvatar(
                            icon: Icons.free_breakfast_outlined,
                            color: Tokens.categoryPalette[0],
                          ),
                          title: '早餐',
                          subtitle: '今天 10:31 · 包子铺 · 现金',
                          tags: const <String>['工作日'],
                          amountCents: 667,
                          amountKind: MoneyKind.expense,
                        ),
                        DetailRow(
                          avatar: CategoryAvatar(
                            icon: Icons.payments_outlined,
                            color: Tokens.categoryPalette[2],
                          ),
                          title: '工资',
                          subtitle: '今天 09:00 · 公司 · 储蓄卡',
                          marks: const <String>['待报销'],
                          amountCents: 880000,
                          amountKind: MoneyKind.income,
                        ),
                      ],
                    ),
                  ),
                ]),
                _section('StatTile 统计小格', <Widget>[
                  AppCard(
                    child: Row(
                      children: const <Widget>[
                        Expanded(
                          child: StatTile(
                            label: '收入',
                            valueCents: 880000,
                            kind: MoneyKind.income,
                            signed: true,
                          ),
                        ),
                        Expanded(
                          child: StatTile(
                            label: '支出',
                            valueCents: 66700,
                            kind: MoneyKind.expense,
                            signed: true,
                          ),
                        ),
                        Expanded(
                          child: StatTile(label: '结余', valueCents: 813300),
                        ),
                      ],
                    ),
                  ),
                ]),
                _section('BudgetProgressBar 预算进度', <Widget>[
                  AppCard(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        const BudgetProgressBar(
                          usedCents: 120000,
                          totalCents: 200000,
                        ),
                        const SizedBox(height: Tokens.s20),
                        const BudgetProgressBar(
                          usedCents: 260000,
                          totalCents: 200000,
                        ),
                        const SizedBox(height: Tokens.s20),
                        const BudgetProgressBar(
                          usedCents: 150000,
                          totalCents: 200000,
                          markerLabel: '今天',
                          markerRatio: 0.6,
                        ),
                      ],
                    ),
                  ),
                ]),
                _section('CoverCard 封面卡', <Widget>[
                  CoverCard(
                    balanceCents: 813300,
                    incomeCents: 880000,
                    expenseCents: 66700,
                    balanceLabel: '本月结余',
                    incomeLabel: '本月收入',
                    expenseLabel: '本月支出',
                    onTap: () => _flash('点击封面卡'),
                  ),
                ]),
                _section('KeyPad 数字键盘', <Widget>[
                  AppCard(
                    padding: const EdgeInsets.symmetric(
                      horizontal: Tokens.s8,
                      vertical: Tokens.s12,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        Padding(
                          padding: const EdgeInsets.only(left: Tokens.s8),
                          child: Text(
                            _amount,
                            style: TextStyle(
                              fontSize: Tokens.fontAmount,
                              fontWeight: FontWeight.w600,
                              color: Theme.of(context).colorScheme.onSurface,
                              fontFeatures: const <FontFeature>[
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(height: Tokens.s8),
                        KeyPad(
                          allowDecimal:
                              CurrencyScope.maybeCurrencyOf(context)
                                  ?.decimals !=
                              0,
                          againLabel: '再记',
                          saveLabel: s.save,
                          onDigit: _pushDigit,
                          onDot: _pushDot,
                          onBackspace: _popDigit,
                          onCalculator: () => _flash('打开计算器（后续 WP 接入）'),
                          onSaveAndAgain: () => _flash('再记（后续 WP 接入）'),
                          onSave: () => _flash('保存（后续 WP 接入）'),
                        ),
                      ],
                    ),
                  ),
                ]),
                _section('PickerSheet 选择器', <Widget>[
                  FilledButton.tonal(
                    onPressed: () => _openPicker(context),
                    child: const Text('打开半屏选择器（可滚动）'),
                  ),
                ]),
                _section('EmptyState 空态', <Widget>[
                  AppCard(
                    child: EmptyState(
                      message: '本月还没有记录',
                      action: FilledButton.tonal(
                        onPressed: () => _flash('空态操作按钮'),
                        child: const Text('记一笔'),
                      ),
                    ),
                  ),
                ]),
                const SizedBox(height: Tokens.s32),
              ],
            ),
          );
        },
      ),
    );
  }

  /// 一节内容（分组标题 + 组件）。
  Widget _section(String title, List<Widget> children) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        SectionHeader(title),
        for (final child in children) child,
        const SizedBox(height: Tokens.s16),
      ],
    );
  }

  /// 令牌色板行。
  Widget _tokenRow(BuildContext context, ColorScheme scheme) {
    return Row(
      children: <Widget>[
        _swatch('seed', Tokens.seed, scheme),
        _swatch('支出', Tokens.expenseOf(context), scheme),
        _swatch('收入', Tokens.incomeOf(context), scheme),
        _swatch('警告', Tokens.warnOf(context), scheme),
      ],
    );
  }

  /// 单个色板。
  Widget _swatch(String label, Color color, ColorScheme scheme) {
    return Expanded(
      child: Column(
        children: <Widget>[
          Container(
            height: Tokens.avatarMd,
            decoration: BoxDecoration(color: color, borderRadius: Tokens.br12),
          ),
          const SizedBox(height: Tokens.s4),
          Text(
            label,
            style: TextStyle(
              fontSize: Tokens.fontCaption,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  /// 浅色 / 深色并排预览（金额类组件验收要求各一版）。
  Widget _themePair(WidgetBuilder builder) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _themePreview(false, '浅色', builder),
        const SizedBox(height: Tokens.s8),
        _themePreview(true, '深色', builder),
      ],
    );
  }

  /// 强制指定亮暗的预览容器。
  Widget _themePreview(bool dark, String caption, WidgetBuilder builder) {
    return Theme(
      data: dark ? buildDarkTheme() : buildLightTheme(),
      child: Builder(
        builder: (context) {
          final scheme = Theme.of(context).colorScheme;
          return Container(
            padding: const EdgeInsets.all(Tokens.s12),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerLow,
              borderRadius: Tokens.br12,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  caption,
                  style: TextStyle(
                    fontSize: Tokens.fontCaption,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: Tokens.s8),
                builder(context),
              ],
            ),
          );
        },
      ),
    );
  }

  /// 打开半屏选择器（演示可滚动内容与顶栏动作）。
  Future<void> _openPicker(BuildContext context) async {
    final picked = await PickerSheet.show<String>(
      context: context,
      title: '选择分类',
      actions: <Widget>[
        IconButton(
          icon: const Icon(Icons.search),
          tooltip: '搜索',
          onPressed: () => _flash('选择器内搜索（示例）'),
        ),
        IconButton(
          icon: const Icon(Icons.add),
          tooltip: '新建',
          onPressed: () => _flash('选择器内新建（示例）'),
        ),
        IconButton(
          icon: const Icon(Icons.settings_outlined),
          tooltip: '设置',
          onPressed: () => _flash('选择器内设置（示例）'),
        ),
      ],
      child: Column(
        children: <Widget>[
          for (var i = 1; i <= 16; i++)
            GroupedListTile(
              icon: Icons.label_outline,
              title: '分类 $i',
              subtitle: '示例条目，用于验证半屏可滚动',
              showChevron: true,
              onTap: () => Navigator.of(context).pop('分类 $i'),
            ),
        ],
      ),
    );
    if (!mounted) return;
    if (picked != null) _flash('已选择：$picked');
  }

  /// 数字键：追加一位（最多 8 位整数 + 2 位小数，与 04 规格一致）。
  void _pushDigit(int digit) {
    setState(() {
      if (_amount == '0') {
        _amount = '$digit';
        return;
      }
      final dot = _amount.indexOf('.');
      if (dot >= 0 && _amount.length - dot - 1 >= 2) return;
      final integerLength = dot >= 0 ? dot : _amount.length;
      if (integerLength >= 8) return;
      _amount += '$digit';
    });
  }

  /// 小数点（不可重复）。
  void _pushDot() {
    setState(() {
      if (_amount.contains('.')) return;
      _amount += '.';
    });
  }

  /// 退格（最短回到 `0`）。
  void _popDigit() {
    setState(() {
      _amount = _amount.length <= 1
          ? '0'
          : _amount.substring(0, _amount.length - 1);
    });
  }

  /// 底部提示（陈列页内的交互反馈）。
  void _flash(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }
}
