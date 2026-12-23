// 會話頁接上狀態列的收合：電腦上會話區變窄時，收起的插件與本机出現在「更多」的小框裡；開著的
// 本机小框在本机鈕收起時一併關閉。狀態列自己的排版見 status_row_fold_test.dart。
import 'dart:convert';

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/plugins/host.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'plugins_fixture.dart';

const _machine = {
  'at': 1,
  'cores': 4,
  'cpu': 26,
  'memory': {'total': 100, 'used': 52},
};

class _Api extends Api {
  _Api() : super('http://fake', 't');

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    final Object answer = switch (path) {
      '/plugins' => defaultPluginList(enabled: const {}),
      '/sessions' => const <Object>[],
      '/sessions/s1/git' => {
        'repo': true,
        'branch': 'team/status-row-fixes',
        // 分支領先、落後與改動都在左邊，不會縮：左邊要的寬度大，窄的時候本机與插件都得收。
        'ahead': 120,
        'behind': 30,
        'files': [
          {
            'path': 'app/lib/pages/session/status_row.dart',
            'kind': 'modified',
            'added': 3,
            'removed': 1,
            'binary': false,
          },
        ],
        'truncated': false,
      },
      '/system/resources' => _machine,
      _ => const <String, Object?>{},
    };
    return jsonDecode(jsonEncode(answer)) as T;
  }

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async =>
      jsonDecode(jsonEncode(const <String, Object?>{})) as T;
}

class _Space extends ServerSpace {
  _Space(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final _Api fake;

  @override
  Api get api => fake;
}

class _Workspace extends Workspace {
  _Workspace(this.local) : super(Servers(MemoryStore()));

  final _Space local;

  @override
  List<ServerSpace> get spaces => [local];
}

/// 1280×860、滑鼠操作；會話畫面放在 [width] 寬的區域（右側欄打開、會話區變窄）。
Widget _app(Widget screen, double width) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, child) => UiScale(
    touch: false,
    child: TapThemeScope(
      brightness: Brightness.light,
      child: DefaultTextStyle.merge(
        style: const TextStyle(fontFamily: testSans),
        child: child!,
      ),
    ),
  ),
  home: Align(
    alignment: Alignment.topLeft,
    child: SizedBox(width: width, height: 860, child: screen),
  ),
);

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  testWidgets('電腦上會話區變窄：插件與本机收進「更多」，小框裡一列一項；開著的本机小框一併關閉', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final space = _Space(_Api());
    final workspace = _Workspace(space);
    PluginHost.shared.watch(workspace);
    addTearDown(PluginHost.shared.reset);
    final screen = SessionScreen(
      session: Session.fromJson({
        'id': 's1',
        'projectId': 'p1',
        'title': '跑一下测试',
        'agent': 'claude',
        'createdAt': 1,
        'status': 'running',
        'cli': {'state': 'idle', 'since': 1},
      }),
      space: space,
      now: 10,
      waiting: 0,
      visible: true,
      prefs: Prefs.memory(),
      onMenu: null,
      onMissing: (_) {},
    );
    await tester.pumpWidget(_app(screen, 1200));
    // git 狀態（推送沒來時 2 秒後讀一次）與本机的 CPU、內存。
    await tester.pump(const Duration(seconds: 3));
    await _settle(tester);
    expect(find.bySemanticsLabel(RegExp('^分支：team/status-row-fixes')), findsOneWidget);
    expect(find.bySemanticsLabel('插件：3 个启用中'), findsOneWidget);
    final machineButton = find.bySemanticsLabel(RegExp('^本机'));
    expect(machineButton, findsOneWidget);

    // 寬的時候打開本机的小框，接著會話區變窄：本机鈕收起，小框一併關閉。
    await tester.tap(machineButton, kind: PointerDeviceKind.mouse);
    await _settle(tester);
    expect(find.text('各会话的占用'), findsOneWidget);
    await tester.pumpWidget(_app(screen, 280));
    await _settle(tester);
    // 查實際的讀屏樹（find.bySemanticsLabel 會找到元件上留著、已經不在樹裡的舊節點）。
    expect(find.semantics.byLabel('插件：3 个启用中'), findsNothing);
    expect(find.semantics.byLabel(RegExp('^本机')), findsNothing);
    expect(find.semantics.byLabel(RegExp('^更多状态：.*插件.*本机')), findsOne);
    expect(find.text('各会话的占用'), findsNothing);

    // 「更多」的小框裡有收進來的插件與本机。
    await tester.tap(find.bySemanticsLabel(RegExp('^更多状态：.*插件.*本机')), kind: PointerDeviceKind.mouse);
    await _settle(tester);
    expect(find.text('插件'), findsOneWidget);
    expect(find.text('本机'), findsOneWidget);
    expect(find.text('CPU 26% · 内存 52%'), findsOneWidget);
    await tester.tap(find.text('插件'), kind: PointerDeviceKind.mouse);
    await _settle(tester);
    expect(find.textContaining('管理插件'), findsWidgets);

    await tester.pumpWidget(const SizedBox());
    // 會話串流連線的逾時（10 秒）走完。
    await tester.pump(const Duration(seconds: 11));
    space.dispose();
  });
}
