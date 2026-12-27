// 共享資料夾使用端新會話目錄選擇（延後首次取得、草稿保留與重試）與會話內同步狀態（膠囊、浮層、衝突提示條）元件測試。
import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/git.dart';
import 'package:tap_code/logic/pool.dart';
import 'package:tap_code/pages/new_draft.dart';
import 'package:tap_code/pages/session/pool_sync_panel.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/session/status_row.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/float_portal.dart' show FloatHost;
import 'package:tap_code/ui/status_popover.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'reconnect_test.dart' show FakeApi;
import 'settings_test.dart' show FakeSpace, FakeWorkspace, fakeInfo;
import 'test_now.dart';

class _DraftSpace extends FakeSpace {
  _DraftSpace(super.fake);

  @override
  Future<void> reloadProjects() async {}
}

class _DraftWorkspace extends FakeWorkspace {
  _DraftWorkspace(super.servers);

  late final _DraftSpace draftSpace = _DraftSpace(api);

  @override
  List<ServerSpace> get spaces => [draftSpace];
}

Widget _wrap({required bool desktop, required Widget child}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: Brightness.light),
  builder: (context, inner) => UiScale(
    touch: !desktop,
    child: TapThemeScope(brightness: Brightness.light, child: inner!),
  ),
  home: child,
);

void main() {
  setUp(clearDraftCaches);

  testWidgets('新會話：未開啟 capabilities.kernelPool 時不發 /pool/* 請求且不顯示共享分組', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final ws = _DraftWorkspace(Servers(MemoryStore()));
    ws.draftSpace.capabilities = {'kernelPool': false};
    ws.draftSpace.projects = [const Project(id: 'p1', name: 'local-app', path: '/home/dev/local-app')];
    ws.draftSpace.agents = [
      {'id': 'claude', 'name': 'Claude Code', 'available': true},
    ];
    ws.api.extra = (method, path, body) {
      if (method == 'GET' && path == '/info') return fakeInfo(capabilities: {'kernelPool': false});
      return null;
    };

    final text = TextEditingController();
    addTearDown(text.dispose);
    await tester.pumpWidget(
      _wrap(
        desktop: true,
        child: NewDraft(
          workspace: ws,
          text: text,
          agent: 'claude',
          projectId: 'p1',
          waiting: 0,
          hello: '下午好',
          onMenu: null,
          onCreated: (_) {},
          onMissing: (_) {},
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));

    expect(ws.api.requests.where((r) => r.$2.startsWith('/pool/')), isEmpty);
    await tester.tap(find.bySemanticsLabel('项目目录：local-app'));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('来自其他执行内核的共享文件夹'), findsNothing);
  });

  testWidgets('新會話：選共享副本不立即取得，首次送出帶 replicaId（無 projectId／worktree），失敗保留草稿並可重試', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final ws = _DraftWorkspace(Servers(MemoryStore()));
    ws.draftSpace.capabilities = {'kernelPool': true};
    ws.draftSpace.projects = [const Project(id: 'p1', name: 'local-app', path: '/home/dev/local-app')];
    ws.draftSpace.agents = [
      {'id': 'claude', 'name': 'Claude Code', 'available': true},
    ];

    final sessionBodies = <Map<String, Object?>>[];
    final queuedTexts = <String>[];
    final cloneCalls = <String>[];
    var failFirst = true;
    var receiving = true;
    var cancelled = false;
    final launchGate = Completer<void>();

    ws.api.extra = (method, path, body) {
      if (method == 'GET' && path == '/info') return fakeInfo(capabilities: {'kernelPool': true});
      if (method == 'GET' && path == '/pool/replicas') {
        return {
          'writable': true,
          'servers': [
            {'id': 'srv-a', 'name': 'dev-linux', 'connected': true, 'paired': true},
          ],
          'replicas': [
            {
              'id': 'rep-uncloned',
              'serverId': 'srv-a',
              'folderId': 'f-1',
              'name': 'shared-sdk',
              'path': '/data/pool/replicas/rep-uncloned',
              'state': 'not_cloned',
              'epoch': 1,
              'createdAt': testNow - 100000,
              'clonedAt': null,
              'serverName': 'dev-linux',
            },
            {
              'id': 'rep-offline-cloned',
              'serverId': 'srv-a',
              'folderId': 'f-2',
              'name': 'offline-docs',
              'path': '/data/pool/replicas/rep-offline-cloned',
              'state': 'disconnected',
              'epoch': 1,
              'createdAt': testNow - 200000,
              'clonedAt': testNow - 150000,
              'serverName': 'dev-linux',
            },
          ],
        };
      }
      if (method == 'GET' && path == '/pool/servers/srv-a/available') {
        return {
          'shares': [
            {'id': 'f-1', 'name': 'shared-sdk', 'state': 'active', 'epoch': 1},
          ],
        };
      }
      if (path == '/pool/replicas/rep-uncloned/clone') {
        cloneCalls.add(method);
        if (method == 'POST' && failFirst) {
          failFirst = false;
          throw const ApiError('无法连接「dev-linux」：网络中断', 503, {'code': 'server_unreachable'});
        }
        if (method == 'DELETE') {
          cancelled = true;
          return const <String, Object?>{};
        }
        if (method == 'GET' && cancelled) {
          cancelled = false;
          throw const ApiError('已取消', 409, {'code': 'cancelled'});
        }
        if (method == 'POST' || receiving) {
          return {
            'pending': true,
            'progress': {'phase': 'receiving', 'percent': 45, 'bytes': 13107200},
          };
        }
        return {
          'id': 'rep-uncloned',
          'serverId': 'srv-a',
          'folderId': 'f-1',
          'name': 'shared-sdk',
          'path': '/data/pool/replicas/rep-uncloned',
          'state': 'ready',
          'epoch': 1,
          'clonedAt': testNow,
          'serverName': 'dev-linux',
        };
      }
      if (method == 'POST' && path == '/sessions') {
        final map = (body! as Map).cast<String, Object?>();
        sessionBodies.add(map);
        return {
          'id': 'sess-pool-1',
          'projectId': 'p-replica',
          'agent': 'claude',
          'status': 'running',
          'createdAt': testNow,
        };
      }
      if (method == 'POST' && path == '/sessions/sess-pool-1/queue') {
        queuedTexts.add(((body! as Map)['text'] as String?) ?? '');
        return {'ok': true};
      }
      return null;
    };

    Session? created;
    final text = TextEditingController();
    addTearDown(text.dispose);
    await tester.pumpWidget(
      _wrap(
        desktop: true,
        child: NewDraft(
          workspace: ws,
          text: text,
          agent: 'claude',
          projectId: 'p1',
          waiting: 0,
          hello: '下午好',
          onMenu: null,
          onCreated: (s) => created = s,
          onMissing: (_) {},
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));

    // 打開目錄選擇器，確認「本机项目」下方出現「来自其他执行内核的共享文件夹」
    await tester.tap(find.bySemanticsLabel('项目目录：local-app'));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('本机项目'), findsOneWidget);
    expect(find.text('来自其他执行内核的共享文件夹'), findsOneWidget);
    expect(find.text('shared-sdk'), findsOneWidget);
    expect(find.text('offline-docs'), findsOneWidget);

    // 選擇尚未取得的共享副本：此時不發 /clone 也不發 /sessions
    await tester.tap(find.text('shared-sdk'));
    await tester.pump(const Duration(milliseconds: 200));
    expect(ws.api.requests.where((r) => r.$2.endsWith('/clone')), isEmpty);
    expect(sessionBodies, isEmpty);

    // 輸入第一則訊息並送出 → 首次失敗：不建會話、草稿完整保留、輸入卡上方顯示原因與「重试」
    text.text = '请检查接口实现';
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('发送并开始会话'));
    await tester.pump(const Duration(milliseconds: 200));

    expect(created, isNull);
    expect(text.text, '请检查接口实现');
    expect(find.text('无法连接「dev-linux」：网络中断'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(cloneCalls, ['POST']);
    expect(sessionBodies, isEmpty);

    // 「重试」：顯示已接收的大小；取消後草稿保留，不當成錯誤，也不建會話
    await tester.tap(find.text('重试'));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('正在接收 45% · 12.5 MB'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('正在取消…'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(milliseconds: 200));
    expect(cloneCalls, ['POST', 'POST', 'DELETE', 'GET']);
    expect(find.text('已取消'), findsNothing);
    expect(find.text('重试'), findsNothing);
    expect(text.text, '请检查接口实现');
    expect(sessionBodies, isEmpty);

    // 再送一次：取得完成後建立會話並排入第一則訊息
    await tester.tap(find.bySemanticsLabel('发送并开始会话'));
    await tester.pump(const Duration(milliseconds: 200));
    expect(created, isNull);
    receiving = false;
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(milliseconds: 200));

    expect(created?.id, 'sess-pool-1');
    expect(sessionBodies, hasLength(1));
    expect(sessionBodies.first['replicaId'], 'rep-uncloned');
    expect(sessionBodies.first.containsKey('projectId'), isFalse);
    expect(sessionBodies.first.containsKey('worktree'), isFalse);
    expect(queuedTexts, ['请检查接口实现']);
    expect(text.text, isEmpty);
    expect(launchGate.isCompleted, isFalse);
  });

  testWidgets('新會話：沿用已取得的副本時，開始前已更新或未能更新都在上方提示，與來源一致時不提示', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final ws = _DraftWorkspace(Servers(MemoryStore()));
    ws.draftSpace.capabilities = {'kernelPool': true};
    ws.draftSpace.projects = [const Project(id: 'p1', name: 'local-app', path: '/home/dev/local-app')];
    ws.draftSpace.agents = [
      {'id': 'claude', 'name': 'Claude Code', 'available': true},
    ];
    Map<String, Object?> presync = {'state': 'updated', 'files': 2};
    final replicaBodies = <Object?>[];
    ws.api.extra = (method, path, body) {
      if (method == 'GET' && path == '/info') return fakeInfo(capabilities: {'kernelPool': true});
      if (method == 'GET' && path == '/pool/replicas') {
        return {
          'writable': true,
          'servers': [
            {'id': 'srv-a', 'name': 'dev-linux', 'connected': true, 'paired': true},
          ],
          'replicas': [
            {
              'id': 'rep-cloned',
              'serverId': 'srv-a',
              'folderId': 'f-1',
              'name': 'shared-sdk',
              'path': '/data/pool/replicas/rep-cloned',
              'state': 'ready',
              'epoch': 1,
              'createdAt': testNow - 100000,
              'clonedAt': testNow - 50000,
              'serverName': 'dev-linux',
            },
          ],
        };
      }
      if (method == 'GET' && path == '/pool/servers/srv-a/available') {
        return {
          'shares': [
            {'id': 'f-1', 'name': 'shared-sdk', 'state': 'active', 'epoch': 1},
          ],
        };
      }
      if (method == 'POST' && path == '/sessions') {
        replicaBodies.add((body! as Map)['replicaId']);
        return {
          'id': 'sess-pool-2',
          'projectId': 'p-replica',
          'agent': 'claude',
          'status': 'running',
          'createdAt': testNow,
          'poolPresync': presync,
        };
      }
      if (method == 'POST' && path == '/sessions/sess-pool-2/queue') return {'ok': true};
      return null;
    };

    final created = <Session>[];
    final text = TextEditingController();
    addTearDown(text.dispose);
    await tester.pumpWidget(
      _wrap(
        desktop: true,
        child: NewDraft(
          workspace: ws,
          text: text,
          agent: 'claude',
          projectId: 'p1',
          waiting: 0,
          hello: '下午好',
          onMenu: null,
          onCreated: created.add,
          onMissing: (_) {},
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));

    // 送出後草稿回到原本的目錄：每次都重新選共享副本。
    Future<void> send(String message) async {
      await tester.tap(find.bySemanticsLabel('项目目录：local-app'));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(find.text('shared-sdk'));
      await tester.pump(const Duration(milliseconds: 200));
      text.text = message;
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('发送并开始会话'));
      await tester.pump(const Duration(milliseconds: 200));
    }

    await send('先跑一遍测试');
    expect(created, hasLength(1));
    expect(find.text('副本已更新到最新版本'), findsOneWidget);
    expect(find.text('开始前取得了来源的新版本，2 个文件有改动。'), findsOneWidget);
    // 提示畫在最上層：等它自己收起，不留計時器。
    await tester.pump(const Duration(seconds: 7));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('副本已更新到最新版本'), findsNothing);

    presync = {'state': 'busy', 'behind': 1};
    await send('再看一下日志');
    expect(created, hasLength(2));
    expect(find.text('副本未自动更新'), findsOneWidget);
    expect(find.textContaining('另有会话正在使用这个副本'), findsOneWidget);
    await tester.pump(const Duration(seconds: 7));
    await tester.pump(const Duration(seconds: 1));

    // 與來源一致時不打擾。
    presync = {'state': 'up_to_date'};
    await send('最后确认一次');
    expect(created, hasLength(3));
    expect(replicaBodies, ['rep-cloned', 'rep-cloned', 'rep-cloned']);
    expect(find.text('副本已更新到最新版本'), findsNothing);
    expect(find.text('副本未自动更新'), findsNothing);
  });

  testWidgets('新會話：等回應時這一頁被換成新的一份（例如連線狀態更新），開始前檢查的提示照樣出現', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final ws = _DraftWorkspace(Servers(MemoryStore()));
    ws.draftSpace.capabilities = {'kernelPool': true};
    ws.draftSpace.projects = [const Project(id: 'p1', name: 'local-app', path: '/home/dev/local-app')];
    ws.draftSpace.agents = [
      {'id': 'claude', 'name': 'Claude Code', 'available': true},
    ];
    final launched = Completer<Object?>();
    ws.api.extra = (method, path, body) {
      if (method == 'GET' && path == '/info') return fakeInfo(capabilities: {'kernelPool': true});
      if (method == 'GET' && path == '/pool/replicas') {
        return {
          'writable': true,
          'servers': [
            {'id': 'srv-a', 'name': 'dev-linux', 'connected': true, 'paired': true},
          ],
          'replicas': [
            {
              'id': 'rep-cloned',
              'serverId': 'srv-a',
              'folderId': 'f-1',
              'name': 'shared-sdk',
              'path': '/data/pool/replicas/rep-cloned',
              'state': 'ready',
              'epoch': 1,
              'createdAt': testNow - 100000,
              'clonedAt': testNow - 50000,
              'serverName': 'dev-linux',
            },
          ],
        };
      }
      if (method == 'GET' && path == '/pool/servers/srv-a/available') {
        return {
          'shares': [
            {'id': 'f-1', 'name': 'shared-sdk', 'state': 'active', 'epoch': 1},
          ],
        };
      }
      if (method == 'POST' && path == '/sessions') return launched.future;
      if (method == 'POST' && path == '/sessions/sess-pool-3/queue') return {'ok': true};
      return null;
    };

    final created = <Session>[];
    final text = TextEditingController();
    addTearDown(text.dispose);
    var generation = 0;
    late StateSetter rebuild;
    await tester.pumpWidget(
      _wrap(
        desktop: true,
        child: StatefulBuilder(
          builder: (context, setState) {
            rebuild = setState;
            return NewDraft(
              key: ValueKey(generation),
              workspace: ws,
              text: text,
              agent: 'claude',
              projectId: 'p1',
              waiting: 0,
              hello: '下午好',
              onMenu: null,
              onCreated: created.add,
              onMissing: (_) {},
            );
          },
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.bySemanticsLabel('项目目录：local-app'));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.text('shared-sdk'));
    await tester.pump(const Duration(milliseconds: 200));
    text.text = '先跑一遍测试';
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('发送并开始会话'));
    await tester.pump(const Duration(milliseconds: 100));

    // 送出的那一份換掉之後回應才到。
    rebuild(() => generation++);
    await tester.pump();
    launched.complete({
      'id': 'sess-pool-3',
      'projectId': 'p-replica',
      'agent': 'claude',
      'status': 'running',
      'createdAt': testNow,
      'poolPresync': {'state': 'updated', 'files': 1},
    });
    await tester.pump(const Duration(milliseconds: 200));
    expect(created.map((s) => s.id), ['sess-pool-3']);
    expect(find.text('副本已更新到最新版本'), findsOneWidget);
    expect(find.text('开始前取得了来源的新版本，1 个文件有改动。'), findsOneWidget);
    await tester.pump(const Duration(seconds: 7));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('副本已更新到最新版本'), findsNothing);
  });

  testWidgets('B3 會話內狀態膠囊、點擊浮層（结果待确认／重新查询结果）與可收起衝突提示條', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    const replica = PoolReplica(
      id: 'rep-1',
      serverId: 'srv-a',
      folderId: 'f-1',
      name: 'api-core',
      path: '/data/pool/replicas/rep-1',
      state: 'ready',
      serverName: 'dev-linux',
      clonedAt: 1000,
    );
    final unknownSync = resolvePoolSessionSync(
      replica,
      pushes: [
        PoolPush(
          stream: 'st-1',
          replicaId: 'rep-1',
          state: 'unknown',
          commit: 'abcdef1234567890',
          updatedAt: testNow - 120000,
        ),
      ],
    );

    var open = false;
    var rechecked = false;
    var refreshed = false;
    var detailOpened = false;

    await tester.pumpWidget(
      _wrap(
        desktop: true,
        child: StatefulBuilder(
          builder: (context, setState) => Align(
            alignment: Alignment.bottomLeft,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: StatusRow(
                git: const GitStatus(repo: true, branch: 'main', files: []),
                open: open ? StatusPart.pool : null,
                pool: PoolSyncChip(sync: unknownSync, open: open, onTap: () => setState(() => open = !open)),
                wrap: (part, button) => part == StatusPart.pool
                    ? StatusPopover(
                        name: '共享同步',
                        width: 320,
                        flush: true,
                        open: open,
                        onClose: () => setState(() => open = false),
                        builder: (context, close) => PoolSyncPopoverPanel(
                          replica: replica,
                          sync: unknownSync,
                          rechecking: false,
                          refreshing: false,
                          onRecheckPush: () => rechecked = true,
                          onRefreshStatus: () => refreshed = true,
                          onOpenDetail: () {
                            close();
                            detailOpened = true;
                          },
                        ),
                        child: button,
                      )
                    : button,
              ),
            ),
          ),
        ),
      ),
    );

    expect(find.text('共享 · 结果待确认'), findsOneWidget);
    expect(find.bySemanticsLabel('共享同步状态：结果待确认，点击查看详情'), findsOneWidget);

    // 點擊膠囊展開浮層，驗證文案、規範讀屏標籤與三顆操作鈕（StatusPopover 在 post-frame 啟動 160ms 淡入動畫）
    await tester.tap(find.bySemanticsLabel('共享同步状态：结果待确认，点击查看详情'));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('共享同步 · 来自 dev-linux'), findsOneWidget);
    expect(find.textContaining('系统不会自动重新推送'), findsOneWidget);
    expect(find.bySemanticsLabel('重新查询提交 abcdef1 的写回结果'), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('重新查询提交 abcdef1 的写回结果'));
    await tester.pump();
    expect(rechecked, isTrue);

    await tester.tap(find.text('重新检查状态'));
    await tester.pump();
    expect(refreshed, isTrue);

    await tester.tap(find.text('查看同步详情'));
    await tester.pump();
    expect(detailOpened, isTrue);
  });

  testWidgets('B3 A 端衝突提示條可暫時收起，狀態列琥珀膠囊仍常駐', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    const replica = PoolReplica(
      id: 'rep-c',
      serverId: 'srv-a',
      folderId: 'f-c',
      name: 'tap-code-docs',
      path: '/data/pool/replicas/rep-c',
      state: 'blocked',
      serverName: 'dev-linux',
      clonedAt: 1000,
    );
    final conflictSync = resolvePoolSessionSync(replica);
    var dismissed = false;

    await tester.pumpWidget(
      _wrap(
        desktop: false,
        child: StatefulBuilder(
          builder: (context, setState) => Column(
            mainAxisAlignment: MainAxisAlignment.end,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!dismissed)
                PoolConflictBanner(
                  serverName: conflictSync.serverName,
                  refreshing: false,
                  onRefresh: () {},
                  onOpenDetail: () {},
                  onDismiss: () => setState(() => dismissed = true),
                ),
              StatusRow(
                git: const GitStatus(repo: true, branch: 'main', files: []),
                pool: PoolSyncChip(sync: conflictSync, open: false, onTap: () {}),
              ),
            ],
          ),
        ),
      ),
    );

    expect(find.text('共享目录在「dev-linux」上有待处理的写回冲突，同步已暂停；仍可在本地副本继续对话。'), findsOneWidget);
    expect(find.textContaining('你仍可'), findsNothing);
    expect(find.text('来源有冲突'), findsOneWidget);

    // 點擊 × 暫時收起提示條，狀態列膠囊仍在
    await tester.tap(find.bySemanticsLabel('暂时收起冲突提示'));
    await tester.pump();
    expect(find.textContaining('共享目录在「dev-linux」上有待处理的写回冲突'), findsNothing);
    expect(find.text('来源有冲突'), findsOneWidget);
  });

  testWidgets('會話同步膠囊與浮層：來源切換分支顯示切換按鈕、切換中停用、失敗在面板內顯示後端錯誤', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    const replica = PoolReplica(
      id: 'rep-sw',
      serverId: 'srv-a',
      folderId: 'f-sw',
      name: 'api-core',
      path: '/data/pool/replicas/rep-sw',
      state: 'ready',
      serverName: 'dev-linux',
      clonedAt: 1000,
      branch: 'feature-a',
      sourceBranch: 'feature-b',
      sourceVersioned: true,
      sourcePaused: false,
      quickSync: true,
      local: PoolReplicaLocal(dirty: 1),
    );
    final sync = resolvePoolSessionSync(replica);
    var open = false;
    var switching = false;
    String? error;
    var switchClicks = 0;
    late StateSetter panelSetState;

    await tester.pumpWidget(
      _wrap(
        desktop: true,
        child: Overlay(
          initialEntries: [
            OverlayEntry(
              builder: (_) => Align(
                alignment: Alignment.bottomLeft,
                child: StatefulBuilder(
                  builder: (context, setState) {
                    panelSetState = setState;
                    return StatusRow(
                      git: const GitStatus(repo: true, branch: 'feature-a', files: []),
                      pool: PoolSyncChip(sync: sync, open: open, onTap: () => setState(() => open = !open)),
                      wrap: (part, button) => part == StatusPart.pool
                          ? StatusPopover(
                              name: '共享同步',
                              width: 320,
                              flush: true,
                              open: open,
                              onClose: () => setState(() => open = false),
                              builder: (context, close) => PoolSyncPopoverPanel(
                                replica: replica,
                                sync: sync,
                                rechecking: false,
                                refreshing: false,
                                switching: switching,
                                error: error,
                                onRecheckPush: () {},
                                onRefreshStatus: () {},
                                onSwitchBranch: () {
                                  switchClicks++;
                                  setState(() => switching = true);
                                },
                              ),
                              child: button,
                            )
                          : button,
                    );
                  },
                ),
              ),
            ),
          ],
        ),
      ),
    );

    expect(find.text('来源已切换到 feature-b'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('共享同步状态：来源已切换到 feature-b，点击查看详情'));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    expect(find.text('切换到 feature-b'), findsOneWidget);
    await tester.tap(find.text('切换到 feature-b'));
    await tester.pump();
    expect(switchClicks, 1);
    expect(find.text('正在切换到 feature-b…'), findsOneWidget);

    // 切換中停用按鈕：再點擊不會重複送出。
    await tester.tap(find.text('正在切换到 feature-b…'));
    await tester.pump();
    expect(switchClicks, 1);

    // 切換失敗時在面板內顯示後端的 error。
    panelSetState(() {
      switching = false;
      error = '本地副本有 1 个未提交或未追踪的文件，请先提交或清理后再切换分支';
    });
    await tester.pump();
    expect(find.text('本地副本有 1 个未提交或未追踪的文件，请先提交或清理后再切换分支'), findsOneWidget);
  });

  testWidgets('會話同步浮層：來源暫停停用更新與推送；無共同歷史不提示「合并」而給切換按鈕', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    const pausedReplica = PoolReplica(
      id: 'rep-p',
      serverId: 'srv-a',
      folderId: 'f-p',
      name: 'api-core',
      path: '/data/pool/replicas/rep-p',
      state: 'ready',
      serverName: 'dev-linux',
      clonedAt: 1000,
      branch: 'main',
      sourceBranch: 'main',
      sourcePaused: true,
      quickSync: true,
      local: PoolReplicaLocal(dirty: 1, behind: 1),
    );
    final pausedSync = resolvePoolSessionSync(pausedReplica);
    await tester.pumpWidget(
      _wrap(
        desktop: true,
        child: PoolSyncPopoverPanel(
          replica: pausedReplica,
          sync: pausedSync,
          rechecking: false,
          refreshing: false,
          onRecheckPush: () {},
          onRefreshStatus: () {},
        ),
      ),
    );
    expect(find.text('「dev-linux」当前不在任何分支上，已暂停同步'), findsOneWidget);
    expect(find.text('更新到最新'), findsOneWidget);
    expect(find.text('推送本地改动'), findsOneWidget);
    expect(tester.getSemantics(find.text('更新到最新')).flagsCollection.isEnabled.toString(), endsWith('isFalse'));
    expect(tester.getSemantics(find.text('推送本地改动')).flagsCollection.isEnabled.toString(), endsWith('isFalse'));

    const unrelatedReplica = PoolReplica(
      id: 'rep-u',
      serverId: 'srv-a',
      folderId: 'f-u',
      name: 'api-core',
      path: '/data/pool/replicas/rep-u',
      state: 'ready',
      serverName: 'dev-linux',
      clonedAt: 1000,
      branch: 'main',
      sourceBranch: 'main',
      quickSync: true,
      local: PoolReplicaLocal(ahead: 2, behind: 2, unrelated: true),
    );
    final unrelatedSync = resolvePoolSessionSync(unrelatedReplica);
    var switched = false;
    await tester.pumpWidget(
      _wrap(
        desktop: true,
        child: PoolSyncPopoverPanel(
          replica: unrelatedReplica,
          sync: unrelatedSync,
          rechecking: false,
          refreshing: false,
          onRecheckPush: () {},
          onRefreshStatus: () {},
          onSwitchBranch: () => switched = true,
        ),
      ),
    );
    expect(find.textContaining('合并'), findsNothing);
    expect(find.text('切换到 main'), findsOneWidget);
    await tester.tap(find.text('切换到 main'));
    await tester.pump();
    expect(switched, isTrue);

    // 手機膠囊顯示「来源已切换」。
    tester.view.physicalSize = const Size(390, 844);
    const switchedReplica = PoolReplica(
      id: 'rep-m',
      serverId: 'srv-a',
      folderId: 'f-m',
      name: 'api-core',
      path: '/data/pool/replicas/rep-m',
      state: 'ready',
      serverName: 'dev-linux',
      clonedAt: 1000,
      branch: 'feature-a',
      sourceBranch: 'feature-b',
      quickSync: true,
      local: PoolReplicaLocal(),
    );
    final mobileSync = resolvePoolSessionSync(switchedReplica);
    await tester.pumpWidget(
      _wrap(
        desktop: false,
        child: PoolSyncChip(sync: mobileSync, open: false, onTap: () {}),
      ),
    );
    expect(find.text('来源已切换'), findsOneWidget);
  });

  testWidgets('會話同步浮層：來源 paused_no_git 與 paused_other 顯示對應標題與說明並停用操作', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    const noGitReplica = PoolReplica(
      id: 'rep-nogit',
      serverId: 'srv-a',
      folderId: 'f-ng',
      name: 'api-core',
      path: '/data/pool/replicas/rep-nogit',
      state: 'ready',
      serverName: 'dev-linux',
      clonedAt: 1000,
      branch: 'main',
      sourceBranch: 'main',
      sourceVersioned: true,
      sourcePaused: true,
      sourceState: 'paused_no_git',
      quickSync: true,
      local: PoolReplicaLocal(),
    );
    final noGitSync = resolvePoolSessionSync(noGitReplica);
    await tester.pumpWidget(
      _wrap(
        desktop: true,
        child: PoolSyncPopoverPanel(
          replica: noGitReplica,
          sync: noGitSync,
          rechecking: false,
          refreshing: false,
          onRecheckPush: () {},
          onRefreshStatus: () {},
        ),
      ),
    );
    expect(find.text('「dev-linux」未找到原 Git 仓库，已暂停同步'), findsOneWidget);
    expect(find.textContaining('找不到 .git'), findsOneWidget);
    expect(tester.getSemantics(find.text('更新到最新')).flagsCollection.isEnabled.toString(), endsWith('isFalse'));
    expect(tester.getSemantics(find.text('推送本地改动')).flagsCollection.isEnabled.toString(), endsWith('isFalse'));

    const otherReplica = PoolReplica(
      id: 'rep-other',
      serverId: 'srv-a',
      folderId: 'f-o',
      name: 'api-core',
      path: '/data/pool/replicas/rep-other',
      state: 'ready',
      serverName: 'dev-linux',
      clonedAt: 1000,
      branch: 'main',
      sourceBranch: 'main',
      sourceVersioned: true,
      sourcePaused: true,
      sourceState: 'paused_other',
      quickSync: true,
      local: PoolReplicaLocal(),
    );
    final otherSync = resolvePoolSessionSync(otherReplica);
    await tester.pumpWidget(
      _wrap(
        desktop: true,
        child: PoolSyncPopoverPanel(
          replica: otherReplica,
          sync: otherSync,
          rechecking: false,
          refreshing: false,
          onRecheckPush: () {},
          onRefreshStatus: () {},
        ),
      ),
    );
    expect(find.text('「dev-linux」已暂停同步'), findsOneWidget);
    expect(find.textContaining('游离状态'), findsNothing);
  });

  testWidgets('兩段式同步浮層：A 端顯示本機路徑、分支、未提交改動與跳轉按鈕；讀不到本機 Git 時不顯示假數字；B 端來源段唯讀', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    const share = PoolShare(
      id: 'sh-1',
      name: 'tap-code',
      path: '/work/tap-code',
      state: 'active',
      branch: 'main',
      versioned: true,
    );
    const replica = PoolReplica(
      id: 'rep-a',
      serverId: 'srv-a',
      folderId: 'sh-1',
      name: 'tap-code',
      path: '/data/pool/replicas/rep-a',
      state: 'ready',
      serverName: 'dev-linux',
      clonedAt: 1000,
      branch: 'main',
      sourceBranch: 'main',
      sourceVersioned: true,
      branchFromSource: true,
      quickSync: true,
      local: PoolReplicaLocal(dirty: 0, ahead: 1),
    );
    final ownerSync = resolvePoolSessionSync(replica, localOwner: true, localShare: share);
    var openedLocal = false;
    var openedShare = false;

    await tester.pumpWidget(
      _wrap(
        desktop: true,
        child: PoolSyncPopoverPanel(
          replica: replica,
          sync: ownerSync,
          localOwner: true,
          localShare: share,
          localGit: PoolLocalGitSummary.tryParse(const {
            'repo': true,
            'branch': 'main',
            'files': [
              {'path': 'a.dart'},
              {'path': 'b.dart'},
            ],
            'operation': {'kind': 'merge', 'subject': 'feature'},
          }),
          replicaServerName: '笔记本',
          hasLocalSession: true,
          onOpenLocalSession: () => openedLocal = true,
          onOpenLocalShareDetail: () => openedShare = true,
          rechecking: false,
          refreshing: false,
          onRecheckPush: () {},
          onRefreshStatus: () {},
        ),
      ),
    );
    expect(find.text('本机文件夹'), findsOneWidget);
    expect(find.text('/work/tap-code'), findsOneWidget);
    expect(find.text('分支 main · 2 个未提交的改动 · 正在合并'), findsOneWidget);
    expect(find.text('远程副本（笔记本）'), findsOneWidget);
    expect(find.text('推送将写回本机当前分支 main'), findsOneWidget);
    expect(find.textContaining('推送会被拒绝'), findsNothing);
    expect(find.text('在本机打开会话'), findsOneWidget);
    expect(find.text('共享详情'), findsOneWidget);

    await tester.tap(find.text('在本机打开会话'));
    await tester.tap(find.text('共享详情'));
    await tester.pump();
    expect(openedLocal, isTrue);
    expect(openedShare, isTrue);

    // 兩邊分支不同時：舊句子「推送将写回本机当前分支 …」不出現，改顯示分支不同且推送會被拒絕的說明。
    const mismatchedShare = PoolShare(
      id: 'sh-1',
      name: 'tap-code',
      path: '/work/tap-code',
      state: 'active',
      branch: 'feature-ui',
      versioned: true,
    );
    const mismatchedReplica = PoolReplica(
      id: 'rep-a',
      serverId: 'srv-a',
      folderId: 'sh-1',
      name: 'tap-code',
      path: '/data/pool/replicas/rep-a',
      state: 'ready',
      serverName: 'dev-linux',
      clonedAt: 1000,
      branch: 'main',
      sourceBranch: 'feature-ui',
      sourceVersioned: true,
      branchFromSource: true,
      quickSync: true,
      local: PoolReplicaLocal(dirty: 1, ahead: 0),
    );
    await tester.pumpWidget(
      _wrap(
        desktop: true,
        child: PoolSyncPopoverPanel(
          replica: mismatchedReplica,
          sync: resolvePoolSessionSync(mismatchedReplica, localOwner: true, localShare: mismatchedShare),
          localOwner: true,
          localShare: mismatchedShare,
          localGit: PoolLocalGitSummary.tryParse(const {'repo': true, 'branch': 'feature-ui', 'files': <Object>[]}),
          replicaServerName: '笔记本',
          rechecking: false,
          refreshing: false,
          onRecheckPush: () {},
          onRefreshStatus: () {},
        ),
      ),
    );
    expect(find.textContaining('推送将写回本机当前分支'), findsNothing);
    expect(find.text('本机当前在 feature-ui，与远程副本的 main 不同，推送会被拒绝'), findsOneWidget);

    // 未使用 Git 時不顯示推送分支說明。
    const unversionedShare = PoolShare(
      id: 'sh-plain',
      name: 'plain-dir',
      path: '/work/plain-dir',
      state: 'active',
      branch: 'main',
      versioned: false,
    );
    const unversionedReplica = PoolReplica(
      id: 'rep-plain',
      serverId: 'srv-a',
      folderId: 'sh-plain',
      name: 'plain-dir',
      path: '/data/pool/replicas/rep-plain',
      state: 'ready',
      serverName: 'dev-linux',
      clonedAt: 1000,
      branch: 'main',
      sourceBranch: 'main',
      sourceVersioned: false,
      quickSync: true,
      local: PoolReplicaLocal(dirty: 1, ahead: 0),
    );
    await tester.pumpWidget(
      _wrap(
        desktop: true,
        child: PoolSyncPopoverPanel(
          replica: unversionedReplica,
          sync: resolvePoolSessionSync(unversionedReplica, localOwner: true, localShare: unversionedShare),
          localOwner: true,
          localShare: unversionedShare,
          replicaServerName: '笔记本',
          rechecking: false,
          refreshing: false,
          onRecheckPush: () {},
          onRefreshStatus: () {},
        ),
      ),
    );
    expect(find.textContaining('推送将写回本机当前分支'), findsNothing);
    expect(find.textContaining('推送会被拒绝'), findsNothing);

    // 讀不到本機 Git（localGit=null）時不寫假的未提交數字，無本機會話時顯示「在本机新建会话」。
    await tester.pumpWidget(
      _wrap(
        desktop: true,
        child: PoolSyncPopoverPanel(
          replica: replica,
          sync: ownerSync,
          localOwner: true,
          localShare: share,
          localGit: null,
          replicaServerName: '笔记本',
          hasLocalSession: false,
          onOpenLocalSession: () {},
          rechecking: false,
          refreshing: false,
          onRecheckPush: () {},
          onRefreshStatus: () {},
        ),
      ),
    );
    expect(find.text('分支 main'), findsOneWidget);
    expect(find.textContaining('未提交的改动'), findsNothing);
    expect(find.text('在本机新建会话'), findsOneWidget);

    // B 端視角：來源段唯讀並明示回 A 操作，不顯示 A 的未提交數字。
    final bSync = resolvePoolSessionSync(replica, localOwner: false);
    await tester.pumpWidget(
      _wrap(
        desktop: true,
        child: PoolSyncPopoverPanel(
          replica: replica,
          sync: bSync,
          localOwner: false,
          rechecking: false,
          refreshing: false,
          onRecheckPush: () {},
          onRefreshStatus: () {},
        ),
      ),
    );
    expect(find.text('来源文件夹（dev-linux · 只读）'), findsOneWidget);
    expect(find.text('切换来源分支或处理冲突请在「dev-linux」上操作。'), findsOneWidget);
    expect(find.text('本地副本'), findsOneWidget);
  });

  testWidgets('A 端遠端會話浮層「切换本机分支」：能力隱藏、按需載入分支與搜尋、合併確認、全 409 下一步與防重送', (tester) async {
    final share = PoolShare.fromJson(const {
      'id': 'sh-1',
      'name': 'tap-code',
      'path': '/work/tap-code',
      'state': 'active',
      'branch': 'main',
      'versioned': true,
      'peers': ['peer-b'],
    });
    const cleanReplica = PoolReplica(
      id: 'rep-1',
      serverId: 'srv-a',
      folderId: 'sh-1',
      name: 'tap-code',
      path: '/data/pool/replicas/rep-1',
      state: 'ready',
      serverName: 'dev-linux',
      clonedAt: 1000,
      branch: 'main',
      sourceBranch: 'main',
      sourceVersioned: true,
      branchFromSource: true,
      quickSync: true,
      local: PoolReplicaLocal(dirty: 0, ahead: 0),
    );
    const dirtyReplica = PoolReplica(
      id: 'rep-1',
      serverId: 'srv-a',
      folderId: 'sh-1',
      name: 'tap-code',
      path: '/data/pool/replicas/rep-1',
      state: 'ready',
      serverName: 'dev-linux',
      clonedAt: 1000,
      branch: 'main',
      sourceBranch: 'main',
      sourceVersioned: true,
      branchFromSource: true,
      quickSync: true,
      local: PoolReplicaLocal(dirty: 2, ahead: 0),
    );

    // 1. 無能力欄位（未傳 onLoadLocalBranches / onCheckoutLocalBranch）時不顯示「切换本机分支」。
    await tester.pumpWidget(
      _wrap(
        desktop: true,
        child: PoolSyncPopoverPanel(
          replica: cleanReplica,
          sync: resolvePoolSessionSync(cleanReplica, localOwner: true, localShare: share),
          localOwner: true,
          localShare: share,
          rechecking: false,
          refreshing: false,
          onRecheckPush: () {},
          onRefreshStatus: () {},
        ),
      ),
    );
    expect(find.text('切换本机分支'), findsNothing);

    // 2. 支援能力時：按下「切换本机分支」才讀取分支，列出當前勾選、worktree 停用、搜尋過濾；
    //    遠端未推送 + 本機有執行中會話時合併在同一張確認卡，按「仍切换」帶 confirm:true 送出且防連點。
    var branchLoads = 0;
    final checkoutCalls = <(String, bool)>[];
    var pushed = false;
    final checkoutCompleter = Completer<PoolSourceCheckoutResult>();

    await tester.pumpWidget(
      _wrap(
        desktop: true,
        child: PoolSyncPopoverPanel(
          replica: dirtyReplica,
          sync: resolvePoolSessionSync(dirtyReplica, localOwner: true, localShare: share),
          localOwner: true,
          localShare: share,
          replicaServerName: '笔记本',
          runningLocalSessionTitles: const ['本地重构会话'],
          onPush: () => pushed = true,
          onLoadLocalBranches: () async {
            branchLoads++;
            return const PoolSourceBranches(
              current: 'main',
              local: [
                PoolSourceBranch(name: 'main', current: true, subject: 'init'),
                PoolSourceBranch(name: 'feature-a', subject: 'add checkout'),
                PoolSourceBranch(name: 'hotfix', worktree: '/tmp/wt-hotfix'),
              ],
            );
          },
          onCheckoutLocalBranch: (branch, {required confirm}) {
            checkoutCalls.add((branch, confirm));
            return checkoutCompleter.future;
          },
          rechecking: false,
          refreshing: false,
          onRecheckPush: () {},
          onRefreshStatus: () {},
        ),
      ),
    );
    // 開啟浮層時不主動讀分支。
    expect(branchLoads, 0);
    await tester.tap(find.text('切换本机分支'));
    await tester.pump();
    expect(branchLoads, 1);
    expect(find.text('main'), findsOneWidget);
    expect(find.text('feature-a'), findsOneWidget);
    expect(find.text('已在另一个工作树中签出'), findsOneWidget);

    // 點擊 worktree 停用分支無效。
    await tester.tap(find.text('hotfix'));
    await tester.pump();
    expect(checkoutCalls, isEmpty);

    // 搜尋過濾只留 feature-a。
    await tester.enterText(find.bySemanticsLabel('搜索本地分支'), 'feat');
    await tester.pump();
    expect(find.text('feature-a'), findsOneWidget);
    expect(find.text('hotfix'), findsNothing);

    // 點擊 feature-a：因為遠端有未推送改動且本機有執行中會話，合併於同一張確認卡。
    await tester.tap(find.text('feature-a'));
    await tester.pump();
    expect(find.textContaining('远程副本（笔记本）有未推送的改动'), findsOneWidget);
    expect(find.text('· 本地重构会话'), findsOneWidget);
    expect(find.text('先推送并写回本机'), findsOneWidget);
    expect(find.text('仍切换'), findsOneWidget);
    expect(find.text('取消'), findsOneWidget);

    // 連續點擊「仍切换」兩次：期間顯示「正在切换…」並只送出一次 confirm:true。
    await tester.tap(find.text('仍切换'));
    await tester.pump();
    expect(find.text('正在切换…'), findsAtLeastNWidgets(1));
    await tester.tap(find.text('正在切换…').last, warnIfMissed: false);
    await tester.pump();
    expect(checkoutCalls, [('feature-a', true)]);

    // 完成切換後回到總覽頁。
    checkoutCompleter.complete(
      const PoolSourceCheckoutResult(branch: 'feature-a', changed: true, message: '本机已切换到 feature-a 分支'),
    );
    await tester.pump();
    expect(find.text('本机文件夹'), findsOneWidget);
    expect(pushed, isFalse);

    // 3. 每個 409 code 的下一步與重送行為：sessions_running、dirty、blocked（含／不含 waiting）、ignored_conflict、busy。
    Future<void> pumpAndTrigger(
      Object errorToThrow, {
      bool hasLocalSession = true,
      VoidCallback? onOpenLocal,
      VoidCallback? onResolveConflict,
      Future<PoolSourceCheckoutResult> Function(String branch, {required bool confirm})? customCheckout,
    }) async {
      await tester.pumpWidget(
        _wrap(
          desktop: true,
          child: PoolSyncPopoverPanel(
            key: UniqueKey(),
            replica: cleanReplica,
            sync: resolvePoolSessionSync(cleanReplica, localOwner: true, localShare: share),
            localOwner: true,
            localShare: share,
            hasLocalSession: hasLocalSession,
            onOpenLocalSession: onOpenLocal,
            onResolveLocalConflict: onResolveConflict,
            onLoadLocalBranches: () async => const PoolSourceBranches(
              current: 'main',
              local: [
                PoolSourceBranch(name: 'main', current: true),
                PoolSourceBranch(name: 'dev'),
              ],
            ),
            onCheckoutLocalBranch:
                customCheckout ??
                (branch, {required confirm}) async {
                  throw errorToThrow;
                },
            rechecking: false,
            refreshing: false,
            onRecheckPush: () {},
            onRefreshStatus: () {},
          ),
        ),
      );
      await tester.tap(find.text('切换本机分支'));
      await tester.pump();
      await tester.tap(find.text('dev'));
      await tester.pump();
    }

    // 3a. sessions_running：列出會話名稱，「仍切换」帶 confirm:true 重送。
    final retryCalls = <(String, bool)>[];
    await pumpAndTrigger(
      const Object(),
      customCheckout: (branch, {required confirm}) async {
        retryCalls.add((branch, confirm));
        if (!confirm) {
          throw const ApiError('本机有 2 个会话正在此文件夹运行', 409, {
            'code': 'sessions_running',
            'count': 2,
            'sessions': [
              {'id': 's1', 'title': '终端 A'},
              {'id': 's2', 'title': '终端 B'},
            ],
          });
        }
        return PoolSourceCheckoutResult(branch: branch, changed: true, message: 'ok');
      },
    );
    expect(find.text('本机有 2 个会话正在此文件夹运行'), findsOneWidget);
    expect(find.text('· 终端 A'), findsOneWidget);
    expect(find.text('· 终端 B'), findsOneWidget);
    await tester.tap(find.text('仍切换'));
    await tester.pump();
    expect(retryCalls, [('dev', false), ('dev', true)]);

    // 3b. dirty：有本機會話給「在本机打开会话」，沒有給「在本机新建会话」。
    var openedLocal = false;
    await pumpAndTrigger(
      const ApiError('本机文件夹有 3 个未提交的改动', 409, {'code': 'dirty', 'count': 3}),
      hasLocalSession: true,
      onOpenLocal: () => openedLocal = true,
    );
    expect(find.text('本机文件夹有 3 个未提交的改动'), findsOneWidget);
    await tester.tap(find.text('在本机打开会话'));
    await tester.pump();
    expect(openedLocal, isTrue);

    await pumpAndTrigger(
      const ApiError('本机文件夹有 1 个未提交的改动', 409, {'code': 'dirty', 'count': 1}),
      hasLocalSession: false,
      onOpenLocal: () {},
    );
    expect(find.text('在本机新建会话'), findsOneWidget);

    // 3c. blocked 帶 waiting -> 給「切换回 <分支>」並點擊切換。
    final switchBackCalls = <String>[];
    await pumpAndTrigger(
      const Object(),
      customCheckout: (branch, {required confirm}) async {
        switchBackCalls.add(branch);
        if (branch == 'dev') {
          throw const ApiError('写回已暂停，正在等待本机切换回 release', 409, {'code': 'blocked', 'waiting': 'release'});
        }
        return PoolSourceCheckoutResult(branch: branch, changed: true, message: 'ok');
      },
    );
    expect(find.text('切换回 release'), findsOneWidget);
    await tester.tap(find.text('切换回 release'));
    await tester.pump();
    expect(switchBackCalls, ['dev', 'release']);

    // 3d. blocked 不帶 waiting -> 給「在本机处理冲突」。
    var resolved = false;
    await pumpAndTrigger(
      const ApiError('本机文件夹有未完成的写回冲突', 409, {'code': 'blocked'}),
      onResolveConflict: () => resolved = true,
    );
    await tester.tap(find.text('在本机处理冲突'));
    await tester.pump();
    expect(resolved, isTrue);

    // 3e. ignored_conflict -> 最多列 5 個檔名，其餘寫總數。
    await pumpAndTrigger(
      const ApiError('切换会覆盖本机被忽略的文件', 409, {
        'code': 'ignored_conflict',
        'count': 7,
        'files': ['f1.env', 'f2.env', 'f3.env', 'f4.env', 'f5.env', 'f6.env'],
      }),
    );
    expect(find.text('f1.env'), findsOneWidget);
    expect(find.text('f5.env'), findsOneWidget);
    expect(find.text('f6.env'), findsNothing);
    expect(find.text('其余 2 个文件（共 7 个）'), findsOneWidget);

    // 3f. busy -> 給「重试」並重送。
    var busyTries = 0;
    await pumpAndTrigger(
      const Object(),
      customCheckout: (branch, {required confirm}) async {
        busyTries++;
        if (busyTries == 1) {
          throw const ApiError('共享文件夹正在同步或写回，请稍后再切换分支', 409, {'code': 'busy'});
        }
        return PoolSourceCheckoutResult(branch: branch, changed: true, message: 'ok');
      },
    );
    expect(find.text('共享文件夹正在同步或写回，请稍后再切换分支'), findsOneWidget);
    await tester.tap(find.text('重试'));
    await tester.pump();
    expect(busyTries, 2);
  });

  testWidgets('會話頁切換本機分支途中關閉浮層：失敗時以會話頁提示顯示原因；浮層仍開啟時只顯示攔截畫面不重複提示', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    Object checkoutResult = const ApiError('本机文件夹有 2 个未提交的改动', 409, {'code': 'dirty', 'count': 2});
    var checkoutCalls = 0;

    final ownerApi = FakeApi()
      ..answer = (method, path) {
        final p = Uri.parse(path).path;
        return switch ((method, p)) {
          ('GET', '/pool/shares') => {
            'writable': true,
            'shares': [
              {
                'id': 'sh-1',
                'name': 'vis-app',
                'path': '/work/vis-app',
                'state': 'active',
                'branch': 'main',
                'versioned': true,
                'peers': ['peer-b'],
              },
            ],
          },
          ('GET', '/pool/peers') => {
            'peers': [
              {'backendId': 'peer-b', 'name': '笔记本', 'serverId': 'srv-b', 'reverseCapable': true, 'deviceValid': true},
            ],
          },
          ('GET', '/projects/proj-a/git') => {'repo': true, 'branch': 'main', 'files': <Object>[]},
          ('GET', '/pool/shares/sh-1/git/branches') => {
            'current': 'main',
            'local': [
              {'name': 'main', 'current': true, 'subject': 'init'},
              {'name': 'feature-ui', 'current': false, 'subject': 'ui'},
            ],
          },
          ('POST', '/pool/shares/sh-1/git/checkout') => () {
            checkoutCalls++;
            return checkoutResult;
          }(),
          _ => null,
        };
      };

    final relayApi = FakeApi()
      ..answer = (method, path) {
        final p = Uri.parse(path).path;
        return switch ((method, p)) {
          ('GET', '/pool/replicas') => {
            'writable': true,
            'servers': <Object>[],
            'replicas': [
              {
                'id': 'rep-1',
                'serverId': 'owner-a',
                'folderId': 'sh-1',
                'name': 'vis-app',
                'path': '/data/pool/replicas/rep-1',
                'state': 'ready',
                'clonedAt': 1000,
                'branch': 'main',
                'sourceBranch': 'main',
                'sourceVersioned': true,
                'quickSync': true,
                'local': {'dirty': 0, 'ahead': 0},
              },
            ],
          },
          ('GET', '/pool/replicas/rep-1/pushes') => {'pushes': <Object>[]},
          _ => null,
        };
      };

    final ownerSpace = _PoolSessionSpace(ownerApi)
      ..capabilities = {'kernelPool': true, 'kernelPoolReverse': true, 'kernelPoolSourceCheckout': true}
      ..projects = const [Project(id: 'proj-a', name: 'vis-app', path: '/work/vis-app')];
    final relaySpace = _PoolSessionSpace(relayApi, relay: 'srv-b')
      ..capabilities = {'kernelPool': true, 'kernelPoolReverse': true};

    final session = Session.fromJson({
      'id': 's-remote',
      'projectId': 'proj-b',
      'title': '远程会话',
      'agent': 'claude',
      'createdAt': 1,
      'status': 'running',
      'cli': {'state': 'idle', 'since': 1},
      'directory': '/data/pool/replicas/rep-1',
      'ownerProjectId': 'proj-a',
      'poolShareId': 'sh-1',
      'poolReplicaId': 'rep-1',
    });

    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans, brightness: Brightness.light),
        builder: (context, child) => UiScale(
          touch: false,
          child: TapThemeScope(
            brightness: Brightness.light,
            child: FloatHost(child: child!),
          ),
        ),
        home: SessionScreen(
          session: session,
          space: relaySpace,
          localSpace: ownerSpace,
          now: 10,
          waiting: 0,
          visible: false,
          onMenu: () {},
          onMissing: (_) {},
        ),
      ),
    );
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    // 1. 開啟同步浮層 -> 啟動切換本機分支 -> 切換完成前先關閉浮層 -> 請求回傳 409 -> 會話頁彈出提示顯示後端原因。
    final syncChip = find.byType(PoolSyncChip);
    expect(syncChip, findsOneWidget);
    await tester.tap(syncChip);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.byType(PoolSyncPopoverPanel), findsOneWidget);

    await tester.tap(find.text('切换本机分支'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    final gate1 = Completer<void>();
    ownerApi.hold = gate1;
    await tester.tap(find.text('feature-ui'));
    await tester.pump();
    expect(ownerApi.requests.where((r) => r == ('POST', '/pool/shares/sh-1/git/checkout')).length, 1);

    // 先關閉浮層，再放行後端回傳 409。
    ownerApi.hold = null;
    await tester.tap(syncChip);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.byType(PoolSyncPopoverPanel), findsNothing);

    gate1.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(checkoutCalls, 1);
    expect(find.text('本机文件夹有 2 个未提交的改动'), findsOneWidget);
    expect(find.bySemanticsLabel('关闭提示'), findsOneWidget);

    // 關閉提示後再測浮層仍開著時失敗：只顯示浮層內攔截畫面，不額外彈出會話頁提示。
    await tester.tap(find.bySemanticsLabel('关闭提示'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('本机文件夹有 2 个未提交的改动'), findsNothing);

    checkoutResult = const ApiError('本机文件夹有 4 个未提交的改动', 409, {'code': 'dirty', 'count': 4});
    await tester.tap(syncChip);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    await tester.tap(find.text('切换本机分支'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    final gate2 = Completer<void>();
    ownerApi.hold = gate2;
    await tester.tap(find.text('feature-ui'));
    await tester.pump();
    ownerApi.hold = null;
    gate2.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(checkoutCalls, 2);
    expect(find.byType(PoolSyncPopoverPanel), findsOneWidget);
    expect(find.text('本机文件夹有 4 个未提交的改动'), findsOneWidget);
    expect(find.bySemanticsLabel('关闭提示'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 11));
  });
}

class _PoolSessionSpace extends ServerSpace {
  _PoolSessionSpace(this.fake, {super.relay})
    : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final FakeApi fake;
  final _listeners = <void Function(Map<String, dynamic>)>[];

  @override
  Api get api => fake;

  @override
  void listen(void Function(Map<String, dynamic> message) listener) => _listeners.add(listener);

  @override
  void unlisten(void Function(Map<String, dynamic> message) listener) => _listeners.remove(listener);
}
