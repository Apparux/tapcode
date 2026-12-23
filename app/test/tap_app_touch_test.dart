// 完整 TapApp 的底部觸控：保留正式的 MaterialApp.builder、偏好監聽、縮放、鍵盤列與浮出層宿主，
// 不啟動無障礙語意，直接按元件在畫面上的座標。後端全部用假的資料，測試 binding 阻擋會話串流連網。
// TargetPlatformVariant 啟用 iOS 鍵盤列；觸控密度仍依實際系統，真機的原生觸控須另外驗收。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/events.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/main.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/ui/float_portal.dart';
import 'package:tap_code/ui/keyboard_bar.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'login_test.dart' show phone;
import 'settings_test.dart' show FakeWorkspace;

const _server = Server(id: 'b1', name: '本机', address: 'http://fake', token: 't', device: 'd1');
const _machine = <String, Object?>{
  'at': 1,
  'cores': 4,
  'cpu': 20,
  'memory': {'total': 8000000000, 'used': 4000000000},
};

/// 工作區沿用設定頁的假後端；正式 TapApp 用另一份已載入的伺服器清單，避免 Workspace 建構時連網。
class _Workspace extends FakeWorkspace {
  _Workspace() : super(Servers(MemoryStore())) {
    space
      ..loaded = true
      ..link = Link.online
      ..projects = [const Project(id: 'p1', name: '测试项目', path: '/test')];
    api.extra = (method, path, body) {
      if (path == '/system/resources') return _machine;
      if (path.startsWith('/usage?')) return <String, Object?>{};
      if (path.endsWith('/transcript')) {
        return {'available': true, 'agentSessionId': 'c1', 'start': 0, 'cursor': 0, 'events': <Object>[]};
      }
      return null;
    };
    space.machine.value = Map<String, dynamic>.from(_machine);
  }

  @override
  List<Session> get sessions => space.sessions;

  @override
  List<Project> get projects => space.projects;

  @override
  List<Never> get relays => const [];

  @override
  bool get settled => true;
}

Finder _named(String label) => find.byWidgetPredicate(
  (widget) => widget is Semantics && widget.properties.label == label,
  description: '名稱為「$label」的元件（不啟動語意樹）',
);

Finder _prefix(String prefix) => find.byWidgetPredicate(
  (widget) => widget is Semantics && (widget.properties.label?.startsWith(prefix) ?? false),
  description: '名稱以「$prefix」開頭的元件（不啟動語意樹）',
);

Finder _status(String prefix) => find.descendant(of: find.byType(SessionScreen), matching: _prefix(prefix));

Future<void> _tap(WidgetTester tester, Finder finder) async {
  expect(finder, findsOneWidget);
  await tester.tapAt(tester.getCenter(finder));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 450));
}

Future<void> _keyboard(WidgetTester tester, double height) async {
  tester.view.viewInsets = FakeViewPadding(bottom: height * tester.view.devicePixelRatio);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 450));
}

void main() {
  for (final touch in [true, false]) {
    for (final size in [10, 12, 14]) {
      testWidgets('縮放：${touch ? '觸控' : '滑鼠'}、字號 $size，底部與右側的按鈕按得到', (tester) async {
        await phone(tester);
        var bottom = 0;
        var right = 0;
        await tester.pumpWidget(
          MaterialApp(
            home: UiScale(
              touch: touch,
              size: size,
              child: Stack(
                children: [
                  Positioned(
                    left: 20,
                    bottom: 0,
                    child: GestureDetector(
                      key: const ValueKey('bottom'),
                      behavior: HitTestBehavior.opaque,
                      onTap: () => bottom++,
                      child: const SizedBox(width: 44, height: 44),
                    ),
                  ),
                  Positioned(
                    right: 0,
                    top: 300,
                    child: GestureDetector(
                      key: const ValueKey('right'),
                      behavior: HitTestBehavior.opaque,
                      onTap: () => right++,
                      child: const SizedBox(width: 44, height: 44),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        await _tap(tester, find.byKey(const ValueKey('bottom')));
        await _tap(tester, find.byKey(const ValueKey('right')));
        expect([bottom, right], [1, 1]);
      });
    }
  }

  for (final size in [10, 11, 12, 13, 14, 15]) {
    testWidgets('完整 App：介面字號 $size，鍵盤收起、打開、再收起，抽屜底部設定仍可觸控', (tester) async {
      await phone(tester);
      tester.view.padding = const FakeViewPadding(top: 59 * 3, bottom: 34 * 3);
      tester.view.viewPadding = const FakeViewPadding(top: 59 * 3, bottom: 34 * 3);
      final servers = Servers(MemoryStore([_server]));
      await servers.load();
      final workspace = _Workspace();
      final prefs = Prefs.memory({'uiSize': size, 'chatSize': 10, 'chatFont': 'maple'});
      await tester.pumpWidget(TapApp(servers: servers, workspace: workspace, prefs: prefs));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(KeyboardBar), findsOneWidget);
      expect(find.byType(FloatHost), findsOneWidget);

      for (final keyboard in [0.0, 300.0, 0.0]) {
        await _keyboard(tester, keyboard);
        await _tap(tester, _named('查看会话'));
        // 手指按著時偏好通知整個 TapApp 重建，點按仍須交給原本的按鈕。
        final finger = await tester.startGesture(tester.getCenter(_named('设置')));
        prefs.chatSizeValue = prefs.chatSize(touch: true) == 14 ? 15 : 14;
        await tester.pump(const Duration(milliseconds: 16));
        await finger.up();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 450));
        expect(find.text('设置'), findsOneWidget);
        await _tap(tester, _named('返回'));
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('设置'), findsNothing);
        expect(tester.state<NavigatorState>(find.byType(Navigator)).canPop(), isFalse);
        expect(tester.takeException(), isNull);
      }

      await tester.pumpWidget(const SizedBox());
      workspace.dispose();
      workspace.space.dispose();
      workspace.servers.dispose();
      servers.dispose();
      prefs.dispose();
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('完整 App：介面字號 $size，鍵盤收起、打開、再收起，會話底部狀態列仍可觸控', (tester) async {
      await phone(tester);
      tester.view.padding = const FakeViewPadding(top: 59 * 3, bottom: 34 * 3);
      tester.view.viewPadding = const FakeViewPadding(top: 59 * 3, bottom: 34 * 3);
      final servers = Servers(MemoryStore([_server]));
      await servers.load();
      final workspace = _Workspace();
      workspace.space.sessions = [
        Session.fromJson({
          'id': 's1',
          'projectId': 'p1',
          'title': '测试会话',
          'agent': 'claude',
          'createdAt': 1,
          'status': 'running',
          'cli': {'state': 'idle', 'since': 1},
        }),
      ];
      final prefs = Prefs.memory({'uiSize': size, 'chatSize': 10, 'chatFont': 'maple', 'lastSession': 's1'});
      await tester.pumpWidget(TapApp(servers: servers, workspace: workspace, prefs: prefs));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(SessionScreen), findsOneWidget);

      for (final keyboard in [0.0, 300.0, 0.0]) {
        await _keyboard(tester, keyboard);
        await _tap(tester, _status('本机：'));
        expect(find.text('各会话的占用'), findsOneWidget);
        await _tap(tester, _status('本机：'));
        expect(find.text('各会话的占用'), findsNothing);
        await _tap(tester, _status('更多状态：'));
        expect(find.text('项目动作'), findsOneWidget);
        await _tap(tester, _status('更多状态：'));
        expect(find.text('项目动作'), findsNothing);
        expect(tester.takeException(), isNull);
      }

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 11));
      workspace.dispose();
      workspace.space.dispose();
      workspace.servers.dispose();
      servers.dispose();
      prefs.dispose();
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  }
}
