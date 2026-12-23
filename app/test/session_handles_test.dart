// 會話畫面開著（保持掛載）時登記自己的恢復（state/session_handles.dart；網頁端 App.tsx 的 handles、SessionView 的
// SessionHandle）：會話欄選單的「恢复」由它做，帶回這段對話最後的模型、審批模式與思考強度；畫面收掉時拿掉，會話欄改照原本
// 的啟動參數。會話串流連不上（測試裡沒有後端）。
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/session_handles.dart';
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'login_test.dart' show phone;

/// 不連後端的 API：開新的執行回 new-1，記下送出的請求與內容。
class _Api extends Api {
  _Api() : super('http://fake', 't');

  final posts = <({String path, Object? body})>[];

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async =>
      jsonDecode(jsonEncode(path == '/sessions' ? const <Object>[] : const <String, Object?>{})) as T;

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    posts.add((path: path, body: body));
    final answer = path == '/sessions'
        ? {'id': 'new-1', 'projectId': 'p1', 'agent': 'claude', 'createdAt': 2, 'status': 'running', 'title': 'claude'}
        : const <String, Object?>{};
    return jsonDecode(jsonEncode(answer)) as T;
  }
}

class _Space extends ServerSpace {
  _Space(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final _Api fake;

  @override
  Api get api => fake;
}

void main() {
  setUp(SessionHandles.reset);

  testWidgets('會話畫面開著時登記恢復：照 CLI 的恢復參數、取代這一個，開好了換過去；收掉時拿掉', (tester) async {
    await phone(tester);
    final api = _Api();
    final launched = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans),
        builder: (context, child) => UiScale(
          touch: true,
          child: TapThemeScope(brightness: Brightness.light, child: child!),
        ),
        home: SessionScreen(
          session: Session.fromJson({
            'id': 's1',
            'projectId': 'p1',
            'title': '跑一下测试',
            'agent': 'claude',
            'createdAt': 1,
            'status': 'exited',
            'exitCode': 0,
            'agentSessionId': 'conversation-s1',
          }),
          space: _Space(api),
          now: 10,
          waiting: 0,
          visible: false,
          prefs: Prefs.memory(),
          onMenu: null,
          onMissing: (_) {},
          onLaunched: (session) => launched.add(session.id),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    final restore = SessionHandles.restore('s1');
    expect(restore, isNotNull);
    await restore;
    await tester.pump();
    final request = api.posts.single;
    expect(request.path, '/sessions');
    expect((request.body! as Map)['replaces'], 's1');
    expect((request.body! as Map)['args'], ['--resume', 'conversation-s1']);
    expect(launched, ['new-1']);
    // 別的會話沒有登記。
    expect(SessionHandles.restore('s2'), isNull);

    await tester.pumpWidget(const SizedBox());
    expect(SessionHandles.restore('s1'), isNull);
    // 會話串流連線的逾時（10 秒）走完。
    await tester.pump(const Duration(seconds: 11));
  });

  test('只拿掉自己登記的那一個', () {
    Future<void> first() async {}
    Future<void> second() async {}
    SessionHandles.register('s1', first);
    SessionHandles.register('s1', second);
    SessionHandles.unregister('s1', first);
    expect(SessionHandles.restore('s1'), isNotNull);
    SessionHandles.unregister('s1', second);
    expect(SessionHandles.restore('s1'), isNull);
  });
}
