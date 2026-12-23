// 側欄「团队协作」團隊列與窄側欄工作資料夾標註測試（含過長截斷、專案已移除、降級團隊列）。
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/events.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/logic/team_session.dart' show teamFolderDisplayName;
import 'package:tap_code/pages/sidebar.dart';
import 'package:tap_code/pages/sidebar_rail.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'test_now.dart';

class _FakeApi extends Api {
  _FakeApi() : super('http://fake', 'token');
}

class _FakeSpace extends ServerSpace {
  _FakeSpace(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 'token'));

  final _FakeApi fake;

  @override
  Api get api => fake;
}

class _FakeWorkspace extends Workspace {
  _FakeWorkspace(this.space) : super(Servers(MemoryStore())) {
    space.addListener(notifyListeners);
  }

  final _FakeSpace space;

  @override
  List<ServerSpace> get spaces => [space];

  @override
  List<ServerSpace> get groups => const [];

  @override
  void dispose() {
    space.removeListener(notifyListeners);
    super.dispose();
  }
}

Session _session({
  required String id,
  required String projectId,
  String? teamId,
  String? teamName,
  String? memberName,
}) => Session.fromJson({
  'id': id,
  'projectId': projectId,
  'agent': 'claude',
  'status': 'running',
  'title': memberName ?? '会话',
  'createdAt': testNow - 600000,
  'lastActivityAt': testNow - 60000,
  'seenAt': testNow,
  'teamId': ?teamId,
  'teamName': ?teamName,
  'memberName': ?memberName,
});

TeamSummary _team({
  required String id,
  required String name,
  required String projectId,
  required String leaderSessionId,
  int blockedTasks = 0,
}) => TeamSummary.fromJson({
  'id': id,
  'name': name,
  'projectId': projectId,
  'archived': false,
  'createdAt': testNow - 3600000,
  'updatedAt': testNow - 60000,
  'members': [
    {
      'sessionId': leaderSessionId,
      'displayName': '统筹',
      'role': 'leader',
      'agent': 'claude',
      'state': 'idle',
      'liveState': 'idle',
      'activity': null,
    },
  ],
  'stats': {
    'totalTasks': blockedTasks + 1,
    'inProgressTasks': 0,
    'doneTasks': 1,
    'blockedTasks': blockedTasks,
    'runningMembers': 1,
    'idleMembers': 1,
    'sleepingMembers': 0,
    'waitingApprovalCount': 0,
    'waitingAnswerCount': 0,
  },
});

Widget _app(Widget child, {bool mobile = false}) => MaterialApp(
  theme: ThemeData(fontFamily: testSans),
  builder: (context, inner) => UiScale(
    touch: mobile,
    child: TapThemeScope(brightness: Brightness.light, child: inner!),
  ),
  home: child,
);

void main() {
  test('teamFolderDisplayName 依專案清單取資料夾名、不顯示完整路徑，移除與未載入處理正確', () {
    const projects = [
      Project(id: 'p1', name: 'web-app', path: '/srv/work/web-app'),
      Project(id: 'p2', name: '', path: '/srv/work/fallback-dir/'),
    ];
    expect(teamFolderDisplayName(projectId: 'p1', projects: projects, projectsLoaded: true), 'web-app');
    expect(teamFolderDisplayName(projectId: 'p2', projects: projects, projectsLoaded: true), 'fallback-dir');
    expect(teamFolderDisplayName(projectId: 'missing', projects: projects, projectsLoaded: true), '项目已移除');
    expect(teamFolderDisplayName(projectId: 'missing', projects: const [], projectsLoaded: false), isNull);
    expect(teamFolderDisplayName(projectId: '   ', projects: projects, projectsLoaded: true), isNull);
  });

  testWidgets('側欄團隊列與窄側欄標註工作資料夾名，區分不同專案的同名團隊且不顯示完整路徑', (tester) async {
    tester.view.physicalSize = const Size(640, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final space = _FakeSpace(_FakeApi())
      ..loaded = true
      ..projectsLoaded = true
      ..link = Link.online
      ..projects = const [
        Project(id: 'p-web', name: 'web-app', path: '/srv/workspace/web-app'),
        Project(id: 'p-api', name: 'api-server', path: '/srv/workspace/api-server'),
      ]
      ..sessions = [
        _session(id: 's1', projectId: 'p-web', teamId: 't1', teamName: '开发组', memberName: '统筹'),
        _session(id: 's2', projectId: 'p-api', teamId: 't2', teamName: '开发组', memberName: '统筹'),
      ]
      ..teams = [
        _team(id: 't1', name: '开发组', projectId: 'p-web', leaderSessionId: 's1'),
        _team(id: 't2', name: '开发组', projectId: 'p-api', leaderSessionId: 's2'),
      ];
    final workspace = _FakeWorkspace(space);
    addTearDown(() {
      workspace.dispose();
      space.dispose();
    });

    await tester.pumpWidget(
      _app(
        Row(
          children: [
            SizedBox(
              width: 260,
              height: 760,
              child: Sidebar(
                workspace: workspace,
                activeId: null,
                openIds: const {},
                mobile: false,
                onSelect: (_) {},
                onClose: () {},
                onNew: (_) {},
                onMissing: (_) {},
                onSelectTeam: (_) {},
                onNewTeam: (_) {},
              ),
            ),
            SizedBox(
              width: 56,
              height: 760,
              child: SidebarRail(
                workspace: workspace,
                activeId: null,
                now: testNow,
                onSelect: (_) {},
                onSelectTeam: (_) {},
                onNew: () {},
                onMissing: (_) {},
                onSettings: () {},
                onExpand: () {},
              ),
            ),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('开发组'), findsNWidgets(2));
    expect(find.text('web-app'), findsOneWidget);
    expect(find.text('api-server'), findsOneWidget);
    // 不顯示完整路徑。
    expect(find.textContaining('/srv/workspace'), findsNothing);

    // 窄側欄團隊按鈕的無障礙與懸停標籤附帶工作資料夾名。
    final semHandle = tester.ensureSemantics();
    expect(find.semantics.byLabel('团队协作：开发组 · web-app'), findsOneWidget);
    expect(find.semantics.byLabel('团队协作：开发组 · api-server'), findsOneWidget);
    semHandle.dispose();
  });

  testWidgets('過長團隊名與資料夾名在電腦與手機均單行截斷且無溢出', (tester) async {
    const longTeamName = '跨部门核心前端基础架构与设计系统长期协作开发组';
    const longFolderName = 'enterprise-monorepo-frontend-design-system-workspace';

    for (final mobile in [false, true]) {
      final width = mobile ? 335.0 : 260.0;
      tester.view.physicalSize = Size(width + 40, 760);
      tester.view.devicePixelRatio = 1;

      final space = _FakeSpace(_FakeApi())
        ..loaded = true
        ..projectsLoaded = true
        ..link = Link.online
        ..projects = const [Project(id: 'p-long', name: longFolderName, path: '/srv/$longFolderName')]
        ..sessions = [
          _session(id: 's-long', projectId: 'p-long', teamId: 't-long', teamName: longTeamName, memberName: '统筹'),
        ]
        ..teams = [
          _team(id: 't-long', name: longTeamName, projectId: 'p-long', leaderSessionId: 's-long', blockedTasks: 3),
        ];
      final workspace = _FakeWorkspace(space);

      await tester.pumpWidget(
        _app(
          Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: width,
              height: 760,
              child: Sidebar(
                workspace: workspace,
                activeId: null,
                openIds: const {},
                mobile: mobile,
                onSelect: (_) {},
                onClose: () {},
                onNew: (_) {},
                onMissing: (_) {},
                onSelectTeam: (_) {},
                onNewTeam: (_) {},
              ),
            ),
          ),
          mobile: mobile,
        ),
      );
      await tester.pumpAndSettle();

      // 無 RenderFlex 溢出例外。
      expect(tester.takeException(), isNull);
      final teamText = tester.widget<Text>(find.text(longTeamName));
      final folderText = tester.widget<Text>(find.text(longFolderName));
      expect(teamText.maxLines, 1);
      expect(teamText.overflow, TextOverflow.ellipsis);
      expect(folderText.maxLines, 1);
      expect(folderText.overflow, TextOverflow.ellipsis);
      // 兩者同列不換行（高度均在單行範圍內）。
      expect(tester.getSize(find.text(longTeamName)).height, lessThan(24));
      expect(tester.getSize(find.text(longFolderName)).height, lessThan(22));

      await tester.pumpWidget(const SizedBox.shrink());
      workspace.dispose();
      space.dispose();
    }
    tester.view.reset();
  });

  testWidgets('專案已移除顯示「项目已移除」，降級簡易團隊列與未載入狀態亦正確處理', (tester) async {
    tester.view.physicalSize = const Size(520, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    // 1) 完整團隊與降級團隊：專案存在顯示資料夾名，專案已移除顯示「项目已移除」。
    final space = _FakeSpace(_FakeApi())
      ..loaded = true
      ..projectsLoaded = true
      ..link = Link.online
      ..projects = const [Project(id: 'p-ok', name: 'core-engine', path: '/srv/core-engine')]
      ..sessions = [
        _session(id: 's-gone', projectId: 'p-removed', teamId: 't-gone', teamName: '旧项目组', memberName: '统筹'),
        _session(id: 's-fb-ok', projectId: 'p-ok', teamId: 't-fb-ok', teamName: '降级正常组', memberName: '统筹'),
        _session(id: 's-fb-gone', projectId: 'p-removed-2', teamId: 't-fb-gone', teamName: '降级缺失组', memberName: '统筹'),
      ]
      ..teams = [_team(id: 't-gone', name: '旧项目组', projectId: 'p-removed', leaderSessionId: 's-gone')];
    final workspace = _FakeWorkspace(space);
    addTearDown(() {
      workspace.dispose();
      space.dispose();
    });

    await tester.pumpWidget(
      _app(
        Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 260,
            height: 760,
            child: Sidebar(
              workspace: workspace,
              activeId: null,
              openIds: const {},
              mobile: false,
              onSelect: (_) {},
              onClose: () {},
              onNew: (_) {},
              onMissing: (_) {},
              onSelectTeam: (_) {},
              onNewTeam: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('core-engine'), findsOneWidget);
    // 完整團隊「旧项目组」與降級團隊「降级缺失组」均顯示「项目已移除」。
    expect(find.text('项目已移除'), findsNWidgets(2));

    // 2) loaded=true 但 projectsLoaded=false（例如首次 /projects 失敗、事件連線先送來會話）時，不可誤報「项目已移除」。
    space
      ..loaded = true
      ..projectsLoaded = false
      ..projects = const []
      ..notifyListeners();
    await tester.pumpAndSettle();
    expect(space.isProjectMissing('p-removed'), isFalse);
    expect(find.text('项目已移除'), findsNothing);

    // 3) 收起窄側欄在 loaded=true、projectsLoaded=false 時同樣不附帶「项目已移除」。
    await tester.pumpWidget(
      _app(
        SizedBox(
          width: 56,
          height: 760,
          child: SidebarRail(
            workspace: workspace,
            activeId: null,
            now: testNow,
            onSelect: (_) {},
            onSelectTeam: (_) {},
            onNew: () {},
            onMissing: (_) {},
            onSettings: () {},
            onExpand: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final semHandle = tester.ensureSemantics();
    expect(find.semantics.byLabel('团队协作：旧项目组'), findsOneWidget);
    expect(find.semantics.byLabel('团队协作：降级缺失组'), findsOneWidget);
    expect(find.semantics.byLabel(RegExp('项目已移除')), findsNothing);
    semHandle.dispose();
  });

  testWidgets('桌面端鼠标悬停团队标题与成员列时不浮出按钮、不改变列表行高', (tester) async {
    tester.view.physicalSize = const Size(360, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final space = _FakeSpace(_FakeApi())
      ..loaded = true
      ..projectsLoaded = true
      ..link = Link.online
      ..projects = const [Project(id: 'p-web', name: 'web-app', path: '/srv/workspace/web-app')]
      ..sessions = [
        _session(id: 's1', projectId: 'p-web', teamId: 't1', teamName: '开发组', memberName: '统筹'),
        _session(id: 's2', projectId: 'p-web', teamId: 't1', teamName: '开发组', memberName: '前端开发'),
        _session(id: 's3', projectId: 'p-web'),
      ]
      ..teams = [
        TeamSummary.fromJson({
          'id': 't1',
          'name': '开发组',
          'projectId': 'p-web',
          'archived': false,
          'createdAt': testNow - 3600000,
          'updatedAt': testNow - 60000,
          'members': [
            {
              'sessionId': 's1',
              'displayName': '统筹',
              'role': 'leader',
              'agent': 'claude',
              'state': 'idle',
              'liveState': 'idle',
              'activity': null,
            },
            {
              'sessionId': 's2',
              'displayName': '前端开发',
              'role': 'member',
              'agent': 'codex',
              'state': 'working',
              'liveState': 'working',
              'activity': null,
            },
          ],
          'stats': {
            'totalTasks': 1,
            'inProgressTasks': 1,
            'doneTasks': 0,
            'blockedTasks': 0,
            'runningMembers': 1,
            'idleMembers': 1,
            'sleepingMembers': 0,
            'waitingApprovalCount': 0,
            'waitingAnswerCount': 0,
          },
        }),
      ];
    final workspace = _FakeWorkspace(space);
    addTearDown(() {
      workspace.dispose();
      space.dispose();
    });

    await tester.pumpWidget(
      _app(
        SizedBox(
          width: 260,
          height: 760,
          child: Sidebar(
            workspace: workspace,
            activeId: null,
            openIds: const {},
            mobile: false,
            onSelect: (_) {},
            onClose: () {},
            onNew: (_) {},
            onMissing: (_) {},
            onSelectTeam: (_) {},
            onNewTeam: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final teamHeader = find.text('开发组');
    final leaderRow = find.byKey(const ValueKey('team-member:t1:s1'));
    final memberRow = find.byKey(const ValueKey('team-member:t1:s2'));
    final belowFolder = find.text('web-app').last;

    final beforeLeaderTop = tester.getTopLeft(leaderRow).dy;
    final beforeLeaderHeight = tester.getSize(leaderRow).height;
    final beforeMemberTop = tester.getTopLeft(memberRow).dy;
    final beforeMemberHeight = tester.getSize(memberRow).height;
    final beforeFolderTop = tester.getTopLeft(belowFolder).dy;

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: Offset.zero);
    await tester.pump();

    // 懸停團隊標題：不浮出「面板」按鈕、下方列表位置零位移。
    await mouse.moveTo(tester.getCenter(teamHeader));
    await tester.pumpAndSettle();
    expect(find.text('面板'), findsNothing);
    expect(tester.getTopLeft(leaderRow).dy, closeTo(beforeLeaderTop, 0.01));
    expect(tester.getTopLeft(belowFolder).dy, closeTo(beforeFolderTop, 0.01));

    // 懸停成員列：不插入行內「⋯」按鈕、行高與下方資料夾位置零位移。
    await mouse.moveTo(tester.getCenter(leaderRow));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('「统筹」的操作'), findsNothing);
    expect(tester.getSize(leaderRow).height, closeTo(beforeLeaderHeight, 0.01));
    expect(tester.getTopLeft(memberRow).dy, closeTo(beforeMemberTop, 0.01));
    expect(tester.getTopLeft(belowFolder).dy, closeTo(beforeFolderTop, 0.01));

    await mouse.moveTo(tester.getCenter(memberRow));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('「前端开发」的操作'), findsNothing);
    expect(tester.getSize(memberRow).height, closeTo(beforeMemberHeight, 0.01));
    expect(tester.getTopLeft(belowFolder).dy, closeTo(beforeFolderTop, 0.01));
  });
}
