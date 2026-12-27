// 日期时间滚轮的纯计算：初值钳位、本地日历边界与高度预算。
//
// 不依赖平台通道/插件，记账页与自动记账悬浮窗共用；时间口径统一为本地日历
// 对应的 UTC 毫秒（由 DateTime 构造器在本地时区生成）。
library;

/// 归一后的五列日期时间值（年/月/日/时/分）。
class DateTimeWheelValue {
  /// 创建归一值。
  const DateTimeWheelValue({
    required this.year,
    required this.month,
    required this.day,
    required this.hour,
    required this.minute,
  });

  /// 年（[firstYear]..[lastYear]）。
  final int year;

  /// 月（1..12）。
  final int month;

  /// 日（1..当月天数）。
  final int day;

  /// 时（0..23，24 小时制）。
  final int hour;

  /// 分（0..59）。
  final int minute;

  /// 返回替换指定列的副本。
  DateTimeWheelValue copyWith({
    int? year,
    int? month,
    int? day,
    int? hour,
    int? minute,
  }) {
    return DateTimeWheelValue(
      year: year ?? this.year,
      month: month ?? this.month,
      day: day ?? this.day,
      hour: hour ?? this.hour,
      minute: minute ?? this.minute,
    );
  }

  @override
  bool operator ==(Object other) {
    return other is DateTimeWheelValue &&
        other.year == year &&
        other.month == month &&
        other.day == day &&
        other.hour == hour &&
        other.minute == minute;
  }

  @override
  int get hashCode => Object.hash(year, month, day, hour, minute);

  @override
  String toString() => 'DateTimeWheelValue($year-$month-$day $hour:$minute)';
}

/// 返回 [year] 年 [month] 月的天数；非法月份由本地日历构造器归一后取月末。
int daysInMonth(int year, int month) => DateTime(year, month + 1, 0).day;

/// 将 [day] 钳位到 [year] 年 [month] 月的合法范围（1..当月天数）。
int clampSelectedDay(int day, int year, int month) {
  final maxDay = daysInMonth(year, month);
  if (day < 1) return 1;
  if (day > maxDay) return maxDay;
  return day;
}

/// 把初值归一到合法显示值，绝不越界传给滚轮控制器。
///
/// `initialMs <= 0` 回退到 [now]（或当前时间），避免把 0/负值展示成 1970 或负数索引；
/// `initialMs > 0` 取本地日历时间，再按年→月→日→时→分逐列钳位。
/// 这里只算显示值，不写回任何调用方状态；只有确认才构造新毫秒。
DateTimeWheelValue clampInitialWheelValue({
  required int initialMs,
  int firstYear = 2000,
  int lastYear = 2100,
  DateTime? now,
}) {
  final DateTime source;
  if (initialMs <= 0) {
    source = now ?? DateTime.now();
  } else {
    source = DateTime.fromMillisecondsSinceEpoch(initialMs);
  }
  var year = source.year;
  if (year < firstYear) year = firstYear;
  if (year > lastYear) year = lastYear;
  var month = source.month;
  if (month < 1) month = 1;
  if (month > 12) month = 12;
  final day = clampSelectedDay(source.day, year, month);
  var hour = source.hour;
  if (hour < 0) hour = 0;
  if (hour > 23) hour = 23;
  var minute = source.minute;
  if (minute < 0) minute = 0;
  if (minute > 59) minute = 59;
  return DateTimeWheelValue(
    year: year,
    month: month,
    day: day,
    hour: hour,
    minute: minute,
  );
}

/// 由所选五列构造本地日历对应 UTC 毫秒。
///
/// 秒与毫秒固定为 0（确认新值归零到分钟）；DST 不存在的时刻交给本地日历构造器归一。
/// [localDateTime] 仅供测试注入固定时区的墙钟解析器；生产使用设备本地 [DateTime]。
int buildEpochMs({
  required int year,
  required int month,
  required int day,
  required int hour,
  required int minute,
  DateTime Function(int year, int month, int day, int hour, int minute)?
  localDateTime,
}) {
  final local = (localDateTime ?? DateTime.new)(year, month, day, hour, minute);
  return local.millisecondsSinceEpoch;
}

/// 黄金分割比（约 1.618）；常规竖屏留白用相邻斐波那契数近似这一节奏。
const double dateTimeWheelGoldenRatio = 1.618;

/// 组内留白：标题→日期列头、列头→滚轮。
const double dateTimeWheelTightGap = 8;

/// 过渡留白：时间滚轮→已选预览。
const double dateTimeWheelMediumGap = 13;

/// 跨区留白：日期组→时间组、预览/滚轮→按钮。
const double dateTimeWheelSectionGap = 21;

/// 日期时间滚轮的分区间距方案。
///
/// 常规竖屏按 [dateTimeWheelTightGap]→[dateTimeWheelMediumGap]→
/// [dateTimeWheelSectionGap] 的黄金分割阶梯安排留白，使日期组与时间组之间
/// 出现明显分组；矮屏/横屏可用高度不足以保留预览行时退回紧凑间距，优先保证
/// 两轮视口与按钮热区不被裁切。
class DateTimeWheelSpacing {
  const DateTimeWheelSpacing({
    required this.outerMargin,
    required this.titleGap,
    required this.headerHeight,
    required this.headerGap,
    required this.groupGap,
    required this.previewGap,
    required this.previewHeight,
    required this.actionsGap,
  });

  /// 常规竖屏：8 / 13 / 21 的黄金分割留白阶梯。
  static const DateTimeWheelSpacing regular = DateTimeWheelSpacing(
    outerMargin: dateTimeWheelTightGap,
    titleGap: dateTimeWheelTightGap,
    headerHeight: 20,
    headerGap: dateTimeWheelTightGap,
    groupGap: dateTimeWheelSectionGap,
    previewGap: dateTimeWheelMediumGap,
    previewHeight: 22,
    actionsGap: dateTimeWheelSectionGap,
  );

  /// 矮屏/横屏紧凑间距：缩短列头高度换取日期组与时间组之间的可见分组。
  static const DateTimeWheelSpacing compact = DateTimeWheelSpacing(
    outerMargin: 2,
    titleGap: 2,
    headerHeight: 16,
    headerGap: 4,
    groupGap: 8,
    previewGap: 2,
    previewHeight: 22,
    actionsGap: 2,
  );

  /// 上下外边距（各一份）。
  final double outerMargin;

  /// 标题栏与日期列头之间的间隙。
  final double titleGap;

  /// 列头高度。
  final double headerHeight;

  /// 列头与其下方滚轮之间的间隙。
  final double headerGap;

  /// 日期组与时间组之间的分组留白。
  final double groupGap;

  /// 时间滚轮与已选预览之间的间隙。
  final double previewGap;

  /// 已选预览行高度。
  final double previewHeight;

  /// 预览（或无预览时的末个滚轮）与按钮行之间的间隙。
  final double actionsGap;

  /// 无预览行时的固定垂直 chrome（含上下外边距）。
  double get chromeWithoutPreview =>
      outerMargin * 2 +
      DateTimeWheelLayout.titleHeight +
      titleGap +
      headerHeight * 2 +
      headerGap * 2 +
      groupGap +
      actionsGap +
      DateTimeWheelLayout.buttonHeight;

  /// 含预览行（间隙 + [previewHeight]）时的固定垂直 chrome。
  double get chromeWithPreview =>
      chromeWithoutPreview + previewGap + previewHeight;
}

/// 日期时间滚轮的固定高度预算与最终行数/行高。
///
/// 最终 sheet 外层总高 = `topInset + bottomInset + chrome + 2 × rows × itemExtent`，
/// 其中 `chrome` 是除两轮视口外的固定绘制高度（含预览行时为
/// [DateTimeWheelSpacing.chromeWithPreview]）。
/// `availableViewport` 只用来选行数与行高，剩余空间不拉伸、不转换成空白。
class DateTimeWheelLayout {
  const DateTimeWheelLayout({
    required this.screenWidth,
    required this.screenHeight,
    required this.topInset,
    required this.bottomInset,
    required this.leftInset,
    required this.rightInset,
    required this.maxSheetHeight,
    required this.contentWidth,
    required this.chrome,
    required this.targetRows,
    required this.rows,
    required this.itemExtent,
    required this.showPreview,
    required this.fits,
    required this.spacing,
  });

  /// 标题栏高度（含 48dp 关闭热区）。
  static const double titleHeight = 48;

  /// 底部按钮行高度（48dp 热区）。
  static const double buttonHeight = 48;

  /// 每层滚轮最小行高。
  static const double minItemExtent = 44;

  /// 每层滚轮最大行高（不随 2.0x 放大）。
  static const double maxItemExtent = 48;

  /// 安全区外固定的左右内边距（各一份）。
  static const double horizontalPadding = 16;

  /// 屏幕宽（物理表面全宽，不设 640dp 上限）。
  final double screenWidth;

  /// 屏幕高。
  final double screenHeight;

  /// 生效的 top 安全区（外层快照与 fallback 逐边 max）。
  final double topInset;

  /// 生效的 bottom 安全区。
  final double bottomInset;

  /// 生效的 left 安全区（只内缩内容，不截断物理表面）。
  final double leftInset;

  /// 生效的 right 安全区。
  final double rightInset;

  /// 允许的最大 sheet 高 = `floor(0.90 × screenH)`（IME 打开时取更小者）。
  final double maxSheetHeight;

  /// 内容可用宽 = `screenW - leftInset - rightInset - 32dp`。
  final double contentWidth;

  /// 固定垂直 chrome（[DateTimeWheelSpacing.chromeWithoutPreview] 或
  /// [DateTimeWheelSpacing.chromeWithPreview]）。
  final double chrome;

  /// 预算规则给出的目标行数：矮屏 1、竖屏高屏 4、其余 3。
  final int targetRows;

  /// 最终每层滚轮显示行数（按 44dp 下限收缩）。
  final int rows;

  /// 最终行高（44–48dp）。
  final double itemExtent;

  /// 是否有空间保留预览行。
  final bool showPreview;

  /// 预算是否满足 44dp 最小行高；极端不足时仍给出不溢出的退化行高。
  final bool fits;

  /// 本次布局采用的间距方案。
  final DateTimeWheelSpacing spacing;

  /// 每层滚轮最终视口高度 `rows × itemExtent`。
  double get viewportHeight => rows * itemExtent;

  /// 外层 sheet 总高（含 top/bottom 安全区与两层视口），不含 IME 外移。
  double get contentHeight =>
      topInset + bottomInset + chrome + 2 * viewportHeight;

  /// 按预算表计算布局。
  static DateTimeWheelLayout compute({
    required double screenWidth,
    required double screenHeight,
    required double topInset,
    required double bottomInset,
    required double leftInset,
    required double rightInset,
    double imeBottom = 0,
  }) {
    final double maxByRatio = (screenHeight * 9 / 10).floorToDouble();
    final double maxByIme = screenHeight - (imeBottom > 0 ? imeBottom : 0);
    final double maxSheetHeight = maxByIme < maxByRatio ? maxByIme : maxByRatio;
    final bool isLandscape = screenWidth > screenHeight;
    final int targetRows = maxSheetHeight < 440
        ? 1
        : ((!isLandscape && screenHeight >= 680) ? 4 : 3);

    // 预览行只在有高度余量时保留；紧凑间距与无预览同档，避免矮屏/横屏被留白挤掉滚轮。
    final spacing = maxSheetHeight < 440
        ? DateTimeWheelSpacing.compact
        : DateTimeWheelSpacing.regular;
    var showPreview = maxSheetHeight >= 440;
    var chrome = showPreview
        ? spacing.chromeWithPreview
        : spacing.chromeWithoutPreview;
    var availableBudget = maxSheetHeight - topInset - bottomInset - chrome;
    var availableViewport = (availableBudget / 2).floorToDouble();
    if (showPreview && availableViewport < minItemExtent) {
      showPreview = false;
      chrome = spacing.chromeWithoutPreview;
      availableBudget = maxSheetHeight - topInset - bottomInset - chrome;
      availableViewport = (availableBudget / 2).floorToDouble();
    }

    int rows;
    double itemExtent;
    var fits = true;
    if (availableViewport < minItemExtent) {
      // 极端矮可用区：不再保留预览行，退化到 1 行且按可用高度收口，避免溢出。
      fits = false;
      rows = 1;
      final double fallback = availableViewport < 1 ? 1 : availableViewport;
      itemExtent = fallback > maxItemExtent ? maxItemExtent : fallback;
    } else {
      final int maxRows = (availableViewport / minItemExtent).floor();
      rows = targetRows < maxRows ? targetRows : maxRows;
      if (rows < 1) rows = 1;
      final double perRow = (availableViewport / rows).floorToDouble();
      itemExtent = perRow < minItemExtent
          ? minItemExtent
          : (perRow > maxItemExtent ? maxItemExtent : perRow);
    }

    final double contentWidth =
        screenWidth - leftInset - rightInset - horizontalPadding * 2;
    return DateTimeWheelLayout(
      screenWidth: screenWidth,
      screenHeight: screenHeight,
      topInset: topInset,
      bottomInset: bottomInset,
      leftInset: leftInset,
      rightInset: rightInset,
      maxSheetHeight: maxSheetHeight,
      contentWidth: contentWidth,
      chrome: chrome,
      targetRows: targetRows,
      rows: rows,
      itemExtent: itemExtent,
      showPreview: showPreview,
      fits: fits,
      spacing: spacing,
    );
  }
}
