// 主题（WP-16 / ADR-0017 D2）：Material 3 深浅两套 ThemeData。
//
// 约定：
// - 默认种子色 `Tokens.seed`；primary/secondary/container 与配对 on* 全交给
//   `ColorScheme.fromSeed`（对比度按 M3 色调解算，不手写 primary/onPrimary）；
// - 卡片、sheet、按键统一**连续圆角**（`RoundedSuperellipseBorder`）；
// - 浅色用极淡 elevation1 阴影，深色**禁用阴影**，靠 `surfaceContainer*` 层级分层；
// - 文字字号全部收敛到 `Tokens` 的 6 档字号，避免页面各写各的。
library;

import 'package:material_ui/material_ui.dart';

import 'amount_palette.dart';
import 'pill_palette.dart';
import 'tokens.dart';

/// 构建浅色主题。
///
/// [swapAmountColors] 为 true 时支出/收入两色互换（红涨绿跌）；默认 false。
/// [seedColor] 非空时作为主题种子色；null = 默认品牌蓝。
ThemeData buildLightTheme({bool swapAmountColors = false, Color? seedColor}) =>
    _build(Brightness.light, swapAmountColors, seedColor);

/// 构建深色主题（阴影全部关闭，靠 surface tonal 分层）。
///
/// [swapAmountColors]/[seedColor] 语义同 [buildLightTheme]。
ThemeData buildDarkTheme({bool swapAmountColors = false, Color? seedColor}) =>
    _build(Brightness.dark, swapAmountColors, seedColor);

// ---- 外观解析纯 helper（首页 ThemeSettings 与悬浮面板 payload 共用同一输入口径） ----

/// 应用语言配置取值（与 `configs.app_language` 同值）。
const String kAppLanguageSystem = 'system';
const String kAppLanguageZh = 'zh';
const String kAppLanguageEn = 'en';
const List<String> kAppLanguageOptions = <String>[
  kAppLanguageSystem,
  kAppLanguageZh,
  kAppLanguageEn,
];

/// 主题模式配置取值（与 `configs.theme_mode` 同值）。
const String kThemeModeSystem = 'system';
const String kThemeModeLight = 'light';
const String kThemeModeDark = 'dark';

/// 字体缩放模式：跟随系统（钳制系统倍率 0.85–2.0）。
const String kFontScaleModeSystem = 'system';

/// 字体缩放模式：最小固定档（0.80）。
const String kFontScaleModeFixedXs = 'fixed_xs';

/// 字体缩放模式：小固定档（0.90）。
const String kFontScaleModeFixedS = 'fixed_s';

/// 字体缩放模式：中固定档（1.00，默认）。
const String kFontScaleModeFixedM = 'fixed_m';

/// 字体缩放模式：大固定档（1.10）。
const String kFontScaleModeFixedL = 'fixed_l';

/// 字体缩放模式：最大固定档（1.20）。
const String kFontScaleModeFixedXl = 'fixed_xl';

/// 五档固定字号模式的合法取值（顺序即设置页展示顺序）。
const List<String> kFontScaleFixedModes = <String>[
  kFontScaleModeFixedXs,
  kFontScaleModeFixedS,
  kFontScaleModeFixedM,
  kFontScaleModeFixedL,
  kFontScaleModeFixedXl,
];

/// 默认字体档：中档（1.00）。
const String kFontScaleModeDefault = kFontScaleModeFixedM;

/// WP-14 旧写值：读取时规范化并回写，不参与运行时分派。
const String kLegacyFontScaleModeFixedSmall = 'fixed_small';
const String kLegacyFontScaleModeFixedLarge = 'fixed_large';
const String kLegacyFontScaleSmall = 'small';
const String kLegacyFontScaleStandard = 'standard';
const String kLegacyFontScaleLarge = 'large';

/// 系统字号缩放钳制上下限。
const double kFontScaleSystemMin = 0.85;
const double kFontScaleSystemMax = 2.0;

/// 五档固定字号缩放比。
const double kFontScaleFixedXs = 0.80;
const double kFontScaleFixedS = 0.90;
const double kFontScaleFixedM = 1.00;
const double kFontScaleFixedL = 1.10;
const double kFontScaleFixedXl = 1.20;

/// 把旧 `font_scale` 取值迁移为新的五档模式。
String migrateLegacyFontScale(String? raw) => switch (raw) {
  kLegacyFontScaleLarge => kFontScaleModeFixedL,
  _ => kFontScaleModeFixedM,
};

/// 规范化 `font_scale_mode`（兼容旧写值；非法/缺失回落 `fixed_m`）。
String normalizeFontScaleMode(String? raw) => switch (raw) {
  kFontScaleModeSystem => kFontScaleModeSystem,
  kFontScaleModeFixedXs => kFontScaleModeFixedXs,
  kFontScaleModeFixedS => kFontScaleModeFixedS,
  kFontScaleModeFixedM => kFontScaleModeFixedM,
  kFontScaleModeFixedL => kFontScaleModeFixedL,
  kFontScaleModeFixedXl => kFontScaleModeFixedXl,
  kLegacyFontScaleModeFixedSmall => kFontScaleModeFixedM,
  kLegacyFontScaleModeFixedLarge => kFontScaleModeFixedL,
  _ => kFontScaleModeFixedM,
};

/// 模式对应的固定缩放比；仅明确的 `system` 返回 null（走系统钳制）。
double? fixedFontScaleFor(String? mode) => switch (mode) {
  kFontScaleModeSystem => null,
  kFontScaleModeFixedXs => kFontScaleFixedXs,
  kFontScaleModeFixedS => kFontScaleFixedS,
  kFontScaleModeFixedM => kFontScaleFixedM,
  kFontScaleModeFixedL => kFontScaleFixedL,
  kFontScaleModeFixedXl => kFontScaleFixedXl,
  kLegacyFontScaleModeFixedSmall => kFontScaleFixedM,
  kLegacyFontScaleModeFixedLarge => kFontScaleFixedL,
  _ => kFontScaleFixedM,
};

/// 解析 `theme_mode` 字符串（未知值回落跟随系统）。
ThemeMode parseThemeMode(String raw) => switch (raw) {
  kThemeModeLight => ThemeMode.light,
  kThemeModeDark => ThemeMode.dark,
  _ => ThemeMode.system,
};

/// 序列化 [ThemeMode] 为配置字符串。
String encodeThemeMode(ThemeMode mode) => switch (mode) {
  ThemeMode.light => kThemeModeLight,
  ThemeMode.dark => kThemeModeDark,
  ThemeMode.system => kThemeModeSystem,
};

/// 把原始 `theme_mode` 规范为合法字符串（未知值回落 `system`）。
String normalizeThemeModeName(String? raw) => switch (raw) {
  kThemeModeLight => kThemeModeLight,
  kThemeModeDark => kThemeModeDark,
  _ => kThemeModeSystem,
};

/// `"1"`/`"0"` 布尔配置解析；空串/非法值回落 [fallback]。
bool parseConfigBit(String raw, {required bool fallback}) {
  if (raw == '1') return true;
  if (raw == '0') return false;
  return fallback;
}

/// 主题 seed 解析：动态色且拿到系统主色时优先系统主色；否则自选色（0 = 默认）。
Color? resolveThemeSeedColor({
  required bool dynamicTheme,
  int? systemAccent,
  required int seedColor,
}) {
  if (dynamicTheme && systemAccent != null) return Color(systemAccent);
  return seedColor == 0 ? null : Color(seedColor);
}

double? _clampedSystemFontScale(double? raw) {
  if (raw == null || !raw.isFinite || raw <= 0) return null;
  return raw.clamp(kFontScaleSystemMin, kFontScaleSystemMax).toDouble();
}

/// 按字体档解析有效 [TextScaler]：固定档独立替换，`system` 优先宿主系统倍率，
/// 否则钳制平台倍率。
TextScaler resolveTextScalerForMode(
  String fontScaleMode,
  TextScaler platform, {
  double? systemFontScale,
}) {
  final fixed = fixedFontScaleFor(fontScaleMode);
  if (fixed != null) return TextScaler.linear(fixed);
  final hostScale = _clampedSystemFontScale(systemFontScale);
  if (hostScale != null) return TextScaler.linear(hostScale);
  return platform.clamp(
    minScaleFactor: kFontScaleSystemMin,
    maxScaleFactor: kFontScaleSystemMax,
  );
}

/// 按字体档包裹根内容（与首页 `buildScaledAppContent` 同一输入规则）。
Widget buildScaledAppContentForMode({
  required String fontScaleMode,
  double? systemFontScale,
  required Widget child,
}) {
  final fixed = fixedFontScaleFor(fontScaleMode);
  final hostScale = fixed == null
      ? _clampedSystemFontScale(systemFontScale)
      : null;
  final effective = fixed ?? hostScale;
  if (effective != null) {
    return Builder(
      builder: (BuildContext context) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(effective)),
        child: child,
      ),
    );
  }
  return MediaQuery.withClampedTextScaling(
    minScaleFactor: kFontScaleSystemMin,
    maxScaleFactor: kFontScaleSystemMax,
    child: child,
  );
}

/// 显式应用语言对应的 Locale；`system`/非法值返回 null 交给系统解析。
Locale? explicitLocaleForAppLanguage(String appLanguage) =>
    switch (appLanguage) {
      kAppLanguageZh => const Locale('zh'),
      kAppLanguageEn => const Locale('en'),
      _ => null,
    };

/// 解析应用实际 Locale：显式 `zh`/`en` 优先；`system` 取平台首选支持语言
/// （zh / en），其余不支持语言回退中文。
Locale resolveAppLocale({
  required String appLanguage,
  required Iterable<Locale> platformLocales,
}) {
  final explicit = explicitLocaleForAppLanguage(appLanguage);
  if (explicit != null) return explicit;
  for (final locale in platformLocales) {
    final code = locale.languageCode.toLowerCase();
    if (code == 'zh') return const Locale('zh');
    if (code == 'en') return const Locale('en');
  }
  return const Locale('zh');
}

/// 有效 lang 标签规范化（面板 payload 生效语言只用 zh/en）。
String normalizeEffectiveLangTag(String? raw) {
  final tag = (raw ?? '').trim().toLowerCase();
  if (tag == 'en' || tag.startsWith('en-') || tag.startsWith('en_')) {
    return 'en';
  }
  return 'zh';
}

/// 有效 lang 标签 → Locale（供悬浮面板直接使用 payload 生效语言）。
Locale localeForEffectiveLang(String? raw) =>
    Locale(normalizeEffectiveLangTag(raw));

/// 悬浮面板 payload `appearance` 的共享解析结果。
///
/// 首页 `ThemeSettings`/`main.dart` 走同一组纯函数；面板不初始化 `ThemeController`
/// 单例，直接由 versioned payload 构造本快照并复用主题/字号/语言解析。
class ThemeAppearance {
  const ThemeAppearance({
    this.themeMode = kThemeModeSystem,
    this.dynamicTheme = false,
    this.seedColor = 0,
    this.amountColorSwap = true,
    this.fontScaleMode = kFontScaleModeDefault,
    this.lang = kAppLanguageZh,
    this.systemDark,
    this.systemFontScale,
  });

  /// 防御式解析 payload `appearance` 对象；缺失/非法值回落与首页相同默认。
  factory ThemeAppearance.fromJson(Map<String, Object?> json) {
    final rawMode = json['themeMode'];
    final rawDynamic = json['dynamicTheme'];
    final rawSeed = json['seedColor'];
    final rawSwap = json['amountColorSwap'];
    final rawFontScale = json['fontScaleMode'];
    final rawLang = json['lang'];
    final rawSystemDark = json['systemDark'];
    final rawSystemFontScale = json['systemFontScale'];
    return ThemeAppearance(
      themeMode: normalizeThemeModeName(rawMode is String ? rawMode : null),
      dynamicTheme: rawDynamic is bool ? rawDynamic : false,
      seedColor: rawSeed is num ? rawSeed.toInt() : 0,
      amountColorSwap: rawSwap is bool ? rawSwap : true,
      fontScaleMode: normalizeFontScaleMode(
        rawFontScale is String ? rawFontScale : null,
      ),
      lang: normalizeEffectiveLangTag(rawLang is String ? rawLang : null),
      systemDark: rawSystemDark is bool ? rawSystemDark : null,
      systemFontScale:
          rawSystemFontScale is num &&
              rawSystemFontScale.isFinite &&
              rawSystemFontScale > 0
          ? rawSystemFontScale.toDouble()
          : null,
    );
  }

  final String themeMode;
  final bool dynamicTheme;
  final int seedColor;
  final bool amountColorSwap;
  final String fontScaleMode;
  final String lang;

  /// 宿主上报的系统深色状态；缺失时由平台亮度决定。
  final bool? systemDark;

  /// 宿主上报的系统字号倍率；仅 `system` 档消费。
  final double? systemFontScale;

  /// 解析后的 [ThemeMode]；`system` 模式优先宿主上报的深色状态。
  ThemeMode get resolvedThemeMode {
    if (themeMode == kThemeModeSystem && systemDark != null) {
      return systemDark! ? ThemeMode.dark : ThemeMode.light;
    }
    return parseThemeMode(themeMode);
  }

  /// 解析后的主题 seed（动态色可用时优先系统主色）。
  Color? seedColorFor({int? systemAccent}) => resolveThemeSeedColor(
    dynamicTheme: dynamicTheme,
    systemAccent: systemAccent,
    seedColor: seedColor,
  );

  /// 浅色主题（与首页相同输入/输出）。
  ThemeData lightTheme({int? systemAccent}) => buildLightTheme(
    swapAmountColors: amountColorSwap,
    seedColor: seedColorFor(systemAccent: systemAccent),
  );

  /// 深色主题（与首页相同输入/输出）。
  ThemeData darkTheme({int? systemAccent}) => buildDarkTheme(
    swapAmountColors: amountColorSwap,
    seedColor: seedColorFor(systemAccent: systemAccent),
  );

  /// 按字体档解析 [TextScaler]。
  TextScaler resolveTextScaler(TextScaler platform) => resolveTextScalerForMode(
    fontScaleMode,
    platform,
    systemFontScale: systemFontScale,
  );

  /// 按字体档包裹内容。
  Widget buildScaledContent({required Widget child}) =>
      buildScaledAppContentForMode(
        fontScaleMode: fontScaleMode,
        systemFontScale: systemFontScale,
        child: child,
      );

  /// 面板生效语言对应 Locale。
  Locale get locale => localeForEffectiveLang(lang);
}

ThemeData _build(
  Brightness brightness,
  bool swapAmountColors,
  Color? seedColor,
) {
  final dark = brightness == Brightness.dark;
  // v5.2：中性表面按目标令牌收口；primary/onPrimary 交给 fromSeed 生成，
  // 避免手写主色/前景在用户自选种子色后失配或对比度不足。
  final seed = seedColor ?? Tokens.seed;
  final scheme = ColorScheme.fromSeed(seedColor: seed, brightness: brightness)
      .copyWith(
        surface: dark ? Tokens.surfaceDark : Tokens.surfaceLight,
        onSurface: dark ? Tokens.textPrimaryDark : Tokens.textPrimaryLight,
        onSurfaceVariant: dark
            ? Tokens.textSecondaryDark
            : Tokens.textSecondaryLight,
        outline: dark ? Tokens.dividerStrongDark : Tokens.dividerStrongLight,
        outlineVariant: dark ? Tokens.hairlineDark : Tokens.hairlineLight,
        surfaceDim: dark ? Tokens.pageBackgroundDark : const Color(0xFFF2F2F5),
        surfaceBright: dark ? const Color(0xFF2A2F35) : Tokens.surfaceLight,
        surfaceContainerLowest: dark
            ? const Color(0xFF14171B)
            : Tokens.surfaceLight,
        surfaceContainerLow: dark ? Tokens.surfaceDark : Tokens.surfaceLight,
        surfaceContainer: dark
            ? const Color(0xFF1E2226)
            : const Color(0xFFFAFAFC),
        surfaceContainerHigh: dark ? Tokens.fillDark : Tokens.fillLight,
        surfaceContainerHighest: dark ? Tokens.fillDark : Tokens.fillLight,
      );
  final expense = dark ? Tokens.expenseDark : Tokens.expenseLight;
  final income = dark ? Tokens.incomeDark : Tokens.incomeLight;
  // 收支配色（WP-21c）：挂到主题扩展上，Tokens.expenseOf/incomeOf 优先读取。
  final amountPalette = swapAmountColors
      ? AmountPalette(expense: income, income: expense)
      : AmountPalette(expense: expense, income: income);
  final pillPalette = PillPalette.forBrightness(brightness);
  final base = ThemeData(colorScheme: scheme);
  final text = _textTheme(base.textTheme);

  final buttonTextStyle = text.labelLarge?.copyWith(fontSize: Tokens.fontBody);
  final iconTheme = IconThemeData(
    color: scheme.onSurfaceVariant,
    size: Tokens.iconLg,
  );

  return base.copyWith(
    colorScheme: scheme,
    textTheme: text,
    // 主题扩展：收支配色（AmountPalette）与币种胶囊配色（PillPalette）。
    extensions: <ThemeExtension<dynamic>>[amountPalette, pillPalette],
    primaryTextTheme: text,
    // v5.2：页面背景与卡片表面分离（#FBFBFD / #FFFFFF；深色 #101418 / #191C20）。
    scaffoldBackgroundColor: dark
        ? Tokens.pageBackgroundDark
        : Tokens.pageBackgroundLight,
    canvasColor: scheme.surface,
    dividerColor: scheme.outlineVariant,
    iconTheme: iconTheme,
    // 转场：M3 Expressive 前向淡入（280ms 量级由框架 route 决定；曲线来自令牌）。
    pageTransitionsTheme: const PageTransitionsTheme(
      builders: <TargetPlatform, PageTransitionsBuilder>{
        TargetPlatform.android: FadeForwardsPageTransitionsBuilder(),
      },
    ),
    appBarTheme: AppBarThemeData(
      toolbarHeight: Tokens.appBarHeight,
      backgroundColor: scheme.surface,
      foregroundColor: scheme.onSurface,
      surfaceTintColor: Tokens.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: false,
      titleTextStyle: text.titleLarge,
      iconTheme: IconThemeData(
        color: scheme.onSurfaceVariant,
        size: Tokens.iconLg,
      ),
    ),
    cardTheme: CardThemeData(
      color: scheme.surface,
      surfaceTintColor: Tokens.transparent,
      shadowColor: Tokens.shadowColor,
      elevation: dark ? 0 : 1,
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      shape: const RoundedSuperellipseBorder(borderRadius: Tokens.br16),
    ),
    chipTheme: ChipThemeData(
      backgroundColor: scheme.surfaceContainerHighest,
      selectedColor: scheme.primary,
      secondarySelectedColor: scheme.primary,
      labelStyle: TextStyle(
        fontSize: Tokens.fontLabel,
        fontWeight: FontWeight.w500,
        color: scheme.onSurfaceVariant,
      ),
      secondaryLabelStyle: TextStyle(
        fontSize: Tokens.fontLabel,
        fontWeight: FontWeight.w600,
        color: scheme.onPrimary,
      ),
      padding: const EdgeInsets.symmetric(horizontal: Tokens.s12),
      labelPadding: EdgeInsets.zero,
      side: BorderSide.none,
      showCheckmark: false,
      shape: const StadiumBorder(),
    ),
    inputDecorationTheme: InputDecorationThemeData(
      filled: true,
      fillColor: scheme.surfaceContainerHighest,
      contentPadding: const EdgeInsets.symmetric(
        horizontal: Tokens.s16,
        vertical: Tokens.s12,
      ),
      hintStyle: TextStyle(
        fontSize: Tokens.fontBody,
        color: scheme.onSurfaceVariant,
      ),
      labelStyle: TextStyle(
        fontSize: Tokens.fontBody,
        color: scheme.onSurfaceVariant,
      ),
      border: const OutlineInputBorder(
        borderRadius: Tokens.br12,
        borderSide: BorderSide.none,
      ),
      enabledBorder: const OutlineInputBorder(
        borderRadius: Tokens.br12,
        borderSide: BorderSide.none,
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: Tokens.br12,
        borderSide: BorderSide(
          color: scheme.primary,
          width: Tokens.borderWidth,
        ),
      ),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: scheme.surfaceContainerLow,
      modalBackgroundColor: scheme.surfaceContainerLow,
      surfaceTintColor: Tokens.transparent,
      elevation: 0,
      modalElevation: 0,
      showDragHandle: true,
      dragHandleColor: scheme.outlineVariant,
      dragHandleSize: const Size(
        Tokens.sheetHandleWidth,
        Tokens.sheetHandleHeight,
      ),
      clipBehavior: Clip.antiAlias,
      shape: const RoundedSuperellipseBorder(borderRadius: Tokens.brTop28),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: scheme.surface,
      surfaceTintColor: Tokens.transparent,
      elevation: 0,
      shape: const RoundedSuperellipseBorder(borderRadius: Tokens.br28),
      titleTextStyle: text.titleLarge,
      contentTextStyle: text.bodyMedium,
      insetPadding: const EdgeInsets.all(Tokens.s24),
    ),
    dividerTheme: DividerThemeData(
      color: scheme.outlineVariant,
      thickness: Tokens.dividerThickness,
      space: Tokens.dividerThickness,
    ),
    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: scheme.primaryContainer,
      foregroundColor: scheme.onPrimaryContainer,
      elevation: brightness == Brightness.dark ? 0 : 2,
      sizeConstraints: const BoxConstraints.tightFor(
        width: Tokens.fabSize,
        height: Tokens.fabSize,
      ),
      shape: const RoundedSuperellipseBorder(borderRadius: Tokens.br16),
    ),
    navigationBarTheme: NavigationBarThemeData(
      height: Tokens.navBarHeight,
      backgroundColor: scheme.surfaceContainerLow,
      surfaceTintColor: Tokens.transparent,
      elevation: 0,
      indicatorColor: scheme.secondaryContainer,
      indicatorShape: const StadiumBorder(),
      labelTextStyle: WidgetStateProperty.resolveWith<TextStyle?>((states) {
        final selected = states.contains(WidgetState.selected);
        return text.labelMedium?.copyWith(
          color: selected ? scheme.onSurface : scheme.onSurfaceVariant,
          fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
        );
      }),
      iconTheme: WidgetStateProperty.resolveWith<IconThemeData?>((states) {
        final selected = states.contains(WidgetState.selected);
        return IconThemeData(
          size: Tokens.iconLg,
          color: selected ? scheme.primary : scheme.onSurfaceVariant,
        );
      }),
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(
      color: scheme.primary,
      linearTrackColor: scheme.surfaceContainerHighest,
      linearMinHeight: Tokens.progressBarHeight,
      circularTrackColor: Tokens.transparent,
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: scheme.inverseSurface,
      contentTextStyle: text.bodyMedium?.copyWith(
        color: scheme.onInverseSurface,
      ),
      actionTextColor: scheme.inversePrimary,
      elevation: 2,
      shape: const RoundedSuperellipseBorder(borderRadius: Tokens.br12),
    ),
    listTileTheme: ListTileThemeData(
      // 功能图标保持中性色（v5.2 §2.1）；分类色只用于分类圆标。
      iconColor: scheme.onSurfaceVariant,
      textColor: scheme.onSurface,
      contentPadding: const EdgeInsets.symmetric(horizontal: Tokens.s16),
      minLeadingWidth: Tokens.iconLg,
      horizontalTitleGap: Tokens.s12,
      minVerticalPadding: Tokens.s8,
    ),
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: scheme.primary,
      selectionColor: scheme.primary.withValues(alpha: Tokens.alphaStrong),
      selectionHandleColor: scheme.primary,
    ),
    textButtonTheme: TextButtonThemeData(
      style: _buttonStyle(
        scheme: scheme,
        textStyle: buttonTextStyle,
        foreground: scheme.primary,
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: _buttonStyle(scheme: scheme, textStyle: buttonTextStyle),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: _buttonStyle(
        scheme: scheme,
        textStyle: buttonTextStyle,
        foreground: scheme.primary,
        side: BorderSide(color: scheme.outlineVariant),
      ),
    ),
    tooltipTheme: const TooltipThemeData(
      waitDuration: Duration(milliseconds: 400),
    ),
  );
}

/// 组件按钮基样式：连续圆角 16dp、最小 48dp 高（§B4 关键操作要求）。
///
/// 禁用态必须显式降级：早期底色/前景用 `WidgetStatePropertyAll` 写死，
/// 于是「0 金额时的填入金额」「未填金额时的保存」和可用按钮一模一样，
/// 用户无从判断能否点（WP-18 装机验收发现）。此处按 M3 口径（底 12% / 字 38%）
/// 解析 disabled。
ButtonStyle _buttonStyle({
  required ColorScheme scheme,
  TextStyle? textStyle,
  Color? background,
  Color? foreground,
  BorderSide? side,
}) {
  /// 把固定色包装成「可用取原色 / 禁用取降级色」的解析器。
  WidgetStateProperty<Color?>? colorStates(Color? base, Color disabled) {
    if (base == null) return null;
    return WidgetStateProperty.resolveWith<Color?>(
      (Set<WidgetState> states) =>
          states.contains(WidgetState.disabled) ? disabled : base,
    );
  }

  final Color disabledForeground = scheme.onSurface.withValues(
    alpha: Tokens.alphaDisabled,
  );
  final Color disabledBackground = scheme.onSurface.withValues(
    alpha: Tokens.alphaDisabledContainer,
  );

  return ButtonStyle(
    shape: const WidgetStatePropertyAll<OutlinedBorder>(
      RoundedSuperellipseBorder(borderRadius: Tokens.br16),
    ),
    minimumSize: const WidgetStatePropertyAll<Size>(
      Size(Tokens.actionMin, Tokens.actionMin),
    ),
    padding: const WidgetStatePropertyAll<EdgeInsetsGeometry>(
      EdgeInsets.symmetric(horizontal: Tokens.s20, vertical: Tokens.s12),
    ),
    elevation: const WidgetStatePropertyAll<double>(0),
    textStyle: textStyle == null
        ? null
        : WidgetStatePropertyAll<TextStyle>(textStyle),
    backgroundColor: colorStates(background, disabledBackground),
    foregroundColor: colorStates(foreground, disabledForeground),
    side: side == null ? null : WidgetStatePropertyAll<BorderSide>(side),
  );
}

/// 把 M3 默认字号收敛到 6 档令牌字号（display 44 / headline 32 / title 20 /
/// body 15 / label 13 / caption 12）。
TextTheme _textTheme(TextTheme base) {
  TextStyle? sized(
    TextStyle? style,
    double size,
    FontWeight weight, {
    double height = Tokens.lineNormal,
    double letterSpacing = 0,
  }) {
    return style?.copyWith(
      fontSize: size,
      fontWeight: weight,
      height: height,
      letterSpacing: letterSpacing,
    );
  }

  return base.copyWith(
    displayLarge: sized(
      base.displayLarge,
      Tokens.fontDisplay,
      FontWeight.w600,
      height: Tokens.lineTight,
      letterSpacing: Tokens.letterTight,
    ),
    displayMedium: sized(
      base.displayMedium,
      Tokens.fontAmount,
      FontWeight.w600,
      height: Tokens.lineTight,
      letterSpacing: Tokens.letterTight,
    ),
    displaySmall: sized(
      base.displaySmall,
      Tokens.fontHeadline,
      FontWeight.w600,
      height: Tokens.lineTight,
      letterSpacing: Tokens.letterSnug,
    ),
    headlineLarge: sized(
      base.headlineLarge,
      Tokens.fontHeadline,
      FontWeight.w600,
      height: Tokens.lineTight,
      letterSpacing: Tokens.letterSnug,
    ),
    headlineMedium: sized(
      base.headlineMedium,
      Tokens.fontHeadline,
      FontWeight.w600,
      height: Tokens.lineTight,
    ),
    headlineSmall: sized(
      base.headlineSmall,
      Tokens.fontTitle,
      FontWeight.w600,
      height: Tokens.lineTight,
    ),
    titleLarge: sized(base.titleLarge, Tokens.fontTitle, FontWeight.w600),
    titleMedium: sized(base.titleMedium, Tokens.fontBody, FontWeight.w500),
    titleSmall: sized(base.titleSmall, Tokens.fontLabel, FontWeight.w500),
    bodyLarge: sized(base.bodyLarge, Tokens.fontBody, FontWeight.w400),
    bodyMedium: sized(base.bodyMedium, Tokens.fontBody, FontWeight.w400),
    bodySmall: sized(base.bodySmall, Tokens.fontCaption, FontWeight.w400),
    labelLarge: sized(base.labelLarge, Tokens.fontLabel, FontWeight.w500),
    labelMedium: sized(base.labelMedium, Tokens.fontCaption, FontWeight.w500),
    labelSmall: sized(base.labelSmall, Tokens.fontCaption, FontWeight.w400),
  );
}
