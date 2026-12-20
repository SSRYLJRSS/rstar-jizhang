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
import '../format.dart';
import '../home_prefs.dart';
import '../home_quick.dart';
import '../l10n.dart';
import '../design/components/responsive_body.dart';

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
      final s = stringsOf(context);
      setState(() {
        _loading = false;
        _error = userError(e, s, fallback: s.loadFailed);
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
      final s = stringsOf(context);
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text(userError(e, s, fallback: s.msgSaveFailed))),
        );
    }
  }

  void _toggleQuick(String route, bool visible) {
    final entries = <String>[..._prefs.quickEntries];
    if (visible) {
      if (entries.contains(route)) return;
      if (entries.length >= kHomeQuickMax) {
        final s = stringsOf(context);
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(content: Text(s.homeQuickLimitReached(kHomeQuickMax))),
          );
        return;
      }
      entries.add(route);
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

  @override
  Widget build(BuildContext context) {
    final s = stringsOf(context);
    return Scaffold(
      appBar: AppBar(title: Text(s.homeSettingsTitle)),
      body: ResponsiveBody(
        child: _loading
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
                                tooltip: s.stepDown,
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
                                tooltip: s.stepUp,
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
                        _divider(context),
                        GroupedListTile(
                          icon: Icons.format_list_numbered,
                          title: s.homeRecentLimit,
                          subtitle: s.homeRecentLimitHint,
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              IconButton(
                                tooltip: s.stepDown,
                                onPressed: _prefs.recentLimit > 1
                                    ? () => _apply(
                                        _prefs.copyWith(
                                          recentLimit: _prefs.recentLimit - 1,
                                        ),
                                      )
                                    : null,
                                icon: const Icon(Icons.remove),
                              ),
                              Text(
                                '${_prefs.recentLimit}',
                                style: Theme.of(context).textTheme.titleMedium,
                              ),
                              IconButton(
                                tooltip: s.stepUp,
                                onPressed: _prefs.recentLimit < 50
                                    ? () => _apply(
                                        _prefs.copyWith(
                                          recentLimit: _prefs.recentLimit + 1,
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
                    child: ReorderableListView.builder(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      buildDefaultDragHandles: false,
                      itemCount: _prefs.cardOrder.length,
                      onReorderItem: (oldIndex, newIndex) {
                        final order = <String>[..._prefs.cardOrder];
                        final item = order.removeAt(oldIndex);
                        order.insert(newIndex, item);
                        _apply(_prefs.copyWith(cardOrder: order));
                      },
                      itemBuilder: (ctx, i) => KeyedSubtree(
                        key: ValueKey<String>('card-${_prefs.cardOrder[i]}'),
                        child: Column(
                          children: <Widget>[
                            if (i > 0) _divider(context),
                            GroupedListTile(
                              icon: _blockIcon(_prefs.cardOrder[i]),
                              title: _blockLabel(s, _prefs.cardOrder[i]),
                              trailing: ReorderableDelayedDragStartListener(
                                index: i,
                                child: const Padding(
                                  padding: EdgeInsets.all(Tokens.s12),
                                  child: Icon(Icons.drag_handle),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  SectionHeader(
                    s.homeQuickEntries,
                    trailing: Text(
                      s.homeQuickMaxHint(kHomeQuickMax),
                      style: TextStyle(
                        fontSize: Tokens.fontCaption,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  AppCard(
                    padding: EdgeInsets.zero,
                    child: Column(
                      children: <Widget>[
                        ReorderableListView.builder(
                          shrinkWrap: true,
                          physics: const NeverScrollableScrollPhysics(),
                          buildDefaultDragHandles: false,
                          itemCount: _prefs.quickEntries.length,
                          onReorderItem: (oldIndex, newIndex) {
                            final entries = <String>[..._prefs.quickEntries];
                            final item = entries.removeAt(oldIndex);
                            entries.insert(newIndex, item);
                            _apply(_prefs.copyWith(quickEntries: entries));
                          },
                          itemBuilder: (ctx, i) => KeyedSubtree(
                            key: ValueKey<String>(
                              'quick-${_prefs.quickEntries[i]}',
                            ),
                            child: Column(
                              children: <Widget>[
                                if (i > 0) _divider(context),
                                GroupedListTile(
                                  icon: homeQuickIcon(_prefs.quickEntries[i]),
                                  title: homeQuickLabel(
                                    s,
                                    _prefs.quickEntries[i],
                                  ),
                                  trailing: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: <Widget>[
                                      IconButton(
                                        // 这里是从首页快捷入口隐藏（非删除），
                                        // 工具提示用「关闭」避免误导。
                                        tooltip: s.close,
                                        onPressed: () => _toggleQuick(
                                          _prefs.quickEntries[i],
                                          false,
                                        ),
                                        icon: const Icon(
                                          Icons.visibility_off_outlined,
                                        ),
                                      ),
                                      ReorderableDelayedDragStartListener(
                                        index: i,
                                        child: const Padding(
                                          padding: EdgeInsets.all(Tokens.s12),
                                          child: Icon(Icons.drag_handle),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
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
      ),
    );
  }

  List<Widget> _hiddenQuickChips(RstarStrings s) {
    final hidden = kHomeQuickRoutes
        .where((route) => !_prefs.quickEntries.contains(route))
        .toList(growable: false);
    if (hidden.isEmpty) return const <Widget>[];
    final atLimit = _prefs.quickEntries.length >= kHomeQuickMax;
    final scheme = Theme.of(context).colorScheme;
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
                key: ValueKey<String>('home-quick-chip-$route'),
                backgroundColor: atLimit
                    ? scheme.surfaceContainerHighest.withValues(alpha: 0.6)
                    : null,
                label: Text(
                  homeQuickLabel(s, route),
                  style: atLimit
                      ? TextStyle(
                          color: scheme.onSurfaceVariant.withValues(
                            alpha: Tokens.alphaDisabled,
                          ),
                        )
                      : null,
                ),
                avatar: Icon(
                  homeQuickIcon(route),
                  size: Tokens.iconSm,
                  color: atLimit
                      ? scheme.onSurfaceVariant.withValues(
                          alpha: Tokens.alphaDisabled,
                        )
                      : null,
                ),
                onPressed: () => _toggleQuick(route, true),
              ),
          ],
        ),
      ),
    ];
  }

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
