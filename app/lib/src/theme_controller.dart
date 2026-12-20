// 主题与显示设置控制器（WP-21a）：全局唯一 `ValueNotifier<ThemeSettings>`。
//
// 职责（规格 `docs/ui-spec/07-spec-settings-admin.md` §1.1 / WP-21 §2）：
// 1. 启动后从 `configs` 表读一次（键常量见 `crates/rstar-bridge/src/api.rs`
//    `CONFIG_KEY_*`；Dart 侧未导出常量，故此处写字面量并在每个键上注明来源）；
// 2. 设置页每次改动「先落库（set_config）→ 再广播」，UI 由 ValueListenableBuilder
//    监听后立即重建（深色/浅色切换在 `main.dart` 里直接驱动 `MaterialApp.themeMode`）；
// 3. 不引入任何本地存储依赖（红线：禁 shared_preferences）。
//
// 说明：`settings` 是 `ValueNotifier` 子类，首个监听者挂载（`main.dart` 的
// ValueListenableBuilder）时触发一次 [load]——这样 `main()` 里无需额外插入异步
// 启动读取，根 MaterialApp 监听同一份快照即可切换主题、字体缩放与应用语言。
library;

import 'dart:async';
import 'dart:ui' show VoidCallback;

import 'package:flutter/foundation.dart' show ValueNotifier, debugPrint;
import 'package:material_ui/material_ui.dart' show TextScaler, ThemeMode;

import 'db.dart';
import 'platform/channel.dart';
import 'rust/api.dart';

/// 主题与显示设置快照（不可变；字段与 `configs` 键一一对应）。
///
/// 取值口径：
/// - [themeMode]：`system`/`light`/`dark`（bridge `CONFIG_KEY_THEME_MODE`）；
/// - [amountColorSwap]：`"1"` = 支出绿/收入红（红涨绿跌），`"0"` = 支出红/收入绿
///   （bridge `CONFIG_KEY_AMOUNT_COLOR_SWAP`）；
/// - [detailListStyle]：`card`/`compact`（bridge `CONFIG_KEY_DETAIL_LIST_STYLE`）；
/// - [fontScaleMode]：默认 `fixed_m`（1.00）；另有 `fixed_xs`（0.80）/ `fixed_s`（0.90）/
///   `fixed_l`（1.10）/ `fixed_xl`（1.20）与 `system`（跟随系统，clamped 0.85–2.0）；
///   固定档独立替换 `TextScaler.linear`，绝不与系统缩放相乘；
/// - [dynamicTheme]/[amountFont]/[navOrder]/[bottomNavVisible]/[hideSystemBill]：
///   bridge 未预置常量，键名按原版字段命名，见各键注释；
/// - [appLanguage]：`system` 默认跟随系统（不支持语言回退中文）/ `zh` / `en`。
class ThemeSettings {
  /// 创建设置快照（默认值与「原版首次安装」一致）。
  const ThemeSettings({
    this.themeMode = ThemeMode.system,
    this.dynamicTheme = false,
    this.amountColorSwap = true,
    this.amountFont = ThemeController.amountFontBuiltin,
    this.fontScaleMode = ThemeController.fontScaleModeFixedM,
    this.navOrder = ThemeController.defaultNavOrder,
    this.bottomNavVisible = true,
    this.detailListStyle = ThemeController.detailStyleCard,
    this.hideSystemBill = false,
    this.seedColor = 0,
    this.appLanguage = ThemeController.appLanguageSystem,
  });

  /// 深色模式：跟随系统 / 浅色 / 深色。
  final ThemeMode themeMode;

  /// 动态主题（跟随系统主题自动切换配色；原版默认关）。
  final bool dynamicTheme;

  /// 收支配色是否互换（true = 支出绿、收入红）。
  final bool amountColorSwap;

  /// 金额字体（当前仅内置一种，见 [ThemeController.amountFontBuiltin]）。
  final String amountFont;

  /// 字体缩放模式（`system` 或五档固定：`fixed_xs` / `fixed_s` / `fixed_m` /
  /// `fixed_l` / `fixed_xl`）。
  ///
  /// 旧键 `font_scale`（`small`/`standard`/`large`）仅在迁移时读取一次，
  /// 迁移后立即清除，运行时绝不读取旧键；WP-14 遗留的 `fixed_small` /
  /// `fixed_large` 在读取时规范化并回写。
  final String fontScaleMode;

  /// 主页导航顺序（`home,account,report` 的排列）。
  final String navOrder;

  /// 主页底部导航栏是否显示。
  final bool bottomNavVisible;

  /// 明细列表样式（`card`/`compact`）。
  final String detailListStyle;

  /// 是否隐藏系统明细。
  final bool hideSystemBill;

  /// 自选主题色（ARGB；0 = 默认品牌蓝）。
  final int seedColor;

  /// 应用语言（`system` / `zh` / `en`）。
  final String appLanguage;

  /// 固定档文本缩放比；`null` 仅表示明确选择跟随系统（按系统缩放钳制
  /// 0.85–2.0）；缺失/非法值按中档 1.00 处理。
  double? get fixedFontScale =>
      ThemeController.fixedFontScaleFor(fontScaleMode);

  /// 解析实际生效的 [TextScaler]。
  ///
  /// 跟随系统：对 [platform] 做 `clamp(0.85, 2.0)`；固定档：返回独立
  /// `TextScaler.linear(...)` 替换系统缩放，绝不与系统倍率相乘叠加。
  TextScaler resolveTextScaler(TextScaler platform) {
    final fixed = fixedFontScale;
    if (fixed != null) return TextScaler.linear(fixed);
    return platform.clamp(
      minScaleFactor: ThemeController.fontScaleSystemMin,
      maxScaleFactor: ThemeController.fontScaleSystemMax,
    );
  }

  /// 复制并覆盖部分字段。
  ThemeSettings copyWith({
    ThemeMode? themeMode,
    bool? dynamicTheme,
    bool? amountColorSwap,
    String? amountFont,
    String? fontScaleMode,
    String? navOrder,
    bool? bottomNavVisible,
    String? detailListStyle,
    bool? hideSystemBill,
    int? seedColor,
    String? appLanguage,
  }) {
    return ThemeSettings(
      themeMode: themeMode ?? this.themeMode,
      dynamicTheme: dynamicTheme ?? this.dynamicTheme,
      amountColorSwap: amountColorSwap ?? this.amountColorSwap,
      amountFont: amountFont ?? this.amountFont,
      fontScaleMode: fontScaleMode ?? this.fontScaleMode,
      navOrder: navOrder ?? this.navOrder,
      bottomNavVisible: bottomNavVisible ?? this.bottomNavVisible,
      detailListStyle: detailListStyle ?? this.detailListStyle,
      hideSystemBill: hideSystemBill ?? this.hideSystemBill,
      seedColor: seedColor ?? this.seedColor,
      appLanguage: appLanguage ?? this.appLanguage,
    );
  }
}

/// 主题与显示设置单例控制器：`ThemeController.instance.settings`。
///
/// 用法：
/// ```dart
/// ValueListenableBuilder<ThemeSettings>(
///   valueListenable: ThemeController.instance.settings,
///   builder: (context, settings, _) => ...,
/// )
/// ```
class ThemeController {
  ThemeController._();

  /// 全局单例。
  static final ThemeController instance = ThemeController._();

  /// 设置快照（全局唯一；监听即触发一次 [load]）。
  late final ValueNotifier<ThemeSettings> settings = _ThemeSettingsNotifier();

  // ---- configs 键（字面量 = bridge 常量值） ----
  // 来源：crates/rstar-bridge/src/api.rs。Dart 侧未导出 CONFIG_KEY_*，故写入字面量；
  // 改键名必须同步改 Rust 常量与下方字段名。

  /// `CONFIG_KEY_THEME_MODE` = `"theme_mode"`（`system`/`light`/`dark`）。
  static const String keyThemeMode = 'theme_mode';

  /// `CONFIG_KEY_AMOUNT_COLOR_SWAP` = `"amount_color_swap"`（`"1"` 互换 / `"0"` 默认）。
  static const String keyAmountColorSwap = 'amount_color_swap';

  /// `CONFIG_KEY_DETAIL_LIST_STYLE` = `"detail_list_style"`（`card`/`compact`）。
  static const String keyDetailListStyle = 'detail_list_style';

  /// 动态主题开关。bridge 未预置常量（WP-22 configs 缺口），沿用原版字段名。
  static const String keyDynamicTheme = 'dynamic_theme';

  /// 金额字体。bridge 未预置常量（WP-22 缺口），沿用原版字段名。
  static const String keyAmountFont = 'amount_font';

  /// 字体缩放模式（`system` 或五档固定 `fixed_xs`/`fixed_s`/`fixed_m`/`fixed_l`/`fixed_xl`）。
  static const String keyFontScaleMode = 'font_scale_mode';

  /// 旧字体大小键（`small`/`standard`/`large`）：只在迁移时读取一次，
  /// 迁移写入新键后立即置空清除，运行时绝不再读取。
  static const String legacyKeyFontScale = 'font_scale';

  /// 主页导航顺序（逗号分隔的 tab 键）。bridge 未预置常量（WP-22 缺口）。
  static const String keyNavOrder = 'home_nav_order';

  /// 主页底部导航栏显隐。bridge 未预置常量（WP-22 缺口）。
  static const String keyBottomNav = 'home_bottom_nav';

  /// 隐藏系统明细。bridge 未预置常量（WP-22 缺口）。
  static const String keyHideSystemBill = 'hide_system_bills';

  /// 自选主题色（ARGB 十进制；空/0 = 默认品牌蓝）。
  static const String keyThemeSeed = 'theme_seed_color';

  /// 应用语言配置键（与 Rust `auto::CONFIG_APP_LANGUAGE` 同键，B03）。
  static const String keyAppLanguage = 'app_language';

  /// 应用语言：跟随系统（默认）。
  static const String appLanguageSystem = 'system';

  /// 应用语言：中文。
  static const String appLanguageZh = 'zh';

  /// 应用语言：英文。
  static const String appLanguageEn = 'en';

  /// 应用语言合法取值。
  static const List<String> appLanguageOptions = <String>[
    appLanguageSystem,
    appLanguageZh,
    appLanguageEn,
  ];

  // ---- 取值常量 ----

  /// 金额字体：内置（唯一可选值，原版同样只有「内置」）。
  static const String amountFontBuiltin = 'builtin';

  /// 字体缩放模式：跟随系统（系统倍率钳制 0.85–2.0；不叠加固定档）。
  static const String fontScaleModeSystem = 'system';

  /// 字体缩放模式：超小固定档（独立 0.80）。
  static const String fontScaleModeFixedXs = 'fixed_xs';

  /// 字体缩放模式：小固定档（独立 0.90）。
  static const String fontScaleModeFixedS = 'fixed_s';

  /// 字体缩放模式：中固定档（独立 1.00，默认）。
  static const String fontScaleModeFixedM = 'fixed_m';

  /// 字体缩放模式：大固定档（独立 1.10）。
  static const String fontScaleModeFixedL = 'fixed_l';

  /// 字体缩放模式：超大固定档（独立 1.20）。
  static const String fontScaleModeFixedXl = 'fixed_xl';

  /// 五档固定字号滑块的有序取值。
  static const List<String> fontScaleFixedModes = <String>[
    fontScaleModeFixedXs,
    fontScaleModeFixedS,
    fontScaleModeFixedM,
    fontScaleModeFixedL,
    fontScaleModeFixedXl,
  ];

  /// 默认字体档位：中（1.00），避免新装/缺失时跟随过大的系统字号。
  static const String defaultFontScaleMode = fontScaleModeFixedM;

  /// WP-14 已写入 `font_scale_mode` 的遗留固定档值（读取时规范化并回写）。
  static const String legacyFontScaleModeFixedSmall = 'fixed_small';

  /// WP-14 已写入 `font_scale_mode` 的遗留固定档值（读取时规范化并回写）。
  static const String legacyFontScaleModeFixedLarge = 'fixed_large';

  /// 旧键取值：小 / 标准 / 大（仅迁移读取）。
  static const String legacyFontScaleSmall = 'small';

  /// 旧键取值：标准。
  static const String legacyFontScaleStandard = 'standard';

  /// 旧键取值：大。
  static const String legacyFontScaleLarge = 'large';

  /// 系统字体缩放钳制下限。
  static const double fontScaleSystemMin = 0.85;

  /// 系统字体缩放钳制上限。
  static const double fontScaleSystemMax = 2.0;

  /// 固定档缩放比（独立替换，不与系统叠加）。
  static const double fontScaleFixedXs = 0.80;

  /// 固定档缩放比（独立替换，不与系统叠加）。
  static const double fontScaleFixedS = 0.90;

  /// 固定档缩放比（独立替换，不与系统叠加）。
  static const double fontScaleFixedM = 1.00;

  /// 固定档缩放比（独立替换，不与系统叠加）。
  static const double fontScaleFixedL = 1.10;

  /// 固定档缩放比（独立替换，不与系统叠加）。
  static const double fontScaleFixedXl = 1.20;

  /// 把旧键 `font_scale` 的取值映射为新的五档模式。
  ///
  /// 旧「小」略加大成为中新档 `fixed_m`；旧「大」映射到接近旧 1.15 的
  /// `fixed_l`；`standard`/非法/缺失均回落默认 `fixed_m`。
  static String migrateLegacyFontScale(String? raw) => switch (raw) {
    legacyFontScaleLarge => fontScaleModeFixedL,
    _ => fontScaleModeFixedM,
  };

  /// 规范化已存储的 `font_scale_mode`：兼容 WP-14 旧值，并在非法/缺失时回落中档。
  ///
  /// `system` 保持跟随系统；旧 `fixed_small → fixed_m`、`fixed_large → fixed_l`；
  /// 五档新值原样返回；其它值回落 `fixed_m`。
  static String normalizeFontScaleMode(String? raw) => switch (raw) {
    fontScaleModeSystem => fontScaleModeSystem,
    fontScaleModeFixedXs => fontScaleModeFixedXs,
    fontScaleModeFixedS => fontScaleModeFixedS,
    fontScaleModeFixedM => fontScaleModeFixedM,
    fontScaleModeFixedL => fontScaleModeFixedL,
    fontScaleModeFixedXl => fontScaleModeFixedXl,
    legacyFontScaleModeFixedSmall => fontScaleModeFixedM,
    legacyFontScaleModeFixedLarge => fontScaleModeFixedL,
    _ => fontScaleModeFixedM,
  };

  /// 模式对应的固定缩放比；仅明确的 `system` 返回 null（走系统钳制）。
  static double? fixedFontScaleFor(String mode) => switch (mode) {
    fontScaleModeSystem => null,
    fontScaleModeFixedXs => fontScaleFixedXs,
    fontScaleModeFixedS => fontScaleFixedS,
    fontScaleModeFixedM => fontScaleFixedM,
    fontScaleModeFixedL => fontScaleFixedL,
    fontScaleModeFixedXl => fontScaleFixedXl,
    legacyFontScaleModeFixedSmall => fontScaleFixedM,
    legacyFontScaleModeFixedLarge => fontScaleFixedL,
    _ => fontScaleFixedM,
  };

  /// 明细样式：卡片（默认）。
  static const String detailStyleCard = 'card';

  /// 明细样式：紧凑。
  static const String detailStyleCompact = 'compact';

  /// 主页导航顺序默认值（首页-账户-报表，与原版首启一致）。
  static const String defaultNavOrder = 'home,account,report';

  /// 主页导航顺序的全部合法取值（三个 Tab 的全排列，标签由 l10n 拼接）。
  static const List<String> navOrderOptions = <String>[
    'home,account,report',
    'home,report,account',
    'account,home,report',
    'account,report,home',
    'report,home,account',
    'report,account,home',
  ];

  /// 导航 tab 键：首页。
  static const String navKeyHome = 'home';

  /// 导航 tab 键：账户。
  static const String navKeyAccount = 'account';

  /// 导航 tab 键：报表。
  static const String navKeyReport = 'report';

  /// 默认 tab 顺序（与 [defaultNavOrder] 一致）。
  static const List<String> _navKeyDefaults = <String>[
    navKeyHome,
    navKeyAccount,
    navKeyReport,
  ];

  /// 把 `navOrder` 字符串解析成「合法 tab 键顺序」。
  ///
  /// 外壳按返回顺序渲染 `IndexedStack` 与 `NavigationBar`，因此这里必须保证：
  /// - 未知键忽略、重复键只保留首次出现的；
  /// - 缺失的 tab 按默认顺序（首页 / 账户 / 报表）补齐——外壳永远有三个 Tab。
  static List<String> parseNavOrder(String raw) {
    final order = <String>[];
    for (final part in raw.split(',')) {
      final key = part.trim();
      if (_navKeyDefaults.contains(key) && !order.contains(key)) {
        order.add(key);
      }
    }
    for (final key in _navKeyDefaults) {
      if (!order.contains(key)) order.add(key);
    }
    return order;
  }

  /// 启动读取只跑一次（避免每次重建重复查询）。
  Future<void>? _loading;

  /// 从 `configs` 读一次全部设置；失败时保留默认值并打日志（不阻塞启动）。
  ///
  /// 由 [settings] 的首个监听者自动触发；设置页如需强制刷新可调 [reload]。
  Future<void> load() => _loading ??= _readAll();

  /// 强制重新读取（丢弃上次结果）。
  Future<void> reload() {
    _loading = null;
    return load();
  }

  /// 深色模式：落库 + 广播。
  Future<void> setThemeMode(ThemeMode mode) => _persist(
    keyThemeMode,
    encodeThemeMode(mode),
    (ThemeSettings t) => t.copyWith(themeMode: mode),
  );

  /// 动态主题开关。
  Future<void> setDynamicTheme(bool value) => _persist(
    keyDynamicTheme,
    _bit(value),
    (ThemeSettings t) => t.copyWith(dynamicTheme: value),
  );

  /// 收支配色互换。
  Future<void> setAmountColorSwap(bool value) => _persist(
    keyAmountColorSwap,
    _bit(value),
    (ThemeSettings t) => t.copyWith(amountColorSwap: value),
  );

  /// 金额字体。
  Future<void> setAmountFont(String value) => _persist(
    keyAmountFont,
    value,
    (ThemeSettings t) => t.copyWith(amountFont: value),
  );

  /// 字体缩放模式（`system` 或五档固定）：写入前规范化为合法新值并落库。
  Future<void> setFontScaleMode(String value) {
    final normalized = normalizeFontScaleMode(value);
    return _persist(
      keyFontScaleMode,
      normalized,
      (ThemeSettings t) => t.copyWith(fontScaleMode: normalized),
    );
  }

  /// 主页导航顺序。
  Future<void> setNavOrder(String value) => _persist(
    keyNavOrder,
    value,
    (ThemeSettings t) => t.copyWith(navOrder: value),
  );

  /// 底部导航栏显隐。
  Future<void> setBottomNavVisible(bool value) => _persist(
    keyBottomNav,
    _bit(value),
    (ThemeSettings t) => t.copyWith(bottomNavVisible: value),
  );

  /// 明细列表样式。
  Future<void> setDetailListStyle(String value) => _persist(
    keyDetailListStyle,
    value,
    (ThemeSettings t) => t.copyWith(detailListStyle: value),
  );

  /// 隐藏系统明细。
  Future<void> setHideSystemBill(bool value) => _persist(
    keyHideSystemBill,
    _bit(value),
    (ThemeSettings t) => t.copyWith(hideSystemBill: value),
  );

  /// 自选主题色（0 = 恢复默认品牌蓝）。
  Future<void> setSeedColor(int value) => _persist(
    keyThemeSeed,
    '$value',
    (ThemeSettings t) => t.copyWith(seedColor: value),
  );

  /// 应用语言（`system`/`zh`/`en`）：落库、广播并同步原生语言。
  ///
  /// 配置键 `app_language` 同时被 Rust 悬浮面板读取；Android 13+ 经平台通道
  /// 调用 `LocaleManager` 同步原生通知/无障碍资源语言，低版本返回 false 忽略。
  Future<void> setAppLanguage(String value) async {
    final normalized = _parseEnum(value, appLanguageOptions, appLanguageSystem);
    await _persist(
      keyAppLanguage,
      normalized,
      (ThemeSettings t) => t.copyWith(appLanguage: normalized),
    );
    unawaited(PlatformChannel.setApplicationLanguage(normalized));
  }

  /// 解析 `theme_mode` 字符串（未知值回落跟随系统）。
  static ThemeMode parseThemeMode(String raw) => switch (raw) {
    'light' => ThemeMode.light,
    'dark' => ThemeMode.dark,
    _ => ThemeMode.system,
  };

  /// 序列化 [ThemeMode]（与 bridge `CONFIG_KEY_THEME_MODE` 取值一致）。
  static String encodeThemeMode(ThemeMode mode) => switch (mode) {
    ThemeMode.light => 'light',
    ThemeMode.dark => 'dark',
    ThemeMode.system => 'system',
  };

  /// 先落库再广播：写失败时 UI 保持旧值（设置页负责提示），不会出现幻影状态。
  ///
  /// [mutate] 在写库**完成后**才作用于当前快照：连续快速改动不同项时，
  /// 每次改动都基于「最新内存值」叠加，而不是用发起时的旧快照覆盖回去。
  Future<void> _persist(
    String key,
    String value,
    ThemeSettings Function(ThemeSettings current) mutate,
  ) async {
    await ensureDb();
    await setConfig(key: key, value: value);
    settings.value = mutate(settings.value);
  }

  /// 读取全部键并构造快照（任何单键缺失都按默认值）。
  Future<void> _readAll() async {
    try {
      await ensureDb();
      final mode = await getConfig(key: keyThemeMode);
      final dynamicTheme = await getConfig(key: keyDynamicTheme);
      final swap = await getConfig(key: keyAmountColorSwap);
      final amountFont = await getConfig(key: keyAmountFont);
      final fontScaleMode = await _readFontScaleMode();
      final navOrder = await getConfig(key: keyNavOrder);
      final bottomNav = await getConfig(key: keyBottomNav);
      final listStyle = await getConfig(key: keyDetailListStyle);
      final hideSystem = await getConfig(key: keyHideSystemBill);
      final seedRaw = int.tryParse(await getConfig(key: keyThemeSeed)) ?? 0;
      final appLanguageRaw = await getConfig(key: keyAppLanguage);

      final defaults = const ThemeSettings();
      final appLanguage = _parseEnum(
        appLanguageRaw,
        appLanguageOptions,
        appLanguageSystem,
      );
      settings.value = ThemeSettings(
        themeMode: parseThemeMode(mode),
        dynamicTheme: _parseBit(dynamicTheme, defaults.dynamicTheme),
        amountColorSwap: _parseBit(swap, defaults.amountColorSwap),
        // 当前只有「内置」一种字体：非法/空值一律回落默认。
        amountFont: amountFont == amountFontBuiltin
            ? amountFont
            : defaults.amountFont,
        fontScaleMode: fontScaleMode,
        navOrder: navOrderOptions.contains(navOrder)
            ? navOrder
            : defaults.navOrder,
        bottomNavVisible: _parseBit(bottomNav, defaults.bottomNavVisible),
        detailListStyle: _parseEnum(listStyle, <String>[
          detailStyleCard,
          detailStyleCompact,
        ], defaults.detailListStyle),
        hideSystemBill: _parseBit(hideSystem, defaults.hideSystemBill),
        seedColor: seedRaw,
        appLanguage: appLanguage,
      );
      // 启动读取后同步原生语言：Android 13+ 应用级 LocaleManager 覆盖，
      // system 清空覆盖；低版本原生通知跟随系统语言。
      unawaited(PlatformChannel.setApplicationLanguage(appLanguage));
    } catch (error) {
      // 读失败不阻塞启动：沿用默认值（固定中档 + 默认展示项），下次进设置页可重试。
      debugPrint('ThemeController.load failed: $error');
    }
  }

  /// 读取字体缩放模式；仅当新键缺失/为空时执行一次旧键迁移。
  ///
  /// 新键已存在时绝不读取旧键；若其值是 WP-14 遗留的 `fixed_small` /
  /// `fixed_large` 或非法值，先规范化为五档新值并 best-effort 回写，保证
  /// 重复读取幂等且不会再写回旧值。新键缺失时走旧 `font_scale` 映射：写新键
  /// 后立即清空旧键，运行时不再读取旧键。
  Future<String> _readFontScaleMode() async {
    final raw = await getConfig(key: keyFontScaleMode);
    if (raw.isNotEmpty) {
      final normalized = normalizeFontScaleMode(raw);
      if (normalized != raw) {
        try {
          await setConfig(key: keyFontScaleMode, value: normalized);
        } catch (error) {
          debugPrint(
            'ThemeController normalize font_scale_mode failed: $error',
          );
        }
      }
      return normalized;
    }
    final legacy = await getConfig(key: legacyKeyFontScale);
    final migrated = migrateLegacyFontScale(legacy);
    await setConfig(key: keyFontScaleMode, value: migrated);
    // 写新键成功后立即清除旧键；清旧键失败只记录日志，不丢弃已迁移的新模式
    // （下次启动会直接读取新键，旧键不会再被读取）。
    try {
      await setConfig(key: legacyKeyFontScale, value: '');
    } catch (error) {
      debugPrint('ThemeController clear legacy font_scale failed: $error');
    }
    return migrated;
  }

  /// bool → `"1"`/`"0"`（与原版 configs 口径一致）。
  static String _bit(bool value) => value ? '1' : '0';

  /// `"1"`/`"0"` → bool；空串（键不存在）与非法值回落 [fallback]。
  static bool _parseBit(String raw, bool fallback) {
    if (raw == '1') return true;
    if (raw == '0') return false;
    return fallback;
  }

  /// 枚举型字符串解析：不在白名单内回落 [fallback]。
  static String _parseEnum(String raw, List<String> allowed, String fallback) =>
      allowed.contains(raw) ? raw : fallback;
}

/// 设置快照通知器：首个监听者挂载时触发一次 [ThemeController.load]。
///
/// 这样 `main.dart` 的改动可以压到最小（import + `ValueListenableBuilder` 包
/// `MaterialApp`），无需在 `main()` 里额外插入异步读取；监听者通常就是根
/// `ValueListenableBuilder`，挂载时机与 `runApp` 同帧。
class _ThemeSettingsNotifier extends ValueNotifier<ThemeSettings> {
  _ThemeSettingsNotifier() : super(const ThemeSettings());

  /// 是否已触发过启动读取。
  bool _bootstrapped = false;

  @override
  void addListener(VoidCallback listener) {
    super.addListener(listener);
    if (_bootstrapped) return;
    _bootstrapped = true;
    // 故意不 await：启动读取在后台完成后自行 notifyListeners。
    unawaited(ThemeController.instance.load());
  }
}
