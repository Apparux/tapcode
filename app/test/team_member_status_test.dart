// 成員的上下文與額度圖示（pages/team/team_member_status.dart 的 TeamMemberStatusInline）改為點擊才顯示詳情，
// 避免滑鼠移開後詳情仍停留在畫面上：滑鼠移上去不打開；
// 點擊打開，再點一次、點外面、按 Esc 關閉。
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/pages/team/team_member_status.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'login_test.dart' show wrap;

final _member = TeamMember.fromJson({
  'sessionId': 's_be',
  'displayName': '后端开发',
  'role': 'member',
  'agent': 'claude',
  'status': 'running',
  'liveState': 'running',
  'cliStatus': {'model': 'claude-opus-4-6', 'contextTokens': 170000, 'contextWindow': 200000},
});

Future<Finder> _pump(WidgetTester tester) async {
  tester.view.physicalSize = const Size(900, 600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    wrap(
      UiScale(
        touch: false,
        child: Builder(
          builder: (context) => Align(
            alignment: Alignment.topLeft,
            child: Padding(
              padding: const EdgeInsets.all(40),
              child: TeamMemberStatusInline(member: _member),
            ),
          ),
        ),
      ),
      Brightness.light,
    ),
  );
  await tester.pumpAndSettle();
  return find.bySemanticsLabel(RegExp('^后端开发 状态'));
}

Finder get _detail => find.text('上下文已用 85%');

void main() {
  testWidgets('滑鼠移上去、停着、移开都不打开详情', (tester) async {
    final badge = await _pump(tester);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(tester.getCenter(badge));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    expect(_detail, findsNothing);
    await mouse.moveTo(const Offset(600, 500));
    await tester.pumpAndSettle();
    expect(_detail, findsNothing);
  });

  testWidgets('点击打开，再点一次关闭；滑鼠移开后仍开着，直到你关闭', (tester) async {
    final badge = await _pump(tester);
    // 詳情開著時圖示的語意被浮層蓋過，第二次點照記下的位置點。
    final at = tester.getCenter(badge);
    await tester.tap(badge);
    await tester.pumpAndSettle();
    expect(_detail, findsOneWidget);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: at);
    await mouse.moveTo(const Offset(880, 580));
    await tester.pumpAndSettle();
    expect(_detail, findsOneWidget);
    await tester.tapAt(at);
    await tester.pumpAndSettle();
    expect(_detail, findsNothing);
  });

  testWidgets('点外面与按 Esc 关闭', (tester) async {
    final badge = await _pump(tester);
    await tester.tap(badge);
    await tester.pumpAndSettle();
    expect(_detail, findsOneWidget);
    await tester.tapAt(const Offset(880, 580));
    await tester.pumpAndSettle();
    expect(_detail, findsNothing);
    await tester.tap(badge);
    await tester.pumpAndSettle();
    expect(_detail, findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(_detail, findsNothing);
    expect(tester.takeException(), isNull);
  });
}
