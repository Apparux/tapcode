// 團隊的會話不在專案資料夾裡管理與顯示，但在「历史对话」與「搜索」照樣找得到並標上團隊與成員名稱。
// 覆蓋：
// - 側欄有團隊與一般會話混在同一專案（含已結束、已隱藏、休假原統籌、臨時統籌、卸任臨時統籌、恢復接替血緣）以及僅有團隊的專案
//   （電腦 272×860 與手機 340×844、淺色與深色共 4 張黃金截圖）。
// - 「已隐藏的会话」與收起側欄 SidebarRail 不列團隊會話。
// - 「历史对话」與「搜索所有对话」及命令面板「搜索会话与操作」照樣列出團隊會話、標上「团队名 · 成员名」且點擊可開啟該會話
//   （歷史與搜尋各淺色／深色、命令面板淺色共 5 張黃金截圖）。
import 'dart:async';
import 'dart:io' show Directory, File, Platform;
import 'dart:ui' as ui;

import 'package:clock/clock.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryMouseButton;
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:tap_code/api/api.dart' show Api, ApiError;
import 'package:tap_code/api/events.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/pages/hidden_sessions.dart';
import 'package:tap_code/pages/history_list.dart';
import 'package:tap_code/pages/palette.dart';
import 'package:tap_code/pages/search_sheet.dart';
import 'package:tap_code/pages/sidebar.dart';
import 'package:tap_code/pages/sidebar_rail.dart';
import 'package:tap_code/pages/team/team_member_detail.dart'
    show TeamMemberDetail, TeamMemberRolePromptEditor, TeamMemberVacationForm, teamMemberVacationIntro;
import 'package:tap_code/pages/team/team_member_menu.dart';
import 'package:tap_code/pages/workspace.dart' show WorkspacePage;
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/session_ops.dart';
import 'package:tap_code/state/session_requests.dart';
import 'package:tap_code/state/teams.dart' show TeamController;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/context_menu.dart' show BrowserContextMenuGuard;
import 'package:tap_code/ui/controls.dart' show TapButton;
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'pages_fakes.dart';
import 'test_now.dart';

int get _now => testNow;

Session _mkSession(
  String id,
  String projectId, {
  required String title,
  String status = 'running',
  String cliState = 'idle',
  String? agentSessionId,
  String? replaces,
  int? pinnedAt,
  int? hiddenAt,
  int? seenAt,
  Map<String, Object?>? approval,
  int ageMin = 5,
}) => Session.fromJson({
  'id': id,
  'projectId': projectId,
  'title': title,
  'name': title,
  'agent': 'claude',
  'createdAt': _now - ageMin * 60000,
  'status': status,
  'agentSessionId': ?agentSessionId,
  'replaces': ?replaces,
  'pinnedAt': ?pinnedAt,
  'hiddenAt': ?hiddenAt,
  'seenAt': ?seenAt,
  'approval': ?approval,
  'activity': {'lastOutputAt': _now - ageMin * 60000},
  if (status == 'running') 'cli': {'state': cliState, 'since': _now - ageMin * 60000},
});

TeamSummary _mixedTeam() => TeamSummary.fromJson({
  'id': 'team-leave',
  'name': '统筹休假联调组',
  'projectId': 'p1',
  'autoWorktree': true,
  'status': 'active',
  'createdAt': _now - 60 * 60000,
  'updatedAt': _now - 2 * 60000,
  'primaryLeaderSessionId': 't-primary',
  'effectiveLeaderSessionId': 't-deputy',
  'actingLeader': {'sessionId': 't-deputy', 'displayName': '临时统筹', 'agent': 'claude', 'termId': 'term-2'},
  'leaderVacation': {'id': 'term-2', 'phase': 'active', 'revision': 1, 'deputySessionId': 't-deputy'},
  'members': [
    {
      'sessionId': 't-primary',
      'displayName': '原统筹',
      'role': 'leader',
      'leadershipSeat': 'primary',
      'isEffectiveLeader': false,
      'useWorktree': false,
      'sortOrder': 0,
      'agent': 'claude',
      'status': 'running',
      'liveState': 'idle',
      'vacation': {'since': _now - 30 * 60000},
    },
    {
      'sessionId': 't-deputy',
      'displayName': '临时统筹',
      'role': 'acting_leader',
      'leadershipSeat': 'deputy',
      'isEffectiveLeader': true,
      'useWorktree': false,
      'sortOrder': 1,
      'agent': 'claude',
      'status': 'running',
      'liveState': 'running',
      // 第二行寫固定的文字：沒有回覆與任務時會寫最近會話的實際時刻，截圖每次都不同。
      'progress': {'text': '接口已拆分，等待后端完成。', 'at': _now - 5 * 60000},
    },
    {
      'sessionId': 't-archived-deputy',
      'displayName': '旧临时统筹',
      'role': 'member',
      'leadershipSeat': null,
      'leadershipSeatArchived': true,
      'useWorktree': false,
      'sortOrder': 2,
      'agent': 'claude',
      'status': 'exited',
      'liveState': 'ended',
    },
    {
      'sessionId': 't-backend',
      'displayName': '后端开发',
      'role': 'member',
      'useWorktree': true,
      'sortOrder': 3,
      'agent': 'claude',
      'status': 'running',
      'liveState': 'waiting_approval',
      'pendingApprovals': 1,
      'taskCode': 'T259',
    },
    {
      'sessionId': 't-qa',
      'displayName': '测试工程师',
      'role': 'member',
      'useWorktree': true,
      'sortOrder': 4,
      'agent': 'claude',
      'status': 'exited',
      'liveState': 'ended',
    },
  ],
  'stats': {'totalTasks': 3, 'doneTasks': 1, 'runningMembers': 2, 'waitingApprovals': 1},
});

TeamSummary _teamOnlyProjectTeam() => TeamSummary.fromJson({
  'id': 'team-only',
  'name': '独立文档组',
  'projectId': 'p2',
  'autoWorktree': false,
  'status': 'active',
  'createdAt': _now - 40 * 60000,
  'updatedAt': _now - 10 * 60000,
  'members': [
    {
      'sessionId': 't-doc-lead',
      'displayName': '文档统筹',
      'role': 'leader',
      'useWorktree': false,
      'sortOrder': 0,
      'agent': 'claude',
      'status': 'running',
      'liveState': 'running',
      'progress': {'text': '安装说明已更新。', 'at': _now - 5 * 60000},
    },
  ],
  'stats': {'totalTasks': 1, 'doneTasks': 0, 'runningMembers': 1},
});

PagesWorkspace _mixedWorkspace({PagesApi? api}) {
  final workspace = PagesWorkspace(
    api ?? PagesApi({}),
    sessions: [
      // 一般會話：web-app 中 1 個執行中、1 個已結束、1 個已隱藏。
      _mkSession('n-run', 'p1', title: '修复首页卡片边距', status: 'running', cliState: 'idle', agentSessionId: 'cli-n-run'),
      _mkSession('n-end', 'p1', title: '整理暗色主题色板', status: 'exited', agentSessionId: 'cli-n-end', ageMin: 18),
      _mkSession(
        'n-hide',
        'p1',
        title: '旧的样式排查记录',
        status: 'exited',
        hiddenAt: _now - 25 * 60000,
        agentSessionId: 'cli-n-hide',
        ageMin: 30,
      ),
      // 團隊會話（同專案 p1）：含休假原統籌、臨時統籌、卸任臨時統籌、等批且置頂成員、已結束成員、恢復前被取代且已隱藏的舊會話。
      _mkSession('t-primary', 'p1', title: '统筹休假联调组-原统筹', status: 'running', agentSessionId: 'cli-t-primary'),
      _mkSession(
        't-deputy',
        'p1',
        title: '统筹休假联调组-临时统筹',
        status: 'running',
        cliState: 'busy',
        agentSessionId: 'cli-t-deputy',
      ),
      _mkSession(
        't-archived-deputy',
        'p1',
        title: '统筹休假联调组-旧临时统筹',
        status: 'exited',
        agentSessionId: 'cli-t-archived',
        ageMin: 45,
      ),
      _mkSession(
        't-backend-old',
        'p1',
        title: '统筹休假联调组-后端开发旧轮',
        status: 'exited',
        hiddenAt: _now - 20 * 60000,
        agentSessionId: 'cli-t-backend',
        ageMin: 22,
      ),
      _mkSession(
        't-backend',
        'p1',
        title: '统筹休假联调组-后端开发',
        status: 'running',
        cliState: 'waiting',
        replaces: 't-backend-old',
        pinnedAt: _now - 10 * 60000,
        approval: {'id': 'ap-1', 'tool': 'Bash', 'summary': 'cargo test'},
        agentSessionId: 'cli-t-backend',
        ageMin: 3,
      ),
      _mkSession('t-qa', 'p1', title: '统筹休假联调组-测试工程师', status: 'exited', agentSessionId: 'cli-t-qa', ageMin: 12),
      // 團隊專用專案 p2（沒有一般會話）。
      _mkSession('t-doc-lead', 'p2', title: '独立文档组-文档统筹', status: 'running', agentSessionId: 'cli-t-doc'),
    ],
  );
  workspace.space
    ..loaded = true
    ..projectsLoaded = true
    ..link = Link.online
    ..capabilities = {'batch': true, 'history': true, 'teamLeaderLeave': true}
    ..projects = const [
      Project(id: 'p1', name: 'web-app', path: '/srv/web-app'),
      Project(id: 'p2', name: 'team-only-docs', path: '/srv/team-only-docs'),
    ]
    ..teams = [_mixedTeam(), _teamOnlyProjectTeam()];
  return workspace;
}

Future<void> _saveFallbackShot(WidgetTester tester, Key key, String name) async {
  final dir = Platform.environment['TAP_SESSION_TEAM_SHOTS'];
  if (dir == null || dir.isEmpty) return;
  final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(key));
  final image = await tester.runAsync(() => boundary.toImage(pixelRatio: 2));
  final bytes = await tester.runAsync(() => image!.toByteData(format: ui.ImageByteFormat.png));
  image!.dispose();
  await tester.runAsync(() async {
    await Directory(dir).create(recursive: true);
    await File('$dir/$name.png').writeAsBytes(bytes!.buffer.asUint8List());
  });
}

Widget _sidebarApp(Widget child, {required Brightness brightness, required bool mobile}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, inner) => UiScale(
    touch: mobile,
    child: TapThemeScope(
      brightness: brightness,
      child: Builder(
        builder: (context) => ColoredBox(color: TapTheme.colorsOf(context).sidebarBg, child: inner!),
      ),
    ),
  ),
  home: child,
);

void main() {
  setUp(clearHistoryCache);

  group('側欄隔離團隊會話（電腦與手機、淺色與深色）', () {
    for (final mobile in [false, true]) {
      final device = mobile ? 'phone' : 'desktop';
      for (final brightness in lightOnly) {
        testWidgets('側欄混排專案與團隊：$device · ${brightness.name}', (tester) async {
          tester.view.physicalSize = mobile ? const Size(340, 844) : const Size(272, 860);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);

          final workspace = _mixedWorkspace();
          final selected = <String>[];
          await tester.pumpWidget(
            _sidebarApp(
              Sidebar(
                workspace: workspace,
                activeId: 'n-run',
                openIds: const {'n-run'},
                mobile: mobile,
                onSelect: (session) => selected.add(session.id),
                onClose: () {},
                onNew: (_) {},
                onMissing: (_) {},
                onHidden: () {},
                onSelectTeam: (_) {},
              ),
              brightness: brightness,
              mobile: mobile,
            ),
          );
          await tester.pumpAndSettle();

          // 專案資料夾 web-app 只列一般會話，不列任何團隊會話；純團隊專案 team-only-docs 僅出現在團隊列的工作資料夾標註，不建專案資料夾。
          expect(find.text('web-app'), findsNWidgets(2));
          expect(find.bySemanticsLabel('web-app'), findsOneWidget);
          expect(find.text('team-only-docs'), findsOneWidget);
          expect(find.bySemanticsLabel('team-only-docs'), findsNothing);
          expect(find.text('修复首页卡片边距'), findsOneWidget);
          expect(find.text('统筹休假联调组-后端开发'), findsNothing);
          expect(find.text('统筹休假联调组-原统筹'), findsNothing);
          expect(find.text('统筹休假联调组-临时统筹'), findsNothing);
          expect(find.text('统筹休假联调组-旧临时统筹'), findsNothing);
          expect(find.text('统筹休假联调组-测试工程师'), findsNothing);
          expect(find.text('独立文档组-文档统筹'), findsNothing);

          // 團隊成員的 approval／pinnedAt 不會讓它們冒進普通「等你回应」「置顶」區。
          expect(find.text('等你回应'), findsNothing);
          expect(find.text('置顶'), findsNothing);

          // 資料夾計數、「已结束」與「已隐藏」都只算一般會話（各 1 個）。
          expect(find.text('已结束 1 个'), findsOneWidget);
          expect(find.text('已隐藏 1 个'), findsOneWidget);

          // 團隊只在「团队协作」底下呈現，休假生效期間原統籌預設收合進「已休假（1）」，點在崗成員可打開其原生會話。
          expect(find.text('团队协作'), findsOneWidget);
          expect(find.text('统筹休假联调组'), findsOneWidget);
          expect(find.text('已休假（1）'), findsOneWidget);
          expect(find.text('独立文档组'), findsOneWidget);

          await expectLater(
            find.byType(MaterialApp),
            matchesGoldenFile('goldens/sidebar_team_apart_${device}_${brightness.name}.png'),
          );

          await tester.tap(find.text('后端开发'));
          await tester.pumpAndSettle();
          expect(selected, ['t-backend']);
        });
      }
    }

    testWidgets('已隐藏的会话面板與收起側欄 SidebarRail 均不列團隊會話', (tester) async {
      final workspace = _mixedWorkspace();
      await phone1x(tester);
      await tester.pumpWidget(
        pagesApp(HiddenSessions(workspace: workspace, ops: SessionOps(workspace), now: _now), Brightness.light),
      );
      await tester.pumpAndSettle();
      expect(find.text('旧的样式排查记录'), findsOneWidget);
      expect(find.text('统筹休假联调组-后端开发旧轮'), findsNothing);

      // 收起側欄只列團隊入口與一般會話（n-run），不重複列團隊成員會話。
      tester.view.physicalSize = const Size(80, 720);
      tester.view.devicePixelRatio = 1;
      await tester.pumpWidget(
        _sidebarApp(
          SidebarRail(
            workspace: workspace,
            activeId: 'n-run',
            now: _now,
            onSelect: (_) {},
            onExpand: () {},
            onNew: () {},
            onMissing: (_) {},
            onSelectTeam: (_) {},
          ),
          brightness: Brightness.light,
          mobile: false,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('团队协作：统筹休假联调组 · web-app'), findsOneWidget);
      expect(find.bySemanticsLabel('团队协作：独立文档组 · team-only-docs'), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('^修复首页卡片边距')), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('^统筹休假联调组-')), findsNothing);
      expect(find.bySemanticsLabel(RegExp('^独立文档组-')), findsNothing);
    });
  });

  group('歷史對話與搜尋保留團隊會話並標上團隊標籤', () {
    for (final brightness in lightOnly) {
      testWidgets('历史对话：標示「团队名 · 成员名」且點擊打開（${brightness.name}）', (tester) async {
        final workspace = _mixedWorkspace();
        final api = PagesApi({
          'GET /history': (uri, body) => {
            'items': [
              {
                'agent': 'claude',
                'agentSessionId': 'cli-t-backend',
                'cwd': '/srv/web-app',
                'title': '修正交接包分页契约',
                'prompt': '照第 7 节更新交接清单解析',
                'updatedAt': _now - 3 * 60000,
                'projectId': 'p1',
                'tapSessionId': 't-backend',
              },
              {
                'agent': 'claude',
                'agentSessionId': 'cli-t-primary',
                'cwd': '/srv/web-app',
                'title': '规划休假交接流程',
                'updatedAt': _now - 15 * 60000,
                'projectId': 'p1',
              },
              {
                'agent': 'claude',
                'agentSessionId': 'cli-n-run',
                'cwd': '/srv/web-app',
                'title': '修复首页卡片边距',
                'updatedAt': _now - 25 * 60000,
                'projectId': 'p1',
                'tapSessionId': 'n-run',
              },
            ],
            'truncated': false,
          },
        });
        final opened = <String>[];
        final resumed = <String>[];
        await phone1x(tester);
        await tester.pumpWidget(
          pagesApp(
            Builder(
              builder: (context) => ColoredBox(
                color: TapTheme.colorsOf(context).bg,
                child: CustomScrollView(
                  slivers: [
                    SliverPadding(
                      padding: const EdgeInsets.all(16),
                      sliver: HistoryList(
                        api: api,
                        agent: 'claude',
                        name: 'Claude Code',
                        projectId: null,
                        projects: workspace.projects,
                        sessions: workspace.sessions,
                        teams: workspace.teams,
                        onResume: (item) async => resumed.add(item.agentSessionId),
                        onOpen: opened.add,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            brightness,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('统筹休假联调组 · 后端开发'), findsOneWidget);
        expect(find.text('统筹休假联调组 · 原统筹'), findsOneWidget);
        expect(find.text('修复首页卡片边距'), findsOneWidget);

        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('goldens/history_team_badge_${brightness.name}.png'),
        );

        await tester.tap(find.text('修正交接包分页契约'));
        await tester.pumpAndSettle();
        expect(opened, ['t-backend']);
        expect(resumed, isEmpty);
      });

      testWidgets('搜索所有对话：標示「团队名 · 成员名」且點擊打開（${brightness.name}）', (tester) async {
        final workspace = _mixedWorkspace();
        final api = PagesApi({
          'GET /search': (uri, body) => {
            'conversations': [
              {
                'agent': 'claude',
                'agentSessionId': 'cli-t-backend',
                'cwd': '/srv/web-app',
                'title': '修正交接包分页契约',
                'updatedAt': _now - 3 * 60000,
                'projectId': 'p1',
                'tapSessionId': 't-backend',
                'hits': [
                  {'kind': 'prompt', 'snippet': '请更新交接包分页与 handoffStage 重读', 'start': 3, 'length': 3, 'uuid': 'u-t1'},
                ],
                'total': 1,
              },
              {
                'agent': 'claude',
                'agentSessionId': 'cli-n-run',
                'cwd': '/srv/web-app',
                'title': '修复首页卡片边距',
                'updatedAt': _now - 10 * 60000,
                'projectId': 'p1',
                'tapSessionId': 'n-run',
                'hits': [
                  {'kind': 'reply', 'snippet': '已调整交接卡片与侧栏间距', 'start': 3, 'length': 2, 'uuid': 'u-n1'},
                ],
                'total': 1,
              },
            ],
            'truncated': false,
            'indexed': 6,
          },
        });
        final opened = <String>[];
        await phone1x(tester);
        await tester.pumpWidget(
          pagesApp(
            Opener(
              open: (context) => showSearchSheet(
                context,
                space: PagesSpace(api),
                projects: workspace.projects,
                sessions: workspace.sessions,
                teams: workspace.teams,
                initial: '交接',
                onOpen: (conversation, _) => opened.add(conversation.tapSessionId ?? conversation.agentSessionId),
              ),
            ),
            brightness,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('统筹休假联调组 · 后端开发'), findsOneWidget);
        expect(find.text('修复首页卡片边距'), findsOneWidget);

        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('goldens/search_team_badge_${brightness.name}.png'),
        );

        await tester.tap(find.text('修正交接包分页契约'));
        await tester.pumpAndSettle();
        expect(opened, ['t-backend']);
      });
    }

    testWidgets('命令面板（搜索会话与操作）：可搜團隊與成員名、標示團隊標籤、點開該會話，且已隱藏只計一般會話', (tester) async {
      final workspace = _mixedWorkspace();
      final selected = <String>[];
      await phone1x(tester);
      await tester.pumpWidget(
        pagesApp(
          Opener(
            open: (context) => showPalette(
              context,
              items: paletteItems(
                workspace: workspace,
                activeId: 'n-run',
                recent: const ['n-run', 't-backend'],
                now: _now,
                onNew: () {},
                onSelect: selected.add,
                onSearch: () {},
                onHidden: () {},
              ),
            ),
          ),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();

      // 已隱藏計數只算一般會話（1 个，不含 t-backend-old）；X2(1) 起已隐藏的会话改為隨打隨出。
      await tester.enterText(find.byType(EditableText), '隐藏');
      await tester.pumpAndSettle();
      expect(find.text('已隐藏的会话'), findsOneWidget);
      expect(find.text('1 个'), findsOneWidget);

      // 依成員名或團隊名搜尋可找到團隊會話並顯示標籤。
      await tester.enterText(find.byType(EditableText), '后端开发');
      await tester.pumpAndSettle();
      expect(find.text('统筹休假联调组-后端开发'), findsOneWidget);
      expect(find.text('统筹休假联调组 · 后端开发'), findsOneWidget);

      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/palette_team_badge_light.png'));

      await tester.tap(find.text('统筹休假联调组-后端开发'));
      await tester.pumpAndSettle();
      expect(selected, ['t-backend']);
    });
  });

  group('首屏載入與防覆蓋、索引快取與等你角標口徑', () {
    test('S1：ServerSpace.start 將 /teams 併入首屏，失敗不擋；較舊 HTTP 不蓋掉新快照；S2 快取依參照命中', () async {
      final teamsGate = Completer<void>();
      final api = PagesApi({
        'GET /sessions': (_, _) => [
          {
            'id': 't-lead',
            'projectId': 'p1',
            'title': '核心组-统筹',
            'agent': 'claude',
            'createdAt': _now,
            'status': 'running',
          },
          {'id': 'n-1', 'projectId': 'p1', 'title': '一般任务', 'agent': 'claude', 'createdAt': _now, 'status': 'running'},
        ],
        'GET /projects': (_, _) => [
          {'id': 'p1', 'name': 'web-app', 'path': '/srv/web-app'},
        ],
        'GET /teams': (_, _) => {
          'teams': [
            {
              'id': 'team-a',
              'name': '核心组',
              'projectId': 'p1',
              'autoWorktree': false,
              'status': 'active',
              'createdAt': _now,
              'updatedAt': _now,
              'members': [
                {
                  'sessionId': 't-lead',
                  'displayName': '统筹',
                  'role': 'leader',
                  'useWorktree': false,
                  'sortOrder': 0,
                  'agent': 'claude',
                  'status': 'running',
                  'liveState': 'running',
                },
              ],
              'stats': const <String, Object?>{},
            },
          ],
        },
      });
      final space = PagesSpace(api);
      addTearDown(space.dispose);

      // 正常首屏：start() 完成當下 loaded == true 且 teams 已就位。
      await space.start();
      expect(space.loaded, isTrue);
      expect(space.teams.map((t) => t.id).toList(), ['team-a']);

      // Workspace.teamIndex 參照未變時回傳同一實例，更新團隊後立即重算。
      final ws = PagesWorkspace(api);
      ws.space
        ..sessions = space.sessions
        ..teams = space.teams;
      final firstIndex = ws.teamIndex;
      expect(identical(ws.teamIndex, firstIndex), isTrue);
      expect(firstIndex.containsKey('t-lead'), isTrue);
      ws.space.removeTeam('team-a');
      final secondIndex = ws.teamIndex;
      expect(identical(secondIndex, firstIndex), isFalse);
      expect(secondIndex, isEmpty);

      // 舊後端 /teams 回 404 時不阻擋首屏 loaded。
      final legacyApi = PagesApi({
        'GET /sessions': (_, _) => const <Object?>[],
        'GET /projects': (_, _) => const <Object?>[],
        'GET /teams': (_, _) => const ApiError('未找到', 404),
      });
      final legacySpace = PagesSpace(legacyApi);
      addTearDown(legacySpace.dispose);
      await legacySpace.start();
      expect(legacySpace.loaded, isTrue);
      expect(legacySpace.teams, isEmpty);

      // 模擬 /teams 慢回傳途中本機已先透過事件／putTeam 歸檔移除團隊：慢回來的舊 HTTP 不可覆寫回來。
      final slowApi = _DelayedTeamsApi(teamsGate.future);
      final slowSpace = _ControlledSpace(slowApi);
      addTearDown(slowSpace.dispose);
      final starting = slowSpace.start();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      slowSpace.putTeam(
        TeamSummary.fromJson({
          'id': 'team-old',
          'name': '旧团队',
          'projectId': 'p1',
          'autoWorktree': false,
          'status': 'active',
          'createdAt': _now,
          'updatedAt': _now,
          'members': const <Object?>[],
          'stats': const <String, Object?>{},
        }),
      );
      slowSpace.removeTeam('team-old');
      teamsGate.complete();
      await starting;
      expect(slowSpace.teams, isEmpty);
    });

    test('R3：/teams 格式錯誤或逾時不拖垮會話清單與事件連線，逾時晚到時自動補上團隊', () async {
      // 1) /teams 拋 FormatException（回傳非 JSON）時，會話清單照常載入、事件連線照常建立。
      final badFormatApi = _ThrowingTeamsApi(
        const FormatException('Unexpected character'),
        sessions: [
          {
            'id': 's-ok-1',
            'projectId': 'p1',
            'title': '正常会话',
            'agent': 'claude',
            'createdAt': _now,
            'status': 'running',
          },
        ],
      );
      final badFormatSpace = _ControlledSpace(badFormatApi);
      addTearDown(badFormatSpace.dispose);
      await badFormatSpace.start();
      expect(badFormatSpace.loaded, isTrue);
      expect(badFormatSpace.sessions.map((s) => s.id).toList(), ['s-ok-1']);
      expect(badFormatSpace.teams, isEmpty);
      expect(badFormatSpace.events, isNotNull);

      // 2) /teams 回傳型別錯誤（例如非 Map 或欄位型別異常）時同樣不拖垮首屏。
      final badTypeApi = _ThrowingTeamsApi(
        TypeError(),
        sessions: [
          {
            'id': 's-ok-2',
            'projectId': 'p1',
            'title': '正常会话2',
            'agent': 'claude',
            'createdAt': _now,
            'status': 'running',
          },
        ],
      );
      final badTypeSpace = _ControlledSpace(badTypeApi);
      addTearDown(badTypeSpace.dispose);
      await badTypeSpace.start();
      expect(badTypeSpace.loaded, isTrue);
      expect(badTypeSpace.sessions.map((s) => s.id).toList(), ['s-ok-2']);
      expect(badTypeSpace.teams, isEmpty);
      expect(badTypeSpace.events, isNotNull);

      // 3) /teams 逾時超過上限時先顯示會話清單，原請求稍後完成（epoch 未變）時補上團隊清單。
      final origTimeout = ServerSpace.initialTeamsTimeout;
      ServerSpace.initialTeamsTimeout = const Duration(milliseconds: 30);
      addTearDown(() => ServerSpace.initialTeamsTimeout = origTimeout);

      final gate = Completer<void>();
      final timeoutApi = _DelayedTeamsApi(
        gate.future,
        sessions: [
          {
            'id': 's-fast',
            'projectId': 'p1',
            'title': '首屏先到',
            'agent': 'claude',
            'createdAt': _now,
            'status': 'running',
          },
        ],
      );
      final timeoutSpace = _ControlledSpace(timeoutApi);
      addTearDown(timeoutSpace.dispose);

      await timeoutSpace.start();
      // /teams 尚未完成，但會話清單與事件連線已就緒。
      expect(timeoutSpace.loaded, isTrue);
      expect(timeoutSpace.sessions.map((s) => s.id).toList(), ['s-fast']);
      expect(timeoutSpace.teams, isEmpty);
      expect(timeoutSpace.events, isNotNull);

      // 原請求稍後到達，自動補上團隊清單並觸發監聽通知。
      var notified = 0;
      timeoutSpace.addListener(() => notified++);
      gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(timeoutSpace.teams.map((t) => t.id).toList(), ['team-old']);
      expect(notified, greaterThan(0));
    });

    testWidgets('S3：手機選單「在等你」角標按 X5(1) 聚合團隊待批告警與一般可見會話，不重複計算成員會話', (tester) async {
      await phone1x(tester);
      final workspace = _mixedWorkspace();
      // _mixedWorkspace 有 1 個團隊待批告警（team-leave 的 t-backend），一般會話 n-run 無等批：
      // 聚合後角標顯示 1 个在等你（不把成員會話同時算作一般會話造成重複計數）。
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: testSans),
          builder: (context, child) => UiScale(
            touch: true,
            child: TapThemeScope(brightness: Brightness.light, child: child!),
          ),
          home: WorkspacePage(workspace: workspace, prefs: Prefs.memory()),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.bySemanticsLabel(RegExp(r'1 个在等你')), findsOneWidget);

      // 新增一個一般會話等審批：角標累加為 2 个在等你。
      workspace.space.sessions = [
        ...workspace.space.sessions,
        _mkSession(
          'n-wait',
          'p1',
          title: '等待批准的一般会话',
          status: 'running',
          cliState: 'waiting',
          approval: {'id': 'ap-n1', 'tool': 'Bash', 'summary': 'npm test'},
        ),
      ];
      workspace.space.notifyListeners();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.bySemanticsLabel(RegExp(r'2 个在等你')), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });
  });

  group('側欄團隊成員右鍵選單、確認文案與瀏覽器原生右鍵屏蔽', () {
    test('四種成員型態的右鍵選單項目與確認框文字對照後端實際行為', () {
      const caps = {'teamVacation': true, 'teamReviews': true, 'teamLeaderLeave': true};
      final teamActiveLeave = _mixedTeam();
      final teamNormal = TeamSummary.fromJson({
        'id': 'team-norm',
        'name': '开发组',
        'projectId': 'p1',
        'autoWorktree': true,
        'status': 'active',
        'createdAt': _now,
        'updatedAt': _now,
        'members': [
          {
            'sessionId': 'lead-s',
            'displayName': '统筹',
            'role': 'leader',
            'leadershipSeat': 'primary',
            'isEffectiveLeader': true,
            'useWorktree': false,
            'sortOrder': 0,
            'agent': 'claude',
            'status': 'running',
            'liveState': 'idle',
            'rolePrompt': '负责排期',
          },
          {
            'sessionId': 'fe-s',
            'displayName': '前端开发',
            'role': 'member',
            'useWorktree': true,
            'sortOrder': 1,
            'agent': 'claude',
            'status': 'running',
            'liveState': 'idle',
            'rolePrompt': '负责界面',
          },
          {
            'sessionId': 'vac-s',
            'displayName': '休假成员',
            'role': 'member',
            'useWorktree': true,
            'sortOrder': 2,
            'agent': 'claude',
            'status': 'exited',
            'liveState': 'sleeping',
            'rolePrompt': '负责脚本',
            'vacation': {'since': _now - 60000},
          },
          {
            'sessionId': 'pending:new-1',
            'displayName': '待启动成员',
            'role': 'member',
            'useWorktree': true,
            'sortOrder': 3,
            'agent': 'claude',
            'status': 'exited',
            'liveState': 'standby',
            'rolePrompt': '',
          },
        ],
        'stats': const <String, Object?>{},
      });

      final feSession = _mkSession(
        'fe-s',
        'p1',
        title: '开发组-前端开发',
        status: 'running',
        cliState: 'idle',
        seenAt: _now - 10 * 60000,
      );
      final leadSession = _mkSession('lead-s', 'p1', title: '开发组-统筹', status: 'running', cliState: 'idle');

      // 1) 一般運行中成員（未讀）：三組齊全（不含暫未支援的修改成员名称），結束／刪除／移出確認框明確說明對團隊影響。
      final feItems = teamMemberMenuEntries(
        team: teamNormal,
        member: teamNormal.members[1],
        session: feSession,
        activeId: 'other',
        capabilities: caps,
        onEnterSession: () {},
        onOpenProcess: () {},
        onToggleRead: (_) {},
        onManageSession: () {},
        onEndSession: () {},
        onDeleteSession: () {},
        onOpenVacation: () {},
        onEndVacation: () {},
        onEditRolePrompt: () {},
        onRequestReview: () {},
        onRemoveMember: () {},
      );
      expect(feItems.map((e) => e.label).toList(), [
        '进入会话',
        '查看过程',
        '标为已读',
        '管理会话…',
        '结束会话…',
        '删除会话…',
        '休假…',
        '修改角色说明…',
        '请求评价',
        '移出成员…',
      ]);
      expect(feItems.map((e) => e.label), isNot(contains('修改成员名称')));
      final endDanger = feItems.firstWhere((e) => e.id == 'team-end').danger!;
      expect(endDanger.confirm, contains('进行中的任务将暂停并通知统筹'));
      final delDanger = feItems.firstWhere((e) => e.id == 'team-delete').danger!;
      expect(delDanger.confirm, contains('成员将回到待启动状态'));
      expect(delDanger.confirm, contains('进行中的任务将暂停并通知统筹'));
      final rmDanger = feItems.firstWhere((e) => e.id == 'team-remove').danger!;
      expect(rmDanger.confirm, contains('不再接收团队任务'));
      expect(rmDanger.confirm, contains('进行中的任务仍挂在其名下'));
      expect(rmDanger.confirm, contains('其会话不会结束，之后会回到项目文件夹'));

      // 2) 休假中成員：顯示「销假」而非「休假…」。
      final vacItems = teamMemberMenuEntries(
        team: teamNormal,
        member: teamNormal.members[2],
        session: null,
        activeId: null,
        capabilities: caps,
        onEnterSession: () {},
        onOpenProcess: () {},
        onOpenVacation: () {},
        onEndVacation: () {},
        onEditRolePrompt: () {},
        onRequestReview: () {},
        onRemoveMember: () {},
      );
      expect(vacItems.map((e) => e.label), contains('销假'));
      expect(vacItems.map((e) => e.label), isNot(contains('休假…')));

      // 3) 原統籌（未休假）：顯示「统筹休假…」，不顯示「请求评价」「移出成员…」，確認框照後端實際行為寫明暫存與自動恢復。
      final leadItems = teamMemberMenuEntries(
        team: teamNormal,
        member: teamNormal.members[0],
        session: leadSession,
        activeId: 'other',
        capabilities: caps,
        onEnterSession: () {},
        onOpenProcess: () {},
        onToggleRead: (_) {},
        onManageSession: () {},
        onEndSession: () {},
        onDeleteSession: () {},
        onOpenLeaderLeave: () {},
        onEditRolePrompt: () {},
        onRequestReview: () {},
        onRemoveMember: () {},
      );
      expect(leadItems.map((e) => e.label), contains('标为未读'));
      expect(leadItems.map((e) => e.label), contains('统筹休假…'));
      expect(leadItems.map((e) => e.label), isNot(contains('请求评价')));
      expect(leadItems.map((e) => e.label), isNot(contains('移出成员…')));
      expect(leadItems.firstWhere((e) => e.id == 'team-delete').danger!.confirm, contains('统筹将回到待启动状态'));
      expect(
        leadItems.firstWhere((e) => e.id == 'team-end').danger!.confirm,
        contains('结束后成员进展将暂存，统筹恢复后送达；向团队发送消息时将自动恢复统筹'),
      );

      // 4) 臨時統籌（休假任期 active）：顯示「统筹销假…」，不顯示「统筹休假…」「请求评价」「移出成员…」。
      final deputy = teamActiveLeave.members.firstWhere((m) => m.sessionId == 't-deputy');
      final deputyItems = teamMemberMenuEntries(
        team: teamActiveLeave,
        member: deputy,
        session: null,
        activeId: null,
        capabilities: caps,
        onEnterSession: () {},
        onOpenProcess: () {},
        onOpenLeaderLeave: () {},
        onOpenLeaderReturn: () {},
        onEditRolePrompt: () {},
        onRequestReview: () {},
        onRemoveMember: () {},
      );
      expect(deputyItems.map((e) => e.label), contains('统筹销假…'));
      expect(deputyItems.map((e) => e.label), isNot(contains('统筹休假…')));
      expect(deputyItems.map((e) => e.label), isNot(contains('请求评价')));
      expect(deputyItems.map((e) => e.label), isNot(contains('移出成员…')));

      // 5) 待啟動成員：顯示「启动并进入」，不顯示「查看过程」「管理会话…」「结束会话…」「删除会话…」。
      final standbyItems = teamMemberMenuEntries(
        team: teamNormal,
        member: teamNormal.members[3],
        session: null,
        activeId: null,
        capabilities: caps,
        onEnterSession: () {},
        onOpenProcess: () {},
        onManageSession: () {},
        onEndSession: () {},
        onDeleteSession: () {},
        onOpenVacation: () {},
        onEditRolePrompt: () {},
        onRequestReview: () {},
        onRemoveMember: () {},
      );
      expect(standbyItems.first.label, '启动并进入');
      expect(standbyItems.map((e) => e.label), isNot(contains('查看过程')));
      expect(standbyItems.map((e) => e.label), isNot(contains('管理会话…')));

      // 6) R2 目標統籌判定：統籌會話存在且可進團隊模式才回傳 ID，否則為 null（不顯示無憑證入口）。
      final teamWithActivity = TeamSummary.fromJson({
        'id': 'team-norm',
        'name': '开发组',
        'projectId': 'p1',
        'autoWorktree': true,
        'status': 'active',
        'createdAt': _now,
        'updatedAt': _now,
        'primaryLeaderSessionId': 'lead-s',
        'effectiveLeaderSessionId': 'lead-s',
        'members': [
          for (final m in teamNormal.members)
            {
              'sessionId': m.sessionId,
              'displayName': m.displayName,
              'role': m.role,
              'leadershipSeat': m.leadershipSeat,
              'isEffectiveLeader': m.isEffectiveLeader,
              'useWorktree': m.useWorktree,
              'sortOrder': m.sortOrder,
              'agent': m.agent,
              'status': m.status,
              'liveState': m.liveState,
              'activity': null,
            },
        ],
        'stats': const <String, Object?>{},
      });
      expect(leaderLeaveTargetSessionId(teamWithActivity, [leadSession]), 'lead-s');
      expect(leaderLeaveTargetSessionId(teamWithActivity, const []), isNull);
    });

    test('TeamController(autoLoad: false) 收到無關空間通知時不主動拉取團隊詳情', () async {
      var detailFetches = 0;
      final api = PagesApi({
        'GET /teams/team-quiet': (_, _) {
          detailFetches++;
          return const <String, Object?>{};
        },
      });
      final space = PagesSpace(api);
      addTearDown(space.dispose);
      space.teams = [
        TeamSummary.fromJson({
          'id': 'team-quiet',
          'name': '静默组',
          'projectId': 'p1',
          'autoWorktree': false,
          'status': 'active',
          'lastSeq': 5,
          'createdAt': _now,
          'updatedAt': _now,
          'members': const <Object?>[],
          'stats': const <String, Object?>{},
        }),
      ];
      final ctrl = TeamController(space: space, teamId: 'team-quiet', autoLoad: false);
      addTearDown(ctrl.dispose);

      // 即使伺服器推來新的 lastSeq，輕量控制器也不應自動拉全頁詳情。
      space.putTeam(
        TeamSummary.fromJson({
          'id': 'team-quiet',
          'name': '静默组',
          'projectId': 'p1',
          'autoWorktree': false,
          'status': 'active',
          'lastSeq': 9,
          'createdAt': _now,
          'updatedAt': _now,
          'members': const <Object?>[],
          'stats': const <String, Object?>{},
        }),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(detailFetches, 0);
    });

    testWidgets('R2：從側欄點擊「统筹休假…」切進統籌會話團隊分頁開啟表單，送出請求帶非空 page 與 ownerKey', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      addTearDown(SessionRequests.instance.reset);

      Map<String, dynamic>? postedLeaveBody;
      final teamJson = {
        'id': 'team-leave',
        'name': '统筹休假联调组',
        'projectId': 'p1',
        'autoWorktree': true,
        'status': 'active',
        'lastSeq': 1,
        'createdAt': _now - 60 * 60000,
        'updatedAt': _now - 2 * 60000,
        'primaryLeaderSessionId': 't-primary',
        'effectiveLeaderSessionId': 't-primary',
        'members': [
          {
            'sessionId': 't-primary',
            'displayName': '原统筹',
            'role': 'leader',
            'leadershipSeat': 'primary',
            'isEffectiveLeader': true,
            'useWorktree': false,
            'sortOrder': 0,
            'agent': 'claude',
            'status': 'running',
            'liveState': 'idle',
            'activity': null,
            'rolePrompt': '负责任务排期',
          },
          {
            'sessionId': 't-backend',
            'displayName': '后端开发',
            'role': 'member',
            'useWorktree': true,
            'sortOrder': 1,
            'agent': 'claude',
            'status': 'running',
            'liveState': 'idle',
            'activity': null,
            'rolePrompt': '负责服务端接口',
          },
        ],
        'stats': {'totalTasks': 1, 'doneTasks': 0, 'runningMembers': 2},
      };
      final api = PagesApi({
        'GET /teams/team-leave': (_, _) => {
          'summary': teamJson,
          'tasks': const <Object?>[],
          'events': const <Object?>[],
          'hasOlder': false,
        },
        'GET /teams/team-leave/leader-leave/drafts/current': (_, _) => {
          'draft': {
            'id': 'd-1',
            'direction': 'outbound',
            'state': 'ready',
            'revision': 1,
            'updatedAt': _now,
            'text': '当前正在推进 T322 联调，请临时统筹继续跟进。',
          },
        },
        'GET /agents/claude/models': (_, _) => {
          'models': [
            {'id': 'claude-opus-4', 'name': 'Opus'},
          ],
          'default': {'model': 'claude-opus-4'},
        },
        'POST /teams/team-leave/leader-leave': (_, body) {
          postedLeaveBody = (body as Map).cast<String, dynamic>();
          return {
            'summary': teamJson,
            'term': {'id': 'term-9', 'phase': 'handingOver', 'revision': 1},
          };
        },
      });
      final workspace = PagesWorkspace(api);
      workspace.space.capabilities = {
        ...workspace.space.capabilities,
        'teamVacation': true,
        'teamReviews': true,
        'teamLeaderLeave': true,
        'teamLeaderControl': true,
      };
      workspace.space.projects = [const Project(id: 'p1', name: 'web-app', path: '/srv/web-app')];
      workspace.space.teams = [TeamSummary.fromJson(teamJson)];
      workspace.space.sessions = [
        _mkSession('n-run', 'p1', title: '普通会话', status: 'running', cliState: 'idle'),
        _mkSession('t-primary', 'p1', title: '统筹休假联调组-原统筹', status: 'running', cliState: 'idle'),
        _mkSession('t-backend', 'p1', title: '统筹休假联调组-后端开发', status: 'running', cliState: 'idle'),
      ];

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

      // 右鍵點側欄「原统筹」並選「统筹休假…」。
      await tester.tapAt(tester.getCenter(find.textContaining('原统筹').first), buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      expect(find.text('统筹休假…'), findsOneWidget);
      await tester.tap(find.text('统筹休假…'), kind: PointerDeviceKind.mouse);
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      // 自動進入統籌會話並開啟統籌休假表單（開始休假按鈕可見）。
      expect(find.text('开始休假'), findsOneWidget);
      await tester.tap(find.text('开始休假'), kind: PointerDeviceKind.mouse);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(postedLeaveBody, isNotNull);
      expect(postedLeaveBody!['page'], isA<String>());
      expect((postedLeaveBody!['page'] as String).isNotEmpty, isTrue);
      expect(postedLeaveBody!['ownerKey'], isA<String>());
      expect((postedLeaveBody!['ownerKey'] as String).isNotEmpty, isTrue);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('R4：右鍵「休假…」與「修改角色说明…」直接複用詳情頁共用表單元件', (tester) async {
      tester.view.physicalSize = const Size(640, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final workspace = _mixedWorkspace();
      workspace.space.capabilities = {...workspace.space.capabilities, 'teamVacation': true, 'teamReviews': true};
      workspace.space.teams = [
        TeamSummary.fromJson({
          'id': 'team-r4',
          'name': '共用表单组',
          'projectId': 'p1',
          'autoWorktree': true,
          'status': 'active',
          'createdAt': _now,
          'updatedAt': _now,
          'members': [
            {
              'sessionId': 't-backend',
              'displayName': '后端开发',
              'role': 'member',
              'useWorktree': true,
              'sortOrder': 0,
              'agent': 'claude',
              'status': 'running',
              'liveState': 'idle',
              'rolePrompt': '负责服务端接口',
            },
          ],
          'stats': const <String, Object?>{},
        }),
      ];
      workspace.space.sessions = [
        _mkSession('t-backend', 'p1', title: '共用表单组-后端开发', status: 'running', cliState: 'idle'),
      ];

      await tester.pumpWidget(
        _sidebarApp(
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
                onHidden: () {},
                onSelectTeam: (_) {},
              ),
            ),
          ),
          brightness: Brightness.light,
          mobile: false,
        ),
      );
      await tester.pumpAndSettle();

      // 1) 開啟「休假…」：使用共用元件 TeamMemberVacationForm，含詳情頁一致的模式切換與說明文字。
      await tester.tapAt(tester.getCenter(find.text('后端开发')), buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('休假…'), kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      expect(find.byType(TeamMemberVacationForm), findsOneWidget);
      expect(find.text(teamMemberVacationIntro), findsOneWidget);
      expect(find.text('手动销假'), findsOneWidget);
      expect(find.text('定时回归'), findsOneWidget);
      await tester.tap(find.text('取消'), kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();

      // 2) 開啟「修改角色说明…」：使用共用元件 TeamMemberRolePromptEditor。
      await tester.tapAt(tester.getCenter(find.text('后端开发')), buttons: kSecondaryMouseButton);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      await tester.tap(find.text('修改角色说明…'), kind: PointerDeviceKind.mouse);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(TeamMemberRolePromptEditor), findsOneWidget);
      expect(find.text('角色说明'), findsOneWidget);
      await tester.tap(find.text('取消'), kind: PointerDeviceKind.mouse);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    });

    testWidgets('網頁版右鍵屏蔽命中範圍：側欄全區屏蔽，側欄外與表單彈層不屏蔽；團隊標題開自家選單', (tester) async {
      tester.view.physicalSize = const Size(520, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final workspace = _mixedWorkspace();
      workspace.space.capabilities = {
        ...workspace.space.capabilities,
        'teamVacation': true,
        'teamReviews': true,
        'teamLeaderLeave': true,
      };
      await tester.pumpWidget(
        _sidebarApp(
          Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 272,
              height: 760,
              child: Sidebar(
                workspace: workspace,
                activeId: 'n-run',
                openIds: const {'n-run'},
                mobile: false,
                onSelect: (_) {},
                onClose: () {},
                onNew: (_) {},
                onMissing: (_) {},
                onHidden: () {},
                onSelectTeam: (_) {},
                onNewTeam: (_) {},
              ),
            ),
          ),
          brightness: Brightness.light,
          mobile: false,
        ),
      );
      await tester.pumpAndSettle();

      // 1) 整個側欄（一般會話列、團隊成員列、專案資料夾列、團隊標題列、「团队协作」標題列、側欄內空白處）均啟用瀏覽器原生右鍵屏蔽。
      expect(BrowserContextMenuGuard.debugWouldSuppressAt(tester.getCenter(find.text('修复首页卡片边距'))), isTrue);
      expect(BrowserContextMenuGuard.debugWouldSuppressAt(tester.getCenter(find.text('后端开发'))), isTrue);
      expect(BrowserContextMenuGuard.debugWouldSuppressAt(tester.getCenter(find.text('web-app').last)), isTrue);
      final teamHeadCenter = tester.getCenter(find.text('统筹休假联调组'));
      expect(BrowserContextMenuGuard.debugWouldSuppressAt(teamHeadCenter), isTrue);
      expect(BrowserContextMenuGuard.debugWouldSuppressAt(tester.getCenter(find.text('团队协作'))), isTrue);
      expect(BrowserContextMenuGuard.debugWouldSuppressAt(const Offset(136, 650)), isTrue);

      // 2) 側欄外區域（模擬對話區／輸入框）不屏蔽瀏覽器原生右鍵。
      expect(BrowserContextMenuGuard.debugWouldSuppressAt(const Offset(450, 400)), isFalse);

      // 右鍵點團隊標題列彈出自家團隊選單（而非成員選單），點外部收起。
      await tester.tapAt(teamHeadCenter, buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      expect(find.text('打开团队'), findsOneWidget);
      expect(find.text('折叠成员'), findsOneWidget);
      expect(find.text('重命名'), findsOneWidget);
      expect(find.text('团队设置…'), findsOneWidget);
      expect(find.text('归档团队…'), findsOneWidget);
      expect(find.text('进入会话'), findsNothing);
      expect(find.text('移出成员…'), findsNothing);
      await tester.tapAt(const Offset(450, 400));
      await tester.pumpAndSettle();

      // 3) 打開表單彈層（ModalRoute 非目前路由）後，底層會話列與成員列不再屏蔽瀏覽器原生右鍵。
      final sessionCenter = tester.getCenter(find.text('修复首页卡片边距'));
      final memberCenter = tester.getCenter(find.text('后端开发'));
      await tester.tapAt(memberCenter, buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('休假…'), kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      expect(BrowserContextMenuGuard.debugWouldSuppressAt(sessionCenter), isFalse);
      await tester.tap(find.text('取消'), kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      expect(BrowserContextMenuGuard.debugWouldSuppressAt(sessionCenter), isTrue);

      // 4) TickerMode 關閉（隱藏掛著的會話）時不屏蔽。
      await tester.pumpWidget(
        _sidebarApp(
          TickerMode(
            enabled: false,
            child: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 272,
                height: 760,
                child: Sidebar(
                  workspace: workspace,
                  activeId: 'n-run',
                  openIds: const {'n-run'},
                  mobile: false,
                  onSelect: (_) {},
                  onClose: () {},
                  onNew: (_) {},
                  onMissing: (_) {},
                  onHidden: () {},
                  onSelectTeam: (_) {},
                  onNewTeam: (_) {},
                ),
              ),
            ),
          ),
          brightness: Brightness.light,
          mobile: false,
        ),
      );
      await tester.pump();
      expect(BrowserContextMenuGuard.debugWouldSuppressAt(sessionCenter), isFalse);

      // 5) 元件 dispose 後已解除登記，不再命中。
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(BrowserContextMenuGuard.debugWouldSuppressAt(sessionCenter), isFalse);
      expect(BrowserContextMenuGuard.debugWouldSuppressAt(memberCenter), isFalse);
    });

    for (final brightness in Brightness.values) {
      testWidgets('側欄團隊成員右鍵選單黃金截圖（desktop · ${brightness.name}）', (tester) async {
        tester.view.physicalSize = const Size(520, 760);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        final workspace = _mixedWorkspace();
        workspace.space.capabilities = {
          ...workspace.space.capabilities,
          'teamVacation': true,
          'teamReviews': true,
          'teamLeaderLeave': true,
        };
        // 讓「后端开发」帶 rolePrompt 且空閒未讀，以完整呈現三組選單項目。
        workspace.space.teams = [
          TeamSummary.fromJson({
            'id': 'team-leave',
            'name': '统筹休假联调组',
            'projectId': 'p1',
            'autoWorktree': true,
            'status': 'active',
            'createdAt': _now - 60 * 60000,
            'updatedAt': _now - 2 * 60000,
            'members': [
              {
                'sessionId': 't-primary',
                'displayName': '原统筹',
                'role': 'leader',
                'leadershipSeat': 'primary',
                'isEffectiveLeader': true,
                'useWorktree': false,
                'sortOrder': 0,
                'agent': 'claude',
                'status': 'running',
                'liveState': 'idle',
                'rolePrompt': '负责任务排期',
              },
              {
                'sessionId': 't-backend',
                'displayName': '后端开发',
                'role': 'member',
                'useWorktree': true,
                'sortOrder': 1,
                'agent': 'claude',
                'status': 'running',
                'liveState': 'idle',
                'taskCode': 'T259',
                'rolePrompt': '负责服务端接口与测试',
              },
            ],
            'stats': {'totalTasks': 3, 'doneTasks': 1, 'runningMembers': 1},
          }),
        ];
        workspace.space.sessions = [
          _mkSession('n-run', 'p1', title: '修复首页卡片边距', status: 'running', cliState: 'idle'),
          _mkSession('t-primary', 'p1', title: '统筹休假联调组-原统筹', status: 'running', cliState: 'idle'),
          _mkSession(
            't-backend',
            'p1',
            title: '统筹休假联调组-后端开发',
            status: 'running',
            cliState: 'idle',
            seenAt: _now - 10 * 60000,
          ),
        ];

        await tester.pumpWidget(
          _sidebarApp(
            Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 272,
                height: 760,
                child: Sidebar(
                  workspace: workspace,
                  activeId: 'n-run',
                  openIds: const {'n-run'},
                  mobile: false,
                  onSelect: (_) {},
                  onClose: () {},
                  onNew: (_) {},
                  onManage: (_) {},
                  onMissing: (_) {},
                  onHidden: () {},
                  onSelectTeam: (_) {},
                ),
              ),
            ),
            brightness: brightness,
            mobile: false,
          ),
        );
        await tester.pumpAndSettle();

        final memberCenter = tester.getCenter(find.text('后端开发'));
        await tester.tapAt(memberCenter, buttons: kSecondaryMouseButton);
        await tester.pumpAndSettle();

        expect(find.text('进入会话'), findsOneWidget);
        expect(find.text('查看过程'), findsOneWidget);
        expect(find.text('标为已读'), findsOneWidget);
        expect(find.text('修改成员名称'), findsNothing);
        expect(find.text('管理会话…'), findsOneWidget);
        expect(find.text('结束会话…'), findsOneWidget);
        expect(find.text('删除会话…'), findsOneWidget);
        expect(find.text('休假…'), findsOneWidget);
        expect(find.text('修改角色说明…'), findsOneWidget);
        expect(find.text('请求评价'), findsOneWidget);
        expect(find.text('移出成员…'), findsOneWidget);

        // 驗證右鍵選單打開後，連外圍遮罩也屏蔽瀏覽器原生右鍵。
        expect(BrowserContextMenuGuard.debugWouldSuppressAt(const Offset(450, 400)), isTrue);

        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('goldens/sidebar_team_member_menu_desktop_${brightness.name}.png'),
        );

        // 點擊「删除会话…」進入就地確認框，確認文案包含對團隊影響。
        await tester.tap(find.text('删除会话…'), kind: PointerDeviceKind.mouse);
        await tester.pumpAndSettle();
        expect(find.textContaining('成员将回到待启动状态'), findsOneWidget);
        expect(find.textContaining('进行中的任务将暂停并通知统筹'), findsOneWidget);
      });
    }
  });

  group('角色說明防舊覆寫、清掉殘留休假請求、統籌已結束不顯示休假入口', () {
    testWidgets('1) 角色說明未改動時保存不可按；表單開著期間別處修改則攔截覆寫並提供載入最新內容', (tester) async {
      tester.view.physicalSize = const Size(640, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      var patchCalls = 0;
      String? lastSavedPrompt;
      Map<String, Object?> makeTeamJson(String prompt) => {
        'id': 'team-rp',
        'name': '角色说明防覆盖组',
        'projectId': 'p1',
        'autoWorktree': true,
        'status': 'active',
        'lastSeq': 1,
        'createdAt': _now,
        'updatedAt': _now,
        'members': [
          {
            'sessionId': 't-backend',
            'displayName': '后端开发',
            'role': 'member',
            'useWorktree': true,
            'sortOrder': 0,
            'agent': 'claude',
            'status': 'running',
            'liveState': 'idle',
            'rolePrompt': prompt,
          },
        ],
        'stats': const <String, Object?>{},
      };

      final api = PagesApi({
        'PATCH /teams/team-rp/members/t-backend': (_, body) {
          patchCalls++;
          lastSavedPrompt = (body as Map)['rolePrompt'] as String?;
          return makeTeamJson(lastSavedPrompt ?? '');
        },
      });
      final workspace = PagesWorkspace(api);
      workspace.space.capabilities = {...workspace.space.capabilities, 'teamVacation': true, 'teamReviews': true};
      workspace.space.projects = [const Project(id: 'p1', name: 'web-app', path: '/srv/web-app')];
      workspace.space.teams = [TeamSummary.fromJson(makeTeamJson('原始角色说明'))];
      workspace.space.sessions = [
        _mkSession('t-backend', 'p1', title: '角色说明防覆盖组-后端开发', status: 'running', cliState: 'idle'),
      ];

      await tester.pumpWidget(
        _sidebarApp(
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
                onHidden: () {},
                onSelectTeam: (_) {},
              ),
            ),
          ),
          brightness: Brightness.light,
          mobile: false,
        ),
      );
      await tester.pumpAndSettle();

      // 打開側欄「修改角色说明…」。
      await tester.tapAt(tester.getCenter(find.text('后端开发')), buttons: kSecondaryMouseButton);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      await tester.tap(find.text('修改角色说明…'), kind: PointerDeviceKind.mouse);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // 1a) 尚未修改文字：「保存」不可按。
      final saveFinder = find.widgetWithText(TapButton, '保存');
      expect(tester.widget<TapButton>(saveFinder).onPressed, isNull);

      // 1b) 修改文字後，「保存」變成可按。
      final field = find.descendant(of: find.byType(TeamMemberRolePromptEditor), matching: find.byType(EditableText));
      await tester.enterText(field, '本地正在编辑的草稿');
      await tester.pump();
      expect(tester.widget<TapButton>(saveFinder).onPressed, isNotNull);

      // 1c) 表單開著期間，別處更新了角色說明：保留本地草稿不覆寫，顯示衝突提示與「加载最新内容」，且「保存」停用不送出。
      workspace.space.putTeam(TeamSummary.fromJson(makeTeamJson('统筹在别处更新后的说明')));
      await tester.pump();
      expect(find.text('角色说明已在其他位置更改'), findsOneWidget);
      expect(find.widgetWithText(TapButton, '加载最新内容'), findsOneWidget);
      expect(tester.widget<TapButton>(saveFinder).onPressed, isNull);
      expect(patchCalls, 0);

      // 1d) 點擊「加载最新内容」後，載入最新文字且衝突解除；內容未再改動時「保存」仍停用。
      await tester.tap(find.widgetWithText(TapButton, '加载最新内容'), kind: PointerDeviceKind.mouse);
      await tester.pump();
      expect(find.text('角色说明已在其他位置更改'), findsNothing);
      expect(tester.widget<EditableText>(field).controller.text, '统筹在别处更新后的说明');
      expect(tester.widget<TapButton>(saveFinder).onPressed, isNull);

      // 1e) 在最新內容基礎上再修改後，可正常保存送出 PATCH。
      await tester.enterText(field, '统筹在别处更新后的说明（补充测试要求）');
      await tester.pump();
      expect(tester.widget<TapButton>(saveFinder).onPressed, isNotNull);
      await tester.tap(saveFinder, kind: PointerDeviceKind.mouse);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(patchCalls, 1);
      expect(lastSavedPrompt, '统筹在别处更新后的说明（补充测试要求）');

      // 1f) 即使表單未收到 didUpdateWidget，保存前透過 loadLatest 偵測到遠端已變也絕不覆寫。
      var externalLatest = '基线说明';
      var directSaveCalls = 0;
      await tester.pumpWidget(
        _sidebarApp(
          TeamMemberRolePromptEditor(
            member: TeamSummary.fromJson(makeTeamJson('基线说明')).members.first,
            loadLatest: () async => externalLatest,
            onSave: (_) async => directSaveCalls++,
          ),
          brightness: Brightness.light,
          mobile: false,
        ),
      );
      await tester.pump();
      final directField = find.descendant(
        of: find.byType(TeamMemberRolePromptEditor),
        matching: find.byType(EditableText),
      );
      await tester.enterText(directField, '准备覆盖的旧草稿');
      await tester.pump();
      externalLatest = '另一设备刚保存的新说明';
      await tester.tap(find.widgetWithText(TapButton, '保存'), kind: PointerDeviceKind.mouse);
      await tester.pump();
      expect(directSaveCalls, 0);
      expect(find.text('角色说明已在其他位置更改'), findsOneWidget);
      expect(find.widgetWithText(TapButton, '加载最新内容'), findsOneWidget);
    });

    testWidgets('2) 切換到統籌會話失敗時清掉「打開休假表單」待辦請求，且超時請求自動丟棄不殘留', (tester) async {
      tester.view.physicalSize = const Size(520, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      addTearDown(SessionRequests.instance.reset);

      final teamJson = {
        'id': 'team-fail-switch',
        'name': '切换失败清理组',
        'projectId': 'p1',
        'autoWorktree': false,
        'status': 'active',
        'createdAt': _now,
        'updatedAt': _now,
        'primaryLeaderSessionId': 't-lead-gone',
        'effectiveLeaderSessionId': 't-lead-gone',
        'members': [
          {
            'sessionId': 't-lead-gone',
            'displayName': '原统筹',
            'role': 'leader',
            'leadershipSeat': 'primary',
            'isEffectiveLeader': true,
            'useWorktree': false,
            'sortOrder': 0,
            'agent': 'claude',
            'status': 'running',
            'liveState': 'idle',
            'activity': null,
          },
        ],
        'stats': const <String, Object?>{},
      };
      final space = PagesSpace(PagesApi(const {}));
      addTearDown(space.dispose);
      space.capabilities = {...space.capabilities, 'teamLeaderLeave': true};
      final team = TeamSummary.fromJson(teamJson);
      final leadSession = _mkSession('t-lead-gone', 'p1', title: '切换失败清理组-原统筹', status: 'running', cliState: 'idle');
      space.teams = [team];
      space.sessions = [leadSession];

      // 2a) 打開右鍵選單後，切換統籌會話失敗（回傳 false）：待辦的 teamLeaderLeave 請求立即被清掉。
      await tester.pumpWidget(
        _sidebarApp(
          Builder(
            builder: (context) => GestureDetector(
              onTap: () => showTeamMemberContextMenu(
                context: context,
                at: const Offset(40, 40),
                area: null,
                space: space,
                team: team,
                member: team.members.first,
                session: leadSession,
                activeId: null,
                onOpenSession: (_) {},
                onOpenLeaderSession: (_) => false,
                onSelectSession: (_) {},
                onToggleRead: (_, _) async {},
                onEndSession: (_) async {},
                onDeleteSession: (_) async {},
              ),
              child: const SizedBox(width: 200, height: 200, child: Text('触发菜单')),
            ),
          ),
          brightness: Brightness.light,
          mobile: false,
        ),
      );
      await tester.tap(find.text('触发菜单'));
      await tester.pumpAndSettle();
      expect(find.text('统筹休假…'), findsOneWidget);
      await tester.tap(find.text('统筹休假…'), kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      expect(SessionRequests.instance.takePanel('t-lead-gone'), isNull);

      // 2b) 請求超過有效期限未被取走時，下次 takePanel 自動丟棄，不突然跳出表單。
      final t0 = DateTime(2026, 12, 8, 12, 0, 0);
      withClock(Clock.fixed(t0), () {
        SessionRequests.instance.requestPanel('t-lead-ttl', PanelRequest.teamLeaderLeave);
      });
      withClock(Clock.fixed(t0.add(SessionRequests.leaderSheetRequestTtl + const Duration(seconds: 1))), () {
        expect(SessionRequests.instance.takePanel('t-lead-ttl'), isNull);
      });
    });

    testWidgets('3) 統籌會話已結束時，側欄與團隊分頁入口均照同一規則不顯示「统筹休假／销假」', (tester) async {
      tester.view.physicalSize = const Size(420, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      const caps = {'teamLeaderLeave': true, 'teamVacation': true, 'teamReviews': true};
      final endedLeaderTeam = TeamSummary.fromJson({
        'id': 'team-ended-lead',
        'name': '统筹已结束组',
        'projectId': 'p1',
        'autoWorktree': false,
        'status': 'active',
        'createdAt': _now,
        'updatedAt': _now,
        'primaryLeaderSessionId': 'lead-ended',
        'effectiveLeaderSessionId': 'lead-ended',
        'members': [
          {
            'sessionId': 'lead-ended',
            'displayName': '架构统筹',
            'role': 'leader',
            'leadershipSeat': 'primary',
            'isEffectiveLeader': true,
            'useWorktree': false,
            'sortOrder': 0,
            'agent': 'claude',
            'status': 'exited',
            'liveState': 'ended',
            'activity': null,
          },
        ],
        'stats': const <String, Object?>{},
      });
      final endedLeaderSession = _mkSession('lead-ended', 'p1', title: '统筹已结束组-架构统筹', status: 'exited');

      // 3a) 共用規則與側欄選單：統籌已結束時回傳 true／null，不出現「统筹休假…」。
      expect(isEffectiveLeaderSessionEnded(endedLeaderTeam, sessions: [endedLeaderSession]), isTrue);
      expect(leaderLeaveTargetSessionId(endedLeaderTeam, [endedLeaderSession]), isNull);
      final menuItems = teamMemberMenuEntries(
        team: endedLeaderTeam,
        member: endedLeaderTeam.members.first,
        session: endedLeaderSession,
        activeId: null,
        capabilities: caps,
        onEnterSession: () {},
        onOpenLeaderLeave: () {},
        onOpenLeaderReturn: () {},
      );
      expect(menuItems.map((e) => e.label), isNot(contains('统筹休假…')));
      expect(menuItems.map((e) => e.label), isNot(contains('统筹销假…')));

      // 3b) 團隊分頁成員詳情頁照同一規則：不顯示「开启休假」按鈕並提示先恢復統籌。
      await tester.pumpWidget(
        _sidebarApp(
          SizedBox(
            width: 380,
            height: 700,
            child: TeamMemberDetail(
              member: endedLeaderTeam.members.first,
              teamSummary: endedLeaderTeam,
              quota: const [],
              waking: false,
              canLeaderLeave: true,
              onBack: () {},
              onOpenSession: (_) {},
              onWakeMember: (_, {openAfter = false}) {},
              onRemoveMember: (_) {},
              onSaveRolePrompt: (_) async {},
              onOpenLeaderLeave: () {},
              onOpenLeaderReturn: () {},
            ),
          ),
          brightness: Brightness.light,
          mobile: false,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.widgetWithText(TapButton, '开启休假'), findsNothing);
      expect(find.text('统筹会话已结束，请先恢复统筹后再开启休假。'), findsOneWidget);
    });
  });

  group('會話與紀錄自帶所屬團隊欄位（/teams 很慢或失敗時首屏不閃進專案資料夾）', () {
    List<Map<String, Object?>> rawSessionsWithTeamFields() => [
      {
        'id': 'n-run',
        'projectId': 'p1',
        'title': '修复首页卡片边距',
        'name': '修复首页卡片边距',
        'agent': 'claude',
        'createdAt': _now - 5 * 60000,
        'status': 'running',
        'agentSessionId': 'cli-n-run',
        'activity': {'lastOutputAt': _now - 5 * 60000},
        'cli': {'state': 'idle', 'since': _now - 5 * 60000},
      },
      {
        'id': 'n-hide',
        'projectId': 'p1',
        'title': '旧的样式排查记录',
        'name': '旧的样式排查记录',
        'agent': 'claude',
        'createdAt': _now - 30 * 60000,
        'status': 'exited',
        'hiddenAt': _now - 25 * 60000,
        'agentSessionId': 'cli-n-hide',
        'activity': {'lastOutputAt': _now - 30 * 60000},
      },
      {
        'id': 't-primary',
        'projectId': 'p1',
        'title': '统筹休假联调组-原统筹',
        'name': '统筹休假联调组-原统筹',
        'agent': 'claude',
        'createdAt': _now - 10 * 60000,
        'status': 'running',
        'agentSessionId': 'cli-t-primary',
        'teamId': 'team-leave',
        'teamName': '统筹休假联调组',
        'memberName': '原统筹',
        'activity': {'lastOutputAt': _now - 10 * 60000},
        'cli': {'state': 'idle', 'since': _now - 10 * 60000},
      },
      {
        'id': 't-backend',
        'projectId': 'p1',
        'title': '统筹休假联调组-后端开发',
        'name': '统筹休假联调组-后端开发',
        'agent': 'claude',
        'createdAt': _now - 3 * 60000,
        'status': 'running',
        'pinnedAt': _now - 10 * 60000,
        'approval': {'id': 'ap-1', 'tool': 'Bash', 'summary': 'cargo test'},
        'agentSessionId': 'cli-t-backend',
        'teamId': 'team-leave',
        'teamName': '统筹休假联调组',
        'memberName': '后端开发',
        'activity': {'lastOutputAt': _now - 3 * 60000},
        'cli': {'state': 'waiting', 'since': _now - 3 * 60000},
      },
      {
        'id': 't-hide',
        'projectId': 'p1',
        'title': '统筹休假联调组-后端旧轮',
        'name': '统筹休假联调组-后端旧轮',
        'agent': 'claude',
        'createdAt': _now - 22 * 60000,
        'status': 'exited',
        'hiddenAt': _now - 20 * 60000,
        'agentSessionId': 'cli-t-backend',
        'teamId': 'team-leave',
        'teamName': '统筹休假联调组',
        'memberName': '后端开发',
        'activity': {'lastOutputAt': _now - 22 * 60000},
      },
      {
        'id': 't-doc-lead',
        'projectId': 'p2',
        'title': '独立文档组-文档统筹',
        'name': '独立文档组-文档统筹',
        'agent': 'claude',
        'createdAt': _now - 6 * 60000,
        'status': 'running',
        'agentSessionId': 'cli-t-doc',
        'teamId': 'team-docs',
        'teamName': '独立文档组',
        'memberName': '文档统筹',
        'activity': {'lastOutputAt': _now - 6 * 60000},
        'cli': {'state': 'idle', 'since': _now - 6 * 60000},
      },
    ];

    List<Map<String, Object?>> rawProjects() => const [
      {'id': 'p1', 'name': 'web-app', 'path': '/srv/web-app'},
      {'id': 'p2', 'name': 'team-only-docs', 'path': '/srv/team-only-docs'},
    ];

    testWidgets('/teams 很慢逾時時，首屏專案資料夾、置頂、等你回應與已隱藏均不出現團隊會話，晚到後平滑補上團隊區塊', (tester) async {
      final origTimeout = ServerSpace.initialTeamsTimeout;
      ServerSpace.initialTeamsTimeout = const Duration(milliseconds: 30);
      addTearDown(() => ServerSpace.initialTeamsTimeout = origTimeout);

      final teamsGate = Completer<void>();
      final api = PagesApi({
        'GET /sessions': (_, _) => rawSessionsWithTeamFields(),
        'GET /projects': (_, _) => rawProjects(),
        'GET /info': (_, _) => {
          'agents': const <Object?>[],
          'capabilities': {'batch': true, 'history': true, 'sessionTeam': true},
        },
      });
      final slowApi = _CustomDelayedTeamsApi(
        api,
        teamsGate.future,
        teamsPayload: {
          'teams': [
            {
              'id': 'team-leave',
              'name': '统筹休假联调组',
              'projectId': 'p1',
              'autoWorktree': true,
              'status': 'active',
              'createdAt': _now - 60 * 60000,
              'updatedAt': _now - 2 * 60000,
              'members': [
                {
                  'sessionId': 't-primary',
                  'displayName': '原统筹',
                  'role': 'leader',
                  'useWorktree': false,
                  'sortOrder': 0,
                  'agent': 'claude',
                  'status': 'running',
                  'liveState': 'idle',
                },
                {
                  'sessionId': 't-backend',
                  'displayName': '后端开发',
                  'role': 'member',
                  'useWorktree': true,
                  'sortOrder': 1,
                  'agent': 'claude',
                  'status': 'running',
                  'liveState': 'waiting_approval',
                },
              ],
              'stats': const <String, Object?>{},
            },
          ],
        },
      );
      final workspace = PagesWorkspace(slowApi);
      workspace.space.loaded = false;
      addTearDown(workspace.space.dispose);

      await tester.runAsync(() => workspace.space.start());
      // 此刻 /teams 已逾時、尚未完成（teams 為空），但會話清單已載入。
      expect(workspace.space.loaded, isTrue);
      expect(workspace.space.teams, isEmpty);

      tester.view.physicalSize = const Size(272, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final selected = <String>[];
      await tester.pumpWidget(
        _sidebarApp(
          Sidebar(
            workspace: workspace,
            activeId: 'n-run',
            openIds: const {'n-run'},
            mobile: false,
            onSelect: (session) => selected.add(session.id),
            onClose: () {},
            onNew: (_) {},
            onMissing: (_) {},
            onHidden: () {},
            onSelectTeam: (_) {},
          ),
          brightness: Brightness.light,
          mobile: false,
        ),
      );
      await tester.pump();

      // 首屏第一幀：一般會話正常顯示，所有團隊會話與純團隊專案均不出現在專案資料夾、置頂或等你回應；
      // 同時「团队协作」區塊先依會話自帶的 teamName 與 memberName 顯示簡易團隊分組與所屬資料夾標註，點擊可開啟會話。
      expect(find.text('web-app'), findsNWidgets(2));
      expect(find.bySemanticsLabel('web-app'), findsOneWidget);
      expect(find.text('修复首页卡片边距'), findsOneWidget);
      expect(find.text('team-only-docs'), findsOneWidget);
      expect(find.bySemanticsLabel('team-only-docs'), findsNothing);
      expect(find.text('统筹休假联调组-原统筹'), findsNothing);
      expect(find.text('统筹休假联调组-后端开发'), findsNothing);
      expect(find.text('独立文档组-文档统筹'), findsNothing);
      expect(find.text('等你回应'), findsNothing);
      expect(find.text('置顶'), findsNothing);
      expect(find.text('已隐藏 1 个'), findsOneWidget);
      expect(find.text('团队协作'), findsOneWidget);
      expect(find.text('统筹休假联调组'), findsOneWidget);
      expect(find.text('1 项待批 · 2 个会话'), findsOneWidget);
      expect(find.text('原统筹'), findsOneWidget);
      expect(find.text('后端开发'), findsOneWidget);
      expect(find.text('独立文档组'), findsOneWidget);
      expect(find.text('文档统筹'), findsOneWidget);

      await tester.tap(find.text('后端开发'));
      await tester.pump();
      expect(selected, ['t-backend']);

      // 慢的 /teams 回來後，team-leave 原地切換為完整的團隊分組（副標題升級為正式統計），未在 /teams 中的 team-docs 仍保留簡易分組，全程不閃。
      await tester.runAsync(() async {
        teamsGate.complete();
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('团队协作'), findsOneWidget);
      expect(find.text('统筹休假联调组'), findsOneWidget);
      expect(find.text('1 项待批 · 2 个会话'), findsNothing);
      expect(find.text('独立文档组'), findsOneWidget);
      expect(find.text('统筹休假联调组-后端开发'), findsNothing);
    });

    testWidgets('/teams 請求失敗時，側欄顯示簡易團隊分組可正常開啟團隊會話，且歷史與搜尋直接依欄位標示團隊', (tester) async {
      final api = PagesApi({
        'GET /sessions': (_, _) => rawSessionsWithTeamFields(),
        'GET /projects': (_, _) => rawProjects(),
        'GET /teams': (_, _) => const ApiError('服务暂不可用', 500),
        'GET /info': (_, _) => {
          'agents': const <Object?>[],
          'capabilities': {'batch': true, 'history': true, 'sessionTeam': true},
        },
        'GET /history': (_, _) => {
          'items': [
            {
              'agent': 'claude',
              'agentSessionId': 'cli-archived-member',
              'cwd': '/srv/web-app',
              'title': '后端历史任务记录',
              'updatedAt': _now - 5 * 60000,
              'projectId': 'p1',
              'tapSessionId': 's-old-not-in-list',
              'teamId': 'team-leave',
              'teamName': '统筹休假联调组',
              'memberName': '后端开发',
            },
          ],
          'truncated': false,
        },
        'GET /search': (_, _) => {
          'conversations': [
            {
              'agent': 'claude',
              'agentSessionId': 'cli-archived-member',
              'cwd': '/srv/web-app',
              'title': '后端历史任务记录',
              'updatedAt': _now - 5 * 60000,
              'projectId': 'p1',
              'tapSessionId': 's-old-not-in-list',
              'teamId': 'team-leave',
              'teamName': '统筹休假联调组',
              'memberName': '后端开发',
              'hits': [
                {'kind': 'prompt', 'snippet': '排查首屏团队闪烁', 'start': 2, 'length': 2, 'uuid': 'u-1'},
              ],
              'total': 1,
            },
          ],
          'truncated': false,
          'indexed': 1,
        },
      });
      final workspace = PagesWorkspace(api);
      workspace.space.loaded = false;
      addTearDown(workspace.space.dispose);

      await tester.runAsync(() => workspace.space.start());
      expect(workspace.space.loaded, isTrue);
      expect(workspace.space.teams, isEmpty);

      tester.view.physicalSize = const Size(272, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final selected = <String>[];
      await tester.pumpWidget(
        RepaintBoundary(
          key: const ValueKey('fallback-shot'),
          child: _sidebarApp(
            Sidebar(
              workspace: workspace,
              activeId: 'n-run',
              openIds: const {'n-run'},
              mobile: false,
              onSelect: (session) => selected.add(session.id),
              onClose: () {},
              onNew: (_) {},
              onMissing: (_) {},
              onHidden: () {},
              onSelectTeam: (_) {},
            ),
            brightness: Brightness.light,
            mobile: false,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await _saveFallbackShot(tester, const ValueKey('fallback-shot'), 'sidebar_fallback_team_desktop_light');

      expect(find.text('修复首页卡片边距'), findsOneWidget);
      expect(find.text('统筹休假联调组-原统筹'), findsNothing);
      expect(find.text('统筹休假联调组-后端开发'), findsNothing);
      expect(find.text('team-only-docs'), findsOneWidget);
      expect(find.bySemanticsLabel('team-only-docs'), findsNothing);
      expect(find.text('等你回应'), findsNothing);
      expect(find.text('置顶'), findsNothing);
      // /teams 讀不到時，側欄仍以簡易團隊分組顯示團隊與成員名稱，點擊標題列或成員列可開啟對應會話。
      expect(find.text('团队协作'), findsOneWidget);
      expect(find.text('统筹休假联调组'), findsOneWidget);
      expect(find.text('后端开发'), findsOneWidget);
      expect(find.text('独立文档组'), findsOneWidget);
      await tester.tap(find.text('统筹休假联调组'));
      await tester.pump();
      expect(selected, ['t-primary']);

      // 手機側欄淺色簡易團隊分組：驗證呈現並於要求截圖時輸出一份手機淺色圖。
      tester.view.physicalSize = const Size(340, 844);
      await tester.pumpWidget(
        RepaintBoundary(
          key: const ValueKey('fallback-shot-phone'),
          child: _sidebarApp(
            Sidebar(
              workspace: workspace,
              activeId: 'n-run',
              openIds: const {'n-run'},
              mobile: true,
              onSelect: (session) => selected.add(session.id),
              onClose: () {},
              onNew: (_) {},
              onMissing: (_) {},
              onHidden: () {},
              onSelectTeam: (_) {},
            ),
            brightness: Brightness.light,
            mobile: true,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('统筹休假联调组'), findsOneWidget);
      expect(find.text('独立文档组'), findsOneWidget);
      await _saveFallbackShot(tester, const ValueKey('fallback-shot-phone'), 'sidebar_fallback_team_phone_light');

      // 收起側欄 SidebarRail 在 /teams 讀不到時同樣保留簡易團隊入口按鈕。
      tester.view.physicalSize = const Size(80, 720);
      await tester.pumpWidget(
        _sidebarApp(
          SidebarRail(
            workspace: workspace,
            activeId: 'n-run',
            now: _now,
            onSelect: (session) => selected.add(session.id),
            onExpand: () {},
            onNew: () {},
            onMissing: (_) {},
            onSelectTeam: (_) {},
          ),
          brightness: Brightness.light,
          mobile: false,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.bySemanticsLabel('团队协作：统筹休假联调组 · web-app'), findsOneWidget);

      // 即使 teams 為空且 sessions 清單無該舊會話，歷史對話與搜尋仍照回傳欄位標示「统筹休假联调组 · 后端开发」。
      await phone1x(tester);
      await tester.pumpWidget(
        pagesApp(
          CustomScrollView(
            slivers: [
              SliverPadding(
                padding: const EdgeInsets.all(16),
                sliver: HistoryList(
                  api: api,
                  agent: 'claude',
                  name: 'Claude Code',
                  projectId: null,
                  projects: workspace.projects,
                  sessions: const <Session>[],
                  teams: const <TeamSummary>[],
                  onResume: (_) async {},
                  onOpen: (_) {},
                ),
              ),
            ],
          ),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('统筹休假联调组 · 后端开发'), findsOneWidget);

      await tester.pumpWidget(
        pagesApp(
          Opener(
            open: (context) => showSearchSheet(
              context,
              space: PagesSpace(api),
              projects: workspace.projects,
              sessions: const <Session>[],
              teams: const <TeamSummary>[],
              initial: '首屏',
              onOpen: (_, _) {},
            ),
          ),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('统筹休假联调组 · 后端开发'), findsOneWidget);
    });
  });
}

class _DelayedTeamsApi extends PagesApi {
  _DelayedTeamsApi(this.teamsReady, {List<Object?> sessions = const <Object?>[]})
    : super({'GET /sessions': (_, _) => sessions, 'GET /projects': (_, _) => const <Object?>[]});

  final Future<void> teamsReady;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    if (Uri.parse(path).path == '/teams') {
      await teamsReady;
      return {
        'teams': [
          {
            'id': 'team-old',
            'name': '旧团队',
            'projectId': 'p1',
            'autoWorktree': false,
            'status': 'active',
            'createdAt': _now,
            'updatedAt': _now,
            'members': const <Object?>[],
            'stats': const <String, Object?>{},
          },
        ],
      } as T;
    }
    return super.get<T>(path, wait: wait);
  }
}

class _ThrowingTeamsApi extends PagesApi {
  _ThrowingTeamsApi(this.failure, {List<Object?> sessions = const <Object?>[]})
    : super({'GET /sessions': (_, _) => sessions, 'GET /projects': (_, _) => const <Object?>[]});

  final Object failure;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    if (Uri.parse(path).path == '/teams') throw failure;
    return super.get<T>(path, wait: wait);
  }
}

class _CustomDelayedTeamsApi extends PagesApi {
  _CustomDelayedTeamsApi(PagesApi delegate, this.teamsReady, {required this.teamsPayload}) : super(delegate.routes);

  final Future<void> teamsReady;
  final Map<String, Object?> teamsPayload;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    if (Uri.parse(path).path == '/teams') {
      await teamsReady;
      return teamsPayload as T;
    }
    return super.get<T>(path, wait: wait);
  }
}

class _ControlledSpace extends ServerSpace {
  _ControlledSpace(this.fake) : super(const Server(id: 'slow', name: '慢本机', address: 'http://fake', token: 't'));

  final PagesApi fake;

  @override
  PagesApi get api => fake;
}
