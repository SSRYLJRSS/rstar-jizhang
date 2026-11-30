// 主题（WP-16 / ADR-0017 D2）：Material 3 深浅两套 ThemeData。
//
// 约定：
// - 种子色固定 `Tokens.seed`，primary/secondary/container 全交给 `ColorScheme.fromSeed`；
// - 卡片、sheet、按键统一**连续圆角**（`RoundedSuperellipseBorder`）；
// - 浅色用极淡 elevation1 阴影，深色**禁用阴影**，靠 `surfaceContainer*` 层级分层；
// - 文字字号全部收敛到 `Tokens` 的 6 档字号，避免页面各写各的。
library;

import 'package:material_ui/material_ui.dart';

import 'amount_palette.dart';
import 'tokens.dart';

/// 构建浅色主题。
///
/// [swapAmountColors] 为 true 时支出/收入两色互换（红涨绿跌）；默认 false，
/// 现有调用点无需改动。
ThemeData buildLightTheme({bool swapAmountColors = false}) =>
    _build(Brightness.light, swapAmountColors);

/// 构建深色主题（阴影全部关闭，靠 surface tonal 分层）。
///
/// [swapAmountColors] 语义同 [buildLightTheme]。
ThemeData buildDarkTheme({bool swapAmountColors = false}) =>
    _build(Brightness.dark, swapAmountColors);

ThemeData _build(Brightness brightness, bool swapAmountColors) {
  final scheme = ColorScheme.fromSeed(
    seedColor: Tokens.seed,
    brightness: brightness,
  );
  final expense = brightness == Brightness.dark
      ? Tokens.expenseDark
      : Tokens.expenseLight;
  final income = brightness == Brightness.dark
      ? Tokens.incomeDark
      : Tokens.incomeLight;
  // 收支配色（WP-21c）：挂到主题扩展上，Tokens.expenseOf/incomeOf 优先读取。
  final amountPalette = swapAmountColors
      ? AmountPalette(expense: income, income: expense)
      : AmountPalette(expense: expense, income: income);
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
    // 主题扩展：目前只有收支配色（AmountPalette）。
    extensions: <ThemeExtension<dynamic>>[amountPalette],
    primaryTextTheme: text,
    scaffoldBackgroundColor: scheme.surface,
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
      color: scheme.surfaceContainerLow,
      surfaceTintColor: Tokens.transparent,
      shadowColor: Tokens.shadowColor,
      elevation: brightness == Brightness.dark ? 0 : 1,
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
      backgroundColor: scheme.surfaceContainerHigh,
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
      iconColor: scheme.primary,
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
      style: _buttonStyle(
        scheme: scheme,
        textStyle: buttonTextStyle,
        background: scheme.primary,
        foreground: scheme.onPrimary,
      ),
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
