// 主导端外连反向同步通道与本地项目远程池化执行（A -> B）单元与元件测试：
// 1. 数据模型与接口契约：RemoteServer、PoolPeer、Session 关联字段、PoolApi 授权／撤销／幂等执行／代理同步。
// 2. 侧栏分组（navLayout）：主导端统一视图归入本地项目且隐藏空副本目录；筛选至远程内核或直连远程内核时完整保留独立副本与会话。
// 3. 同步状态区分（resolvePoolSessionSync）：远程任务完成未写回（unpushed）vs 已写回本机（synced）vs 存在写回冲突（conflict）vs 离线独立运行（disconnected）。
// 4. 元件交互：PoolAuthorizeSheet 按服务器一键授权与撤销、NewDraft「执行位置」读取远程内核 CLI／模型并幂等重试 POST /pool/execute、未写回提示条与本机冲突直达条。
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/backend_info.dart';
import 'package:tap_code/logic/pool.dart';
import 'package:tap_code/logic/servers.dart';
import 'package:tap_code/logic/session_order.dart';
import 'package:tap_code/pages/new_draft.dart';
import 'package:tap_code/pages/session/pool_sync_panel.dart';
import 'package:tap_code/pages/settings/pool_authorize_sheet.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'test_now.dart';

class _StubApi extends Api {
  _StubApi(this.handler, {String address = 'http://local', String base = '/api/v1'}) : super(address, 'tok', base);

  final Object? Function(String method, String path, Object? body) handler;
  final requests = <(String, String, Object?)>[];

  Future<T> _run<T>(String method, String path, Object? body) async {
    requests.add((method, path, body));
    final result = handler(method, path, body);
    if (result is ApiError) throw result;
    return jsonDecode(jsonEncode(result)) as T;
  }

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) => _run<T>('GET', path, null);

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) =>
      _run<T>('POST', path, body ?? const {});

  @override
  Future<T> put<T>(String path, [Object? body]) => _run<T>('PUT', path, body ?? const {});

  @override
  Future<T> patch<T>(String path, [Object? body]) => _run<T>('PATCH', path, body ?? const {});

  @override
  Future<T> patchWithin<T>(String path, Object? body, Duration wait) => _run<T>('PATCH', path, body);

  @override
  Future<T> delete<T>(String path) => _run<T>('DELETE', path, null);

  @override
  Future<T> deleteWithin<T>(String path, Duration wait) => _run<T>('DELETE', path, null);
}

class _TestSpace extends ServerSpace {
  _TestSpace(this.stubApi, {String id = 'local', String name = '本机', super.relay, RemoteServer? remoteInfo})
    : super(Server(id: id, name: name, address: stubApi.address, token: 'tok')) {
    if (remoteInfo != null) remote = remoteInfo;
  }

  final _StubApi stubApi;

  @override
  Api get api => stubApi;

  @override
  Future<void> reloadProjects() async {}
}

class _TestWorkspace extends Workspace {
  _TestWorkspace({required this.localSpace, this.relaySpaces = const [], Servers? savedServers})
    : super(savedServers ?? Servers(MemoryStore()));

  final _TestSpace localSpace;
  final List<_TestSpace> relaySpaces;
  final wokenServers = <String>[];

  @override
  ServerSpace? get hostSpace => localSpace;

  @override
  List<ServerSpace> get relays => relaySpaces;

  @override
  List<ServerSpace> get spaces => [
    localSpace,
    for (final r in relaySpaces)
      if (r.remote?.state != 'disconnected') r,
  ];

  @override
  Future<void> setConnection(String server, bool connected) async {
    if (connected) wokenServers.add(server);
  }

  @override
  Future<void> reloadServers() async {}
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

  group('数据模型与 PoolApi 契约', () {
    test('RemoteServer、PoolPeer、BackendInfo 与 Session 池化关联字段解析与 copyWith', () {
      final info = BackendInfo.fromJson({
        'backendId': 'owner-a',
        'capabilities': {'kernelPool': true, 'kernelPoolReverse': true},
      });
      expect(info.kernelPool, isTrue);
      expect(info.kernelPoolReverse, isTrue);

      final srv = RemoteServer.fromJson({
        'id': 'srv-b1',
        'name': 'build-node',
        'url': 'https://b1.example.com',
        'backendId': 'backend-b1',
        'state': 'disconnected',
        'error': '连续5分钟未打开此服务器的会话，已自动断开连接',
        'kernelPool': true,
        'kernelPoolReverse': true,
      });
      expect(srv.backendId, 'backend-b1');
      expect(srv.kernelPool, isTrue);
      expect(srv.kernelPoolReverse, isTrue);
      expect(isIdleDisconnected(srv), isTrue);

      final manualOff = RemoteServer.fromJson({
        'id': 'srv-b2',
        'name': 'manual-off',
        'url': 'https://b2.example.com',
        'state': 'disconnected',
      });
      expect(isIdleDisconnected(manualOff), isFalse);

      final peer = PoolPeer.fromJson({
        'backendId': 'backend-b1',
        'name': 'build-node',
        'version': '0.5.0',
        'seenAt': testNow,
        'deviceValid': true,
        'serverId': 'srv-b1',
        'reverseCapable': true,
        'connected': true,
      });
      expect(peer.serverId, 'srv-b1');
      expect(peer.reverseCapable, isTrue);
      expect(peer.connected, isTrue);

      final session = Session.fromJson({
        'id': 'sess-remote-1',
        'projectId': 'proj-replica-b1',
        'title': '远程编译验证',
        'agent': 'codex',
        'createdAt': testNow,
        'status': 'running',
        'ownerBackendId': 'owner-a',
        'ownerProjectId': 'proj-local-a',
        'poolShareId': 'share-1',
        'poolReplicaId': 'rep-1',
      });
      expect(session.ownerBackendId, 'owner-a');
      expect(session.ownerProjectId, 'proj-local-a');
      expect(session.poolShareId, 'share-1');
      expect(session.poolReplicaId, 'rep-1');

      final roundTrip = Session.fromJson(session.toJson());
      expect(roundTrip.ownerBackendId, 'owner-a');
      expect(roundTrip.ownerProjectId, 'proj-local-a');
      expect(roundTrip.poolShareId, 'share-1');
      expect(roundTrip.poolReplicaId, 'rep-1');

      final tagged = session.copyWith(server: 'srv-b1');
      expect(tagged.server, 'srv-b1');
      expect(tagged.ownerProjectId, 'proj-local-a');
      expect(tagged.poolReplicaId, 'rep-1');
    });

    test('PoolApi 授权、撤销、幂等远程执行与代理／直连副本同步路由', () async {
      final api = _StubApi((method, path, body) {
        switch ((method, path)) {
          case ('POST', '/pool/shares/authorize'):
            return {
              'id': 'share-1',
              'name': 'tap-app',
              'path': '/home/dev/tap-app',
              'state': 'active',
              'useGitignore': true,
              'peers': ['backend-b1'],
            };
          case ('DELETE', '/pool/shares/share-1/grants/backend-b1'):
            return {
              'id': 'share-1',
              'name': 'tap-app',
              'path': '/home/dev/tap-app',
              'state': 'active',
              'useGitignore': true,
              'peers': <String>[],
            };
          case ('POST', '/pool/execute'):
            return {
              'serverId': 'srv-b1',
              'shareId': 'share-1',
              'replicaId': 'rep-1',
              'remoteProjectId': 'proj-rep-1',
              'replica': {
                'id': 'rep-1',
                'serverId': 'owner-a',
                'folderId': 'share-1',
                'name': 'tap-app',
                'path': '/var/lib/tap-code/pool/replicas/rep-1',
                'state': 'ready',
                'clonedAt': testNow,
              },
              'session': {
                'id': 'sess-99',
                'projectId': 'proj-rep-1',
                'title': '运行测试',
                'agent': 'claude',
                'createdAt': testNow,
                'status': 'running',
                'ownerBackendId': 'owner-a',
                'ownerProjectId': 'proj-local-1',
                'poolShareId': 'share-1',
                'poolReplicaId': 'rep-1',
              },
            };
          case ('POST', '/pool/remote/srv-b1/replicas/rep-1/fetch'):
          case ('POST', '/pool/replicas/rep-1/fetch'):
            return {
              'id': 'rep-1',
              'serverId': 'owner-a',
              'folderId': 'share-1',
              'name': 'tap-app',
              'path': '/var/lib/tap-code/pool/replicas/rep-1',
              'state': 'ready',
            };
          case ('POST', '/pool/remote/srv-b1/replicas/rep-1/update'):
          case ('POST', '/pool/replicas/rep-1/update'):
            return {'result': 'updated', 'files': 4};
          case ('POST', '/pool/remote/srv-b1/replicas/rep-1/push'):
          case ('POST', '/pool/replicas/rep-1/push'):
            return {
              'committed': true,
              'push': {'stream': 'st-1', 'replicaId': 'rep-1', 'state': 'synced', 'items': 2},
            };
        }
        throw ApiError('unexpected $method $path', 404);
      });

      final pool = PoolApi(api);
      final shared = await pool.authorizeShare(path: '/home/dev/tap-app', name: 'tap-app', grant: ['srv-b1']);
      expect(shared.peers, ['backend-b1']);

      final afterRevoke = await pool.revokeShareGrant('share-1', 'backend-b1');
      expect(afterRevoke.peers, isEmpty);

      final exec = await pool.executeRemote(
        idempotencyKey: 'uuid-key-1',
        projectId: 'proj-local-1',
        serverId: 'srv-b1',
        agent: 'claude',
        args: const ['--model', 'opus'],
        initialPrompt: '运行构建',
      );
      expect(exec.replicaId, 'rep-1');
      expect(exec.session.ownerProjectId, 'proj-local-1');

      // 主导端代理（serverId != null）与直连 B 端（serverId == null）自动分流
      await pool.remoteReplicaFetch('rep-1', serverId: 'srv-b1', confirm: true);
      await pool.remoteReplicaUpdate('rep-1', serverId: 'srv-b1');
      final proxiedPush = await pool.remoteReplicaPush('rep-1', serverId: 'srv-b1', message: '完成编译修复');
      expect(proxiedPush.committed, isTrue);
      expect(proxiedPush.push?.isSynced, isTrue);

      await pool.remoteReplicaFetch('rep-1');
      await pool.remoteReplicaUpdate('rep-1');
      await pool.remoteReplicaPush('rep-1');

      final paths = [for (final r in api.requests) '${r.$1} ${r.$2}'];
      expect(
        paths,
        containsAll([
          'POST /pool/shares/authorize',
          'DELETE /pool/shares/share-1/grants/backend-b1',
          'POST /pool/execute',
          'POST /pool/remote/srv-b1/replicas/rep-1/fetch',
          'POST /pool/remote/srv-b1/replicas/rep-1/update',
          'POST /pool/remote/srv-b1/replicas/rep-1/push',
          'POST /pool/replicas/rep-1/fetch',
          'POST /pool/replicas/rep-1/update',
          'POST /pool/replicas/rep-1/push',
        ]),
      );
    });
  });

  group('侧栏分组与独立远程运维（navLayout）', () {
    const localProj = Project(id: 'p-local', name: 'tap-code', path: '/home/dev/tap-code');
    const remoteReplicaProj = Project(
      id: 'p-b1-replica',
      name: 'tap-code',
      path: '/var/lib/tap-code/pool/replicas/rep-1',
      server: 'srv-b1',
    );
    const remoteStandaloneProj = Project(
      id: 'p-b1-own',
      name: 'ops-scripts',
      path: '/srv/ops-scripts',
      server: 'srv-b1',
    );

    final localSession = Session(
      id: 's-local',
      projectId: 'p-local',
      title: '本地编辑设计文档',
      agent: 'claude',
      createdAt: 100,
      status: 'running',
    );
    final remotePoolSession = Session(
      id: 's-remote-pool',
      projectId: 'p-b1-replica',
      title: '远程全量编译',
      agent: 'codex',
      createdAt: 200,
      status: 'running',
      server: 'srv-b1',
      ownerBackendId: 'owner-a',
      ownerProjectId: 'p-local',
      poolShareId: 'share-1',
      poolReplicaId: 'rep-1',
    );
    final remoteOwnSession = Session(
      id: 's-remote-own',
      projectId: 'p-b1-own',
      title: '巡检脚本',
      agent: 'claude',
      createdAt: 150,
      status: 'running',
      server: 'srv-b1',
    );

    test('主导端统一视图：远程池化会话归入本地项目且保留 server 标记，隐藏远程空副本文件夹，不影响远程自有项目', () {
      final layout = navLayout(
        [localSession, remotePoolSession, remoteOwnSession],
        const [localProj, remoteReplicaProj, remoteStandaloneProj],
        const ['srv-b1'],
      );

      expect(layout.groups.map((g) => g.key).toList(), ['p-local', 'p-b1-own']);
      final localGroup = layout.groups.first;
      expect(localGroup.server, isNull);
      expect(localGroup.sessions.map((s) => s.id).toList(), ['s-local', 's-remote-pool']);
      expect(localGroup.sessions[1].server, 'srv-b1');
    });

    test('筛选侧栏范围至远程服务器或直连远程服务器时，远程副本目录与全部会话完整正常呈现', () {
      // 1) 在主导端将侧栏筛选至 srv-b1（项目列表仅含 srv-b1 的项目）
      final scopedToB1 = navLayout(
        [remotePoolSession, remoteOwnSession],
        const [remoteReplicaProj, remoteStandaloneProj],
        const ['srv-b1'],
      );
      expect(scopedToB1.groups.map((g) => g.key).toSet(), {'p-b1-replica', 'p-b1-own'});
      final b1ReplicaGroup = scopedToB1.groups.firstWhere((g) => g.key == 'p-b1-replica');
      expect(b1ReplicaGroup.sessions.map((s) => s.id), ['s-remote-pool']);

      // 2) 直接连接至 B1（server == null）
      const directReplicaProj = Project(
        id: 'p-b1-replica',
        name: 'tap-code',
        path: '/var/lib/tap-code/pool/replicas/rep-1',
      );
      final directSession = remotePoolSession.copyWith(clearServer: true);
      final directOnB1 = navLayout([directSession], const [directReplicaProj]);
      expect(directOnB1.groups.single.key, 'p-b1-replica');
      expect(directOnB1.groups.single.sessions.single.id, 's-remote-pool');
    });
  });

  group('远程任务完成与本机文件写回状态区分（resolvePoolSessionSync）', () {
    test('清晰区分改动未写回本机、已写回本机、存在写回冲突与离线独立运行', () {
      const unpushedReplica = PoolReplica(
        id: 'rep-1',
        serverId: 'owner-a',
        folderId: 'share-1',
        name: 'tap-code',
        path: '/data/pool/replicas/rep-1',
        state: 'ready',
        clonedAt: 1000,
        quickSync: true,
        local: PoolReplicaLocal(dirty: 3, ahead: 1),
        latestPush: PoolPush(stream: 'st-0', replicaId: 'rep-1', state: 'synced', items: 1),
      );
      final unpushedOnOwner = resolvePoolSessionSync(unpushedReplica, localOwner: true);
      expect(unpushedOnOwner.kind, PoolSessionSyncKind.unpushed);
      expect(unpushedOnOwner.desktopLabel, '改动未写回本机');
      expect(unpushedOnOwner.mobileLabel, '未写回');

      final unpushedDirectB = resolvePoolSessionSync(unpushedReplica, localOwner: false);
      expect(unpushedDirectB.kind, PoolSessionSyncKind.unpushed);
      expect(unpushedDirectB.desktopLabel, '改动未推送');
      expect(unpushedDirectB.mobileLabel, '未推送');

      const cleanSyncedReplica = PoolReplica(
        id: 'rep-1',
        serverId: 'owner-a',
        folderId: 'share-1',
        name: 'tap-code',
        path: '/data/pool/replicas/rep-1',
        state: 'ready',
        clonedAt: 1000,
        quickSync: true,
        local: PoolReplicaLocal(dirty: 0, ahead: 0),
        latestPush: PoolPush(stream: 'st-1', replicaId: 'rep-1', state: 'synced', items: 3, commit: '1234567890'),
      );
      final syncedOnOwner = resolvePoolSessionSync(cleanSyncedReplica, localOwner: true);
      expect(syncedOnOwner.kind, PoolSessionSyncKind.synced);
      expect(syncedOnOwner.desktopLabel, '已写回本机');
      expect(syncedOnOwner.mobileLabel, '已写回');

      const blockedLocalShare = PoolShare(
        id: 'share-1',
        name: 'tap-code',
        path: '/home/dev/tap-code',
        state: 'blocked',
        blockedTx: 'tx-conflict-1',
      );
      final conflictOnOwner = resolvePoolSessionSync(
        cleanSyncedReplica,
        localOwner: true,
        localShare: blockedLocalShare,
      );
      expect(conflictOnOwner.kind, PoolSessionSyncKind.conflict);
      expect(conflictOnOwner.desktopLabel, '存在写回冲突');

      const offlineReplica = PoolReplica(
        id: 'rep-1',
        serverId: 'owner-a',
        folderId: 'share-1',
        name: 'tap-code',
        path: '/data/pool/replicas/rep-1',
        state: 'disconnected',
        clonedAt: 1000,
        quickSync: true,
      );
      final offlineOnOwner = resolvePoolSessionSync(offlineReplica, localOwner: true);
      expect(offlineOnOwner.kind, PoolSessionSyncKind.disconnected);
      expect(offlineOnOwner.detail, contains('离线期间独立工作'));
    });
  });

  group('元件交互验证', () {
    testWidgets('PoolAuthorizeSheet 展示已添加远程内核、提示旧版升级，并支持按服务器一键授权与撤销', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      var currentShare = <String, Object?>{
        'id': 'share-1',
        'name': 'local-app',
        'path': '/home/dev/local-app',
        'state': 'active',
        'excludes': ['node_modules/'],
        'useGitignore': true,
        'peers': <String>[],
      };
      var hasShare = false;

      final localApi = _StubApi((method, path, body) {
        switch ((method, path)) {
          case ('GET', '/pool/shares'):
            return {
              'writable': true,
              'shares': hasShare ? [currentShare] : <Object>[],
            };
          case ('GET', '/pool/peers'):
            return {
              'peers': [
                {
                  'backendId': 'backend-b1',
                  'name': 'build-01',
                  'version': '0.5.0',
                  'serverId': 'srv-b1',
                  'reverseCapable': true,
                  'connected': true,
                  'deviceValid': true,
                },
              ],
            };
          case ('GET', '/servers'):
            return [
              {
                'id': 'srv-b1',
                'name': 'build-01',
                'url': 'https://bero.example.com',
                'backendId': 'backend-b1',
                'state': 'online',
                'kernelPool': true,
                'kernelPoolReverse': true,
              },
              {
                'id': 'srv-old',
                'name': 'legacy-box',
                'url': 'https://old.example.com',
                'backendId': 'backend-old',
                'state': 'online',
                'kernelPool': false,
                'kernelPoolReverse': false,
              },
            ];
          case ('POST', '/pool/shares/preview'):
            return {
              'files': 42,
              'bytes': 102400,
              'excluded': 5,
              'gitignoreExcluded': 3,
              'tooLarge': 0,
              'unsupported': 0,
              'sensitive': <String>[],
              'entries': <Object>[],
            };
          case ('POST', '/pool/shares/authorize'):
            hasShare = true;
            currentShare = {
              ...currentShare,
              'peers': ['backend-b1'],
            };
            return currentShare;
          case ('DELETE', '/pool/shares/share-1/grants/backend-b1'):
            currentShare = {...currentShare, 'peers': <String>[]};
            return currentShare;
        }
        throw ApiError('unexpected $method $path', 404);
      });

      final localSpace = _TestSpace(localApi)..capabilities = {'kernelPool': true, 'kernelPoolReverse': true};
      final ws = _TestWorkspace(localSpace: localSpace);
      const project = Project(id: 'p1', name: 'local-app', path: '/home/dev/local-app');

      await tester.pumpWidget(
        _wrap(
          desktop: true,
          child: PoolAuthorizeSheet(workspace: ws, project: project),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('本地项目：local-app'), findsOneWidget);
      expect(find.text('42 个文件 · 100 KB'), findsOneWidget);
      expect(find.text('需升级远程内核以支持反向同步通道'), findsOneWidget);

      // 一键授权 build-01
      await tester.tap(find.bySemanticsLabel('授权 build-01 远程执行此项目'));
      await tester.pumpAndSettle();

      expect(find.text('已授权「build-01」远程执行此项目'), findsOneWidget);
      expect(find.text('已授权'), findsOneWidget);

      // 单独撤销 build-01（等待 ArmedDangerButton 0.6s 冷却后确认）
      await tester.tap(find.bySemanticsLabel('撤销 build-01 的远程执行授权'));
      await tester.pump();
      expect(find.textContaining('撤销后该远程内核无法继续拉取或推送此项目'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 700));
      await tester.tap(find.text('确认撤销'));
      await tester.pumpAndSettle();

      expect(find.text('已撤销「build-01」对此项目的访问授权'), findsOneWidget);
      expect(
        localApi.requests.map((r) => '${r.$1} ${r.$2}'),
        containsAll([
          'POST /pool/shares/preview',
          'POST /pool/shares/authorize',
          'DELETE /pool/shares/share-1/grants/backend-b1',
        ]),
      );
    });

    testWidgets('PoolAuthorizeSheet 改了排除规则后旧的扫描与敏感文件确认失效，重新扫描后才能授权', (tester) async {
      tester.view.physicalSize = const Size(1280, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      var scans = 0;
      final localApi = _StubApi((method, path, body) {
        switch ((method, path)) {
          case ('GET', '/pool/shares'):
            return {'writable': true, 'shares': <Object>[]};
          case ('GET', '/pool/peers'):
            return {'peers': <Object>[]};
          case ('GET', '/servers'):
            return [
              {
                'id': 'srv-b1',
                'name': 'build-01',
                'url': 'https://bero.example.com',
                'backendId': 'backend-b1',
                'state': 'online',
                'kernelPool': true,
                'kernelPoolReverse': true,
              },
            ];
          case ('POST', '/pool/shares/preview'):
            scans++;
            return {
              'files': scans == 1 ? 42 : 40,
              'bytes': 102400,
              'excluded': 5,
              'gitignoreExcluded': 3,
              'tooLarge': 0,
              'unsupported': 0,
              'sensitive': scans == 1 ? ['.env'] : <String>[],
              'entries': <Object>[],
            };
          case ('POST', '/pool/shares/authorize'):
            return {
              'id': 'share-1',
              'name': 'local-app',
              'path': '/home/dev/local-app',
              'state': 'active',
              'excludes': (body as Map)['excludes'],
              'useGitignore': true,
              'peers': ['backend-b1'],
            };
        }
        throw ApiError('unexpected $method $path', 404);
      });
      final localSpace = _TestSpace(localApi)..capabilities = {'kernelPool': true, 'kernelPoolReverse': true};
      final ws = _TestWorkspace(localSpace: localSpace);
      const project = Project(id: 'p1', name: 'local-app', path: '/home/dev/local-app');

      await tester.pumpWidget(
        _wrap(
          desktop: true,
          child: PoolAuthorizeSheet(workspace: ws, project: project),
        ),
      );
      await tester.pumpAndSettle();
      int authorizeCalls() => localApi.requests.where((r) => r.$2 == '/pool/shares/authorize').length;
      final grant = find.bySemanticsLabel('授权 build-01 远程执行此项目');

      // 有疑似敏感文件：未确认前不能授权。
      expect(find.text('检测到 1 个疑似包含凭据或密钥的文件'), findsOneWidget);
      await tester.tap(grant);
      await tester.pumpAndSettle();
      expect(authorizeCalls(), 0);
      await tester.tap(find.bySemanticsLabel('已确认上述疑似敏感文件可纳入远程同步'));
      await tester.pumpAndSettle();

      // 改了自定义排除规则：旧的扫描结果与确认一起失效，按授权不会送出。
      await tester.tap(find.textContaining('自定义与预设排除规则'));
      await tester.pumpAndSettle();
      await tester.enterText(find.bySemanticsLabel('自定义排除规则，每行一条'), 'tmp-cache/');
      await tester.pumpAndSettle();
      expect(find.text('排除规则已更改，上方的文件数与安全检查结果已失效。重新扫描后才能授权。'), findsOneWidget);
      expect(find.bySemanticsLabel('已确认上述疑似敏感文件可纳入远程同步'), findsNothing);
      await tester.tap(grant);
      await tester.pumpAndSettle();
      expect(authorizeCalls(), 0);

      // 重新扫描后照新规则授权。
      await tester.tap(find.text('重新扫描'));
      await tester.pumpAndSettle();
      expect(scans, 2);
      expect(find.textContaining('排除规则已更改'), findsNothing);
      expect(find.text('40 个文件 · 100 KB'), findsOneWidget);
      await tester.tap(grant);
      await tester.pumpAndSettle();
      expect(authorizeCalls(), 1);
      final sent = localApi.requests.lastWhere((r) => r.$2 == '/pool/shares/authorize').$3 as Map;
      expect(sent['excludes'], contains('tmp-cache/'));
    });

    testWidgets('NewDraft 选择远程执行位置时加载远程内核模型，且失败重试复用同一 idempotencyKey', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final executeBodies = <Map<String, dynamic>>[];
      var failOnce = true;

      final localApi = _StubApi((method, path, body) {
        final uri = Uri.parse(path);
        switch ((method, uri.path)) {
          case ('GET', '/pool/replicas'):
            return {'writable': true, 'servers': <Object>[], 'replicas': <Object>[]};
          case ('GET', '/pool/shares'):
            return {
              'writable': true,
              'shares': [
                {
                  'id': 'share-1',
                  'name': 'local-app',
                  'path': '/home/dev/local-app',
                  'state': 'active',
                  'useGitignore': true,
                  'peers': ['backend-b1'],
                },
              ],
            };
          case ('GET', '/pool/peers'):
            return {
              'peers': [
                {
                  'backendId': 'backend-b1',
                  'name': 'build-01',
                  'serverId': 'srv-b1',
                  'reverseCapable': true,
                  'connected': true,
                  'deviceValid': true,
                },
              ],
            };
          case ('GET', '/projects/p1/worktree/bases'):
            return {
              'repo': true,
              'commits': true,
              'branch': 'main',
              'branches': ['main'],
            };
          case ('GET', '/projects/p1/commands'):
            return {'commands': <Object>[]};
          case ('GET', '/agents/claude/models'):
            return {
              'models': [
                {'id': 'local-only-model', 'name': 'Local Model', 'efforts': <Object>[]},
              ],
              'default': {'model': 'local-only-model', 'modelName': 'Local Model'},
            };
          case ('POST', '/pool/execute'):
            final req = (body! as Map).cast<String, dynamic>();
            executeBodies.add(req);
            if (failOnce) {
              failOnce = false;
              throw const ApiError('远程同步通道握手超时', 504);
            }
            return {
              'serverId': 'srv-b1',
              'shareId': 'share-1',
              'replicaId': 'rep-1',
              'remoteProjectId': 'proj-b1-rep',
              'replica': {
                'id': 'rep-1',
                'serverId': 'owner-a',
                'folderId': 'share-1',
                'name': 'local-app',
                'path': '/var/lib/tap-code/pool/replicas/rep-1',
                'state': 'ready',
                'clonedAt': testNow,
              },
              'session': {
                'id': 'sess-b1-1',
                'projectId': 'proj-b1-rep',
                'title': '远程编译',
                'agent': req['agent'],
                'createdAt': testNow,
                'status': 'running',
                'ownerBackendId': 'owner-a',
                'ownerProjectId': 'p1',
                'poolShareId': 'share-1',
                'poolReplicaId': 'rep-1',
              },
            };
        }
        return const <String, Object?>{};
      });

      final remoteApi = _StubApi((method, path, body) {
        final uri = Uri.parse(path);
        if (method == 'GET' && uri.path == '/agents/codex/models') {
          return {
            'models': [
              {'id': 'bero-codex-pro', 'name': 'Bero Codex Pro', 'efforts': <Object>[]},
            ],
            'default': {'model': 'bero-codex-pro', 'modelName': 'Bero Codex Pro'},
          };
        }
        return const <String, Object?>{};
      }, base: '/api/v1/servers/srv-b1/api');

      final localSpace = _TestSpace(localApi)
        ..capabilities = {'kernelPool': true, 'kernelPoolReverse': true}
        ..projects = const [Project(id: 'p1', name: 'local-app', path: '/home/dev/local-app')]
        ..agents = const [
          {'id': 'claude', 'name': 'Claude Code', 'available': true},
        ];

      final b1Space =
          _TestSpace(
              remoteApi,
              id: 'srv-b1',
              name: 'build-01',
              relay: 'srv-b1',
              remoteInfo: const RemoteServer(
                id: 'srv-b1',
                name: 'build-01',
                url: 'https://bero.example.com',
                backendId: 'backend-b1',
                state: 'online',
                kernelPool: true,
                kernelPoolReverse: true,
              ),
            )
            ..capabilities = {'kernelPool': true, 'kernelPoolReverse': true}
            ..agents = const [
              // 远程内核 B1 仅安装了 Codex（未安装 Claude Code），验证执行位置切换后读取 B1 的 CLI 与模型
              {'id': 'codex', 'name': 'Codex', 'available': true},
            ];

      final ws = _TestWorkspace(localSpace: localSpace, relaySpaces: [b1Space]);
      final text = TextEditingController(text: '执行完整集成测试');
      final cfg = DraftConfig();
      final created = <Session>[];
      addTearDown(text.dispose);

      await tester.pumpWidget(
        _wrap(
          desktop: true,
          child: NewDraft(
            workspace: ws,
            config: cfg,
            text: text,
            agent: 'claude',
            projectId: 'p1',
            waiting: 0,
            hello: '下午好',
            plugins: const [],
            onMenu: null,
            onCreated: created.add,
            onMissing: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 切换「执行位置」为远程内核 build-01
      expect(find.bySemanticsLabel('执行位置：本机'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('执行位置：本机'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('build-01'));
      await tester.pumpAndSettle();

      expect(find.bySemanticsLabel('执行位置：build-01'), findsOneWidget);
      // 自动切到 B1 可用的 Codex 并从 B1 加载模型清单
      expect(remoteApi.requests.any((r) => r.$2 == '/agents/codex/models'), isTrue);
      await tester.tap(find.text('默认模型'));
      await tester.pumpAndSettle();
      expect(find.text('Bero Codex Pro'), findsOneWidget);
      await tester.tap(find.text('Bero Codex Pro'));
      await tester.pumpAndSettle();
      expect(find.text('Bero Codex Pro'), findsOneWidget);

      // 首次点击发送：模拟 504 失败，草稿保留且展示重试条
      await tester.tap(find.bySemanticsLabel('发送并开始会话'));
      await tester.pumpAndSettle();
      expect(executeBodies, hasLength(1));
      final firstKey = executeBodies.first['idempotencyKey'] as String;
      expect(firstKey, isNotEmpty);
      expect(text.text, '执行完整集成测试');
      expect(find.text('重试'), findsOneWidget);

      // 点击「重试」：必须复用完全相同的 idempotencyKey！
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(executeBodies, hasLength(2));
      expect(executeBodies[1]['idempotencyKey'], firstKey);
      expect(executeBodies[1]['projectId'], 'p1');
      expect(executeBodies[1]['serverId'], 'srv-b1');
      expect(executeBodies[1]['agent'], 'codex');
      expect(created, hasLength(1));
      expect(created.single.server, 'srv-b1');
      expect(created.single.ownerProjectId, 'p1');
      expect(b1Space.sessions.any((s) => s.id == 'sess-b1-1'), isTrue);
    });

    testWidgets('NewDraft 遇到 409 branch_choice：原位顯示兩個按鈕、保留草稿與模型、同選複用冪等鍵、改選換鍵、dirty 保留選擇', (tester) async {
      final executeBodies = <Map<String, dynamic>>[];
      var attempt = 0;

      final localApi = _StubApi((method, path, body) {
        switch ((method, path)) {
          case ('GET', '/pool/shares'):
            return {
              'writable': true,
              'shares': [
                {
                  'id': 'share-1',
                  'name': 'tap-app',
                  'path': '/home/dev/tap-app',
                  'state': 'active',
                  'useGitignore': true,
                  'peers': ['backend-b1'],
                },
              ],
            };
          case ('GET', '/pool/peers'):
            return {
              'peers': [
                {
                  'backendId': 'backend-b1',
                  'name': 'build-01',
                  'serverId': 'srv-b1',
                  'reverseCapable': true,
                  'connected': true,
                  'deviceValid': true,
                },
              ],
            };
          case ('GET', '/pool/replicas'):
            return {'replicas': <Object>[], 'servers': <Object>[], 'writable': true};
          case ('POST', '/pool/execute'):
            attempt++;
            final map = (body as Map).cast<String, dynamic>();
            executeBodies.add(map);
            if (attempt == 1) {
              throw const ApiError('需要选择分支', 409, {
                'code': 'branch_choice',
                'branches': {'replica': 'feature-a', 'source': 'feature-b'},
              });
            }
            if (attempt == 2 || attempt == 3) {
              throw const ApiError('本地副本有 1 个未提交的文件，请先清理后再切换', 409, {'code': 'dirty'});
            }
            return {
              'serverId': 'srv-b1',
              'shareId': 'share-1',
              'replicaId': 'rep-1',
              'remoteProjectId': 'proj-rep-1',
              'replica': {
                'id': 'rep-1',
                'serverId': 'owner-a',
                'folderId': 'share-1',
                'name': 'tap-app',
                'path': '/var/lib/tap-code/pool/replicas/rep-1',
                'state': 'ready',
                'clonedAt': testNow,
                'branch': 'feature-a',
                'sourceBranch': 'feature-b',
              },
              'session': {
                'id': 'sess-keep-1',
                'projectId': 'proj-rep-1',
                'agent': 'codex',
                'createdAt': testNow,
                'status': 'running',
                'ownerBackendId': 'owner-a',
                'ownerProjectId': 'p1',
                'poolShareId': 'share-1',
                'poolReplicaId': 'rep-1',
              },
            };
        }
        return <String, dynamic>{};
      });

      final remoteApi = _StubApi((method, path, body) {
        if (method == 'GET' && path == '/agents/codex/models') {
          return {
            'models': [
              {'id': 'codex-pro', 'name': 'Bero Codex Pro'},
            ],
          };
        }
        return <String, dynamic>{};
      });

      final localSpace = _TestSpace(localApi)
        ..capabilities = {'kernelPool': true, 'kernelPoolReverse': true}
        ..projects = [const Project(id: 'p1', name: 'tap-app', path: '/home/dev/tap-app')]
        ..agents = [
          {'id': 'claude', 'name': 'Claude Code', 'available': true},
        ];
      final b1Space =
          _TestSpace(
              remoteApi,
              id: 'srv-b1',
              name: 'build-01',
              relay: 'srv-b1',
              remoteInfo: const RemoteServer(
                id: 'srv-b1',
                name: 'build-01',
                url: 'https://bero.example.com',
                state: 'online',
                backendId: 'backend-b1',
              ),
            )
            ..capabilities = {'kernelPool': true, 'kernelPoolReverse': true}
            ..agents = [
              {'id': 'codex', 'name': 'Codex', 'available': true},
            ];

      final ws = _TestWorkspace(localSpace: localSpace, relaySpaces: [b1Space]);
      final text = TextEditingController(text: '测试分支选择草稿保留');
      final cfg = DraftConfig();
      final created = <Session>[];
      addTearDown(text.dispose);

      await tester.pumpWidget(
        _wrap(
          desktop: true,
          child: NewDraft(
            workspace: ws,
            config: cfg,
            text: text,
            agent: 'claude',
            projectId: 'p1',
            waiting: 0,
            hello: '下午好',
            plugins: const [],
            onMenu: null,
            onCreated: created.add,
            onMissing: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.bySemanticsLabel('执行位置：本机'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('build-01'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('默认模型'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Bero Codex Pro'));
      await tester.pumpAndSettle();

      // 1. 首次送出回 409 branch_choice：原位顯示選擇、保留草稿與模型。
      await tester.tap(find.bySemanticsLabel('发送并开始会话'));
      await tester.pumpAndSettle();
      expect(find.text('「build-01」上的副本在 feature-a，本机当前在 feature-b。要在哪个分支开始？'), findsOneWidget);
      expect(find.text('切换到 feature-b'), findsOneWidget);
      expect(find.text('继续使用 feature-a'), findsOneWidget);
      expect(text.text, '测试分支选择草稿保留');
      expect(find.text('Bero Codex Pro'), findsOneWidget);
      expect(created, isEmpty);

      // 2. 點「切换到 feature-b」回 409 dirty：原位顯示錯誤並保留選擇，再點同按鈕複用同一個冪等鍵。
      await tester.tap(find.text('切换到 feature-b'));
      await tester.pumpAndSettle();
      expect(find.text('本地副本有 1 个未提交的文件，请先清理后再切换'), findsOneWidget);
      expect(find.text('切换到 feature-b'), findsOneWidget);
      expect(find.text('继续使用 feature-a'), findsOneWidget);
      final followKey1 = executeBodies[1]['idempotencyKey'] as String;
      expect(executeBodies[1]['branchChoice'], {'mode': 'follow', 'branch': 'feature-b'});

      await tester.tap(find.text('切换到 feature-b'));
      await tester.pumpAndSettle();
      expect(executeBodies[2]['idempotencyKey'], followKey1);

      // 3. 改點「继续使用 feature-a」：換新的冪等鍵並成功啟動會話。
      await tester.tap(find.text('继续使用 feature-a'));
      await tester.pumpAndSettle();
      final keepKey = executeBodies[3]['idempotencyKey'] as String;
      expect(keepKey, isNot(followKey1));
      expect(executeBodies[3]['branchChoice'], {'mode': 'keep', 'branch': 'feature-a'});
      expect(created, hasLength(1));
      expect(created.single.id, 'sess-keep-1');
    });

    testWidgets('NewDraft 分支選擇回 409 changed 時收起舊選擇，切換成功帶 archivedBranch 時顯示提示', (tester) async {
      final executeBodies = <Map<String, dynamic>>[];
      var attempt = 0;

      final localApi = _StubApi((method, path, body) {
        switch ((method, path)) {
          case ('GET', '/pool/shares'):
            return {
              'writable': true,
              'shares': [
                {
                  'id': 'share-1',
                  'name': 'tap-app',
                  'path': '/home/dev/tap-app',
                  'state': 'active',
                  'useGitignore': true,
                  'peers': ['backend-b1'],
                },
              ],
            };
          case ('GET', '/pool/peers'):
            return {
              'peers': [
                {
                  'backendId': 'backend-b1',
                  'name': 'build-01',
                  'serverId': 'srv-b1',
                  'reverseCapable': true,
                  'connected': true,
                  'deviceValid': true,
                },
              ],
            };
          case ('GET', '/pool/replicas'):
            return {'replicas': <Object>[], 'servers': <Object>[], 'writable': true};
          case ('POST', '/pool/execute'):
            attempt++;
            executeBodies.add((body as Map).cast<String, dynamic>());
            if (attempt == 1) {
              throw const ApiError('需要选择分支', 409, {
                'code': 'branch_choice',
                'branches': {'replica': 'feature-a', 'source': 'feature-b'},
              });
            }
            if (attempt == 2) {
              throw const ApiError('「本机」当前在分支 feature-c，请重新确认后再切换', 409, {'code': 'changed'});
            }
            if (attempt == 3) {
              throw const ApiError('需要选择分支', 409, {
                'code': 'branch_choice',
                'branches': {'replica': 'feature-a', 'source': 'feature-c'},
              });
            }
            return {
              'serverId': 'srv-b1',
              'shareId': 'share-1',
              'replicaId': 'rep-1',
              'remoteProjectId': 'proj-rep-1',
              'switch': {'result': 'switched', 'files': 2, 'archivedBranch': 'feature-c-old-1700000000'},
              'session': {
                'id': 'sess-follow-c',
                'projectId': 'proj-rep-1',
                'agent': 'codex',
                'createdAt': testNow,
                'status': 'running',
                'ownerBackendId': 'owner-a',
                'ownerProjectId': 'p1',
                'poolShareId': 'share-1',
                'poolReplicaId': 'rep-1',
              },
            };
        }
        return <String, dynamic>{};
      });

      final remoteApi = _StubApi((method, path, body) => <String, dynamic>{});
      final localSpace = _TestSpace(localApi)
        ..capabilities = {'kernelPool': true, 'kernelPoolReverse': true}
        ..projects = [const Project(id: 'p1', name: 'tap-app', path: '/home/dev/tap-app')]
        ..agents = [
          {'id': 'claude', 'name': 'Claude Code', 'available': true},
        ];
      final b1Space =
          _TestSpace(
              remoteApi,
              id: 'srv-b1',
              name: 'build-01',
              relay: 'srv-b1',
              remoteInfo: const RemoteServer(
                id: 'srv-b1',
                name: 'build-01',
                url: 'https://bero.example.com',
                state: 'online',
                backendId: 'backend-b1',
              ),
            )
            ..capabilities = {'kernelPool': true, 'kernelPoolReverse': true}
            ..agents = [
              {'id': 'codex', 'name': 'Codex', 'available': true},
            ];

      final ws = _TestWorkspace(localSpace: localSpace, relaySpaces: [b1Space]);
      final text = TextEditingController(text: '验证 changed 与 archivedBranch');
      final cfg = DraftConfig();
      final created = <Session>[];
      addTearDown(text.dispose);

      await tester.pumpWidget(
        _wrap(
          desktop: true,
          child: NewDraft(
            workspace: ws,
            config: cfg,
            text: text,
            agent: 'claude',
            projectId: 'p1',
            waiting: 0,
            hello: '下午好',
            plugins: const [],
            onMenu: null,
            onCreated: created.add,
            onMissing: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.bySemanticsLabel('执行位置：本机'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('build-01'));
      await tester.pumpAndSettle();

      await tester.tap(find.bySemanticsLabel('发送并开始会话'));
      await tester.pumpAndSettle();
      expect(find.text('切换到 feature-b'), findsOneWidget);

      // 選「切换到 feature-b」回 409 changed：收起舊的選擇、顯示原因、清除冪等鍵。
      await tester.tap(find.text('切换到 feature-b'));
      await tester.pumpAndSettle();
      expect(find.text('切换到 feature-b'), findsNothing);
      expect(find.text('「本机」当前在分支 feature-c，请重新确认后再切换'), findsOneWidget);

      // 重新送出得到新的分支選擇，選「切换到 feature-c」成功並顯示原分支保留提示。
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(find.text('切换到 feature-c'), findsOneWidget);
      await tester.tap(find.text('切换到 feature-c'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('原分支的本地提交已保留在 feature-c-old-1700000000'), findsOneWidget);
      expect(created.single.id, 'sess-follow-c');
      // 讓 6 秒 Toast 計時器自然收尾，避免 widget 測試結束時殘留未執行的 Timer。
      await tester.pump(const Duration(seconds: 7));
    });

    testWidgets('PoolUnpushedNoticeBar 与主導端 PoolConflictBanner 呈现非干扰写回与本机冲突入口', (tester) async {
      var pushed = 0;
      var resolved = 0;

      await tester.pumpWidget(
        _wrap(
          desktop: true,
          child: Column(
            children: [
              PoolUnpushedNoticeBar(dirty: 3, ahead: 0, onPush: () => pushed++, onClose: () {}),
              PoolConflictBanner(
                serverName: '本机',
                localOwner: true,
                refreshing: false,
                onRefresh: () {},
                onResolveLocal: () => resolved++,
                onDismiss: () {},
              ),
            ],
          ),
        ),
      );

      expect(find.text('远程任务已暂停或完成，共 3 项改动尚未推送写回本机'), findsOneWidget);
      await tester.tap(find.text('推送并写回本机'));
      expect(pushed, 1);

      expect(find.textContaining('存在写回冲突，本机改动已受保护'), findsOneWidget);
      await tester.tap(find.text('在本机处理冲突'));
      expect(resolved, 1);
    });

    testWidgets('PoolUnpushedNoticeBar 直接在執行端打開的會話：寫推送到來源，不寫写回本机；改動有變化時給重新确认', (tester) async {
      var pushed = 0;
      Future<void> show(PoolUnpushedNoticeBar bar) => tester.pumpWidget(_wrap(desktop: true, child: bar));
      PoolUnpushedNoticeBar bar({bool pushing = false, bool preparing = false, PoolActionOutcome? outcome}) =>
          PoolUnpushedNoticeBar(
            dirty: 2,
            ahead: 1,
            source: '笔记本',
            pushing: pushing,
            preparing: preparing,
            outcome: outcome,
            onPush: () => pushed++,
            onClose: () {},
          );
      await show(bar());
      expect(find.text('任务已暂停或完成，共 2 项改动与 1 个提交尚未推送到「笔记本」'), findsOneWidget);
      expect(find.textContaining('写回本机'), findsNothing);
      await tester.tap(find.text('推送本地改动'));
      expect(pushed, 1);

      // 還在讀要推送的改動：不寫「正在推送」。
      await show(bar(pushing: true, preparing: true));
      expect(find.text('正在读取要推送的改动…'), findsOneWidget);
      await show(bar(pushing: true));
      expect(find.text('正在推送改动到「笔记本」…'), findsOneWidget);

      await show(
        bar(outcome: poolPushErrorOutcome(const ApiError('要提交的改动在确认后有变化，请重新确认后再推送', 409, {'code': 'changed'}))),
      );
      await tester.tap(find.text('重新确认'));
      expect(pushed, 2);
      await show(bar(outcome: poolPushErrorOutcome(const ApiError('连接超时', 504))));
      expect(find.text('重新确认'), findsNothing);
    });

    for (final desktop in [true, false]) {
      testWidgets('新會話選了未授權的遠端（${desktop ? '電腦' : '手機'}）：底部「授权并继续」一步授權；按送出時授權後接著送出，取消則留著草稿', (tester) async {
        tester.view.physicalSize = desktop ? const Size(1280, 860) : const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        final executes = <Object?>[];
        final grants = <Object?>[];
        Map<String, Object?> share(List<String> peers) => {
          'id': 'share-1',
          'name': 'local-app',
          'path': '/home/dev/local-app',
          'state': 'active',
          'useGitignore': true,
          'peers': peers,
        };
        var peers = <String>[];
        final localApi = _StubApi((method, path, body) {
          final uri = Uri.parse(path);
          switch ((method, uri.path)) {
            case ('GET', '/pool/replicas'):
              return {'writable': true, 'servers': <Object>[], 'replicas': <Object>[]};
            case ('GET', '/pool/shares'):
              return {
                'writable': true,
                'shares': peers.isEmpty ? <Object>[] : [share(peers)],
              };
            case ('GET', '/pool/peers'):
              return {'peers': <Object>[]};
            case ('GET', '/servers'):
              return [
                {
                  'id': 'srv-b1',
                  'name': 'build-01',
                  'url': 'https://build.example.com',
                  'backendId': 'backend-b1',
                  'state': 'online',
                  'kernelPool': true,
                  'kernelPoolReverse': true,
                },
              ];
            case ('POST', '/pool/shares/preview'):
              return {
                'files': 3,
                'bytes': 1024,
                'excluded': 0,
                'gitignoreExcluded': 0,
                'tooLarge': 0,
                'unsupported': 0,
                'sensitive': ['.env'],
                'entries': <Object>[],
              };
            case ('POST', '/pool/shares/authorize'):
              grants.add(body);
              peers = ['backend-b1'];
              return share(peers);
            case ('POST', '/pool/execute'):
              executes.add(body);
              throw const ApiError('远程同步通道握手超时', 504);
          }
          return const <String, Object?>{};
        });
        final remoteApi = _StubApi((_, _, _) => const <String, Object?>{}, base: '/api/v1/servers/srv-b1/api');
        final localSpace = _TestSpace(localApi)
          ..capabilities = {'kernelPool': true, 'kernelPoolReverse': true}
          ..projects = const [Project(id: 'p1', name: 'local-app', path: '/home/dev/local-app')]
          ..agents = const [
            {'id': 'claude', 'name': 'Claude Code', 'available': true},
          ];
        final remote =
            _TestSpace(
                remoteApi,
                id: 'srv-b1',
                name: 'build-01',
                relay: 'srv-b1',
                remoteInfo: const RemoteServer(
                  id: 'srv-b1',
                  name: 'build-01',
                  url: 'https://build.example.com',
                  backendId: 'backend-b1',
                  state: 'online',
                  kernelPool: true,
                  kernelPoolReverse: true,
                ),
              )
              ..capabilities = {'kernelPool': true, 'kernelPoolReverse': true}
              ..agents = const [
                {'id': 'claude', 'name': 'Claude Code', 'available': true},
              ];
        final text = TextEditingController(text: '跑一遍测试');
        addTearDown(text.dispose);
        await tester.pumpWidget(
          _wrap(
            desktop: desktop,
            child: NewDraft(
              workspace: _TestWorkspace(localSpace: localSpace, relaySpaces: [remote]),
              config: DraftConfig(),
              text: text,
              agent: 'claude',
              projectId: 'p1',
              waiting: 0,
              hello: '下午好',
              plugins: const [],
              onMenu: null,
              onCreated: (_) {},
              onMissing: (_) {},
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.bySemanticsLabel('执行位置：本机'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('build-01'));
        await tester.pumpAndSettle();

        // 授權面板：那一列不另放「授权」，底部只有取消與「授权并继续」；疑似敏感檔確認前不能按。
        expect(find.byType(PoolAuthorizeSheet), findsOneWidget);
        expect(find.bySemanticsLabel('授权 build-01 远程执行此项目'), findsNothing);
        expect(find.text('请先确认疑似敏感文件。'), findsOneWidget);
        expect(find.bySemanticsLabel('请先确认疑似敏感文件。'), findsOneWidget);
        await tester.tap(find.text('授权并继续'));
        await tester.pumpAndSettle();
        expect(grants, isEmpty);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(find.byType(PoolAuthorizeSheet), findsNothing);
        expect(find.bySemanticsLabel('执行位置：build-01'), findsOneWidget);
        expect(executes, isEmpty);

        // 按送出：同一個面板，授權成功就接著送出那一句。
        await tester.tap(find.bySemanticsLabel('发送并开始会话'));
        await tester.pumpAndSettle();
        await tester.tap(find.bySemanticsLabel('已确认上述疑似敏感文件可纳入远程同步'));
        await tester.pumpAndSettle();
        expect(find.text('请先确认疑似敏感文件。'), findsNothing);
        await tester.tap(find.text('授权并继续'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('已授权「build-01」执行此项目'), findsOneWidget);
        await tester.pumpAndSettle();
        expect(find.byType(PoolAuthorizeSheet), findsNothing);
        expect(grants, hasLength(1));
        expect(executes, hasLength(1));
        expect((executes.single! as Map)['serverId'], 'srv-b1');
        // 這次沒送成（模擬逾時）：草稿還在。
        expect(text.text, '跑一遍测试');
        await tester.pump(const Duration(seconds: 7));
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('PoolAuthorizeSheet 尚未连接远程内核时直接内嵌外连表单，连接后当场授权', (tester) async {
      var servers = <Map<String, Object?>>[];
      var peers = <Map<String, Object?>>[];
      Map<String, Object?>? currentShare;
      Map<String, Object?>? postServerBody;
      Map<String, Object?>? authorizeBody;

      final localApi = _StubApi((method, path, body) {
        if (method == 'GET' && path == '/pool/shares') {
          return {
            'shares': [?currentShare],
            'writable': true,
          };
        }
        if (method == 'GET' && path == '/servers') return servers;
        if (method == 'GET' && path == '/pool/peers') return {'peers': peers};
        if (method == 'POST' && path == '/pool/shares/preview') {
          return {
            'files': 5,
            'bytes': 2048,
            'excluded': 0,
            'tooLarge': 0,
            'unsupported': 0,
            'sensitive': const <String>[],
            'entries': const <Object>[],
          };
        }
        if (method == 'POST' && path == '/servers') {
          postServerBody = (body! as Map).cast<String, Object?>();
          servers = [
            {
              'id': 'srv-b1',
              'name': 'build-01',
              'url': postServerBody!['url'],
              'backendId': 'backend-b1',
              'state': 'online',
              'kernelPool': true,
              'kernelPoolReverse': true,
            },
          ];
          peers = [
            {
              'backendId': 'backend-b1',
              'name': 'build-01',
              'serverId': 'srv-b1',
              'reverseCapable': true,
              'connected': true,
              'deviceValid': true,
            },
          ];
          return servers.single;
        }
        if (method == 'POST' && path == '/pool/shares/authorize') {
          authorizeBody = (body! as Map).cast<String, Object?>();
          currentShare = {
            'id': 'share-p1',
            'name': 'tap-app',
            'path': '/work/tap-app',
            'state': 'active',
            'peers': ['backend-b1'],
            'epoch': 1,
            'head': '1111111111111111111111111111111111111111',
            'appliedCommit': '1111111111111111111111111111111111111111',
          };
          return currentShare;
        }
        return const <String, Object?>{};
      });

      final localSpace = _TestSpace(localApi)..capabilities = {'kernelPool': true, 'kernelPoolReverse': true};
      final ws = _TestWorkspace(localSpace: localSpace);
      const proj = Project(id: 'p1', name: 'tap-app', path: '/work/tap-app');

      await tester.pumpWidget(
        _wrap(
          desktop: true,
          child: SizedBox(
            width: 520,
            height: 680,
            child: PoolAuthorizeSheet(workspace: ws, project: proj),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('尚未连接远程执行内核'), findsOneWidget);
      expect(find.text('连接远程内核'), findsOneWidget);

      await tester.enterText(find.bySemanticsLabel('远程内核网址'), 'https://bero.example.com');
      await tester.enterText(find.bySemanticsLabel('访问令牌'), 'tap_bero_secret');
      await tester.pump();
      await tester.ensureVisible(find.text('连接远程内核'));
      await tester.tap(find.text('连接远程内核'));
      await tester.pumpAndSettle();

      expect(postServerBody, {'url': 'https://bero.example.com', 'token': 'tap_bero_secret'});
      expect(find.text('build-01'), findsOneWidget);

      await tester.ensureVisible(find.text('授权'));
      await tester.tap(find.text('授权'));
      await tester.pumpAndSettle();

      expect(authorizeBody, isNotNull);
      expect(authorizeBody!['grant'], ['srv-b1']);
      expect(find.text('已授权「build-01」远程执行此项目'), findsOneWidget);
    });

    testWidgets('PoolAuthorizeSheet 主列表收起未授权的旧版被动连入内核，并支持将此设备已保存的直连服务器一键连接并授权', (tester) async {
      var localServers = <Map<String, Object?>>[];
      var peers = <Map<String, Object?>>[
        {
          'backendId': 'legacy-inbound-1',
          'name': 'other-connected-in',
          'version': '0.4.0',
          'seenAt': testNow - 60000,
          'deviceValid': true,
          'reverseCapable': false,
          'connected': true,
        },
      ];
      Map<String, Object?>? currentShare;
      Map<String, Object?>? approvedPairingBody;
      Map<String, Object?>? authorizeBody;
      var pairingApproved = false;

      final directRemoteApi = _StubApi((method, path, body) {
        if (method == 'POST' && path == '/pairings') {
          return {
            'id': 'pair-direct-1',
            'code': 'fedcba9876543210fedcba9876543210',
            'short': 'DCBA4321',
            'expiresAt': testNow + 300000,
          };
        }
        if (method == 'GET' && path == '/pairings/pair-direct-1') {
          return {
            'state': 'claimed',
            'claim': {'name': '本机 上的 Tap-Code', 'check': '6182'},
          };
        }
        if (method == 'POST' && path == '/pairings/pair-direct-1/approve') {
          approvedPairingBody = (body! as Map).cast<String, Object?>();
          pairingApproved = true;
          localServers = [
            {
              'id': 'srv-linux-1',
              'name': 'my-linux-box',
              'url': 'https://linux.example.com',
              'backendId': 'backend-linux',
              'state': 'online',
              'kernelPool': true,
              'kernelPoolReverse': true,
            },
          ];
          peers = [
            {
              'backendId': 'backend-linux',
              'name': 'my-linux-box',
              'serverId': 'srv-linux-1',
              'reverseCapable': true,
              'connected': true,
              'deviceValid': true,
            },
            ...peers,
          ];
          return {'name': approvedPairingBody!['name'], 'expiresAt': null};
        }
        return const <String, Object?>{};
      }, address: 'https://linux.example.com');

      final localApi = _StubApi((method, path, body) {
        if (method == 'GET' && path == '/pool/shares') {
          return {
            'shares': [?currentShare],
            'writable': true,
          };
        }
        if (method == 'GET' && path == '/servers') return localServers;
        if (method == 'GET' && path == '/pool/peers') return {'peers': peers};
        if (method == 'POST' && path == '/pool/shares/preview') {
          return {
            'files': 3,
            'bytes': 1024,
            'excluded': 0,
            'tooLarge': 0,
            'unsupported': 0,
            'sensitive': const <String>[],
            'entries': const <Object>[],
          };
        }
        if (method == 'POST' && path == '/servers') {
          return {
            'id': 'srv-linux-1',
            'name': 'my-linux-box',
            'url': 'https://linux.example.com',
            'state': 'connecting',
            'pairing': {'check': '6182', 'by': 'Tap Code 客户端', 'expiresAt': testNow + 300000},
          };
        }
        if (method == 'GET' && path == '/servers/srv-linux-1') {
          if (pairingApproved) return localServers.single;
          return {
            'id': 'srv-linux-1',
            'name': 'my-linux-box',
            'url': 'https://linux.example.com',
            'state': 'connecting',
            'pairing': {'check': '6182', 'by': 'Tap Code 客户端', 'expiresAt': testNow + 300000},
          };
        }
        if (method == 'POST' && path == '/pool/shares/authorize') {
          authorizeBody = (body! as Map).cast<String, Object?>();
          currentShare = {
            'id': 'share-p1',
            'name': 'tap-app',
            'path': '/work/tap-app',
            'state': 'active',
            'peers': ['backend-linux'],
            'epoch': 1,
            'head': '1111111111111111111111111111111111111111',
            'appliedCommit': '1111111111111111111111111111111111111111',
          };
          return currentShare;
        }
        return const <String, Object?>{};
      });

      final savedServers = Servers(
        MemoryStore([
          const Server(id: 'local-host', name: '本机', address: 'http://127.0.0.1:3001', token: 't1', device: 'd1'),
          const Server(
            id: 'backend-linux',
            name: 'my-linux-box',
            address: 'https://linux.example.com',
            token: 'dev_secret_linux',
            device: 'd2',
          ),
        ]),
      );
      await savedServers.load();

      final localSpace = _TestSpace(localApi)..capabilities = {'kernelPool': true, 'kernelPoolReverse': true};
      final ws = _TestWorkspace(localSpace: localSpace, savedServers: savedServers);
      addTearDown(() {
        ws.dispose();
        localSpace.dispose();
      });
      const proj = Project(id: 'p1', name: 'tap-app', path: '/work/tap-app');

      await tester.pumpWidget(
        _wrap(
          desktop: true,
          child: SizedBox(
            width: 520,
            height: 680,
            child: PoolAuthorizeSheet(workspace: ws, project: proj, directApiBuilder: (_) => directRemoteApi),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1. 其他机器被动连过来的旧记录（other-connected-in）默认收起，不混入主列表；
      // 2. 此设备已连接的直连远程服务器（my-linux-box）直接出现在「本机外连的远程内核」主列表中，提供「连接并授权」。
      expect(find.text('本机外连的远程内核（1）'), findsOneWidget);
      expect(find.text('my-linux-box'), findsOneWidget);
      expect(find.text('连接并授权'), findsOneWidget);
      expect(find.text('other-connected-in'), findsNothing);
      expect(find.text('旧版被动连入的内核（1，由对方连接本机）'), findsOneWidget);

      await tester.tap(find.text('连接并授权'));
      await tester.pumpAndSettle();

      expect(approvedPairingBody, isNotNull);
      expect(authorizeBody, isNotNull);
      expect(authorizeBody!['grant'], ['srv-linux-1']);
      expect(find.text('已连接「my-linux-box」并授权远程执行此项目'), findsOneWidget);
    });

    testWidgets('NewDraft 遠端執行（POST /pool/execute）封存確認：保留草稿、確認換新冪等鍵、directory_in_use 同鍵重試並提示保留位置', (tester) async {
      final executeBodies = <Map<String, Object?>>[];
      var step = 0;

      final localApi = _StubApi((method, path, body) {
        if (method == 'GET' && path == '/pool/shares') {
          return {
            'shares': [
              {
                'id': 'share-p1',
                'name': 'tap-app',
                'path': '/home/dev/tap-app',
                'state': 'active',
                'peers': ['backend-b1'],
                'epoch': 2,
                'branch': 'main',
                'versioned': true,
              },
            ],
            'writable': true,
          };
        }
        if (method == 'GET' && path == '/pool/peers') {
          return {
            'peers': [
              {
                'backendId': 'backend-b1',
                'name': 'build-01',
                'serverId': 'srv-b1',
                'reverseCapable': true,
                'connected': true,
                'deviceValid': true,
              },
            ],
          };
        }
        if (method == 'POST' && path == '/pool/execute') {
          final map = (body! as Map).cast<String, Object?>();
          executeBodies.add(map);
          step++;
          if (step == 1) {
            throw const ApiError('来源已重建共享历史，本地副本有 1 个未提交或未追踪的文件、1 个分支共 2 个未推送的提交。', 409, {
              'code': 'archive_confirmation_required',
              'epoch': 2,
              'archivePath': '/remote/replicas/rep-1.old-999',
              'sessions': 0,
              'dirty': 1,
              'unpushed': [
                {'branch': 'feat-x', 'commits': 2},
              ],
            });
          }
          if (step == 2) {
            throw const ApiError('本地副本目录正在被其他程序占用，无法封存旧副本', 409, {'code': 'directory_in_use'});
          }
          return {
            'serverId': 'srv-b1',
            'shareId': 'share-p1',
            'replicaId': 'rep-1',
            'remoteProjectId': 'rproj-1',
            'archivePath': '/remote/replicas/rep-1.old-999',
            'archivedBranch': 'feat-x',
            'archivedTotal': 2,
            'session': {
              'id': 'sess-arch-1',
              'projectId': 'rproj-1',
              'agent': 'codex',
              'createdAt': testNow,
              'status': 'running',
            },
          };
        }
        return <String, dynamic>{};
      });

      final remoteApi = _StubApi((method, path, body) => <String, dynamic>{});
      final localSpace = _TestSpace(localApi)
        ..capabilities = {'kernelPool': true, 'kernelPoolReverse': true}
        ..projects = [const Project(id: 'p1', name: 'tap-app', path: '/home/dev/tap-app')]
        ..agents = [
          {'id': 'claude', 'name': 'Claude Code', 'available': true},
        ];
      final b1Space =
          _TestSpace(
              remoteApi,
              id: 'srv-b1',
              name: 'build-01',
              relay: 'srv-b1',
              remoteInfo: const RemoteServer(
                id: 'srv-b1',
                name: 'build-01',
                url: 'https://bero.example.com',
                state: 'online',
                backendId: 'backend-b1',
              ),
            )
            ..capabilities = {'kernelPool': true, 'kernelPoolReverse': true}
            ..agents = [
              {'id': 'codex', 'name': 'Codex', 'available': true},
            ];

      final ws = _TestWorkspace(localSpace: localSpace, relaySpaces: [b1Space]);
      final text = TextEditingController(text: '保留草稿测试封存确认');
      final cfg = DraftConfig();
      final created = <Session>[];
      addTearDown(text.dispose);

      await tester.pumpWidget(
        _wrap(
          desktop: true,
          child: NewDraft(
            workspace: ws,
            config: cfg,
            text: text,
            agent: 'claude',
            projectId: 'p1',
            waiting: 0,
            hello: '下午好',
            plugins: const [],
            onMenu: null,
            onCreated: created.add,
            onMissing: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.bySemanticsLabel('执行位置：本机'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('build-01'));
      await tester.pumpAndSettle();

      await tester.tap(find.bySemanticsLabel('发送并开始会话'));
      await tester.pumpAndSettle();
      expect(text.text, '保留草稿测试封存确认');
      expect(find.text('未提交或未追踪的文件：1 个'), findsOneWidget);
      expect(find.text('分支 feat-x：2 个未推送提交'), findsOneWidget);
      expect(find.text('封存位置：/remote/replicas/rep-1.old-999'), findsOneWidget);

      await tester.tap(find.text('封存并重新取得'));
      await tester.pumpAndSettle();
      expect(find.text('本地副本目录正在被其他程序占用，无法封存旧副本'), findsOneWidget);
      expect(text.text, '保留草稿测试封存确认');

      await tester.tap(find.text('封存并重新取得'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(executeBodies, hasLength(3));
      expect(executeBodies[0]['archiveConfirm'], isNull);
      expect(executeBodies[1]['idempotencyKey'], isNot(executeBodies[0]['idempotencyKey']));
      expect(executeBodies[2]['idempotencyKey'], executeBodies[1]['idempotencyKey']);
      expect(executeBodies[2]['archiveConfirm'], {
        'epoch': 2,
        'sessions': 0,
        'dirty': 1,
        'unpushed': [
          {'branch': 'feat-x', 'commits': 2},
        ],
      });
      expect(find.text('旧副本已保留在 /remote/replicas/rep-1.old-999（分支 feat-x，共 2 个未推送提交）'), findsOneWidget);
      expect(created.single.id, 'sess-arch-1');
      await tester.pump(const Duration(seconds: 7));
    });

    testWidgets('NewDraft 在 B 上以副本開會話（POST /sessions）封存確認：帶 archiveConfirm、同確認重試沿用冪等鍵並提示保留位置', (tester) async {
      final launchBodies = <Map<String, Object?>>[];
      var step = 0;

      final localApi = _StubApi((method, path, body) {
        if (method == 'GET' && path == '/pool/replicas') {
          return {
            'replicas': [
              {
                'id': 'rep-b1',
                'serverId': 'srv-a',
                'folderId': 'f-1',
                'name': 'shared-doc',
                'path': '/b/replicas/rep-b1',
                'state': 'rebuilt',
                'epoch': 1,
                'clonedAt': testNow - 5000,
                'serverName': 'dev-a',
              },
            ],
            'servers': [
              {'id': 'srv-a', 'name': 'dev-a', 'connected': true, 'paired': true},
            ],
            'writable': true,
          };
        }
        if (method == 'GET' && path == '/pool/servers/srv-a/available') {
          return {
            'shares': [
              {'id': 'f-1', 'name': 'shared-doc', 'state': 'active', 'epoch': 2},
            ],
          };
        }
        if (method == 'POST' && path == '/sessions') {
          final map = (body! as Map).cast<String, Object?>();
          launchBodies.add(map);
          step++;
          if (step == 1) {
            throw const ApiError('来源已重建共享历史，本地副本有 2 个未提交或未追踪的文件。', 409, {
              'code': 'archive_confirmation_required',
              'epoch': 2,
              'archivePath': '/b/replicas/rep-b1.old-555',
              'sessions': 0,
              'dirty': 2,
              'unpushed': <Object>[],
            });
          }
          if (step == 2) {
            throw const ApiError('本地副本目录正在被其他程序占用', 409, {'code': 'directory_in_use'});
          }
          return {
            'id': 'sess-b-arch',
            'projectId': 'p-rep-b1',
            'agent': 'claude',
            'createdAt': testNow,
            'status': 'running',
            'archivePath': '/b/replicas/rep-b1.old-555',
          };
        }
        if (method == 'GET' && path == '/projects') return <Object>[];
        if (method == 'POST' && path == '/sessions/sess-b-arch/queue') return {'queue': const <Object>[]};
        return <String, dynamic>{};
      });

      final localSpace = _TestSpace(localApi)
        ..capabilities = {'kernelPool': true}
        ..agents = [
          {'id': 'claude', 'name': 'Claude Code', 'available': true},
        ];
      final ws = _TestWorkspace(localSpace: localSpace);
      final text = TextEditingController(text: '在 B 上启动共享副本');
      final cfg = DraftConfig()
        ..selectReplica(
          const PoolReplica(
            id: 'rep-b1',
            serverId: 'srv-a',
            folderId: 'f-1',
            name: 'shared-doc',
            path: '/b/replicas/rep-b1',
            state: 'rebuilt',
            epoch: 1,
            clonedAt: 1000,
            serverName: 'dev-a',
          ),
        );
      final created = <Session>[];
      addTearDown(text.dispose);

      await tester.pumpWidget(
        _wrap(
          desktop: true,
          child: NewDraft(
            workspace: ws,
            config: cfg,
            text: text,
            agent: 'claude',
            projectId: null,
            waiting: 0,
            hello: '下午好',
            plugins: const [],
            onMenu: null,
            onCreated: created.add,
            onMissing: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.bySemanticsLabel('发送并开始会话'));
      await tester.pumpAndSettle();
      expect(text.text, '在 B 上启动共享副本');
      expect(find.text('未提交或未追踪的文件：2 个'), findsOneWidget);
      expect(find.text('封存位置：/b/replicas/rep-b1.old-555'), findsOneWidget);

      await tester.tap(find.text('封存并重新取得'));
      await tester.pumpAndSettle();
      expect(find.text('本地副本目录正在被其他程序占用'), findsOneWidget);

      await tester.tap(find.text('封存并重新取得'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(launchBodies, hasLength(3));
      expect(launchBodies[0]['replicaId'], 'rep-b1');
      expect(launchBodies[0]['archiveConfirm'], isNull);
      expect(launchBodies[1]['idempotencyKey'], isNot(launchBodies[0]['idempotencyKey']));
      expect(launchBodies[2]['idempotencyKey'], launchBodies[1]['idempotencyKey']);
      expect(launchBodies[2]['archiveConfirm'], {'epoch': 2, 'sessions': 0, 'dirty': 2, 'unpushed': const <Object>[]});
      expect(find.text('旧副本已保留在 /b/replicas/rep-b1.old-555'), findsOneWidget);
      expect(created.single.id, 'sess-b-arch');
      await tester.pump(const Duration(seconds: 7));
    });
  });
}
