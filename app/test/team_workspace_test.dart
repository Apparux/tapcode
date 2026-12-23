// 工作區頁裡的團隊頁：正在看團隊時，成員的會話啟動了（統籌收到第一條需求），工作區不自動跳進那個
// 會話（以前「沒有正在看的會話就打開還在跑的」把團隊頁換掉）。
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/pages/team/team_page.dart';
import 'package:tap_code/pages/workspace.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'pages_fakes.dart';
import 'test_now.dart';

void main() {
  testWidgets('正在看团队页时成员的会话启动了，不自动跳进那个会话', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final team = {
      'id': 't1',
      'name': '登录重构组',
      'projectId': 'p1',
      'status': 'active',
      'lastSeq': 1,
      'members': [
        {'sessionId': 'pending:a', 'displayName': '统筹', 'role': 'leader', 'agent': 'claude', 'liveState': 'standby'},
      ],
      'tasks': const [],
      'events': [
        {
          'seq': 1,
          'teamId': 't1',
          'kind': 'system',
          'createdAt': testNow,
          'payload': {'text': '已创建团队'},
        },
      ],
    };
    final api = PagesApi({'GET /teams/t1': (uri, body) => team});
    final workspace = PagesWorkspace(api);
    workspace.space.teams = [TeamSummary.fromJson(team)];
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans),
        builder: (context, child) => UiScale(
          touch: false,
          child: TapThemeScope(brightness: Brightness.light, child: child!),
        ),
        home: WorkspacePage(workspace: workspace, prefs: Prefs.memory()),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.bySemanticsLabel(RegExp('^团队 登录重构组')), kind: PointerDeviceKind.mouse);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(TeamScreen), findsOneWidget);

    // 統籌收到第一條需求、啟動了：會話清單多一個在跑的會話。
    workspace.space.sessions = [
      Session.fromJson({
        'id': 'a',
        'projectId': 'p1',
        'title': '登录重构组-统筹',
        'agent': 'claude',
        'createdAt': testNow,
        'status': 'running',
        'cli': {'state': 'busy', 'since': testNow},
      }),
    ];
    workspace.space.notifyListeners();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(TeamScreen), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 11));
  });
}
