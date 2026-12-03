// 首页设置（F3-03）：卡片顺序、预算卡、最近记录天数、快捷入口。
//
// 只读写 [HomePrefs]（configs 键值），首页重新进入/下拉刷新后按偏好渲染；
// 不改变任何账务口径，也不删除已有明细。
library;

import 'package:material_ui/material_ui.dart';

import '../design/components/app_card.dart';
import '../design/components/grouped_list_tile.dart';
import '../design/components/section_header.dart';
import '../design/tokens.dart';
import '../home_prefs.dart';
import '../l10n.dart';

/// 首页设置页。
class HomeSettingsPage extends StatefulWidget {
  /// 创建首页设置页。
  const HomeSettingsPage({super.key, this.load, this.save});

  /// 偏好加载器（测试注入；null = 走 bridge）。
  final Future<HomePrefs> Function()? load;

  /// 偏好保存器（测试注入；null = 走 bridge）。
  final Future<void> Function(HomePrefs)? save;

  @override
  State<HomeSettingsPage> createState() => _HomeSettingsPageState();
}

class _HomeSettingsPageState extends State<HomeSettingsPage> {
  HomePrefs _prefs = const HomePrefs();
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final prefs = await (widget.load ?? loadHomePrefs)();
      if (!mounted) return;
      setState(() {
        _prefs = normalizeHomePrefs(prefs);
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e.toString();
      });
    }
  }

  Future<void> _apply(HomePrefs next) async {
    final normalized = normalizeHomePrefs(next);
    setState(() => _prefs = normalized);
    try {
      await (widget.save ?? saveHomePrefs)(normalized);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text('${stringsOf(context).msgSaveFailed}: $e')),
        );
    }
  }

  void _moveCard(int index, int delta) {
    final order = <String>[..._prefs.cardOrder];
    final target = index + delta;
    if (target < 0 || target >= order.length) return;
    final item = order.removeAt(index);
    order.insert(target, item);
    _apply(_prefs.copyWith(cardOrder: order));
  }

  void _moveQuick(int index, int delta) {
    final entries = <String>[..._prefs.quickEntries];
    final target = index + delta;
    if (target < 0 || target >= entries.length) return;
    final item = entries.removeAt(index);
    entries.insert(target, item);
    _apply(_prefs.copyWith(quickEntries: entries));
  }

  void _toggleQuick(String route, bool visible) {
    final entries = <String>[..._prefs.quickEntries];
    if (visible) {
      if (!entries.contains(route)) entries.add(route);
    } else {
      entries.remove(route);
    }
    _apply(_prefs.copyWith(quickEntries: entries));
  }

  String _blockLabel(RstarStrings s, String key) => switch (key) {
    kHomeBlockRecent => s.homeRecent,
    kHomeBlockBudget => s.budgetsTitle,
    kHomeBlockQuick => s.homeQuickEntries,
    _ => key,
  };

  String _routeLabel(RstarStrings s, String route) => switch (route) {
    '/list' => s.entryDetails,
    '/charts' => s.entryCharts,
    '/accounts' => s.entryAccounts,
    '/categories' => s.entryCategories,
    '/books' => s.entryBooks,
    _ => route,
  };

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return Scaffold(
      appBar: AppBar(title: Text(s.homeSettingsTitle)),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(Tokens.s24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      '${s.loadFailed}: $_error',
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: Tokens.s12),
                    FilledButton(onPressed: _load, child: Text(s.retry)),
                  ],
                ),
              ),
            )
          : ListView(
              padding: const EdgeInsets.fromLTRB(
                Tokens.s16,
                Tokens.s8,
                Tokens.s16,
                Tokens.s32,
              ),
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.only(bottom: Tokens.s8),
                  child: Text(
                    s.homeSettingsHint,
                    style: TextStyle(
                      fontSize: Tokens.fontLabel,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
                SectionHeader(s.homeDisplaySection),
                AppCard(
                  padding: EdgeInsets.zero,
                  child: Column(
                    children: <Widget>[
                      GroupedListTile(
                        icon: Icons.savings_outlined,
                        title: s.homeShowBudget,
                        trailing: Switch(
                          value: _prefs.showBudget,
                          onChanged: (value) =>
                              _apply(_prefs.copyWith(showBudget: value)),
                        ),
                        onTap: () => _apply(
                          _prefs.copyWith(showBudget: !_prefs.showBudget),
                        ),
                      ),
                      _divider(context),
                      GroupedListTile(
                        icon: Icons.history,
                        title: s.homeRecentDays,
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            IconButton(
                              tooltip: s.moveDown,
                              onPressed: _prefs.recentDays > 1
                                  ? () => _apply(
                                      _prefs.copyWith(
                                        recentDays: _prefs.recentDays - 1,
                                      ),
                                    )
                                  : null,
                              icon: const Icon(Icons.remove),
                            ),
                            Text(
                              '${_prefs.recentDays}',
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                            IconButton(
                              tooltip: s.moveUp,
                              onPressed: _prefs.recentDays < 5
                                  ? () => _apply(
                                      _prefs.copyWith(
                                        recentDays: _prefs.recentDays + 1,
                                      ),
                                    )
                                  : null,
                              icon: const Icon(Icons.add),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                SectionHeader(s.homeCardOrder),
                AppCard(
                  padding: EdgeInsets.zero,
                  child: Column(
                    children: <Widget>[
                      for (
                        var i = 0;
                        i < _prefs.cardOrder.length;
                        i++
                      ) ...<Widget>[
                        if (i > 0) _divider(context),
                        GroupedListTile(
                          icon: _blockIcon(_prefs.cardOrder[i]),
                          title: _blockLabel(s, _prefs.cardOrder[i]),
                          trailing: _orderButtons(
                            s,
                            i,
                            _prefs.cardOrder.length,
                            (delta) => _moveCard(i, delta),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                SectionHeader(s.homeQuickEntries),
                AppCard(
                  padding: EdgeInsets.zero,
                  child: Column(
                    children: <Widget>[
                      for (
                        var i = 0;
                        i < _prefs.quickEntries.length;
                        i++
                      ) ...<Widget>[
                        if (i > 0) _divider(context),
                        GroupedListTile(
                          icon: Icons.apps,
                          title: _routeLabel(s, _prefs.quickEntries[i]),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              _orderButtons(
                                s,
                                i,
                                _prefs.quickEntries.length,
                                (delta) => _moveQuick(i, delta),
                              ),
                              IconButton(
                                tooltip: s.delete,
                                onPressed: () =>
                                    _toggleQuick(_prefs.quickEntries[i], false),
                                icon: const Icon(Icons.visibility_off_outlined),
                              ),
                            ],
                          ),
                        ),
                      ],
                      if (_prefs.quickEntries.isEmpty)
                        Padding(
                          padding: const EdgeInsets.all(Tokens.s16),
                          child: Text(
                            s.homeQuickEmpty,
                            style: TextStyle(
                              fontSize: Tokens.fontLabel,
                              color: Theme.of(context)
                                  .colorScheme
                                  .onSurfaceVariant,
                            ),
                          ),
                        ),
                      ..._hiddenQuickChips(s),
                    ],
                  ),
                ),
                const SizedBox(height: Tokens.s16),
                OutlinedButton.icon(
                  onPressed: () => _apply(const HomePrefs()),
                  icon: const Icon(Icons.restart_alt),
                  label: Text(s.reset),
                ),
              ],
            ),
    );
  }

  List<Widget> _hiddenQuickChips(RstarStrings s) {
    final hidden = kHomeQuickRoutes
        .where((route) => !_prefs.quickEntries.contains(route))
        .toList(growable: false);
    if (hidden.isEmpty) return const <Widget>[];
    return <Widget>[
      _divider(context),
      Padding(
        padding: const EdgeInsets.all(Tokens.s12),
        child: Wrap(
          spacing: Tokens.s8,
          runSpacing: Tokens.s8,
          children: <Widget>[
            for (final route in hidden)
              ActionChip(
                label: Text(_routeLabel(s, route)),
                avatar: const Icon(Icons.add, size: Tokens.iconSm),
                onPressed: () => _toggleQuick(route, true),
              ),
          ],
        ),
      ),
    ];
  }

  Widget _orderButtons(
    RstarStrings s,
    int index,
    int length,
    void Function(int delta) onMove,
  ) => Row(
    mainAxisSize: MainAxisSize.min,
    children: <Widget>[
      IconButton(
        tooltip: s.moveUp,
        onPressed: index > 0 ? () => onMove(-1) : null,
        icon: const Icon(Icons.keyboard_arrow_up),
      ),
      IconButton(
        tooltip: s.moveDown,
        onPressed: index < length - 1 ? () => onMove(1) : null,
        icon: const Icon(Icons.keyboard_arrow_down),
      ),
    ],
  );

  IconData _blockIcon(String key) => switch (key) {
    kHomeBlockRecent => Icons.history,
    kHomeBlockBudget => Icons.savings_outlined,
    kHomeBlockQuick => Icons.apps,
    _ => Icons.widgets_outlined,
  };

  Widget _divider(BuildContext context) => Divider(
    height: Tokens.dividerThickness,
    thickness: Tokens.dividerThickness,
    indent: Tokens.s16,
    endIndent: Tokens.s16,
    color: Theme.of(context).colorScheme.outlineVariant,
  );
}
