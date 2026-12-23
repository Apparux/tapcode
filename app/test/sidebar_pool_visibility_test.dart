// 側欄共享資料夾與受管會話可見性元件測試：
// 1. B 端側欄：副本資料夾改用共享圖示並按優先序顯示單一狀態標記，底下每個會話列亦帶共享小圖示；無 kernelPool 能力不請求 /pool/replicas。
// 2. A 端側欄：共享資料夾顯示共享圖示與優先序標記（冲突 > 已暂停）；遠端會話在 [B 名称] 前帶小圖示並顯示未写回，本機會話不加共享圖示。
import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/events.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/servers.dart' show RemoteServer;
import 'package:tap_code/pages/sidebar.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/icon.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'test_now.dart';

typedef _Handler = FutureOr<Object?> Function(String method, String path);

class _FakeApi extends Api {
  _FakeApi(this.handler) : super('http://fake', 'token');

  final _Handler handler;
  final calls = <(String, String)>[];

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    calls.add(('GET', path));
    return (await handler('GET', path)) as T;
  }
}

class _FakeSpace extends ServerSpace {
  _FakeSpace(this.fake, {required Server server, super.relay, RemoteServer? remote}) : super(server) {
    this.remote = remote;
  }

  final _FakeApi fake;
  final _fakeListeners = <void Function(Map<String, dynamic>)>[];

  @override
  Api get api => fake;

  @override
  void listen(void Function(Map<String, dynamic> message) listener) => _fakeListeners.add(listener);

  @override
  void unlisten(void Function(Map<String, dynamic> message) listener) => _fakeListeners.remove(listener);

  void emit(Map<String, dynamic> message) {
    for (final listener in List.of(_fakeListeners)) {
      listener(message);
    }
  }

  void seed({
    Map<String, Object?> caps = const {'kernelPool': true},
    List<Project> projects = const [],
    List<Session> sessions = const [],
  }) {
    loaded = true;
    projectsLoaded = true;
    link = Link.online;
    capabilities = caps;
    this.projects = projects;
    this.sessions = sessions;
  }

  void updateSessions(List<Session> next) {
    sessions = next;
    notifyListeners();
  }
}

class _FakeWorkspace extends Workspace {
  _FakeWorkspace(this.local, {this.remotes = const []}) : super(Servers(MemoryStore())) {
    local.addListener(notifyListeners);
    for (final r in remotes) {
      r.addListener(notifyListeners);
    }
  }

  final _FakeSpace local;
  final List<_FakeSpace> remotes;

  @override
  List<ServerSpace> get spaces => [local, ...remotes];

  @override
  List<ServerSpace> get groups => remotes;

  @override
  void dispose() {
    local.removeListener(notifyListeners);
    for (final r in remotes) {
      r.removeListener(notifyListeners);
    }
    super.dispose();
  }
}

Widget _host(Workspace workspace, {bool desktop = true}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  home: UiScale(
    touch: !desktop,
    child: TapThemeScope(
      brightness: Brightness.light,
      child: SizedBox(
        width: desktop ? 280 : 390,
        height: 844,
        child: Sidebar(
          workspace: workspace,
          activeId: null,
          openIds: const {},
          onSelect: (_) {},
          onClose: () {},
          onNew: (_) {},
          onMissing: (_) {},
          onRemoved: (_) {},
          mobile: !desktop,
        ),
      ),
    ),
  ),
);

void main() {
  testWidgets('B 端側欄：副本資料夾與子會話皆標共享圖示並呈現優先序狀態；無 kernelPool 能力不查 /pool/replicas', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    // 1. 無 kernelPool 能力：完全不請求 /pool/replicas 或 /pool/shares。
    final noPoolApi = _FakeApi((_, _) => const <String, Object?>{});
    final noPoolSpace =
        _FakeSpace(
          noPoolApi,
          server: const Server(id: 'local', name: '笔记本', address: 'http://b', token: 't'),
        )..seed(
          caps: const {'kernelPool': false},
          projects: const [Project(id: 'p-1', name: 'plain', path: '/work/plain')],
        );
    final noPoolWs = _FakeWorkspace(noPoolSpace);
    addTearDown(noPoolWs.dispose);
    await tester.pumpWidget(_host(noPoolWs));
    await tester.pump(const Duration(milliseconds: 200));
    expect(noPoolApi.calls.where((c) => c.$2.startsWith('/pool/')), isEmpty);

    // 2. 開啟 kernelPool：副本資料夾顯示共享圖示與「分支不同」，底下每個會話亦帶共享小圖示，一般專案不帶。
    final bApi = _FakeApi((method, path) {
      if (path == '/pool/shares') return {'shares': <Object>[], 'writable': true};
      if (path == '/pool/replicas') {
        return {
          'writable': true,
          'servers': [
            {'id': 'srv-a', 'name': 'dev-linux', 'connected': true, 'paired': true},
          ],
          'replicas': [
            {
              'id': 'rep-1',
              'serverId': 'srv-a',
              'folderId': 'sh-1',
              'name': 'tap-code',
              'path': '/data/pool/replicas/rep-1',
              'state': 'ready',
              'serverName': 'dev-linux',
              'clonedAt': testNow - 10000,
              'branch': 'main',
              'sourceBranch': 'trunk',
              'sourceVersioned': true,
              'branchFromSource': true,
              'local': {'dirty': 1, 'ahead': 0, 'behind': 0, 'canFastForward': false, 'unrelated': false},
            },
          ],
        };
      }
      return <String, Object?>{};
    });
    final bSpace =
        _FakeSpace(
          bApi,
          server: const Server(id: 'local', name: '笔记本', address: 'http://b', token: 't'),
        )..seed(
          caps: const {'kernelPool': true},
          projects: const [
            Project(id: 'p-rep', name: 'tap-code', path: '/data/pool/replicas/rep-1'),
            Project(id: 'p-local', name: 'local-notes', path: '/work/local-notes'),
          ],
          sessions: [
            Session.fromJson({
              'id': 's-b1',
              'projectId': 'p-rep',
              'agent': 'claude',
              'status': 'running',
              'title': '副本任务一',
              'createdAt': testNow - 5000,
              'lastActivityAt': testNow - 1000,
              'seenAt': testNow,
              'poolReplicaId': 'rep-1',
            }),
            Session.fromJson({
              'id': 's-b2',
              'projectId': 'p-local',
              'agent': 'claude',
              'status': 'running',
              'title': '普通本地任务',
              'createdAt': testNow - 6000,
              'lastActivityAt': testNow - 2000,
              'seenAt': testNow,
            }),
          ],
        );
    final bWs = _FakeWorkspace(bSpace);
    addTearDown(bWs.dispose);
    await tester.pumpWidget(_host(bWs));
    await tester.pump(const Duration(milliseconds: 300));

    // 分支不同優先於未推送：只顯示 1 個「分支不同」，不出現「未推送」。
    expect(find.text('分支不同'), findsOneWidget);
    expect(find.text('未推送'), findsNothing);
    // 副本資料夾與底下會話各有 1 顆 folderTree 圖示（共 2 顆），普通專案與普通會話沒有。
    final folderTreeIcons = find.byWidgetPredicate((w) => w is TapIconView && w.icon == TapIcon.folderTree);
    expect(folderTreeIcons, findsNWidgets(2));
    expect(find.bySemanticsLabel(RegExp('由共享文件夹管理 · 来自「dev-linux」 · 分支 main')), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('tap-code，来自「dev-linux」的共享文件夹 · 分支 main · 来源已切换到 trunk')), findsOneWidget);
  });

  testWidgets('A 端側欄：共享資料夾標共享圖示與狀態；遠端會話帶小圖示與未写回，本機會話不加共享圖示', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final aApi = _FakeApi((method, path) {
      if (path == '/pool/shares') {
        return {
          'writable': true,
          'shares': [
            {
              'id': 'sh-1',
              'name': 'tap-code',
              'path': '/work/tap-code',
              'state': 'active',
              'branch': 'main',
              'versioned': true,
              'peers': ['peer-b'],
            },
            {
              'id': 'sh-2',
              'name': 'blocked-app',
              'path': '/work/blocked-app',
              'state': 'blocked',
              'blockedTx': 'tx-1',
              'branch': 'main',
              'versioned': true,
              'peers': ['peer-b'],
            },
          ],
        };
      }
      if (path == '/pool/replicas') return {'replicas': <Object>[], 'servers': <Object>[], 'writable': true};
      return <String, Object?>{};
    });
    final bApi = _FakeApi((method, path) {
      if (path == '/pool/replicas') {
        return {
          'writable': false,
          'servers': <Object>[],
          'replicas': [
            {
              'id': 'rep-1',
              'serverId': 'srv-a',
              'folderId': 'sh-1',
              'name': 'tap-code',
              'path': '/b/replicas/rep-1',
              'state': 'ready',
              'serverName': 'dev-linux',
              'clonedAt': testNow - 10000,
              'branch': 'main',
              'sourceBranch': 'main',
              'sourceVersioned': true,
              'local': {'dirty': 2, 'ahead': 0, 'behind': 0, 'canFastForward': false, 'unrelated': false},
            },
          ],
        };
      }
      return <String, Object?>{};
    });

    final aSpace =
        _FakeSpace(
          aApi,
          server: const Server(id: 'local', name: 'dev-linux', address: 'http://a', token: 'ta'),
        )..seed(
          caps: const {'kernelPool': true, 'kernelPoolReverse': true},
          projects: const [
            Project(id: 'p-1', name: 'tap-code', path: '/work/tap-code'),
            Project(id: 'p-2', name: 'blocked-app', path: '/work/blocked-app'),
          ],
          sessions: [
            Session.fromJson({
              'id': 's-local',
              'projectId': 'p-1',
              'agent': 'claude',
              'status': 'running',
              'title': '本机重构',
              'createdAt': testNow - 4000,
              'lastActivityAt': testNow - 1000,
              'seenAt': testNow,
            }),
          ],
        );
    final bRemote =
        _FakeSpace(
          bApi,
          server: const Server(id: 'local', name: 'dev-linux', address: 'http://a', token: 'ta'),
          relay: 'srv-b',
          remote: const RemoteServer(id: 'srv-b', name: '笔记本', url: 'http://b', state: 'online'),
        )..seed(
          caps: const {'kernelPool': true, 'kernelPoolReverse': true},
          projects: const [Project(id: 'p-b1', name: 'tap-code', path: '/b/replicas/rep-1', server: 'srv-b')],
          sessions: [
            Session.fromJson({
              'id': 's-remote',
              'projectId': 'p-b1',
              'server': 'srv-b',
              'ownerProjectId': 'p-1',
              'poolShareId': 'sh-1',
              'poolReplicaId': 'rep-1',
              'agent': 'claude',
              'status': 'running',
              'title': '远端任务',
              'createdAt': testNow - 3000,
              'lastActivityAt': testNow - 500,
              'seenAt': testNow,
            }),
          ],
        );

    final ws = _FakeWorkspace(aSpace, remotes: [bRemote]);
    addTearDown(ws.dispose);
    await tester.pumpWidget(_host(ws));
    await tester.pump(const Duration(milliseconds: 300));

    // 兩個共享資料夾 + 1 個遠端會話 = 3 顆 folderTree 圖示（本機會話「本机重构」沒有共享圖示）。
    final folderTreeIcons = find.byWidgetPredicate((w) => w is TapIconView && w.icon == TapIcon.folderTree);
    expect(folderTreeIcons, findsNWidgets(3));
    expect(find.text('冲突'), findsOneWidget);
    expect(find.text('未写回'), findsOneWidget);
    expect(find.text('笔记本'), findsAtLeastNWidgets(1));
    expect(find.bySemanticsLabel(RegExp('共享文件夹远程会话 · 运行于 笔记本 · 分支 main · 改动尚未写回本机')), findsOneWidget);
  });

  testWidgets('會話由忙碌轉閒或結束時僅重讀該副本（GET /pool/replicas?id=…），不重讀其他副本，並合併短時變化', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    var rep1Dirty = 0;
    Map<String, Object?> replicaJson(String id, String name, int dirty) => {
      'id': id,
      'serverId': 'srv-a',
      'folderId': 'sh-$id',
      'name': name,
      'path': '/data/pool/replicas/$id',
      'state': 'ready',
      'serverName': 'dev-linux',
      'clonedAt': testNow - 10000,
      'branch': 'main',
      'sourceBranch': 'main',
      'sourceVersioned': true,
      'local': {'dirty': dirty, 'ahead': 0, 'behind': 0, 'canFastForward': false, 'unrelated': false},
    };

    final bApi = _FakeApi((method, path) {
      if (path == '/pool/shares') return {'shares': <Object>[], 'writable': true};
      if (path == '/pool/replicas') {
        return {
          'writable': true,
          'servers': <Object>[],
          'replicas': [replicaJson('rep-1', 'tap-code', rep1Dirty), replicaJson('rep-2', 'other-repo', 0)],
        };
      }
      if (path == '/pool/replicas?id=rep-1') {
        return {
          'writable': true,
          'servers': <Object>[],
          'replicas': [replicaJson('rep-1', 'tap-code', rep1Dirty)],
        };
      }
      return <String, Object?>{};
    });

    Session makeSession({
      required String id,
      required String projectId,
      String? replicaId,
      String status = 'running',
      String cliState = 'idle',
    }) => Session.fromJson({
      'id': id,
      'projectId': projectId,
      'agent': 'claude',
      'status': status,
      'title': id == 's-1' ? '副本忙碌任务' : '普通任务',
      'createdAt': testNow - 5000,
      'lastActivityAt': testNow - 1000,
      'seenAt': testNow,
      'poolReplicaId': ?replicaId,
      'cli': {'state': cliState},
    });

    final bSpace =
        _FakeSpace(
          bApi,
          server: const Server(id: 'local', name: '笔记本', address: 'http://b', token: 't'),
        )..seed(
          caps: const {'kernelPool': true},
          projects: const [
            Project(id: 'p-1', name: 'tap-code', path: '/data/pool/replicas/rep-1'),
            Project(id: 'p-2', name: 'other-repo', path: '/data/pool/replicas/rep-2'),
            Project(id: 'p-local', name: 'local-only', path: '/work/local-only'),
          ],
          sessions: [
            makeSession(id: 's-1', projectId: 'p-1', replicaId: 'rep-1', cliState: 'busy'),
            makeSession(id: 's-plain', projectId: 'p-local', cliState: 'busy'),
          ],
        );
    final ws = _FakeWorkspace(bSpace);
    addTearDown(ws.dispose);
    await tester.pumpWidget(_host(ws));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('未推送'), findsNothing);
    bApi.calls.clear();

    // 普通非副本會話由忙轉閒：不應觸發任何 /pool/replicas 查詢。
    bSpace.updateSessions([
      makeSession(id: 's-1', projectId: 'p-1', replicaId: 'rep-1', cliState: 'busy'),
      makeSession(id: 's-plain', projectId: 'p-local', cliState: 'idle'),
    ]);
    await tester.pump(const Duration(milliseconds: 350));
    expect(bApi.calls, isEmpty);

    // 副本會話由忙轉閒，短時間內接著結束：合併成一次 GET /pool/replicas?id=rep-1，不查全量也不查 rep-2。
    rep1Dirty = 1;
    bSpace.updateSessions([
      makeSession(id: 's-1', projectId: 'p-1', replicaId: 'rep-1', cliState: 'idle'),
      makeSession(id: 's-plain', projectId: 'p-local', cliState: 'idle'),
    ]);
    await tester.pump(const Duration(milliseconds: 100));
    bSpace.updateSessions([
      makeSession(id: 's-1', projectId: 'p-1', replicaId: 'rep-1', status: 'exited', cliState: 'idle'),
      makeSession(id: 's-plain', projectId: 'p-local', cliState: 'idle'),
    ]);
    await tester.pump(const Duration(milliseconds: 350));

    expect(bApi.calls, [('GET', '/pool/replicas?id=rep-1')]);
    expect(find.text('未推送'), findsOneWidget);
  });

  testWidgets('讀取期間到達的 pool 事件不丟失：完成後自動補讀一次（副本與共享皆適用）', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final shareLoad1 = Completer<Object?>();
    final replicaLoad1 = Completer<Object?>();
    var shareLoads = 0;
    var replicaDirty = 1;
    var shareBlocked = true;

    Map<String, Object?> replicaPayload(int dirty) => {
      'writable': true,
      'servers': <Object>[],
      'replicas': [
        {
          'id': 'rep-1',
          'serverId': 'srv-a',
          'folderId': 'sh-1',
          'name': 'tap-code',
          'path': '/data/pool/replicas/rep-1',
          'state': 'ready',
          'serverName': 'dev-linux',
          'clonedAt': testNow - 10000,
          'branch': 'main',
          'sourceBranch': 'main',
          'sourceVersioned': true,
          'local': {'dirty': dirty, 'ahead': 0, 'behind': 0, 'canFastForward': false, 'unrelated': false},
        },
      ],
    };

    final api = _FakeApi((method, path) {
      if (path == '/pool/shares') {
        shareLoads++;
        if (shareLoads == 1) return shareLoad1.future;
        return {
          'writable': true,
          'shares': [
            {
              'id': 'sh-1',
              'name': 'shared-a',
              'path': '/work/shared-a',
              'state': shareBlocked ? 'blocked' : 'active',
              if (shareBlocked) 'blockedTx': 'tx-1',
              'branch': 'main',
              'versioned': true,
              'peers': ['peer-b'],
            },
          ],
        };
      }
      if (path == '/pool/replicas') {
        return replicaLoad1.future;
      }
      if (path == '/pool/replicas?id=rep-1') {
        return replicaPayload(replicaDirty);
      }
      return <String, Object?>{};
    });

    final space =
        _FakeSpace(
          api,
          server: const Server(id: 'local', name: 'dev-linux', address: 'http://a', token: 't'),
        )..seed(
          caps: const {'kernelPool': true},
          projects: const [
            Project(id: 'p-a', name: 'shared-a', path: '/work/shared-a'),
            Project(id: 'p-b', name: 'tap-code', path: '/data/pool/replicas/rep-1'),
          ],
        );
    final ws = _FakeWorkspace(space);
    addTearDown(ws.dispose);
    await tester.pumpWidget(_host(ws));
    await tester.pump();

    // 首次讀取尚未返回時，先推送清除衝突與清除未推送的 pool 事件。
    shareBlocked = false;
    replicaDirty = 0;
    space.emit({'type': 'pool', 'shareId': 'sh-1'});
    space.emit({'type': 'pool', 'replicaId': 'rep-1'});

    // 首次請求返回舊快照（blocked + dirty: 1）；finally 必須立刻補讀一次，畫面更新為已清除狀態。
    shareLoad1.complete({
      'writable': true,
      'shares': [
        {
          'id': 'sh-1',
          'name': 'shared-a',
          'path': '/work/shared-a',
          'state': 'blocked',
          'blockedTx': 'tx-1',
          'branch': 'main',
          'versioned': true,
          'peers': ['peer-b'],
        },
      ],
    });
    replicaLoad1.complete(replicaPayload(1));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(api.calls.where((c) => c.$2 == '/pool/shares').length, 2);
    expect(api.calls.where((c) => c.$2 == '/pool/replicas?id=rep-1').length, 1);
    expect(find.text('冲突'), findsNothing);
    expect(find.text('未推送'), findsNothing);
  });

  testWidgets('電腦側欄會話列有共享狀態記號時省去右側時間；無記號與手機版照舊顯示時間', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final aApi = _FakeApi((method, path) {
      if (path == '/pool/shares') {
        return {
          'writable': true,
          'shares': [
            {
              'id': 'sh-1',
              'name': 'tap-code',
              'path': '/work/tap-code',
              'state': 'active',
              'branch': 'main',
              'versioned': true,
              'peers': ['peer-b'],
            },
          ],
        };
      }
      if (path == '/pool/replicas') return {'replicas': <Object>[], 'servers': <Object>[], 'writable': true};
      return <String, Object?>{};
    });
    final bApi = _FakeApi((method, path) {
      if (path == '/pool/replicas') {
        return {
          'writable': false,
          'servers': <Object>[],
          'replicas': [
            {
              'id': 'rep-1',
              'serverId': 'srv-a',
              'folderId': 'sh-1',
              'name': 'tap-code',
              'path': '/b/replicas/rep-1',
              'state': 'ready',
              'serverName': 'dev-linux',
              'clonedAt': testNow - 10000,
              'branch': 'main',
              'sourceBranch': 'main',
              'sourceVersioned': true,
              'local': {'dirty': 1, 'ahead': 0, 'behind': 0, 'canFastForward': false, 'unrelated': false},
            },
          ],
        };
      }
      return <String, Object?>{};
    });

    // 本機會話在 2 小時前活動（無記號 -> 顯示時間「2小时」）；遠端會話在 3 天前活動（有「未写回」記號 -> 電腦隱藏「3天」、手機照顯示）。
    final now = DateTime.now().millisecondsSinceEpoch;
    final aSpace =
        _FakeSpace(
          aApi,
          server: const Server(id: 'local', name: 'dev-linux', address: 'http://a', token: 'ta'),
        )..seed(
          caps: const {'kernelPool': true, 'kernelPoolReverse': true},
          projects: const [Project(id: 'p-1', name: 'tap-code', path: '/work/tap-code')],
          sessions: [
            Session.fromJson({
              'id': 's-local',
              'projectId': 'p-1',
              'agent': 'claude',
              'status': 'running',
              'title': '本机重构任务',
              'createdAt': now - 7200 * 1000,
              'lastActivityAt': now - 7200 * 1000,
              'seenAt': now,
            }),
          ],
        );
    final bRemote =
        _FakeSpace(
          bApi,
          server: const Server(id: 'local', name: 'dev-linux', address: 'http://a', token: 'ta'),
          relay: 'srv-b',
          remote: const RemoteServer(id: 'srv-b', name: '笔记本', url: 'http://b', state: 'online'),
        )..seed(
          caps: const {'kernelPool': true, 'kernelPoolReverse': true},
          projects: const [Project(id: 'p-b1', name: 'tap-code', path: '/b/replicas/rep-1', server: 'srv-b')],
          sessions: [
            Session.fromJson({
              'id': 's-remote',
              'projectId': 'p-b1',
              'server': 'srv-b',
              'ownerProjectId': 'p-1',
              'poolShareId': 'sh-1',
              'poolReplicaId': 'rep-1',
              'agent': 'claude',
              'status': 'running',
              'title': '重构共享文件夹状态同步逻辑',
              'createdAt': now - 3 * 86400 * 1000,
              'lastActivityAt': now - 3 * 86400 * 1000,
              'seenAt': now,
            }),
          ],
        );

    final ws = _FakeWorkspace(aSpace, remotes: [bRemote]);
    addTearDown(ws.dispose);

    // 電腦版：有「未写回」記號的遠端會話不顯示「3天」也不寫主機名稱文字（僅留共享圖示，提示與讀屏仍帶主機名；
    // 畫面上「笔记本」僅剩下方中轉伺服器分組標題 1 處）；無記號的本機會話仍顯示「2小时」。
    await tester.pumpWidget(_host(ws, desktop: true));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('未写回'), findsOneWidget);
    expect(find.text('3天'), findsNothing);
    expect(find.text('2小时'), findsOneWidget);
    expect(find.text('笔记本'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('共享文件夹远程会话 · 运行于 笔记本 · 分支 main · 改动尚未写回本机')), findsOneWidget);

    // 手機版：寬度足夠，有記號也照舊顯示「3天」與主機名稱「笔记本」（伺服器標題＋會話小標籤共 2 處）。
    tester.view.physicalSize = const Size(390, 844);
    await tester.pumpWidget(_host(ws, desktop: false));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('未写回'), findsOneWidget);
    expect(find.text('3天'), findsOneWidget);
    expect(find.text('2小时'), findsOneWidget);
    expect(find.text('笔记本'), findsNWidgets(2));
  });
}
