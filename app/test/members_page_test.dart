// 成员管理页（仅服务借贷对方，ADR-0081 / A15）：移除默认勾选框、编辑保留原 isDefault、任意可删、空态与提示。

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rstar_flutter/src/design/theme.dart';
import 'package:rstar_flutter/src/pages/members_page.dart';
import 'package:rstar_flutter/src/photo_store.dart';
import 'package:rstar_flutter/src/rust/api.dart';

const MemberDto _self = MemberDto(
  id: 1,
  bookId: 1,
  name: '自己',
  isDefault: true,
  avatarPath: '',
  deleted: false,
);

const MemberDto _family = MemberDto(
  id: 2,
  bookId: 1,
  name: '家人',
  isDefault: false,
  avatarPath: '',
  deleted: false,
);

class _MemberHarness {
  List<MemberDto> members = <MemberDto>[_self, _family];
  final List<(int, String, bool)> updates = <(int, String, bool)>[];
  final List<(String, bool)> inserts = <(String, bool)>[];
  final List<int> deletes = <int>[];
  final List<(int, String)> avatars = <(int, String)>[];
  int pickAvatarCalls = 0;

  Widget build({double textScale = 1.0, Key? key}) => MaterialApp(
    key: key,
    locale: const Locale('zh'),
    supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    theme: buildLightTheme(),
    builder: (BuildContext context, Widget? child) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(textScaler: TextScaler.linear(textScale)),
      child: child!,
    ),
    home: MembersPage(
      bookId: 1,
      loadMembers: (int bookId) async => members,
      insertMember:
          ({
            required int bookId,
            required String name,
            required bool isDefault,
          }) async {
            inserts.add((name, isDefault));
            if (isDefault) {
              members = <MemberDto>[
                for (final m in members)
                  MemberDto(
                    id: m.id,
                    bookId: m.bookId,
                    name: m.name,
                    isDefault: false,
                    avatarPath: m.avatarPath,
                    deleted: m.deleted,
                  ),
              ];
            }
            final id = 10 + members.length;
            members = <MemberDto>[
              ...members,
              MemberDto(
                id: id,
                bookId: bookId,
                name: name,
                isDefault: isDefault,
                avatarPath: '',
                deleted: false,
              ),
            ];
            return id;
          },
      updateMember:
          ({
            required int id,
            required String name,
            required bool isDefault,
          }) async {
            updates.add((id, name, isDefault));
            members = <MemberDto>[
              for (final m in members)
                MemberDto(
                  id: m.id,
                  bookId: m.bookId,
                  name: m.id == id ? name : m.name,
                  isDefault: m.id == id
                      ? isDefault
                      : (isDefault ? false : m.isDefault),
                  avatarPath: m.avatarPath,
                  deleted: m.deleted,
                ),
            ];
          },
      deleteMember: (int id) async {
        deletes.add(id);
        members = <MemberDto>[
          for (final m in members)
            if (m.id != id) m,
        ];
      },
      setAvatar: (int id, String path) async {
        avatars.add((id, path));
      },
      pickAvatar: (int bookId) async {
        pickAvatarCalls += 1;
        return null;
      },
    ),
  );
}

Future<void> _pump(WidgetTester tester, _MemberHarness harness) async {
  await tester.binding.setSurfaceSize(const Size(393, 852));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(harness.build());
  await tester.pumpAndSettle();
}

Future<void> _saveAvatarShot(
  WidgetTester tester,
  GlobalKey key,
  String name,
) async {
  final object = key.currentContext?.findRenderObject();
  if (object is! RenderRepaintBoundary) {
    throw StateError('screenshot boundary missing: $name');
  }
  final dir = Directory('${Directory.current.path}/../build-cache/shots');
  final file = File('${dir.path}/$name');
  await tester.runAsync(() async {
    final image = await object.toImage(pixelRatio: 1.0);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    if (data == null) throw StateError('screenshot encoding failed: $name');
    dir.createSync(recursive: true);
    file.writeAsBytesSync(data.buffer.asUint8List());
  });
  expect(file.existsSync(), isTrue);
  expect(file.lengthSync(), greaterThan(0));
}

void main() {
  testWidgets('成员页显示借贷对方说明、默认标记与列表', (tester) async {
    final harness = _MemberHarness();
    await _pump(tester, harness);

    expect(find.text('成员管理'), findsOneWidget);
    expect(find.text('成员仅用于借贷对方'), findsOneWidget);
    expect(find.text('自己'), findsOneWidget);
    expect(find.text('默认成员'), findsOneWidget);
    expect(find.text('家人'), findsOneWidget);
  });

  testWidgets('编辑默认成员：标题 editMember，移除默认勾选框并保留原 isDefault（A15）', (
    tester,
  ) async {
    final harness = _MemberHarness();
    await _pump(tester, harness);

    await tester.tap(find.byIcon(Icons.edit_outlined).first);
    await tester.pumpAndSettle();
    expect(find.text('编辑成员'), findsOneWidget);
    expect(find.byType(CheckboxListTile), findsNothing);

    await tester.enterText(find.byType(TextField), '本人');
    await tester.tap(find.widgetWithText(TextButton, '保存'));
    await tester.pumpAndSettle();

    expect(harness.updates, <(int, String, bool)>[(1, '本人', true)]);
    expect(find.text('默认成员'), findsOneWidget);
    expect(find.text('自己'), findsNothing);
  });

  testWidgets('新建成员：标题 addMember，无默认勾选框且默认提交 isDefault=false（A15）', (
    tester,
  ) async {
    final harness = _MemberHarness();
    await _pump(tester, harness);

    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();
    expect(find.text('新建成员'), findsOneWidget);
    expect(find.byType(CheckboxListTile), findsNothing);
    await tester.enterText(find.byType(TextField), '朋友');
    await tester.tap(find.widgetWithText(TextButton, '保存'));
    await tester.pumpAndSettle();

    expect(harness.inserts, <(String, bool)>[('朋友', false)]);
    expect(find.text('朋友'), findsOneWidget);
  });

  testWidgets('任意成员（含默认）可删软删', (tester) async {
    final harness = _MemberHarness();
    await _pump(tester, harness);

    await tester.tap(find.byIcon(Icons.delete_outline).first);
    await tester.pumpAndSettle();
    expect(find.text('删除 自己'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, '删除'));
    await tester.pumpAndSettle();

    expect(harness.deletes, <int>[1]);
    expect(find.text('自己'), findsNothing);
    expect(find.text('家人'), findsOneWidget);
  });

  testWidgets('空态显示 membersEmpty；头像入口可打开', (tester) async {
    final harness = _MemberHarness()..members = <MemberDto>[];
    await _pump(tester, harness);
    expect(find.text('暂无成员；新建后可在借贷时选择为对方'), findsOneWidget);

    final withMembers = _MemberHarness();
    await tester.pumpWidget(
      withMembers.build(key: const ValueKey<String>('with-members')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.person).first);
    await tester.pumpAndSettle();
    expect(find.text('更换头像'), findsOneWidget);
    await tester.tap(find.text('更换头像'));
    await tester.pumpAndSettle();
    expect(withMembers.pickAvatarCalls, 1);
  });

  testWidgets('320dp 1.5x 成员页不溢出并输出合成截图', (tester) async {
    final harness = _MemberHarness();
    await tester.binding.setSurfaceSize(const Size(320, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final shotKey = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(key: shotKey, child: harness.build(textScale: 1.5)),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await _saveAvatarShot(tester, shotKey, 'SCOPE59_members_320_1_5x.png');
  });

  testWidgets('成员头像按 DPR 约束解码尺寸', (tester) async {
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.resetDevicePixelRatio);
    debugSetPhotoPathCacheForTest('/synthetic/gen-1', generationName: 'gen-1');
    addTearDown(resetPhotoPathCacheForTest);
    final harness = _MemberHarness()
      ..members = const <MemberDto>[
        MemberDto(
          id: 2,
          bookId: 1,
          name: '家人',
          isDefault: false,
          avatarPath: 'book_1/avatar.jpg',
          deleted: false,
        ),
      ];
    await _pump(tester, harness);

    final avatar = tester
        .widgetList<CircleAvatar>(find.byType(CircleAvatar))
        .firstWhere((widget) => widget.backgroundImage != null);
    final resized = avatar.backgroundImage! as ResizeImage;
    expect(resized.width, 40 * 3);
    expect(resized.height, 40 * 3);
  });
}
