// 會話畫面接上右側欄（session_screen.dart）：手機上頂欄的「打开右侧栏」推入那一頁、「关闭」收起，從螢幕右緣往左拉也拉得出來，
// 拉得不夠就收回，斜著拉時底下的上下拖動退出；電腦上頂欄那一顆展開、收起右邊那一欄（記在偏好裡）。會話串流連不上（測試裡
// 沒有後端）。
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/inspector.dart';
import 'package:tap_code/pages/session/inspector.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'composer_test.dart' show phone;
import 'flutter_test_config.dart';
import 'reconnect_test.dart' show FakeApi;

class _Space extends ServerSpace {
  _Space(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final FakeApi fake;

  @override
  Api get api => fake;
}

/// 一移動就接手的上下拖動：沒有別的手勢先勝出時，第一次移動就開始跟著手指。
class _QuickVertical extends VerticalDragGestureRecognizer {
  @override
  bool hasSufficientGlobalDistanceToAccept(PointerDeviceKind pointerDeviceKind, double? deviceTouchSlop) => true;
}

final session = Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'title': '跑一下测试',
  'agent': 'claude',
  'createdAt': 1,
  'status': 'running',
  'cli': {'state': 'idle', 'since': 1},
});

/// [rebuild]：每次變了就用新的元件重畫會話畫面（工作區 setState 時的 didUpdateWidget；換 MaterialApp 的 home 不會重畫
/// 已經打開的那一頁）。
/// [around]：包在會話畫面外面（看手勢競技場裡別的手勢有沒有退出）。
Widget screen(Prefs prefs, {bool desktop = false, ValueListenable<int>? rebuild, Widget Function(Widget)? around}) =>
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans),
      builder: (context, child) => UiScale(
        touch: !desktop,
        child: TapThemeScope(brightness: Brightness.light, child: child!),
      ),
      home: ValueListenableBuilder<int>(
        valueListenable: rebuild ?? ValueNotifier(0),
        builder: (context, _, _) => (around ?? (child) => child)(
          SessionScreen(
            session: session,
            space: _Space(FakeApi()),
            now: 10,
            waiting: 0,
            visible: false,
            prefs: prefs,
            onMenu: desktop ? null : () {},
            onMissing: (_) {},
          ),
        ),
      ),
    );

/// 等推入、彈回的動畫走完：頂欄的連線點照會話串流（這裡沒有真的連上），一直一閃一閃，pumpAndSettle 等不到靜止。
Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 40; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<void> finish(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  // 會話串流連線的逾時（10 秒）走完。
  await tester.pump(const Duration(seconds: 11));
}

void main() {
  testWidgets('右側欄收起跟隨手指，取消後回彈且解除導覽手勢', (tester) async {
    await phone(tester);
    await tester.pumpWidget(screen(Prefs.memory()));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.bySemanticsLabel('打开右侧栏（详情、改动、文件、Git、终端）'));
    await settle(tester);
    final origin = tester.getTopLeft(find.byType(Inspector)).dx;
    final navigator = tester.state<NavigatorState>(find.byType(Navigator).first);
    final gesture = await tester.startGesture(const Offset(25, 400));
    await gesture.moveBy(const Offset(100, 0), timeStamp: const Duration(milliseconds: 120));
    await tester.pump();
    expect(tester.getTopLeft(find.byType(Inspector)).dx - origin, closeTo(100, 0.5));
    expect(navigator.userGestureInProgress, isTrue);
    await gesture.cancel();
    await settle(tester);
    expect(tester.getTopLeft(find.byType(Inspector)).dx, closeTo(origin, 0.1));
    expect(navigator.userGestureInProgress, isFalse);
    await finish(tester);
  });

  setUp(clearInspectorViews);

  testWidgets('手機：頂欄的「打开右侧栏」推入那一頁，「关闭」收起', (tester) async {
    await phone(tester);
    await tester.pumpWidget(screen(Prefs.memory()));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(Inspector), findsNothing);
    await tester.tap(find.bySemanticsLabel('打开右侧栏（详情、改动、文件、Git、终端）'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(Inspector), findsOneWidget);
    // 第一次是详情。
    expect(inspectorViewOf('s1').value.tab, InspectorTab.details);
    await tester.tap(find.bySemanticsLabel('关闭'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(Inspector), findsNothing);
    await finish(tester);
  });

  testWidgets('手機：App 到背景再回來，右側欄還在；在前景換到別的會話（看不見了）才收起', (tester) async {
    // 避免切到外部瀏覽器（如 Safari）後返回時右側欄被收掉（進背景時 visible 也會變成 false）。
    await phone(tester);
    final prefs = Prefs.memory();
    final rebuild = ValueNotifier(0);
    addTearDown(rebuild.dispose);
    await tester.pumpWidget(screen(prefs, rebuild: rebuild));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.bySemanticsLabel('打开右侧栏（详情、改动、文件、Git、终端）'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(Inspector), findsOneWidget);
    // 離開 App 的第一步是 inactive（還在出畫面）：工作區這時照前景重畫一次，會話畫面 visible 是 false。到了 hidden、paused
    // 就不再出畫面，重畫要等回來才做，所以只模擬到 inactive。
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    rebuild.value++;
    // 收起的過場要走完才看得出來：多推幾格。
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(Inspector), findsOneWidget);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(Inspector), findsOneWidget);
    // 在前景、這個會話看不見了（換到別的會話）：收起。
    rebuild.value++;
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(Inspector), findsNothing);
    await finish(tester);
  });

  testWidgets('手機：從螢幕右緣往左拉出右側欄；拉得不夠就收回', (tester) async {
    await phone(tester);
    await tester.pumpWidget(screen(Prefs.memory()));
    await tester.pump(const Duration(milliseconds: 300));
    // 拉了一點點（不到三分之一、慢慢放開）：收回。手勢的時刻照實給（速度照它算）。
    final short = await tester.createGesture();
    await short.down(const Offset(398, 400), timeStamp: Duration.zero);
    for (var step = 1; step <= 6; step++) {
      await short.moveBy(const Offset(-10, 0), timeStamp: Duration(milliseconds: 100 * step));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(Inspector), findsOneWidget);
    await short.up(timeStamp: const Duration(milliseconds: 700));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(Inspector), findsNothing);
    // 拉過三分之一：打開。
    final long = await tester.createGesture();
    await long.down(const Offset(398, 400), timeStamp: const Duration(seconds: 2));
    for (var step = 1; step <= 10; step++) {
      await long.moveBy(const Offset(-20, 0), timeStamp: Duration(milliseconds: 2000 + 50 * step));
      await tester.pump(const Duration(milliseconds: 50));
    }
    await long.up(timeStamp: const Duration(milliseconds: 2600));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(Inspector), findsOneWidget);
    expect(tester.getTopLeft(find.byType(Inspector)).dx, lessThan(2));
    await finish(tester);
  });

  testWidgets('手機：從右緣斜著往左拉，底下的上下拖動退出；先上下拖動的不拉出右側欄', (tester) async {
    await phone(tester);
    var vertical = 0;
    await tester.pumpWidget(
      screen(
        Prefs.memory(),
        // 對話、終端的上下捲動：同一根手指在手勢競技場裡的上下拖動（一移動就接手，比捲動區還快）。
        around: (child) => RawGestureDetector(
          gestures: {
            _QuickVertical: GestureRecognizerFactoryWithHandlers<_QuickVertical>(
              _QuickVertical.new,
              (recognizer) => recognizer.onUpdate = (_) => vertical++,
            ),
          },
          child: child,
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    final gesture = await tester.createGesture();
    await gesture.down(const Offset(398, 400), timeStamp: Duration.zero);
    // 先往左移出 10（判定為拉出），再斜著往左下拖。
    const moves = [Offset(-14, 3), Offset(-30, 40), Offset(-30, 80), Offset(-30, 80)];
    for (final (index, move) in moves.indexed) {
      await gesture.moveBy(move, timeStamp: Duration(milliseconds: 50 * (index + 1)));
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.byType(Inspector), findsOneWidget);
    expect(vertical, 0);
    await gesture.up(timeStamp: const Duration(milliseconds: 600));
    await tester.pump();
    await settle(tester);
    expect(vertical, 0);
    expect(find.byType(Inspector), findsNothing);

    // 先上下拖：上下拖動照常，之後往左也不拉出。
    final upward = await tester.createGesture();
    await upward.down(const Offset(398, 500), timeStamp: const Duration(seconds: 2));
    const later = [Offset(-1, -14), Offset(-2, -30), Offset(-120, -10), Offset(-80, 0)];
    for (final (index, move) in later.indexed) {
      await upward.moveBy(move, timeStamp: Duration(milliseconds: 2000 + 50 * (index + 1)));
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(vertical, greaterThan(0));
    expect(find.byType(Inspector), findsNothing);
    await upward.up(timeStamp: const Duration(milliseconds: 2300));
    await tester.pump();
    await settle(tester);
    expect(find.byType(Inspector), findsNothing);
    await finish(tester);
  });

  testWidgets('右側拉出一小段後快速放手，依最近速度接續而非全程平均速度', (tester) async {
    await phone(tester);
    await tester.pumpWidget(screen(Prefs.memory()));
    await tester.pump(const Duration(milliseconds: 300));
    final gesture = await tester.createGesture();
    await gesture.down(const Offset(398, 400), timeStamp: Duration.zero);
    await gesture.moveTo(const Offset(397, 400), timeStamp: const Duration(milliseconds: 600));
    for (var i = 1; i <= 5; i++) {
      await gesture.moveTo(Offset(397 - 15.0 * i, 400), timeStamp: Duration(milliseconds: 600 + i * 10));
      await tester.pump(const Duration(milliseconds: 10));
    }
    final before = tester.getTopLeft(find.byType(Inspector)).dx;
    await gesture.up(timeStamp: const Duration(milliseconds: 660));
    await tester.pump();
    final after = tester.getTopLeft(find.byType(Inspector).last).dx;
    expect(after, closeTo(before, 1), reason: '放手切換預覽與頁面時不跳位置');
    await tester.pump(const Duration(milliseconds: 16));
    expect(tester.getTopLeft(find.byType(Inspector).last).dx, lessThan(after));
    await settle(tester);
    expect(tester.getTopLeft(find.byType(Inspector)).dx, closeTo(1, 0.1));
    await finish(tester);
  });

  testWidgets('右側欄拉過門檻後反向甩回，維持未開啟', (tester) async {
    await phone(tester);
    await tester.pumpWidget(screen(Prefs.memory()));
    await tester.pump(const Duration(milliseconds: 300));
    final gesture = await tester.createGesture();
    await gesture.down(const Offset(398, 400), timeStamp: Duration.zero);
    for (var i = 1; i <= 8; i++) {
      await gesture.moveTo(Offset(398 - 32.0 * i, 400), timeStamp: Duration(milliseconds: i * 50));
      await tester.pump(const Duration(milliseconds: 50));
    }
    for (var i = 1; i <= 4; i++) {
      await gesture.moveTo(Offset(142 + 20.0 * i, 400), timeStamp: Duration(milliseconds: 400 + i * 10));
      await tester.pump(const Duration(milliseconds: 10));
    }
    await gesture.up(timeStamp: const Duration(milliseconds: 450));
    await settle(tester);
    expect(find.byType(Inspector), findsNothing);
    await finish(tester);
  });

  testWidgets('電腦：頂欄那一顆展開、收起右邊那一欄，記在偏好裡', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final prefs = Prefs.memory();
    await tester.pumpWidget(screen(prefs, desktop: true));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(InspectorPanel), findsNothing);
    await tester.tap(find.bySemanticsLabel('展开右侧栏（详情、改动、文件、Git、终端）'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(prefs.inspector, isTrue);
    expect(find.byType(InspectorPanel), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('收起右侧栏'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(prefs.inspector, isFalse);
    // 收起時卡片先滑出去（150 毫秒），滑完才拆掉。
    expect(find.byType(InspectorPanel), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(InspectorPanel), findsNothing);
    await finish(tester);
  });
}
