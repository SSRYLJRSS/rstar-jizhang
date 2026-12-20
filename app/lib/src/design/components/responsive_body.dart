// 宽屏版心（C04）：统一断点 680dp，列表/表单/设置/报表内容区居中限宽 640dp。
//
// 只包裹页面内容区；顶栏、Tab、FAB、底部导航与自绘键盘保持原有宽度，
// 不做双栏布局。窄屏（< 680dp）下原样返回 child，不改变现有布局。
library;

import 'package:material_ui/material_ui.dart';

/// 宽屏断点：视口宽度达到该值（>= 680dp）时启用居中版心。
const double kResponsiveBreakpoint = 680;

/// 内容区最大宽度（列表 / 表单 / 设置 / 报表）。
const double kResponsiveBodyMaxWidth = 640;

/// 宽屏内容版心：窄屏铺满；宽屏水平居中并限制最大宽度。
class ResponsiveBody extends StatelessWidget {
  /// 创建宽屏版心。
  const ResponsiveBody({
    super.key,
    required this.child,
    this.maxWidth = kResponsiveBodyMaxWidth,
  });

  /// 内容区子组件。
  final Widget child;

  /// 宽屏下内容区最大宽度（默认 640dp）。
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        if (constraints.maxWidth < kResponsiveBreakpoint) return child;
        final width = maxWidth > constraints.maxWidth
            ? constraints.maxWidth
            : maxWidth;
        return Align(
          alignment: Alignment.topCenter,
          child: SizedBox(
            width: width,
            height: constraints.hasBoundedHeight ? constraints.maxHeight : null,
            child: child,
          ),
        );
      },
    );
  }
}
