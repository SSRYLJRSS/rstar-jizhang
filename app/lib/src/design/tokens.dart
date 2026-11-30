// 设计令牌（WP-16 / ADR-0017 D4）：颜色 / 间距 / 圆角 / 字号 / 动效 / 阴影的唯一来源。
//
// 纪律（AGENTS.md §5「UI 重做纪律」②）：
// - 页面与组件**禁止**出现颜色、圆角、字号字面量，一律引用本文件；
// - 需要新增数值时先在此登记，再在组件里使用（本文件是数值事实来源）；
// - 取值依据 `docs/ui-spec/02-design-language.md` §A2（原版实测）与 §B3（新语言令牌）。
//
// 说明：金额一律 i64 分（Dart int），时间一律 i64 毫秒 UTC；本文件只管像素与配色，
// 不碰业务口径。
library;

import 'package:material_ui/material_ui.dart';

import 'amount_palette.dart';

/// 全局设计令牌总表（纯静态常量 + 少数按亮暗取值的工具方法）。
///
/// 语义色（支出红 / 收入绿 / 警示黄）按亮暗双档提供：
/// 浅色用低饱和一档，深色提亮（§B2「降低饱和度一档，深色模式提亮」）。
abstract final class Tokens {
  // ==========================================================================
  // 颜色
  // ==========================================================================

  /// M3 种子色（沿用旧 UI 强调色，ADR-0017 D2）。
  static const Color seed = Color(0xFF2C7AD9);

  /// 支出（负）— 浅色。
  static const Color expenseLight = Color(0xFFB3261E);

  /// 支出（负）— 深色提亮。
  static const Color expenseDark = Color(0xFFFFB4AB);

  /// 收入（正）— 浅色。
  static const Color incomeLight = Color(0xFF0D7A5F);

  /// 收入（正）— 深色提亮。
  static const Color incomeDark = Color(0xFF6FD3B4);

  /// 警示 — 浅色。
  static const Color warnLight = Color(0xFF8A6A12);

  /// 警示 — 深色。
  static const Color warnDark = Color(0xFFF2C94C);

  /// 封面卡渐变起点（蓝）。
  static const Color coverGradientStart = Color(0xFF2F7FD9);

  /// 封面卡渐变终点（深蓝）。
  static const Color coverGradientEnd = Color(0xFF12335F);

  /// 封面卡文字：恒为白色（深浅色一致，§D2）。
  static const Color onCover = Color(0xFFFFFFFF);

  /// 封面卡次级文字：白色 70%。
  static const Color coverLabel = Color(0xB3FFFFFF);

  /// 模态遮罩：32% 黑（§A4「遮罩 32% 黑」）。
  static const Color scrim = Color(0x52000000);

  /// 全透明（底层背景、去阴影等占位用，避免各组件写 `Colors.transparent`）。
  static const Color transparent = Color(0x00000000);

  /// 浅色 elevation1 阴影色：rgba(16,20,24,.06)（§B3）。
  static const Color shadowColor = Color(0x0F101418);

  /// 分类圆标数据色（柔和粉/红/蓝/绿/紫/青轮转，§A1「分类圆标底色」）。
  ///
  /// 只作**默认调色板**：业务页应优先使用分类自身颜色字段；
  /// 分类无颜色时按 `id % categoryPalette.length` 取。
  static const List<Color> categoryPalette = <Color>[
    Color(0xFFE9839B),
    Color(0xFF7EA6E0),
    Color(0xFF7FC8A9),
    Color(0xFFE5B769),
    Color(0xFF9C8FE0),
    Color(0xFF6FC3CF),
    Color(0xFFE0956B),
    Color(0xFF8FBF6F),
  ];

  // 透明度档（统一在此登记，组件内不写字面量）
  /// 柔和底色（分类圆标渐变的浅端、装饰圆）。
  static const double alphaSoft = 0.10;

  /// 中等底色（分类圆标渐变的深端、选中态底）。
  static const double alphaMedium = 0.16;

  /// 强调底色（chip 背景等）。
  static const double alphaStrong = 0.24;

  /// 禁用态整体透明度（M3 禁用文字 38%）。
  static const double alphaDisabled = 0.38;

  /// 禁用态填充底（M3 禁用容器 12%）。
  static const double alphaDisabledContainer = 0.12;

  /// 封面次级文字透明度。
  static const double alphaCoverLabel = 0.70;

  // ==========================================================================
  // 间距（4 网格，§B3）
  // ==========================================================================

  /// 4dp。
  static const double s4 = 4;

  /// 8dp（页面左右边距）。
  static const double s8 = 8;

  /// 12dp（块间距）。
  static const double s12 = 12;

  /// 16dp（卡片内边距）。
  static const double s16 = 16;

  /// 20dp。
  static const double s20 = 20;

  /// 24dp。
  static const double s24 = 24;

  /// 32dp。
  static const double s32 = 32;

  // ==========================================================================
  // 圆角（连续圆角，§B3：xs8 / sm12 / md16 / lg20 / xl28）
  // ==========================================================================

  /// 8dp。
  static const double r8 = 8;

  /// 12dp（分类方标、输入框）。
  static const double r12 = 12;

  /// 16dp（卡片、按键）。
  static const double r16 = 16;

  /// 20dp。
  static const double r20 = 20;

  /// 28dp（sheet、大卡）。
  static const double r28 = 28;

  /// 全圆（chip、胶囊页签、圆标）。
  static const double rFull = 999;

  /// 8dp 圆角。
  static const BorderRadius br8 = BorderRadius.all(Radius.circular(r8));

  /// 12dp 圆角。
  static const BorderRadius br12 = BorderRadius.all(Radius.circular(r12));

  /// 16dp 圆角。
  static const BorderRadius br16 = BorderRadius.all(Radius.circular(r16));

  /// 20dp 圆角。
  static const BorderRadius br20 = BorderRadius.all(Radius.circular(r20));

  /// 28dp 圆角。
  static const BorderRadius br28 = BorderRadius.all(Radius.circular(r28));

  /// 全圆角。
  static const BorderRadius brFull = BorderRadius.all(Radius.circular(rFull));

  /// sheet 顶部 28dp 圆角（底部直角）。
  static const BorderRadius brTop28 = BorderRadius.vertical(
    top: Radius.circular(r28),
  );

  // ==========================================================================
  // 字号（§B3：display 44 / headline 32 / title 20 / body 15 / label 13 / caption 12）
  // ==========================================================================

  /// 44sp：首页结余、封面结余。
  static const double fontDisplay = 44;

  /// 40sp：记一笔金额大字。
  static const double fontAmount = 40;

  /// 32sp：一级页大标题。
  static const double fontHeadline = 32;

  /// 20sp：区块标题。
  static const double fontTitle = 20;

  /// 15sp：正文。
  static const double fontBody = 15;

  /// 13sp：次要文字 / 按钮。
  static const double fontLabel = 13;

  /// 12sp：说明 / 标记。
  static const double fontCaption = 12;

  /// 紧凑行高（大数字）。
  static const double lineTight = 1.12;

  /// 常规行高（正文）。
  static const double lineNormal = 1.4;

  /// 大字号字距收紧（display 44）。
  static const double letterTight = -0.5;

  /// 中字号字距收紧（headline 32）。
  static const double letterSnug = -0.25;

  // ==========================================================================
  // 动效（§B3：page 280ms easeOutCubic / sheet 300ms / press 90ms / chip 160ms）
  // ==========================================================================

  /// 页面转场 280ms。
  static const Duration pageDuration = Duration(milliseconds: 280);

  /// sheet 上滑 300ms。
  static const Duration sheetDuration = Duration(milliseconds: 300);

  /// 按键按压 90ms。
  static const Duration pressDuration = Duration(milliseconds: 90);

  /// chip / 胶囊选中 160ms。
  static const Duration chipDuration = Duration(milliseconds: 160);

  /// 页面曲线。
  static const Curve pageCurve = Curves.easeOutCubic;

  /// 按压缩放曲线。
  static const Curve pressCurve = Curves.easeOut;

  /// chip 选中曲线。
  static const Curve chipCurve = Curves.easeOutCubic;

  /// 按键按下缩放比（§B2「按压缩放 0.96」）。
  static const double pressedScale = 0.96;

  // ==========================================================================
  // 尺寸（§A2 尺寸表 / §B4 无障碍硬要求）
  // ==========================================================================

  /// 最小触控目标 44dp（§B4）。
  static const double touchMin = 44;

  /// 关键操作（金额 / 保存）最小高度 48dp（§B4）。
  static const double actionMin = 48;

  /// 列表行高 56dp（§A2）。
  static const double rowHeight = 56;

  /// chip 高 32dp（§A2）。
  static const double chipHeight = 32;

  /// FAB 56dp（§A2）。
  static const double fabSize = 56;

  /// 底部导航高 56dp（§A2）。
  static const double navBarHeight = 56;

  /// 导航选中胶囊宽 56dp（§A2）。
  static const double navIndicatorWidth = 56;

  /// 导航选中胶囊高 32dp（§A2）。
  static const double navIndicatorHeight = 32;

  /// 顶栏内容高 64dp（§A2）。
  static const double appBarHeight = 64;

  /// 封面卡高 133dp（§03 首页规格 ①）。
  static const double coverHeight = 133;

  /// 预算进度条高 6dp（原版 2dp 极细线；连续圆角下提升到 6dp 以保证可见性）。
  static const double progressBarHeight = 6;

  /// 进度条「今天」刻度线宽。
  static const double progressMarkerWidth = 2;

  /// 进度条刻度线高（比条本身高 4dp，便于识别）。
  static const double progressMarkerHeight = progressBarHeight + s4;

  /// 分割线粗细 1dp。
  static const double dividerThickness = 1;

  /// 描边粗细 1dp。
  static const double borderWidth = 1;

  /// sheet 拖拽把手宽 32dp。
  static const double sheetHandleWidth = 32;

  /// sheet 拖拽把手高 4dp。
  static const double sheetHandleHeight = 4;

  /// sheet 最大高度 = 屏高 × 0.9（IME 避让红线，AGENTS §5）。
  static const double sheetMaxHeightRatio = 0.9;

  /// sheet 最小高度 = 屏高 × 0.5（选择器「半屏」起点）。
  static const double sheetMinHeightRatio = 0.5;

  /// sheet 顶栏高 56dp。
  static const double sheetHeaderHeight = 56;

  /// 数字键盘键高 56dp（§A2）。
  static const double keyHeight = 56;

  /// 数字键盘右侧保存列宽 68dp（§A2）。
  static const double keypadSaveWidth = 68;

  /// 分类圆标：小 24dp。
  static const double avatarSm = 24;

  /// 分类圆标：中 40dp（默认）。
  static const double avatarMd = 40;

  /// 分类圆标：大 48dp。
  static const double avatarLg = 48;

  /// 分类方标圆角 12dp（§B2「圆角 12dp 方标」）。
  static const double avatarRadius = 12;

  /// 圆标内图标占比（40dp 底 + 24dp 图标，§A3）。
  static const double avatarIconRatio = 0.6;

  /// 小图标 16dp。
  static const double iconSm = 16;

  /// 中图标 20dp。
  static const double iconMd = 20;

  /// 大图标 24dp。
  static const double iconLg = 24;

  /// 空态插画占位 72dp。
  static const double iconEmpty = 72;

  /// 标记（报销/退款）胶囊高 18dp。
  static const double markHeight = 18;

  /// 计算器键位图标 20dp（复用 [iconMd] 语义别名）。
  static const double keyIcon = iconMd;

  // ==========================================================================
  // 工具方法
  // ==========================================================================

  /// 当前上下文是否深色。
  static bool isDark(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark;

  /// 支出（负）色：优先取主题扩展 [AmountPalette]（WP-21c 收支配色/红涨绿跌），
  /// 主题未注册扩展时回退到按亮暗取档的常量。
  static Color expenseOf(BuildContext context) {
    final palette = Theme.of(context).extension<AmountPalette>();
    if (palette != null) return palette.expense;
    return isDark(context) ? expenseDark : expenseLight;
  }

  /// 收入（正）色：优先取主题扩展 [AmountPalette]，回退到按亮暗取档的常量。
  static Color incomeOf(BuildContext context) {
    final palette = Theme.of(context).extension<AmountPalette>();
    if (palette != null) return palette.income;
    return isDark(context) ? incomeDark : incomeLight;
  }

  /// 警示色：按当前主题亮暗取档。
  static Color warnOf(BuildContext context) =>
      isDark(context) ? warnDark : warnLight;

  /// 阴影档：浅色 elevation1；深色为空（深色靠 surface 提亮，禁投影，§B3）。
  static List<BoxShadow> shadowsFor(Brightness brightness) {
    if (brightness == Brightness.dark) return const <BoxShadow>[];
    return const <BoxShadow>[
      BoxShadow(color: shadowColor, blurRadius: 2, offset: Offset(0, 1)),
    ];
  }

  /// 分类圆标默认色（无分类色时按 id 轮转取色）。
  static Color categoryColor(int id) =>
      categoryPalette[id.abs() % categoryPalette.length];
}
