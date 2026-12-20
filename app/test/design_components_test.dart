// UI-01 组件回归：v5.2 卡片与分类圆标的外观合同。
//
// 依据 docs/ui-migration-v5/01-target-design.md §2.1 / §3.1 / §3.2：
// - 卡片：表面色 + 1px 发丝线 + 浅色极淡阴影 / 深色无阴影 + 16dp 圆角；
// - 圆标：正圆、无渐变、同分类色 16%（浅）/ 10%（深）单色浅底、图标用分类色；
// - 稳定色板按分类 id 取色，不随排序位置变化。

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/components/app_card.dart';
import 'package:rstar_flutter/src/design/components/cover_card.dart';
import 'package:rstar_flutter/src/design/components/grouped_list_tile.dart';
import 'package:rstar_flutter/src/design/components/category_avatar.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/design/tokens.dart';

Widget _host(Widget child, {required bool dark}) {
  return MaterialApp(
    theme: dark ? buildDarkTheme() : buildLightTheme(),
    home: Scaffold(body: Center(child: child)),
  );
}

void main() {
  group('AppCard · v5.2 卡片外观', () {
    ShapeDecoration decorationOf(WidgetTester tester) {
      final box = tester.widget<DecoratedBox>(
        find
            .descendant(
              of: find.byType(AppCard),
              matching: find.byType(DecoratedBox),
            )
            .first,
      );
      return box.decoration as ShapeDecoration;
    }

    testWidgets('浅色：白色表面 + 黑 7% 发丝线 + 极淡阴影 + 16dp 圆角', (tester) async {
      await tester.pumpWidget(
        _host(const AppCard(child: Text('内容')), dark: false),
      );
      final scheme = buildLightTheme().colorScheme;
      final decoration = decorationOf(tester);
      expect(decoration.color, Tokens.surfaceLight);
      expect(decoration.color, scheme.surface);
      final shape = decoration.shape as RoundedSuperellipseBorder;
      expect(shape.borderRadius, Tokens.br16);
      expect(shape.side.color, Tokens.hairlineLight);
      expect(shape.side.width, Tokens.borderWidth);
      expect(decoration.shadows, isNotNull);
      expect(decoration.shadows, isNotEmpty);
    });

    testWidgets('深色：深色表面 + 白 9% 发丝线 + 无阴影', (tester) async {
      await tester.pumpWidget(
        _host(const AppCard(child: Text('内容')), dark: true),
      );
      final decoration = decorationOf(tester);
      expect(decoration.color, Tokens.surfaceDark);
      final shape = decoration.shape as RoundedSuperellipseBorder;
      expect(shape.side.color, Tokens.hairlineDark);
      expect(decoration.shadows, isEmpty);
    });

    testWidgets('三档变体视觉一致（不再分叉底色）', (tester) async {
      for (final variant in AppCardVariant.values) {
        await tester.pumpWidget(
          _host(AppCard(variant: variant, child: const Text('x')), dark: false),
        );
        expect(decorationOf(tester).color, Tokens.surfaceLight);
      }
    });
  });

  group('CategoryAvatar · v5.2 圆标', () {
    BoxDecoration decorationOf(WidgetTester tester) {
      final container = tester.widget<Container>(
        find
            .descendant(
              of: find.byType(CategoryAvatar),
              matching: find.byType(Container),
            )
            .first,
      );
      return container.decoration! as BoxDecoration;
    }

    testWidgets('默认正圆、无渐变、浅色 16% 浅底', (tester) async {
      const color = Color(0xFFE9839B);
      await tester.pumpWidget(
        _host(
          const CategoryAvatar(icon: Icons.restaurant, color: color),
          dark: false,
        ),
      );
      final decoration = decorationOf(tester);
      expect(decoration.shape, BoxShape.circle);
      expect(decoration.gradient, isNull);
      expect(decoration.boxShadow, isNull);
      expect(decoration.color!.a, closeTo(Tokens.alphaMedium, 0.001));
      expect(decoration.color!.r, closeTo(color.r, 0.001));

      final icon = tester.widget<Icon>(find.byType(Icon));
      expect(icon.color, color);
    });

    testWidgets('深色 10% 浅底', (tester) async {
      const color = Color(0xFF7EA6E0);
      await tester.pumpWidget(
        _host(
          const CategoryAvatar(icon: Icons.directions_bus, color: color),
          dark: true,
        ),
      );
      final decoration = decorationOf(tester);
      expect(decoration.color!.a, closeTo(Tokens.alphaSoft, 0.001));
    });

    testWidgets('尺寸与图标比例（40dp 底 / 24dp 图标）', (tester) async {
      await tester.pumpWidget(
        _host(
          const CategoryAvatar(
            icon: Icons.local_cafe,
            color: Color(0xFF7FC8A9),
          ),
          dark: false,
        ),
      );
      final container = tester.widget<Container>(
        find
            .descendant(
              of: find.byType(CategoryAvatar),
              matching: find.byType(Container),
            )
            .first,
      );
      expect(
        container.constraints?.maxWidth ?? Tokens.avatarMd,
        Tokens.avatarMd,
      );
      final icon = tester.widget<Icon>(find.byType(Icon));
      expect(
        icon.size,
        closeTo(Tokens.avatarMd * Tokens.avatarIconRatio, 0.01),
      );
    });
  });

  group('Tokens · v5.2 令牌', () {
    test('分类色板顺序稳定（8 色，按 id 取模）', () {
      expect(Tokens.categoryPalette.length, 8);
      expect(Tokens.categoryColor(0), Tokens.categoryPalette[0]);
      expect(Tokens.categoryColor(8), Tokens.categoryPalette[0]);
      expect(Tokens.categoryColor(-1), Tokens.categoryPalette[1]);
      expect(Tokens.categoryColor(3), Tokens.categoryPalette[3]);
    });

    test('新交互目标下限 48dp，旧目标 44dp 保留', () {
      expect(Tokens.touchTarget, 48);
      expect(Tokens.touchMin, 44);
    });

    test('卡片标题 17sp 已登记', () {
      expect(Tokens.fontCardTitle, 17);
    });

    test('深色主题无阴影，浅色有阴影', () {
      expect(Tokens.shadowsFor(Brightness.dark), isEmpty);
      expect(Tokens.shadowsFor(Brightness.light), isNotEmpty);
    });
  });

  group('CoverCard / GroupedListTile · WP-13 回归', () {
    testWidgets('封面卡最小高度 133dp，内容变高时撑开而不裁剪', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildLightTheme(),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 320,
                child: CoverCard(
                  balanceCents: 123456,
                  incomeCents: 500000,
                  expenseCents: 376544,
                  balanceLabel: '结余',
                  incomeLabel: '收入',
                  expenseLabel: '支出',
                ),
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(
        tester.getSize(find.byType(CoverCard)).height,
        greaterThanOrEqualTo(Tokens.coverHeight),
      );
    });

    testWidgets('封面卡在小屏大字号与长文案下撑高超过最小高度且无溢出', (tester) async {
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 640),
            textScaler: TextScaler.linear(2.0),
          ),
          child: MaterialApp(
            theme: buildLightTheme(),
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  width: 320,
                  child: CoverCard(
                    balanceCents: 123456789,
                    incomeCents: 500000,
                    expenseCents: 376544,
                    balanceLabel: '本月结余与累计结余说明文字',
                    incomeLabel: '本月收入',
                    expenseLabel: '本月支出',
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(
        tester.getSize(find.byType(CoverCard)).height,
        greaterThan(Tokens.coverHeight),
      );
    });

    testWidgets('GroupedListTile 默认图标色取 onSurfaceVariant', (tester) async {
      await tester.pumpWidget(
        _host(
          const GroupedListTile(
            icon: Icons.label_outline,
            title: '分类',
            subtitle: '中性说明',
          ),
          dark: false,
        ),
      );
      final icon = tester.widget<Icon>(find.byIcon(Icons.label_outline));
      expect(icon.color, buildLightTheme().colorScheme.onSurfaceVariant);
    });
  });
}
