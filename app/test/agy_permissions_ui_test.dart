import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/cli/agy_pages.dart';
import 'package:tap_code/logic/agent_files.dart';
import 'package:tap_code/logic/cli_menu.dart' show MenuKind;
import 'package:tap_code/pages/session/approval.dart';
import 'package:tap_code/pages/session/chat_pane.dart';
import 'package:tap_code/state/config_doc.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

Future<void> _saveShot(WidgetTester tester, String name) async {
  final dir = Platform.environment['AGY_PERM_SHOT_DIR'];
  if (dir == null || dir.isEmpty) return;
  final boundary = tester.renderObject<RenderRepaintBoundary>(find.byType(RepaintBoundary).first);
  final image = await tester.runAsync(() => boundary.toImage(pixelRatio: 2));
  final bytes = await tester.runAsync(() => image!.toByteData(format: ui.ImageByteFormat.png));
  image!.dispose();
  await tester.runAsync(() async {
    await Directory(dir).create(recursive: true);
    await File('$dir/$name.png').writeAsBytes(bytes!.buffer.asUint8List());
  });
}

Widget _wrap(Widget child, {double width = 460, double? paneWidth, bool dark = false, bool touch = false}) =>
    Directionality(
      textDirection: TextDirection.ltr,
      child: Overlay(
        key: ValueKey('wrap-$dark-$width-$paneWidth-$touch'),
        initialEntries: [
          OverlayEntry(
            builder: (_) => Align(
              alignment: Alignment.topLeft,
              child: RepaintBoundary(
                child: UiScale(
                  touch: touch,
                  child: TapTheme(
                    colors: dark ? TapColors.dark : TapColors.light,
                    shadows: dark ? TapShadows.dark : TapShadows.light,
                    dark: dark,
                    child: Container(
                      color: (dark ? TapColors.dark : TapColors.light).bg,
                      padding: const EdgeInsets.all(16),
                      width: width,
                      child: SingleChildScrollView(
                        child: paneWidth != null ? ChatPane(width: paneWidth, child: child) : child,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );

void main() {
  testWidgets('AgyPermissionsPage 支援檢視、新增純命令前綴自動包裝與刪除權限規則', (tester) async {
    var content = jsonEncode({
      'agentMode': 'auto',
      'permissions': {
        'allow': ['command(git status)'],
        'deny': ['command(rm -rf)'],
      },
    });
    var etag = 'v1';
    final doc = ConfigDoc(
      DocSource(
        load: () async => AgentFileOpened(
          path: '~/.gemini/antigravity-cli/settings.json',
          content: content,
          etag: etag,
          exists: true,
          format: 'json',
        ),
        save: (next, expected) async {
          content = next;
          etag = 'v2';
          return etag;
        },
      ),
    );
    await doc.reload();

    await tester.pumpWidget(_wrap(AgyPermissionsPage(doc: doc, onEditFile: () {})));
    await tester.pumpAndSettle();

    expect(find.text('权限规则'), findsOneWidget);
    expect(find.text('command(git status)'), findsOneWidget);
    expect(find.text('command(rm -rf)'), findsOneWidget);

    await tester.enterText(find.bySemanticsLabel('权限规则'), 'cargo test');
    await tester.pump();
    await tester.tap(find.text('添加'));
    await tester.pumpAndSettle();

    expect(find.text('command(cargo test)'), findsOneWidget);
    final saved = jsonDecode(content) as Map<String, dynamic>;
    expect((saved['permissions'] as Map)['allow'], ['command(git status)', 'command(cargo test)']);
    await _saveShot(tester, 'agy_permissions_page');

    await tester.tap(find.bySemanticsLabel('删除允许规则 command(git status)'));
    await tester.pumpAndSettle();
    expect(find.text('command(git status)'), findsNothing);
    doc.dispose();
  });

  const sampleMenu = WaitingMenu(
    title: '允许运行这条命令？',
    detail: 'cargo test --lib cpa:: -- --nocapture',
    detailKind: 'command',
    kind: MenuKind.approval,
    items: [
      (number: 1, label: '允许运行', selected: true, checked: null, writeIn: false),
      (number: 2, label: '永久允许（cargo test --lib cpa:: -- --nocapture）', selected: false, checked: null, writeIn: false),
      (number: 3, label: '拒绝', selected: false, checked: null, writeIn: false),
    ],
  );

  testWidgets('Antigravity 審批卡片在 PC 寬度下呈現協調的授權範圍選擇器與對齊按鈕列', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    List<String>? savedRules;
    int? approvedNumber;

    await tester.pumpWidget(
      _wrap(
        WaitingCard(
          agent: 'agy',
          menu: sampleMenu,
          onTerminal: () {},
          onMenuPick: (_) {},
          onAllowPrefixRules: (rules, approveNumber) async {
            savedRules = rules;
            approvedNumber = approveNumber;
            return null;
          },
        ),
        width: 720,
        paneWidth: 960,
      ),
    );
    await tester.pumpAndSettle();

    // 預設選中「仅本次」，主按鈕為「允许运行」，長命令選項已收納為精簡膠囊。
    expect(find.text('授权范围'), findsOneWidget);
    expect(find.text('仅本次'), findsOneWidget);
    expect(find.text('cargo test'), findsOneWidget);
    expect(find.text('cargo'), findsOneWidget);
    expect(find.text('允许运行'), findsOneWidget);
    expect(find.text('拒绝'), findsOneWidget);
    await _saveShot(tester, 'agy_approval_pc_light');

    // 點選「cargo test」前綴膠囊 → 主按鈕變為「保存规则并运行」並顯示說明。
    await tester.tap(find.text('cargo test'));
    await tester.pumpAndSettle();
    expect(find.text('保存规则并运行'), findsOneWidget);
    expect(find.textContaining('command(cargo test)'), findsOneWidget);
    await _saveShot(tester, 'agy_approval_pc_prefix_light');

    // 點選「自定义前缀」切換輸入框並輸入 `cargo`，按主按鈕保存並送出單次允許。
    await tester.tap(find.text('自定义前缀'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText), 'cargo');
    await tester.pump();
    await tester.tap(find.text('保存规则并运行'));
    await tester.pumpAndSettle();

    expect(savedRules, ['command(cargo)']);
    expect(approvedNumber, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Antigravity 審批卡片在手機寬度（淺色／深色）下按鈕 50/50 對稱且無溢位', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    for (final dark in [false, true]) {
      await tester.pumpWidget(
        _wrap(
          WaitingCard(
            agent: 'agy',
            menu: sampleMenu,
            onTerminal: () {},
            onMenuPick: (_) {},
            onAllowPrefixRules: (_, _) async => null,
          ),
          width: 390,
          paneWidth: 390,
          dark: dark,
          touch: true,
        ),
      );
      await tester.pumpAndSettle();

      // 手機寬度下「允许运行」與「拒绝」同列等寬並排。
      final allow = tester.getRect(find.bySemanticsLabel('允许运行'));
      final deny = tester.getRect(find.bySemanticsLabel('拒绝'));
      expect(deny.center.dy, closeTo(allow.center.dy, 0.5));
      expect(deny.width, closeTo(allow.width, 1.0));
      expect(tester.takeException(), isNull);
      await _saveShot(tester, dark ? 'agy_approval_mobile_dark' : 'agy_approval_mobile_light');
    }
  });
}
