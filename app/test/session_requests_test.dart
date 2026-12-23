// 別處要會話畫面做的事（lib/state/session_requests.dart）：「看改动」「看意见」打開右側欄的「改动」（對比分支），「搜索所有
// 对话」點了某一處，讀到那裡後交給對話視圖捲過去。會話串流連不上（測試裡沒有後端），對話紀錄由假的後端給。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/inspector.dart';
import 'package:tap_code/pages/session/inspector.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/session_requests.dart';
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'composer_test.dart' show phone;
import 'flutter_test_config.dart';
import 'pages_fakes.dart' show PagesApi, PagesSpace;
import 'reconnect_test.dart' show FakeApi;

class _Space extends ServerSpace {
  _Space(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final FakeApi fake;

  @override
  Api get api => fake;
}

final _session = Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'title': '跑一下测试',
  'agent': 'claude',
  'createdAt': 1,
  'status': 'running',
  'agentSessionId': 'c1',
  'cli': {'state': 'idle', 'since': 1},
});

Widget _screen(FakeApi api, {required bool visible, ServerSpace? space}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, child) => UiScale(
    touch: true,
    child: TapThemeScope(brightness: Brightness.light, child: child!),
  ),
  home: SessionScreen(
    session: _session,
    space: space ?? _Space(api),
    now: 10,
    waiting: 0,
    visible: visible,
    prefs: Prefs.memory(),
    onMenu: () {},
    onMissing: (_) {},
  ),
);

Future<void> _finish(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  // 會話串流連線的逾時（10 秒）走完。
  await tester.pump(const Duration(seconds: 11));
}

void main() {
  setUp(() {
    clearInspectorViews();
    SessionRequests.instance.reset();
  });

  testWidgets('看改动：不在眼前時先記著，切到眼前才推入右側欄的「改动」（對比分支）', (tester) async {
    await phone(tester);
    final api = FakeApi();
    SessionRequests.instance.requestPanel('s1', PanelRequest.changes);
    await tester.pumpWidget(_screen(api, visible: false));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(Inspector), findsNothing);
    await tester.pumpWidget(_screen(api, visible: true));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(Inspector), findsOneWidget);
    final view = inspectorViewOf('s1').value;
    expect(view.tab, InspectorTab.changes);
    expect(view.scope, ChangeScope.branch);
    // 取了就清掉。
    expect(SessionRequests.instance.takePanel('s1'), isNull);
    await _finish(tester);
  });

  testWidgets('看意见：已經在眼前的會話馬上打開「改动」', (tester) async {
    await phone(tester);
    await tester.pumpWidget(_screen(FakeApi(), visible: true));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(Inspector), findsNothing);
    SessionRequests.instance.requestPanel('s1', PanelRequest.changes);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(Inspector), findsOneWidget);
    expect(inspectorViewOf('s1').value.tab, InspectorTab.changes);
    // 別的會話的請求不動這一個。
    SessionRequests.instance.requestPanel('s2', PanelRequest.changes);
    await tester.pump();
    expect(SessionRequests.instance.takePanel('s2'), PanelRequest.changes);
    await _finish(tester);
  });

  testWidgets('搜尋結果：讀到對話紀錄後找到那一處，交給對話視圖（請求清掉）', (tester) async {
    await phone(tester);
    final space = PagesSpace(PagesApi({}));
    SessionRequests.instance.requestJump('s1', (at: 10400, uuid: null, kind: 'prompt'));
    await tester.pumpWidget(_screen(FakeApi(), visible: true, space: space));
    await tester.pump(const Duration(milliseconds: 300));
    // 還沒讀到紀錄：記著。
    expect(SessionRequests.instance.jumpOf('s1'), isNotNull);
    space.deliver({
      'type': 'transcript',
      'id': 's1',
      'page': {
        'available': true,
        'agentSessionId': 'c1',
        'start': 0,
        'cursor': 4,
        'events': [
          {'kind': 'user', 'uuid': 'u1', 'at': 1000, 'text': '第一轮'},
          {'kind': 'assistant', 'uuid': 'a1', 'at': 3000, 'text': '回复一'},
          {'kind': 'user', 'uuid': 'u2', 'at': 10000, 'text': '第二轮'},
          {'kind': 'assistant', 'uuid': 'a2', 'at': 12000, 'text': '回复二'},
        ],
      },
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('第二轮'), findsOneWidget);
    expect(SessionRequests.instance.jumpOf('s1'), isNull);
    await _finish(tester);
  });
}
