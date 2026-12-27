// 側欄全域右鍵屏蔽與「团队协作」標題列、團隊列、降級團隊／成員列自家右鍵選單測試。
import 'dart:convert';

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, SelectableText, ThemeData;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/events.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/pages/desktop_shell.dart';
import 'package:tap_code/pages/sidebar.dart';
import 'package:tap_code/pages/sidebar_rail.dart';
import 'package:tap_code/pages/team/team_member_menu.dart' show fallbackTeamMemberMenuEntries;
import 'package:tap_code/pages/team/team_menu.dart' show fallbackTeamGroupMenuEntries, showTeamGroupContextMenu;
import 'package:tap_code/pages/workspace.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/session_requests.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/context_menu.dart' show BrowserContextMenuGuard, contextMenuOpen;
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'pages_fakes.dart' show PagesApi, PagesWorkspace;
import 'test_now.dart';

class _FakeApi extends Api {
  _FakeApi({this.onPatch}) : super('http://fake', 'token');

  final Object? Function(String path, Object? body)? onPatch;
  final List<({String method, String path, Object? body})> calls = [];

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    calls.add((method: 'GET', path: path, body: null));
    if (path.endsWith('/changes')) {
      return jsonDecode(jsonEncode({'members': const []})) as T;
    }
    throw const ApiError('没有这个接口', 404);
  }

  @override
  Future<T> patch<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    calls.add((method: 'PATCH', path: path, body: body));
    final result = onPatch?.call(path, body);
    if (result != null) return jsonDecode(jsonEncode(result)) as T;
    return jsonDecode(jsonEncode(const <String, Object?>{})) as T;
  }

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    calls.add((method: 'POST', path: path, body: body));
    return jsonDecode(jsonEncode(const <String, Object?>{})) as T;
  }

  @override
  Future<T> put<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    calls.add((method: 'PUT', path: path, body: body));
    return jsonDecode(jsonEncode(const <String, Object?>{})) as T;
  }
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

Map<String, Object?> _teamJson({
  required String id,
  required String name,
  required String leaderSessionId,
  String? workerSessionId,
  String workerName = '前端开发',
  bool leaderStandby = false,
  bool archived = false,
}) => {
  'id': id,
  'name': name,
  'projectId': 'p1',
  'projectName': 'tap-code',
  'archived': archived,
  'createdAt': testNow - 3600000,
  'updatedAt': testNow - 60000,
  'autoWorktree': true,
  'idleSleepMinutes': 30,
  'notifyLeader': true,
  'members': [
    {
      'sessionId': leaderSessionId,
      'displayName': '统筹',
      'role': 'leader',
      'agent': 'claude',
      'state': leaderStandby ? 'standby' : 'idle',
      'liveState': leaderStandby ? 'standby' : 'idle',
      'activity': null,
      'rolePrompt': '负责拆分与验收',
    },
    if (workerSessionId != null)
      {
        'sessionId': workerSessionId,
        'displayName': workerName,
        'role': 'member',
        'agent': 'codex',
        'state': 'working',
        'liveState': 'working',
        'activity': null,
        'rolePrompt': '负责功能开发',
      },
  ],
};

Session _session({
  required String id,
  required String title,
  String projectId = 'p1',
  String agent = 'claude',
  String? teamId,
  String? teamName,
  String? memberName,
  String? teamRole,
  int? seenAt,
  int ageMin = 5,
}) => Session.fromJson({
  'id': id,
  'projectId': projectId,
  'title': title,
  'name': title,
  'agent': agent,
  'createdAt': testNow - ageMin * 60000,
  'status': 'running',
  'seenAt': ?seenAt,
  'activity': {'lastOutputAt': testNow - ageMin * 60000},
  'cli': {'state': 'idle', 'since': testNow - ageMin * 60000},
  'teamId': ?teamId,
  'teamName': ?teamName,
  'memberName': ?memberName,
  'teamRole': ?teamRole,
});

Widget _app(Widget child, {bool mobile = false, Brightness brightness = Brightness.light}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, inner) => UiScale(
    touch: mobile,
    child: TapThemeScope(brightness: brightness, child: inner!),
  ),
  home: child,
);

void main() {
  setUp(() {
    SessionRequests.instance.reset();
  });

  testWidgets('側欄全區與收起窄側欄皆屏蔽瀏覽器原生右鍵，不影響側欄外與可編輯改名輸入框，唯讀文字仍屏蔽', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final teamData = _teamJson(id: 't1', name: '核心开发组', leaderSessionId: 's-lead', workerSessionId: 's-fe');
    final api = _FakeApi(
      onPatch: (path, body) {
        if (path == '/teams/t1' && body is Map && body['name'] is String) {
          return {...teamData, 'name': body['name']};
        }
        return null;
      },
    );
    final space = _FakeSpace(api)
      ..loaded = true
      ..projectsLoaded = true
      ..link = Link.online
      ..capabilities = {'batch': true, 'projectEdit': true, 'teamDashboard': true}
      ..projects = const [Project(id: 'p1', name: 'tap-code', path: '/srv/tap-code')]
      ..sessions = [
        _session(id: 's-lead', title: '核心开发组', teamId: 't1', teamName: '核心开发组', memberName: '统筹'),
        _session(id: 's-fe', title: '前端开发', agent: 'codex', teamId: 't1', teamName: '核心开发组', memberName: '前端开发'),
        _session(id: 's-normal', title: '常规会话'),
      ]
      ..teams = [TeamSummary.fromJson(teamData)];
    final workspace = _FakeWorkspace(space);
    final prefs = Prefs.memory()..sidebar = true;
    final composerController = TextEditingController(text: '对话区输入');
    addTearDown(composerController.dispose);

    await tester.pumpWidget(
      _app(
        DesktopShell(
          prefs: prefs,
          waiting: 0,
          sidebar: Sidebar(
            workspace: workspace,
            activeId: 's-normal',
            openIds: const {'s-normal'},
            mobile: false,
            onSelect: (_) {},
            onClose: () {},
            onNew: (_) {},
            onMissing: (_) {},
            onSettings: ({server}) {},
            onSelectTeam: (_) {},
            onNewTeam: (_) {},
          ),
          rail: SidebarRail(
            workspace: workspace,
            activeId: 's-normal',
            now: testNow,
            onSelect: (_) {},
            onExpand: () => prefs.sidebar = true,
            onNew: () {},
            onMissing: (_) {},
            onSettings: () {},
            onSelectTeam: (_) {},
          ),
          child: ColoredBox(
            color: const Color(0xffffffff),
            child: Center(
              child: SizedBox(width: 400, height: 60, child: CupertinoTextField(controller: composerController)),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 1) 展開側欄內各位置全部屏蔽瀏覽器原生右鍵。
    expect(BrowserContextMenuGuard.debugWouldSuppressAt(const Offset(20, 20)), isTrue);
    expect(BrowserContextMenuGuard.debugWouldSuppressAt(tester.getCenter(find.text('新会话'))), isTrue);
    expect(BrowserContextMenuGuard.debugWouldSuppressAt(tester.getCenter(find.text('全部'))), isTrue);
    expect(BrowserContextMenuGuard.debugWouldSuppressAt(tester.getCenter(find.text('团队协作'))), isTrue);
    expect(BrowserContextMenuGuard.debugWouldSuppressAt(tester.getCenter(find.text('核心开发组'))), isTrue);
    expect(BrowserContextMenuGuard.debugWouldSuppressAt(tester.getCenter(find.text('前端开发'))), isTrue);
    expect(BrowserContextMenuGuard.debugWouldSuppressAt(tester.getCenter(find.text('常规会话'))), isTrue);
    expect(BrowserContextMenuGuard.debugWouldSuppressAt(const Offset(120, 740)), isTrue);
    expect(BrowserContextMenuGuard.debugWouldSuppressAt(const Offset(24, 835)), isTrue);
    expect(BrowserContextMenuGuard.debugWouldSuppressAt(const Offset(250, 400)), isTrue);

    // 2) 無自訂選單的側欄位置按右鍵完全不浮出選單（contextMenuOpen 保持 false）。
    for (final pt in [
      tester.getCenter(find.text('新会话')),
      tester.getCenter(find.text('全部')),
      const Offset(120, 740),
      const Offset(24, 835),
    ]) {
      await tester.tapAt(pt, buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      expect(contextMenuOpen, isFalse);
    }

    // 3) 側欄外的對話區與輸入框不屏蔽瀏覽器原生右鍵。
    final composerCenter = tester.getCenter(find.byType(CupertinoTextField));
    expect(BrowserContextMenuGuard.debugWouldSuppressAt(composerCenter), isFalse);
    expect(BrowserContextMenuGuard.debugWouldSuppressAt(const Offset(900, 120)), isFalse);

    // 4) 側欄開啟團隊行內重命名輸入框時，非唯讀輸入框放行系統右鍵選單，側欄其餘位置仍屏蔽。
    await tester.tapAt(tester.getCenter(find.text('核心开发组')), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('重命名'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    final renameFields = find.descendant(of: find.byType(Sidebar), matching: find.byType(CupertinoTextField));
    expect(renameFields, findsOneWidget);
    expect(BrowserContextMenuGuard.debugWouldSuppressAt(tester.getCenter(renameFields)), isFalse);
    expect(BrowserContextMenuGuard.debugWouldSuppressAt(const Offset(120, 740)), isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    // 5) 收起成窄側欄（SidebarRail）：整個窄側欄範圍皆屏蔽且不浮出任何選單，對話區仍不屏蔽。
    prefs.sidebar = false;
    await tester.pumpAndSettle();
    expect(find.byType(SidebarRail), findsOneWidget);
    expect(BrowserContextMenuGuard.debugWouldSuppressAt(const Offset(20, 20)), isTrue);
    expect(BrowserContextMenuGuard.debugWouldSuppressAt(const Offset(24, 60)), isTrue);
    expect(BrowserContextMenuGuard.debugWouldSuppressAt(const Offset(24, 420)), isTrue);
    expect(BrowserContextMenuGuard.debugWouldSuppressAt(const Offset(24, 830)), isTrue);
    expect(BrowserContextMenuGuard.debugWouldSuppressAt(composerCenter), isFalse);
    await tester.tapAt(const Offset(24, 420), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    expect(contextMenuOpen, isFalse);

    // 6) allowEditable 僅放行可編輯輸入框，唯讀 SelectableText 仍維持屏蔽。
    await tester.pumpWidget(
      _app(
        Center(
          child: BrowserContextMenuGuard(
            allowEditable: true,
            child: const SizedBox(width: 240, height: 60, child: Center(child: SelectableText('只读文本'))),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(BrowserContextMenuGuard.debugWouldSuppressAt(tester.getCenter(find.text('只读文本'))), isTrue);
  });

  testWidgets('「团队协作」分組標題列右鍵與讀屏長按只顯示「新建团队协作…」', (tester) async {
    tester.view.physicalSize = const Size(520, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final space = _FakeSpace(_FakeApi())
      ..loaded = true
      ..projectsLoaded = true
      ..link = Link.online
      ..projects = const [Project(id: 'p1', name: 'tap-code', path: '/srv/tap-code')]
      ..sessions = [
        _session(id: 's-l1', title: '开发组', teamId: 't1', teamName: '开发组', memberName: '统筹'),
        _session(id: 's-w1', title: '前端开发', agent: 'codex', teamId: 't1', teamName: '开发组', memberName: '前端开发'),
      ]
      ..teams = [
        TeamSummary.fromJson(_teamJson(id: 't1', name: '开发组', leaderSessionId: 's-l1', workerSessionId: 's-w1')),
      ];
    final workspace = _FakeWorkspace(space);
    var newTeamClicks = 0;

    await tester.pumpWidget(
      _app(
        Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 272,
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
              onNewTeam: (_) => newTeamClicks++,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 1) 右鍵「团队协作」標題列只顯示「新建团队协作…」，不出現範圍外的「全部折叠／全部展开」。
    final headerCenter = tester.getCenter(find.text('团队协作'));
    await tester.tapAt(headerCenter, buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    expect(contextMenuOpen, isTrue);
    expect(find.text('新建团队协作…'), findsOneWidget);
    expect(find.text('全部折叠'), findsNothing);
    expect(find.text('全部展开'), findsNothing);

    await tester.tap(find.text('新建团队协作…'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(newTeamClicks, 1);
    expect(contextMenuOpen, isFalse);

    // 2) 讀屏長按（SemanticsAction.longPress）可打開同一選單。
    final semHandle = tester.ensureSemantics();
    try {
      tester.semantics.longPress(find.semantics.byLabel(RegExp('团队协作')).first);
      await tester.pumpAndSettle();
      expect(contextMenuOpen, isTrue);
      expect(find.text('新建团队协作…'), findsOneWidget);
    } finally {
      semHandle.dispose();
    }
  });

  testWidgets('完整團隊列右鍵選單：打开团队、查看面板、折叠／展开、重命名、团队设置、归档团队（含清理已合併 worktree）', (tester) async {
    tester.view.physicalSize = const Size(960, 820);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    var teamJson = _teamJson(id: 't1', name: '核心开发组', leaderSessionId: 's-lead', workerSessionId: 's-fe');
    final api = _FakeApi(
      onPatch: (path, body) {
        if (path == '/teams/t1' && body is Map) {
          if (body['name'] is String) {
            teamJson = {...teamJson, 'name': body['name']};
            return teamJson;
          }
          if (body['archived'] == true) {
            return {
              'archive': {'terminated': const [], 'cleanedWorktrees': const [], 'keptWorktrees': const []},
            };
          }
        }
        return null;
      },
    );
    final space = _FakeSpace(api)
      ..loaded = true
      ..projectsLoaded = true
      ..link = Link.online
      ..capabilities = {'teamDashboard': true}
      ..projects = const [Project(id: 'p1', name: 'tap-code', path: '/srv/tap-code')]
      ..sessions = [
        _session(id: 's-lead', title: '核心开发组', teamId: 't1', teamName: '核心开发组', memberName: '统筹'),
        _session(id: 's-fe', title: '前端开发', agent: 'codex', teamId: 't1', teamName: '核心开发组', memberName: '前端开发'),
      ]
      ..teams = [TeamSummary.fromJson(teamJson)];
    final workspace = _FakeWorkspace(space);
    final selectedTeams = <String>[];
    final selectedSessions = <String>[];
    final archivedTeams = <String>[];

    await tester.pumpWidget(
      _app(
        Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 272,
            height: 820,
            child: Sidebar(
              workspace: workspace,
              activeId: null,
              openIds: const {},
              mobile: false,
              onSelect: (session) => selectedSessions.add(session.id),
              onClose: () {},
              onNew: (_) {},
              onMissing: (_) {},
              onSelectTeam: (team) => selectedTeams.add(team.id),
              onNewTeam: (_) {},
              onTeamArchived: archivedTeams.add,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 1) 右鍵出現完整 6 個項目。
    await tester.tapAt(tester.getCenter(find.text('核心开发组')), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    expect(find.text('打开团队'), findsOneWidget);
    expect(find.text('查看面板'), findsOneWidget);
    expect(find.text('折叠成员'), findsOneWidget);
    expect(find.text('重命名'), findsOneWidget);
    expect(find.text('团队设置…'), findsOneWidget);
    expect(find.text('归档团队…'), findsOneWidget);

    // 2) 點「打开团队」。
    await tester.tap(find.text('打开团队'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(selectedTeams, ['t1']);

    // 3) 點「查看面板」：登記 PanelRequest.teamDashboard 並切至統籌會話。
    await tester.tapAt(tester.getCenter(find.text('核心开发组')), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('查看面板'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(SessionRequests.instance.takePanel('s-lead'), PanelRequest.teamDashboard);
    expect(selectedSessions, ['s-lead']);

    // 4) 點「折叠成员」與「展开成员」。
    await tester.tapAt(tester.getCenter(find.text('核心开发组')), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('折叠成员'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(find.text('前端开发'), findsNothing);

    await tester.tapAt(tester.getCenter(find.text('核心开发组')), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('展开成员'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(find.text('前端开发'), findsOneWidget);

    // 5) 點「重命名」並送出新名稱：走 PATCH /teams/t1 並即時更新側欄名稱。
    await tester.tapAt(tester.getCenter(find.text('核心开发组')), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('重命名'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(CupertinoTextField), '平台研发组');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('平台研发组'), findsOneWidget);
    expect(
      api.calls.any((c) => c.method == 'PATCH' && c.path == '/teams/t1' && (c.body as Map)['name'] == '平台研发组'),
      isTrue,
    );

    // 6) 點「团队设置…」開啟既有 TeamManageSheet，打開期間底層側欄解除右鍵屏蔽，關閉後恢復。
    await tester.tapAt(tester.getCenter(find.text('平台研发组')), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('团队设置…'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(find.text('团队设置与归档'), findsOneWidget);
    expect(BrowserContextMenuGuard.debugWouldSuppressAt(const Offset(120, 740)), isFalse);
    await tester.tap(find.text('关闭').last, kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(find.text('团队设置与归档'), findsNothing);
    expect(BrowserContextMenuGuard.debugWouldSuppressAt(const Offset(120, 740)), isTrue);

    // 7) 點「归档团队…」顯示就地確認（寫明自動清理已合併 worktree），確認後帶 cleanupMergedWorktrees: true。
    await tester.tapAt(tester.getCenter(find.text('平台研发组')), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('归档团队…'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(find.textContaining('成员会话保留在侧栏中'), findsOneWidget);
    expect(find.textContaining('已合并且无未提交改动的 worktree 分支将自动清理'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 700));
    await tester.tap(find.text('归档团队'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(
      api.calls.any(
        (c) =>
            c.method == 'PATCH' &&
            c.path == '/teams/t1' &&
            (c.body as Map)['archived'] == true &&
            (c.body as Map)['terminateSessions'] == false &&
            (c.body as Map)['cleanupMergedWorktrees'] == true,
      ),
      isTrue,
    );
    expect(archivedTeams, ['t1']);
    expect(find.text('平台研发组'), findsNothing);
  });

  testWidgets('「查看面板」點擊時重核對目標，切換失敗清掉待辦請求；統籌已啟動時在工作區直達「面板 → 概览」', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    // 1) 驗證切換失敗時 clearPanel 不留殘留請求，且目標消失時不登記請求。
    final teamJson = _teamJson(id: 't-dash', name: '面板联调组', leaderSessionId: 's-lead', workerSessionId: 's-fe');
    final space = _FakeSpace(_FakeApi())
      ..loaded = true
      ..projectsLoaded = true
      ..link = Link.online
      ..capabilities = {'teamDashboard': true}
      ..projects = const [Project(id: 'p1', name: 'tap-code', path: '/srv/tap-code')]
      ..sessions = [
        _session(id: 's-lead', title: '面板联调组', teamId: 't-dash', teamName: '面板联调组', memberName: '统筹'),
        _session(id: 's-fe', title: '前端开发', agent: 'codex', teamId: 't-dash', teamName: '面板联调组', memberName: '前端开发'),
      ]
      ..teams = [TeamSummary.fromJson(teamJson)];

    await tester.pumpWidget(
      _app(
        Builder(
          builder: (context) => GestureDetector(
            onTap: () => showTeamGroupContextMenu(
              context: context,
              at: const Offset(40, 40),
              area: null,
              space: space,
              team: space.teams.first,
              sessions: space.sessions,
              folded: false,
              onOpenLeaderSession: (_) => false,
              onOpenSession: (_) {},
              onToggleFold: () {},
            ),
            child: const SizedBox.expand(child: Center(child: Text('触发'))),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('触发'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('查看面板'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(SessionRequests.instance.takePanel('s-lead'), isNull);

    // 打開選單後、點擊前若統籌會話已從清單消失，點擊時重新核對不登記請求。
    await tester.tap(find.text('触发'));
    await tester.pumpAndSettle();
    space.sessions = [_session(id: 's-fe', title: '前端开发', agent: 'codex', teamId: 't-dash', teamName: '面板联调组')];
    await tester.tap(find.text('查看面板'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(SessionRequests.instance.takePanel('s-lead'), isNull);

    // 2) 完整 WorkspacePage 端對端驗證：右鍵團隊列點「查看面板」切進統籌會話並打開「面板 → 概览」。
    final api = PagesApi({
      'GET /teams/t-dash': (_, _) => {
        'summary': teamJson,
        'tasks': const <Object?>[],
        'events': const <Object?>[],
        'hasOlder': false,
      },
      'GET /teams/t-dash/dashboard': (_, _) => {
        'team': {'id': 't-dash', 'name': '面板联调组', 'projectName': 'tap-code'},
        'window': {'preset': '7d', 'from': testNow - 7 * 86400000, 'to': testNow, 'bucket': 'day'},
        'generatedAt': testNow,
        'headline': {
          'tasksTotal': 0,
          'tasksDone': 0,
          'tasksOpen': 0,
          'tasksBlocked': 0,
          'openIncidents': 0,
          'verifyPassRate': null,
          'avgReworkRounds': null,
        },
        'progress': const <Object?>[],
        'openTasks': const <Object?>[],
        'incidents': const <Object?>[],
        'gantt': const <Object?>[],
        'verifyTrend': const <Object?>[],
        'reviews': const <Object?>[],
        'flaky': const <Object?>[],
        'durations': const <Object?>[],
        'verifyTurnaround': const <Object?>[],
        'resources': const <Object?>[],
        'members': const <Object?>[],
      },
    });
    final workspace = PagesWorkspace(api);
    workspace.space.capabilities = {...workspace.space.capabilities, 'teamDashboard': true};
    workspace.space.projects = const [Project(id: 'p1', name: 'tap-code', path: '/srv/tap-code')];
    workspace.space.teams = [TeamSummary.fromJson(teamJson)];
    workspace.space.sessions = [
      _session(id: 'n-run', title: '常规会话'),
      _session(id: 's-lead', title: '面板联调组-统筹', teamId: 't-dash', teamName: '面板联调组', memberName: '统筹'),
      _session(
        id: 's-fe',
        title: '面板联调组-前端开发',
        agent: 'codex',
        teamId: 't-dash',
        teamName: '面板联调组',
        memberName: '前端开发',
      ),
    ];

    await tester.pumpWidget(_app(WorkspacePage(workspace: workspace, prefs: Prefs.memory())));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    await tester.tapAt(tester.getCenter(find.text('面板联调组').first), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    expect(find.text('查看面板'), findsOneWidget);
    await tester.tap(find.text('查看面板'), kind: PointerDeviceKind.mouse);
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    // 已進入統籌會話的「面板」分頁並顯示「概览」子頁籤。
    expect(find.text('面板'), findsOneWidget);
    expect(find.text('概览'), findsOneWidget);
    expect(find.text('质量'), findsOneWidget);
    expect(find.text('效率与资源'), findsOneWidget);
    // 成员分頁帶「活跃／总数」，例如「成员 1/2」。
    expect(find.textContaining(RegExp(r'^成员 \d+/\d+$')), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('未啟用 teamDashboard 或統籌未啟動時，團隊列右鍵不顯示「查看面板」', (tester) async {
    tester.view.physicalSize = const Size(520, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final space = _FakeSpace(_FakeApi())
      ..loaded = true
      ..projectsLoaded = true
      ..link = Link.online
      ..capabilities = {'teamDashboard': true}
      ..projects = const [Project(id: 'p1', name: 'tap-code', path: '/srv/tap-code')]
      ..sessions = const []
      ..teams = [
        TeamSummary.fromJson(
          _teamJson(id: 't-standby', name: '待启动组', leaderSessionId: 'pending:1', leaderStandby: true),
        ),
      ];
    final workspace = _FakeWorkspace(space);

    await tester.pumpWidget(
      _app(
        Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 272,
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

    await tester.tapAt(tester.getCenter(find.text('待启动组')), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    expect(find.text('打开团队'), findsOneWidget);
    expect(find.text('查看面板'), findsNothing);
    expect(find.text('团队设置…'), findsOneWidget);
  });

  testWidgets('降級簡易團隊列與成員列：子集與完整成員列一致、帶團隊影響確認文案、移除中說明放 note', (tester) async {
    tester.view.physicalSize = const Size(520, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    // 驗證移除中說明位於 note（非右側等寬 hint）。
    final removingEntries = fallbackTeamGroupMenuEntries(
      folded: false,
      projectRemoving: true,
      onOpenTeam: () {},
      onToggleFold: () {},
    );
    expect(removingEntries.first.disabled, isTrue);
    expect(removingEntries.first.note, '所属项目正在移除');
    expect(removingEntries.first.hint, isNull);

    // 降級成員選單單元檢查：後端不送 teamRole 時走中性確認文案；帶 teamRole 時仍可區分統籌與一般成員。
    final noRoleEntries = fallbackTeamMemberMenuEntries(
      session: _session(id: 's-fb-unknown', title: '降级统筹', teamId: 't-fb', teamName: '降级开发组', memberName: '统筹'),
      memberLabel: '统筹',
      activeId: null,
      onEnterSession: () {},
      onEndSession: () {},
      onDeleteSession: () {},
    );
    final noRoleEnd = noRoleEntries.firstWhere((e) => e.id == 'team-end').danger!.confirm;
    final noRoleDelete = noRoleEntries.firstWhere((e) => e.id == 'team-delete').danger!.confirm;
    expect(noRoleEnd, contains('相关团队协作或进行中的任务将受影响'));
    expect(noRoleEnd, isNot(contains('通知统筹')));
    expect(noRoleEnd, isNot(contains('统筹恢复后送达')));
    expect(noRoleDelete, contains('该团队成员席位将回到待启动状态'));
    expect(noRoleDelete, isNot(contains('通知统筹')));
    expect(noRoleDelete, isNot(contains('统筹将回到待启动状态')));

    final leaderRoleEntries = fallbackTeamMemberMenuEntries(
      session: _session(
        id: 's-fb-leader-role',
        title: '统筹',
        teamId: 't-fb',
        teamName: '降级开发组',
        memberName: '统筹',
        teamRole: 'leader',
      ),
      memberLabel: '统筹',
      activeId: null,
      onEnterSession: () {},
      onEndSession: () {},
      onDeleteSession: () {},
    );
    expect(leaderRoleEntries.firstWhere((e) => e.id == 'team-end').danger!.confirm, contains('结束后成员进展将暂存，统筹恢复后送达'));
    expect(leaderRoleEntries.firstWhere((e) => e.id == 'team-delete').danger!.confirm, contains('统筹将回到待启动状态'));

    final memberRoleEntries = fallbackTeamMemberMenuEntries(
      session: _session(
        id: 's-fb-member-role',
        title: '前端开发',
        teamId: 't-fb',
        teamName: '降级开发组',
        memberName: '前端开发',
        teamRole: 'member',
      ),
      memberLabel: '前端开发',
      activeId: null,
      onEnterSession: () {},
      onEndSession: () {},
      onDeleteSession: () {},
    );
    expect(memberRoleEntries.firstWhere((e) => e.id == 'team-end').danger!.confirm, contains('进行中的任务将暂停并通知统筹'));
    expect(memberRoleEntries.firstWhere((e) => e.id == 'team-delete').danger!.confirm, contains('成员将回到待启动状态'));

    // 元件測試照正式環境後端實際會送的欄位（不含 teamRole），驗證兩列都使用中性確認文字。
    final space = _FakeSpace(_FakeApi())
      ..loaded = true
      ..projectsLoaded = true
      ..link = Link.online
      ..capabilities = {'batch': true}
      ..projects = const [Project(id: 'p1', name: 'tap-code', path: '/srv/tap-code')]
      ..sessions = [
        _session(
          id: 's-fb-lead',
          title: '降级统筹',
          teamId: 't-fb',
          teamName: '降级开发组',
          memberName: '统筹',
          seenAt: testNow,
          ageMin: 20,
        ),
        _session(
          id: 's-fb-fe',
          title: '降级前端',
          agent: 'codex',
          teamId: 't-fb',
          teamName: '降级开发组',
          memberName: '前端开发',
          seenAt: testNow - 10 * 60000,
          ageMin: 5,
        ),
      ]
      ..teams = const [];
    final workspace = _FakeWorkspace(space);
    final selected = <String>[];

    await tester.pumpWidget(
      _app(
        Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 272,
            height: 760,
            child: Sidebar(
              workspace: workspace,
              activeId: null,
              openIds: const {},
              mobile: false,
              onSelect: (s) => selected.add(s.id),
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

    // 1) 簡易團隊列右鍵出現「打开团队」「折叠成员」，可打開主會話並切換折疊。
    await tester.tapAt(tester.getCenter(find.text('降级开发组')), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    expect(find.text('打开团队'), findsOneWidget);
    expect(find.text('折叠成员'), findsOneWidget);
    await tester.tap(find.text('打开团队'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(selected.length, 1);
    expect({'s-fb-lead', 's-fb-fe'}, contains(selected.single));

    await tester.tapAt(tester.getCenter(find.text('降级开发组')), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('折叠成员'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(find.text('前端开发'), findsNothing);

    await tester.tapAt(tester.getCenter(find.text('降级开发组')), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('展开成员'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(find.text('前端开发'), findsOneWidget);

    // 2) 降級一般成員列右鍵：與完整成員列子集一致，絕不出現置顶／重命名／选择多个／隐藏／结束或删除…。
    await tester.tapAt(tester.getCenter(find.text('前端开发')), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    expect(find.text('进入会话'), findsOneWidget);
    expect(find.text('标为已读'), findsOneWidget);
    expect(find.text('管理会话…'), findsOneWidget);
    expect(find.text('结束会话…'), findsOneWidget);
    expect(find.text('删除会话…'), findsOneWidget);
    expect(find.text('置顶'), findsNothing);
    expect(find.text('重命名'), findsNothing);
    expect(find.text('选择多个'), findsNothing);
    expect(find.text('隐藏'), findsNothing);
    expect(find.text('结束或删除…'), findsNothing);

    // 降級成員列（無 teamRole）「结束会话…」與「删除会话…」均使用中性確認文字。
    await tester.tap(find.text('结束会话…'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(find.textContaining('相关团队协作或进行中的任务将受影响'), findsOneWidget);
    expect(find.textContaining('进行中的任务将暂停并通知统筹'), findsNothing);
    await tester.tap(find.text('取消'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();

    await tester.tap(find.text('删除会话…'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(find.textContaining('该团队成员席位将回到待启动状态'), findsOneWidget);
    expect(find.textContaining('进行中的任务将暂停并通知统筹'), findsNothing);
    await tester.tapAt(const Offset(500, 740));
    await tester.pumpAndSettle();
    expect(contextMenuOpen, isFalse);

    // 3) 降級統籌列（正式環境無 teamRole）右鍵：「结束会话…」與「删除会话…」亦用中性確認文案，不誤判為一般成員。
    await tester.tapAt(tester.getCenter(find.text('统筹')), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    expect(find.text('标为未读'), findsOneWidget);
    await tester.tap(find.text('结束会话…'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(find.textContaining('相关团队协作或进行中的任务将受影响'), findsOneWidget);
    expect(find.textContaining('通知统筹'), findsNothing);
    await tester.tap(find.text('取消'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除会话…'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(find.textContaining('该团队成员席位将回到待启动状态'), findsOneWidget);
    expect(find.textContaining('通知统筹'), findsNothing);
  });

  testWidgets('手機觸控長按「团队协作」標題與團隊列在列旁開啟選單，不從底部彈出', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final space = _FakeSpace(_FakeApi())
      ..loaded = true
      ..projectsLoaded = true
      ..link = Link.online
      ..projects = const [Project(id: 'p1', name: 'tap-code', path: '/srv/tap-code')]
      ..sessions = [
        _session(id: 's-lead', title: '开发组', teamId: 't1', teamName: '开发组', memberName: '统筹'),
        _session(id: 's-fe', title: '前端开发', agent: 'codex', teamId: 't1', teamName: '开发组', memberName: '前端开发'),
      ]
      ..teams = [
        TeamSummary.fromJson(_teamJson(id: 't1', name: '开发组', leaderSessionId: 's-lead', workerSessionId: 's-fe')),
      ];
    final workspace = _FakeWorkspace(space);

    await tester.pumpWidget(
      _app(
        Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 335,
            height: 844,
            child: Sidebar(
              workspace: workspace,
              activeId: null,
              openIds: const {},
              mobile: true,
              onSelect: (_) {},
              onClose: () {},
              onNew: (_) {},
              onMissing: (_) {},
              onSelectTeam: (_) {},
              onNewTeam: (_) {},
            ),
          ),
        ),
        mobile: true,
      ),
    );
    await tester.pumpAndSettle();

    // 1) 長按「团队协作」標題列彈出「新建团队协作…」且位在標題下方（非畫面底部）。
    final headerRect = tester.getRect(find.text('团队协作'));
    await tester.longPressAt(headerRect.center);
    await tester.pumpAndSettle();
    expect(find.text('新建团队协作…'), findsOneWidget);
    expect(find.text('全部折叠'), findsNothing);
    final headerMenuTop = tester.getTopLeft(find.text('新建团队协作…')).dy;
    expect(headerMenuTop, greaterThanOrEqualTo(headerRect.top));
    expect(headerMenuTop, lessThan(450));
    await tester.tapAt(const Offset(360, 700));
    await tester.pumpAndSettle();

    // 2) 長按團隊列彈出團隊選單且位在團隊列下方（非畫面底部）。
    final teamRect = tester.getRect(find.text('开发组'));
    await tester.longPressAt(teamRect.center);
    await tester.pumpAndSettle();
    expect(find.text('打开团队'), findsOneWidget);
    expect(find.text('归档团队…'), findsOneWidget);
    final teamMenuTop = tester.getTopLeft(find.text('打开团队')).dy;
    expect(teamMenuTop, greaterThanOrEqualTo(teamRect.top));
    expect(teamMenuTop, lessThan(500));
  });
}
