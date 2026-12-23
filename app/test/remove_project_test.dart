// 移除專案容錯、逾時保留移除狀態、孤兒會話選取刪除、專案清單未載入保護與團隊成員對齊元件測試：
// - 移除專案部分失敗（409）：如實顯示錯誤訊息，已刪除的會話立即移出畫面，未刪除的一般會話與團隊成員會話仍可選取與刪除。
// - 屬於已不存在專案的孤兒會話（「已删除的项目」）：預設展開可見，右鍵與「选择多个」「删除全部会话…」均可刪除，不提供無效恢復。
// - 移除請求逾時（狀態碼 0）：保留「正在移除…」狀態並每 2 秒輪詢專案清單，不顯示「无法连接执行内核」，期間禁止點擊切換或自動恢復。
// - 正在移除期間：一般會話列、團隊成員列點擊與成員右鍵選單「进入会话」／「启动并进入」均受阻擋；移除完成後「接着之前的对话」
//   仍保留該目錄歷史項目，點擊後自動重新添加項目並照常帶上 tapSessionId 作為 replaces，由後端自動清空已刪除的過期 replaces。
// - 專案清單尚未載入（projectsLoaded == false）時：不誤判為專案已移除，不阻擋 SessionScreen 與 Restarts 恢復。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/events.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/sidebar.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/restarts.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'login_test.dart' show phone;
import 'test_now.dart';

typedef _Sent = ({String method, String path, Object? body});

int get _now => testNow;
int _ago(int minutes) => _now - minutes * 60000;

Json _makeSession(
  String id, {
  String projectId = 'p-root',
  String topic = '测试会话',
  String agent = 'codex',
  String status = 'exited',
  String? replaces,
  int? interruptedAt,
}) => {
  'id': id,
  'projectId': projectId,
  'title': 'root · $agent',
  'topic': topic,
  'agent': agent,
  'executable': agent,
  'createdAt': _ago(10),
  'status': status,
  if (status == 'exited') 'exitCode': 0,
  'interruptedAt': ?interruptedAt,
  'agentSessionId': 'conv-$id',
  'replaces': ?replaces,
  if (status == 'running') 'cli': {'state': 'idle', 'since': _ago(2)},
  if (status == 'running') 'activity': {'lastOutputAt': _ago(2)},
};

TeamSummary _makeTeam({String id = 'team-root', String projectId = 'p-root', String activeSessionId = 'm-live'}) =>
    TeamSummary.fromJson({
      'id': id,
      'name': 'Root 研发组',
      'projectId': projectId,
      'autoWorktree': false,
      'status': 'active',
      'createdAt': _ago(20),
      'updatedAt': _ago(1),
      'members': [
        {
          'sessionId': activeSessionId,
          'displayName': '后端成员',
          'role': 'member',
          'agent': 'codex',
          'liveState': 'idle',
          'useWorktree': false,
        },
        {
          'sessionId': 'pending:2',
          'displayName': '待启动成员',
          'role': 'member',
          'agent': 'claude',
          'liveState': 'standby',
          'useWorktree': false,
        },
      ],
      'stats': {
        'totalTasks': 1,
        'runningTasks': 0,
        'doneTasks': 1,
        'blockedTasks': 0,
        'pendingApprovals': 0,
        'alertCount': 0,
      },
    });

class _FakeApi extends Api {
  _FakeApi(this.sent) : super('http://fake', 't');

  final List<_Sent> sent;
  Future<Object?> Function()? onDeleteProject;
  Future<void> Function()? onFetchProjects;
  Future<void> Function()? onBatch;
  List<Json> serverSessions = [];
  List<Project> serverProjects = [];
  String? historyTapSessionId;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    if (path == '/sessions') {
      return jsonDecode(jsonEncode(serverSessions)) as T;
    }
    if (path == '/projects') {
      if (onFetchProjects != null) await onFetchProjects!();
      return jsonDecode(
        jsonEncode([
          for (final p in serverProjects) {'id': p.id, 'name': p.name, 'path': p.path},
        ]),
      ) as T;
    }
    if (path.startsWith('/history?agent=')) {
      final agent = path.substring('/history?agent='.length);
      return jsonDecode(
        jsonEncode({
          'items': [
            if (agent == 'codex')
              {
                'agentSessionId': 'hist-root-1',
                'cwd': '/root',
                'title': 'root 历史任务',
                'updatedAt': _ago(30),
                'projectId': 'p-root',
                if (historyTapSessionId != null) 'tapSessionId': historyTapSessionId,
              },
            if (agent == 'claude')
              {'agentSessionId': 'hist-other-1', 'cwd': '/srv/other', 'title': '其他目录历史任务', 'updatedAt': _ago(40)},
          ],
        }),
      ) as T;
    }
    return jsonDecode('{}') as T;
  }

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    sent.add((method: 'POST', path: path, body: body));
    if (path == '/projects') {
      final req = body! as Map;
      final created = Project(id: 'p-readded', name: req['name'] as String, path: req['path'] as String);
      serverProjects = [...serverProjects, created];
      return jsonDecode(jsonEncode({'id': created.id, 'name': created.name, 'path': created.path})) as T;
    }
    if (path == '/sessions/batch') {
      if (onBatch != null) await onBatch!();
      final req = body! as Map;
      final ids = [for (final id in req['ids'] as List) id as String];
      if (req['action'] == 'delete') {
        serverSessions.removeWhere((item) => ids.contains(item['id']));
      }
      return jsonDecode(jsonEncode({'done': ids, 'failed': const <Object>[]})) as T;
    }
    if (path == '/sessions') {
      final req = body! as Map;
      final rawReplaces = req['replaces'] as String?;
      final keptReplaces = rawReplaces != null && serverSessions.any((item) => item['id'] == rawReplaces)
          ? rawReplaces
          : null;
      final created = _makeSession(
        'launched-1',
        projectId: req['projectId'] as String,
        status: 'running',
        replaces: keptReplaces,
      );
      serverSessions = [created, ...serverSessions];
      return jsonDecode(jsonEncode(created)) as T;
    }
    return jsonDecode('{}') as T;
  }

  @override
  Future<T> delete<T>(String path) async {
    sent.add((method: 'DELETE', path: path, body: null));
    if (path.startsWith('/projects/') && onDeleteProject != null) {
      final value = await onDeleteProject!();
      return jsonDecode(jsonEncode(value)) as T;
    }
    return jsonDecode('{}') as T;
  }

  @override
  Future<T> deleteWithin<T>(String path, Duration wait) => delete<T>(path);
}

class _Space extends ServerSpace {
  _Space(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final _FakeApi fake;

  @override
  Api get api => fake;
}

class _Workspace extends Workspace {
  _Workspace({
    required List<Project> projects,
    required List<Json> sessionJsons,
    List<TeamSummary> teams = const [],
    bool projectsLoaded = true,
  }) : super(Servers(MemoryStore())) {
    api.serverProjects = [...projects];
    api.serverSessions = [...sessionJsons];
    local
      ..addListener(notifyListeners)
      ..capabilities = {'batch': true, 'history': true, 'projectEdit': true}
      ..loaded = true
      ..projectsLoaded = projectsLoaded
      ..link = Link.online
      ..projects = [...projects]
      ..teams = [...teams]
      ..sessions = [for (final j in sessionJsons) Session.fromJson(j)];
  }

  final sent = <_Sent>[];
  late final api = _FakeApi(sent);
  late final local = _Space(api);

  @override
  List<ServerSpace> get spaces => [local];

  @override
  List<ServerSpace> get relays => const [];

  @override
  List<ServerSpace> get directs => const [];
}

class _Outcome {
  final selected = <String>[];
  final selectedTeams = <String>[];
  final removed = <String>{};
  final launched = <String>[];
}

Future<_Outcome> _mountSidebar(
  WidgetTester tester,
  _Workspace workspace, {
  bool desktop = false,
  String? activeId,
  Prefs? prefs,
}) async {
  final outcome = _Outcome();
  if (desktop) {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  } else {
    await phone(tester);
  }
  Widget sidebar() => Sidebar(
    workspace: workspace,
    activeId: activeId,
    openIds: {?activeId},
    onSelect: (session) => outcome.selected.add(session.id),
    onSelectTeam: (team) => outcome.selectedTeams.add(team.id),
    onClose: () {},
    onNew: (_) {},
    onMissing: (_) {},
    onRemoved: outcome.removed.addAll,
    onLaunched: (session) => outcome.launched.add(session.id),
    prefs: prefs,
    mobile: !desktop,
  );
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans),
      builder: (context, child) => UiScale(
        touch: !desktop,
        child: TapThemeScope(
          brightness: Brightness.light,
          child: DefaultTextStyle.merge(
            style: const TextStyle(fontFamily: testSans),
            child: child!,
          ),
        ),
      ),
      home: Builder(
        builder: (context) {
          final c = TapTheme.colorsOf(context);
          return ColoredBox(
            color: c.sessionBg,
            child: Overlay(
              initialEntries: [
                OverlayEntry(
                  builder: (context) => Align(
                    alignment: Alignment.topLeft,
                    child: SizedBox(
                      width: desktop ? 272 * desktopPx : 340,
                      child: ColoredBox(color: c.bg, child: sidebar()),
                    ),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  return outcome;
}

Future<void> _close(WidgetTester tester, _Workspace workspace) async {
  workspace.local.dispose();
  await tester.pumpWidget(const SizedBox());
}

Finder _label(String text) => find.bySemanticsLabel(text);
Finder _item(String text) => _label(text).last;

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.tap(finder);
  await _settle(tester);
}

// 團隊列旁的工作資料夾標註也會寫專案名稱，右鍵要點的是專案資料夾列本身：排除團隊列（讀屏標籤以「团队 」開頭）裡的同名文字。
Finder _projectFolder(String name) {
  final inTeam = find
      .descendant(of: find.bySemanticsLabel(RegExp('^团队 ')), matching: find.text(name))
      .evaluate()
      .toSet();
  return find.byElementPredicate((e) => e.widget is Text && (e.widget as Text).data == name && !inTeam.contains(e));
}

Future<void> _rightClick(WidgetTester tester, Finder finder) async {
  final gesture = await tester.startGesture(
    tester.getCenter(finder),
    kind: PointerDeviceKind.mouse,
    buttons: kSecondaryMouseButton,
  );
  await gesture.up();
  await _settle(tester);
}

void main() {
  testWidgets('移除项目部分失败：照实显示错误，已删除会话移出侧栏，未删除会话仍可选取与删除', (tester) async {
    const rootProj = Project(id: 'p-root', name: 'root', path: '/root');
    final s0 = _makeSession('s0', topic: '旧会话零');
    final s1 = _makeSession('s1', topic: '正在运行的会话', status: 'running');
    final s2 = _makeSession('s2', topic: '接续会话二', replaces: 's0');
    final s3 = _makeSession('s3', topic: '未能删除的会话', status: 'running');
    final workspace = _Workspace(projects: [rootProj], sessionJsons: [s0, s1, s2, s3]);

    const errorMessage = '项目「root」已删除 3 个会话，仍有 1 个会话未能删除（「未能删除的会话」（s3）：数据库写入失败：数据库记录受保护），项目尚未移除';
    workspace.api.onDeleteProject = () async {
      workspace.api.serverSessions = [s3];
      throw const ApiError(errorMessage, 409, {
        'error': errorMessage,
        'removed': ['s0', 's1', 's2'],
        'failed': [
          {'id': 's3', 'title': '未能删除的会话', 'error': '数据库写入失败：数据库记录受保护'},
        ],
      });
    };

    final outcome = await _mountSidebar(tester, workspace, activeId: 's1');
    expect(find.text('正在运行的会话'), findsOneWidget);
    expect(find.text('未能删除的会话'), findsOneWidget);

    await _tap(tester, _label('root 的更多操作'));
    await _tap(tester, _item('移除项目…'));
    await tester.pump(const Duration(milliseconds: 700));
    await _tap(tester, _item('结束并移除'));

    expect(find.text(errorMessage), findsOneWidget);
    expect(outcome.removed, containsAll(['s0', 's1', 's2']));
    expect(find.text('正在运行的会话'), findsNothing);
    expect(find.text('未能删除的会话'), findsOneWidget);

    await tester.tapAt(const Offset(390, 800));
    await _settle(tester);
    await _tap(tester, _label('选择多个会话'));
    await _tap(tester, find.text('未能删除的会话'));
    await _tap(tester, _label('删除'));
    await tester.pump(const Duration(milliseconds: 700));
    await _tap(tester, find.text('结束并删除'));

    expect(
      workspace.sent.any(
        (req) =>
            req.method == 'POST' && req.path == '/sessions/batch' && ((req.body as Map)['ids'] as List).contains('s3'),
      ),
      isTrue,
    );
    expect(find.text('未能删除的会话'), findsNothing);
    await _close(tester, workspace);
  });

  testWidgets('属于已不存在项目的孤儿会话：预设展开可见，右键与选择多个均可删除，不显示恢复', (tester) async {
    final oldChain = _makeSession('old-1', projectId: 'missing-proj', topic: '旧执行记录');
    final orphanA = _makeSession('orphan-a', projectId: 'missing-proj', topic: '孤儿会话甲', replaces: 'old-1');
    final orphanB = _makeSession('orphan-b', projectId: 'missing-proj', topic: '孤儿会话乙');
    final workspace = _Workspace(
      projects: const [Project(id: 'p-other', name: 'other', path: '/srv/other')],
      sessionJsons: [oldChain, orphanA, orphanB],
    );

    final outcome = await _mountSidebar(tester, workspace, desktop: true);
    expect(find.text('已删除的项目'), findsOneWidget);
    expect(find.text('孤儿会话甲'), findsOneWidget);
    expect(find.text('孤儿会话乙'), findsOneWidget);

    await _rightClick(tester, find.text('孤儿会话甲'));
    expect(find.text('在这个项目新建会话'), findsNothing);
    expect(find.text('恢复这段对话'), findsNothing);
    expect(find.text('选择多个'), findsOneWidget);
    await _tap(tester, _item('删除会话…'));
    await tester.pump(const Duration(milliseconds: 700));
    await _tap(tester, _item('删除'));

    final firstDelete = workspace.sent.lastWhere((req) => req.path == '/sessions/batch');
    expect((firstDelete.body as Map)['ids'], containsAll(['old-1', 'orphan-a']));
    expect(find.text('孤儿会话甲'), findsNothing);

    await _rightClick(tester, find.text('已删除的项目'));
    expect(find.text('删除全部会话…'), findsOneWidget);
    await _tap(tester, _item('选择多个'));
    expect(_label('恢复'), findsNothing);
    await _tap(tester, _label('删除'));
    await tester.pump(const Duration(milliseconds: 700));
    await _tap(tester, find.text('删除').last);

    expect(find.text('孤儿会话乙'), findsNothing);
    expect(outcome.launched, isEmpty);
    await _close(tester, workspace);
  });

  testWidgets('正在移除期间阻挡一般会话与团队成员进入，移除完成后历史对话保留并可重新添加项目恢复', (tester) async {
    const rootProj = Project(id: 'p-root', name: 'root', path: '/root');
    final s1 = _makeSession('s1', topic: '移除中的会话', status: 'running');
    final teamSession = _makeSession('m-live', topic: '团队成员会话', status: 'running');
    final workspace = _Workspace(projects: [rootProj], sessionJsons: [s1, teamSession], teams: [_makeTeam()]);
    workspace.api.historyTapSessionId = 's1';
    final prefs = Prefs.memory()
      ..recentOpen = true
      ..swipeHinted = true;
    final deleteGate = Completer<Map<String, Object?>>();
    workspace.api.onDeleteProject = () => deleteGate.future;

    final outcome = await _mountSidebar(tester, workspace, desktop: true, prefs: prefs);
    await _rightClick(tester, _projectFolder('root'));
    await _tap(tester, _item('移除项目…'));
    await tester.pump(const Duration(milliseconds: 700));

    // 按下「结束并移除」，此時 DELETE 請求尚在進行中（p-root 處於正在移除狀態）。
    await tester.tap(_item('结束并移除'));
    await tester.pump();
    expect(workspace.isProjectRemoving('p-root'), isTrue);

    // 收起選單後，資料夾標示「正在移除…」，一般會話列與團隊成員列點擊均不觸發切換或自動恢復。
    await tester.tapAt(const Offset(900, 800));
    await _settle(tester);
    expect(find.text('正在移除…'), findsOneWidget);
    await tester.tap(find.text('移除中的会话'));
    await tester.pump();
    await tester.tap(find.text('后端成员'));
    await tester.pump();
    expect(outcome.selected, isEmpty);
    expect(outcome.selectedTeams, isEmpty);

    // 團隊成員右鍵選單的「进入会话」與待啟動成員的「启动并进入」在移除期間停用並顯示提示。
    await _rightClick(tester, find.text('后端成员'));
    expect(find.text('所属项目正在移除'), findsOneWidget);
    await _tap(tester, find.text('进入会话'));
    expect(outcome.selected, isEmpty);
    await tester.tapAt(const Offset(900, 800));
    await _settle(tester);

    await _rightClick(tester, find.text('待启动成员'));
    expect(find.text('所属项目正在移除'), findsOneWidget);
    await _tap(tester, find.text('启动并进入'));
    expect(workspace.sent.where((req) => req.path == '/sessions'), isEmpty);
    await tester.tapAt(const Offset(900, 800));
    await _settle(tester);

    // 完成移除後：會話移出畫面，「接着之前的对话」照承諾保留 root 歷史項目；點擊後重新添加項目並照常送出 replaces，由後端清空已刪除會話關聯。
    workspace.api.serverProjects = [];
    workspace.api.serverSessions = [];
    workspace.local.teams = const [];
    deleteGate.complete({'sessions': 2});
    await _settle(tester);

    expect(workspace.isProjectRemoving('p-root'), isFalse);
    expect(find.text('移除中的会话'), findsNothing);
    expect(find.text('root 历史任务'), findsOneWidget);
    expect(find.text('其他目录历史任务'), findsOneWidget);

    await _tap(tester, find.text('root 历史任务'));
    expect(workspace.sent.any((req) => req.method == 'POST' && req.path == '/projects'), isTrue);
    final launchReq = workspace.sent.lastWhere((req) => req.method == 'POST' && req.path == '/sessions');
    expect((launchReq.body as Map)['projectId'], 'p-readded');
    expect((launchReq.body as Map)['replaces'], 's1');
    expect(outcome.launched, ['launched-1']);
    expect(workspace.local.sessions.single.replaces, isNull);
    await _close(tester, workspace);
  });

  testWidgets('移除项目请求超时（状态码 0）：不解除正在移除、不提示无法连接执行内核，轮询至项目消失后收尾', (tester) async {
    const rootProj = Project(id: 'p-root', name: 'root', path: '/root');
    final s1 = _makeSession('s1', topic: '超时删除中的会话', status: 'running');
    final workspace = _Workspace(projects: [rootProj], sessionJsons: [s1]);
    workspace.api.onDeleteProject = () async => throw const ApiError.unreachable();

    final outcome = await _mountSidebar(tester, workspace);
    await _tap(tester, _label('root 的更多操作'));
    await _tap(tester, _item('移除项目…'));
    await tester.pump(const Duration(milliseconds: 700));
    await _tap(tester, _item('结束并移除'));

    // 狀態碼 0 時保留正在移除狀態，不顯示「无法连接执行内核」，點擊會話列不觸發恢復。
    expect(workspace.isProjectRemoving('p-root'), isTrue);
    expect(find.textContaining('无法连接执行内核'), findsNothing);
    expect(find.text('正在移除…'), findsOneWidget);
    await tester.tap(find.text('超时删除中的会话'));
    await tester.pump();
    expect(outcome.selected, isEmpty);

    // 第一次輪詢（2 秒後）後端仍在刪除，保持移除中。
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(workspace.isProjectRemoving('p-root'), isTrue);

    // 後端完成刪除，下一次輪詢（再過 2 秒）偵測到項目消失並完成收尾。
    workspace.api.serverProjects = [];
    workspace.api.serverSessions = [];
    await tester.pump(const Duration(seconds: 2));
    await _settle(tester);

    expect(workspace.isProjectRemoving('p-root'), isFalse);
    expect(outcome.removed, contains('s1'));
    expect(find.text('超时删除中的会话'), findsNothing);
    await _close(tester, workspace);
  });

  testWidgets('移除项目超时后等待时间届满项目仍在（含请求卡住）：按经过时间解除移除中状态并照实提示重新移除', (tester) async {
    ServerSpace.projectRemovalMaxWait = const Duration(seconds: 4);
    addTearDown(() => ServerSpace.projectRemovalMaxWait = const Duration(seconds: 60));

    const rootProj = Project(id: 'p-root', name: 'root', path: '/root');
    final s1 = _makeSession('s1', topic: '长耗时移除会话', status: 'running');
    final workspace = _Workspace(projects: [rootProj], sessionJsons: [s1]);
    workspace.api.onDeleteProject = () async => throw const ApiError.unreachable();
    final stuckProjects = Completer<void>();
    addTearDown(() {
      if (!stuckProjects.isCompleted) stuckProjects.complete();
    });
    workspace.api.onFetchProjects = () => stuckProjects.future;

    await _mountSidebar(tester, workspace);
    await _tap(tester, _label('root 的更多操作'));
    await _tap(tester, _item('移除项目…'));
    await tester.pump(const Duration(milliseconds: 700));
    await _tap(tester, _item('结束并移除'));

    // 即使重新讀取 `/projects` 的請求因斷線一直卡住不返回，仍按經過時間（4 秒）準時結束並提示。
    expect(workspace.isProjectRemoving('p-root'), isTrue);
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(workspace.isProjectRemoving('p-root'), isTrue);

    await tester.pump(const Duration(seconds: 2));
    await _settle(tester);
    expect(workspace.isProjectRemoving('p-root'), isFalse);
    expect(find.text('未能确认移除结果。项目仍在会话栏中时，请重新移除。'), findsOneWidget);
    stuckProjects.complete();
    await tester.pump();
    await _close(tester, workspace);
  });

  testWidgets('移除项目返回 404：仅后端「项目不存在」且重读确认已消失才当成功；「未找到该服务器」或重读未消失仍照失败显示错误', (tester) async {
    const rootProj = Project(id: 'p-root', name: 'root', path: '/root');
    final s1 = _makeSession('s1', topic: '目标项目的会话', status: 'running');
    final s2 = _makeSession('s2', topic: '已结束用于撤销列对照');
    final workspace = _Workspace(projects: [rootProj], sessionJsons: [s1, s2]);

    // 1) 轉發層返回 404「未找到该服务器」：照失敗顯示錯誤，不移走會話、不關閉目前分頁。
    workspace.api.onDeleteProject = () async => throw const ApiError('未找到该服务器', 404, {'error': '未找到该服务器'});

    final outcome = await _mountSidebar(tester, workspace, activeId: 's1');
    await _tap(tester, _label('root 的更多操作'));
    await _tap(tester, _item('移除项目…'));
    await tester.pump(const Duration(milliseconds: 700));
    await _tap(tester, _item('结束并移除'));

    expect(workspace.isProjectRemoving('p-root'), isFalse);
    expect(outcome.removed, isEmpty);
    expect(find.text('目标项目的会话'), findsOneWidget);
    expect(find.text('未找到该服务器'), findsOneWidget);

    // 收起選單後再測重讀失敗時的單行底部錯誤列：會話仍保留，且單行錯誤列高度與撤銷列高度（40 * 13 / 14）完全一致。
    await tester.tapAt(const Offset(390, 800));
    await _settle(tester);

    // 2) 後端回 404「项目不存在」，但重讀 `/projects` 失敗（連不上）：不誤判為成功收尾，照失敗顯示錯誤且保留會話。
    workspace.api.onDeleteProject = () async =>
        throw const ApiError('项目不存在', 404, {'code': 'project_not_found', 'error': '项目不存在'});
    workspace.api.onFetchProjects = () async => throw const ApiError.unreachable();

    await _tap(tester, _label('root 的更多操作'));
    await _tap(tester, _item('移除项目…'));
    await tester.pump(const Duration(milliseconds: 700));
    await _tap(tester, _item('结束并移除'));
    expect(outcome.removed, isEmpty);
    expect(find.text('目标项目的会话'), findsOneWidget);
    expect(find.text('项目不存在'), findsOneWidget);

    await tester.tapAt(const Offset(390, 800));
    await _settle(tester);

    // 對照側欄底部單行撤銷列與單行錯誤列的高度完全一致（皆為 40 * 13 / 14 ≈ 37.14）。
    workspace.api.onFetchProjects = null;
    await _tap(tester, _label('展开已结束的会话'));
    await _tap(tester, _label('隐藏 root 里 1 个已结束的会话'));
    final undoBarBox = find.ancestor(of: find.textContaining('已隐藏'), matching: find.byType(Container)).first;
    final undoHeight = tester.getSize(undoBarBox).height;
    expect(undoHeight, closeTo(40 * 13 / 14, 0.2));

    // 讓「撤销」拋出單行錯誤，核對單行錯誤提示列與撤銷列高度完全相等。
    workspace.api.onBatch = () async => throw const ApiError('撤销失败', 500, {'error': '撤销失败'});
    await _tap(tester, _label('撤销'));
    final errBarBox = find.ancestor(of: find.text('撤销失败'), matching: find.byType(Container)).first;
    expect(tester.getSize(errBarBox).height, closeTo(undoHeight, 0.01));
    workspace.api.onBatch = null;
    await _tap(tester, _label('关闭'));

    // 3) 後端回 404「项目不存在」（code: project_not_found），且重讀確認項目已不在清單中：當作成功移除收尾不報錯。
    workspace.api.onDeleteProject = () async {
      workspace.api.serverProjects = [];
      workspace.api.serverSessions = [];
      throw const ApiError('项目不存在', 404, {'code': 'project_not_found', 'error': '项目不存在'});
    };

    await _tap(tester, _label('root 的更多操作'));
    await _tap(tester, _item('移除项目…'));
    await tester.pump(const Duration(milliseconds: 700));
    await _tap(tester, _item('结束并移除'));

    expect(workspace.isProjectRemoving('p-root'), isFalse);
    expect(outcome.removed, containsAll(['s1', 's2']));
    expect(find.text('目标项目的会话'), findsNothing);
    expect(find.textContaining('移除项目失败'), findsNothing);
    await _close(tester, workspace);
  });

  testWidgets('项目清单尚未载入时不误判项目已移除，SessionScreen 与 Restarts 保留恢复能力', (tester) async {
    await phone(tester);
    final booted = _ago(5);
    final interrupted = _makeSession('s-int', topic: '重启中断会话', status: 'interrupted', interruptedAt: booted);
    final workspace = _Workspace(projects: const [], sessionJsons: [interrupted], projectsLoaded: false);
    workspace.local.bootedAt = booted;
    final session = workspace.local.sessions.single;
    final restarts = Restarts(Prefs.memory());

    // 首次預載失敗、僅事件串流送達會話（loaded == true 但 projectsLoaded == false）時，不誤判專案已移除。
    expect(workspace.local.isProjectMissing('p-root'), isFalse);
    expect(restarts.idsOf(workspace.local, null), ['s-int']);

    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans),
        builder: (context, child) => UiScale(
          touch: true,
          child: TapThemeScope(brightness: Brightness.light, child: child!),
        ),
        home: SessionScreen(
          session: session,
          space: workspace.local,
          now: _now,
          waiting: 0,
          visible: false,
          onMenu: () {},
          onMissing: (_) {},
          prefs: Prefs.memory(),
        ),
      ),
    );
    await tester.pump();
    expect(find.textContaining('所属项目已移除'), findsNothing);
    expect(find.text('恢复这段对话'), findsOneWidget);

    // 1) 正在移除期間：隱藏恢復按鈕並說明正在移除。
    workspace.local.beginRemovingProject('p-root');
    await tester.pump();
    expect(find.textContaining('所属项目正在移除。'), findsOneWidget);
    expect(find.text('恢复这段对话'), findsNothing);

    // 2) 專案清單載入完成且確實已無該專案：隱藏恢復按鈕並說明專案已移除。
    workspace.local.endRemovingProject('p-root');
    workspace.local.projectsLoaded = true;
    workspace.local.notifyListeners();
    await tester.pump();
    expect(find.textContaining('所属项目已移除，无法恢复此会话。'), findsOneWidget);
    expect(find.text('恢复这段对话'), findsNothing);
    expect(restarts.idsOf(workspace.local, null), isEmpty);
    await _close(tester, workspace);
  });
}
