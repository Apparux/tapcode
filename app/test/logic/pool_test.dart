// 核心池 A／B 端資料模型、敏感路徑辨識、排除規則驗證、狀態文案與設定能力過濾的單元測試；
// B 端一鍵更新與推送：本地狀態文字、更新與推送結果（成功、已是最新、各種 409）、會話提示的顯示條件與路徑正規化。
// 開新會話前檢查副本：後端結果的解析與提示文字。
// 推送前确认：改動清單的解析、按鈕與摘要文字、改動有變化與有衝突時的提示。
import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart' show Api, ApiError;
import 'package:tap_code/api/models.dart' show Session;
import 'package:tap_code/logic/pool.dart';
import 'package:tap_code/logic/settings_nav.dart';
import 'package:tap_code/pages/settings/pool_parts.dart' show formatPoolTime;

class _FakePoolApi extends Api {
  _FakePoolApi(this.handler) : super('http://fake', 'tok');

  final Object? Function(String method, String path, Object? body) handler;
  final calls = <(String, String, Object?)>[];

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    calls.add(('POST', path, body));
    return handler('POST', path, body) as T;
  }
}

void main() {
  group('PoolShare 與清單排序', () {
    test('解析 ShareView 與 writable，衝突封鎖的共享排在最前', () {
      final list = PoolSharesList.fromJson({
        'writable': true,
        'shares': [
          {
            'id': 's-active',
            'name': 'api-core',
            'path': '/srv/api-core',
            'state': 'active',
            'excludes': ['node_modules/'],
            'epoch': 1,
            'peers': ['peer-1'],
            'head': 'abcdef1234567890',
            'appliedCommit': 'abcdef1234567890',
            'blockedTx': null,
            'createdAt': 1000,
            'updatedAt': 2000,
          },
          {
            'id': 's-blocked',
            'name': 'docs',
            'path': '/srv/docs',
            'state': 'blocked',
            'excludes': <String>[],
            'epoch': 2,
            'peers': ['peer-1', 'peer-2'],
            'head': '1111111222222222',
            'appliedCommit': '0000000111111111',
            'blockedTx': 'tx-99',
            'createdAt': 1500,
            'updatedAt': 3000,
          },
        ],
      });

      expect(list.writable, isTrue);
      expect(list.hasBlocked, isTrue);
      final sorted = sortPoolShares(list.shares);
      expect(sorted.map((s) => s.id).toList(), ['s-blocked', 's-active']);
      expect(sorted.first.blockedTx, 'tx-99');
      expect(sorted.first.epoch, 2);
      expect(sorted.first.useGitignore, isFalse);
      expect(shortCommit(sorted.first.head), '1111111');
      final withGi = PoolShare.fromJson({
        'id': 's-gi',
        'name': 'with-gi',
        'path': '/srv/with-gi',
        'state': 'active',
        'useGitignore': true,
      });
      expect(withGi.useGitignore, isTrue);
    });
  });

  test('只有本機連得到的網址：localhost、127.0.0.0/8、::1 與對應到 127 的 IPv6', () {
    for (final address in [
      'http://127.0.0.1:3001',
      'http://127.1.2.3',
      'http://localhost:3001/',
      'http://LOCALHOST',
      'http://app.localhost',
      'http://[::1]:3001',
      'http://[0:0:0:0:0:0:0:1]',
      'http://[::ffff:127.0.0.1]:3001',
    ]) {
      expect(isLoopbackAddress(address), isTrue, reason: address);
    }
    for (final address in [
      'http://fake',
      'http://192.168.1.20:3001',
      'https://tap.example.com',
      'http://100.64.0.5:3001',
      'http://[fd7a:115c:a1e0::1]:3001',
      'http://[::ffff:10.0.0.1]',
      'http://0.0.0.0:3001',
      '',
    ]) {
      expect(isLoopbackAddress(address), isFalse, reason: address);
    }
  });

  group('等對方登記', () {
    test('起點之後才出現的、或之前憑據失效而重新配對的才算新登記', () {
      const before = [
        PoolPeer(backendId: 'peer-a', name: 'mac-studio'),
        PoolPeer(backendId: 'peer-b', name: 'nas02', deviceValid: false),
      ];
      final baseline = poolPeerBaseline(before);
      expect(baseline, {'peer-a': true, 'peer-b': false});
      expect(newlyRegisteredPeers(baseline, before), isEmpty);

      final after = [
        const PoolPeer(backendId: 'peer-a', name: 'mac-studio', seenAt: 99),
        const PoolPeer(backendId: 'peer-b', name: 'nas02'),
        const PoolPeer(backendId: 'peer-c', name: 'dev-linux'),
        const PoolPeer(backendId: 'peer-d', name: 'old', deviceValid: false),
        const PoolPeer(backendId: '', name: '无标识'),
      ];
      // 只更新最近連接時間的不算；憑據仍失效的不算；沒有標識的不算。
      expect(newlyRegisteredPeers(baseline, after).map((peer) => peer.backendId), ['peer-b', 'peer-c']);
    });
  });

  group('PoolPreview 與疑似敏感路徑辨識', () {
    test('後端未回傳 sensitive 欄位時，由 entries 依規則辨識疑似敏感路徑', () {
      final preview = PoolPreview.fromJson({
        'files': 5,
        'bytes': 12345,
        'excluded': 3,
        'tooLarge': 1,
        'unsupported': 2,
        'entries': [
          {'path': 'src', 'kind': 'dir', 'bytes': 8000, 'files': 2},
          {'path': 'src/main.rs', 'kind': 'file', 'bytes': 4000, 'executable': false},
          {'path': 'scripts/run.sh', 'kind': 'file', 'bytes': 200, 'executable': true},
          {'path': '.env.prod', 'kind': 'file', 'bytes': 120, 'executable': false},
          {'path': 'certs/dev.key', 'kind': 'file', 'bytes': 512, 'executable': false},
          {'path': 'config/app_secret.json', 'kind': 'file', 'bytes': 64, 'executable': false},
        ],
      });

      expect(preview.files, 5);
      expect(preview.tooLarge, 1);
      expect(preview.unsupported, 2);
      expect(preview.gitignoreExcluded, 0);
      expect(preview.gitignoreExcludedSamples, isEmpty);
      expect(preview.sensitive, ['.env.prod', 'certs/dev.key', 'config/app_secret.json']);
      expect(preview.entries[2].executable, isTrue);
    });

    test('解析 gitignoreExcluded 與 gitignoreExcludedSamples', () {
      final preview = PoolPreview.fromJson({
        'files': 3,
        'bytes': 512,
        'excluded': 1,
        'gitignoreExcluded': 4,
        'gitignoreExcludedSamples': ['cache/', 'drop.tmp', 'sub/old.bak'],
        'tooLarge': 0,
        'unsupported': 0,
        'entries': <Object?>[],
      });
      expect(preview.excluded, 1);
      expect(preview.gitignoreExcluded, 4);
      expect(preview.gitignoreExcludedSamples, ['cache/', 'drop.tmp', 'sub/old.bak']);
    });

    test('後端有回傳 sensitive 欄位時直接使用後端結果', () {
      final preview = PoolPreview.fromJson({
        'files': 2,
        'bytes': 100,
        'excluded': 0,
        'tooLarge': 0,
        'unsupported': 0,
        'sensitive': ['deep/nested/id_ed25519'],
        'entries': [
          {'path': '.env', 'kind': 'file', 'bytes': 50},
        ],
      });
      expect(preview.sensitive, ['deep/nested/id_ed25519']);
    });

    test('敏感檔名規則涵蓋 .env、金鑰與 credential/secret', () {
      for (final hit in [
        '.env',
        'sub/.env.local',
        'tls/cert.pem',
        'priv.KEY',
        'store.p12',
        'ssh/id_rsa',
        'id_ecdsa',
        'id_ed25519',
        'db_secret.toml',
        'google_credentials.json',
      ]) {
        expect(isSensitivePoolPath(hit), isTrue, reason: hit);
      }
      for (final miss in ['README.md', 'src/main.rs', 'env.example', 'keyboard.dart', 'docs/guide.md']) {
        expect(isSensitivePoolPath(miss), isFalse, reason: miss);
      }
    });
  });

  group('PoolTransaction、變更類型與 PoolEvent', () {
    test('解析衝突事務的 conflict／applied／pending 項目與 seen／artifacts', () {
      final tx = PoolTransaction.fromJson({
        'id': 'tx-1',
        'shareId': 's-1',
        'state': 'recovery_required',
        'resolution': null,
        'old': '1111111111',
        'new': '2222222222',
        'backendId': 'peer-b',
        'writable': true,
        'seen': 'seen-hash-abc',
        'skipped': <String>[],
        'artifacts': true,
        'artifactsExpireAt': 9999999,
        'items': [
          {
            'path': 'hello.txt',
            'before': {'mode': 33188, 'oid': 'aaa', 'bytes': 10},
            'after': {'mode': 33188, 'oid': 'bbb', 'bytes': 20},
            'state': 'conflict',
            'reason': '本机文件已变化',
            'currentBytes': 15,
            'currentModifiedAt': 5000,
          },
          {
            'path': 'added.txt',
            'before': null,
            'after': {'mode': 33188, 'oid': 'ccc', 'bytes': 12},
            'state': 'pending',
          },
          {
            'path': 'old.txt',
            'before': {'mode': 33188, 'oid': 'ddd', 'bytes': 8},
            'after': null,
            'state': 'applied',
          },
          {
            'path': 'run.sh',
            'before': {'mode': 33188, 'oid': 'eee', 'bytes': 8},
            'after': {'mode': 33261, 'oid': 'eee', 'bytes': 8},
            'state': 'pending',
          },
        ],
      });

      expect(tx.isRecoveryRequired, isTrue);
      expect(tx.seen, 'seen-hash-abc');
      expect(tx.artifacts, isTrue);
      expect(tx.conflictItems.map((i) => i.path).toList(), ['hello.txt']);
      expect(tx.appliedItems.map((i) => i.path).toList(), ['old.txt']);
      expect(tx.pendingItems.map((i) => i.path).toList(), ['added.txt', 'run.sh']);
      expect(tx.items[0].changeLabel, '修改');
      expect(tx.items[1].changeLabel, '新增');
      expect(tx.items[2].changeLabel, '删除');
      expect(tx.items[3].changeLabel, '权限变更');
      expect(tx.items[3].after!.executable, isTrue);
    });

    test('解析 WS pool 事件（單筆通知與 refresh:true）', () {
      expect(PoolEvent.fromMessage({'type': 'sessions'}), isNull);
      final single = PoolEvent.fromMessage({
        'type': 'pool',
        'shareId': 's-1',
        'tx': 'tx-1',
        'state': 'recovery_required',
      })!;
      expect(single.refresh, isFalse);
      expect(single.shareId, 's-1');
      expect(single.tx, 'tx-1');
      expect(single.state, 'recovery_required');

      final lagged = PoolEvent.fromMessage({'type': 'pool', 'refresh': true})!;
      expect(lagged.refresh, isTrue);
      expect(lagged.shareId, isNull);
      expect(lagged.affectsShares, isTrue);
      expect(lagged.affectsReplicas, isTrue);

      final replicaEvt = PoolEvent.fromMessage({
        'type': 'pool',
        'replicaId': 'r-1',
        'stream': 'st-1',
        'state': 'synced',
      })!;
      expect(replicaEvt.replicaId, 'r-1');
      expect(replicaEvt.stream, 'st-1');
      expect(replicaEvt.state, 'synced');
      expect(replicaEvt.affectsShares, isFalse);
      expect(replicaEvt.affectsReplicas, isTrue);
    });
  });

  group('B 端副本模型、狀態文案、推算與時間格式', () {
    test('解析 PoolReplicasList、PoolAvailableShare 與 PoolPush', () {
      final list = PoolReplicasList.fromJson({
        'writable': true,
        'servers': [
          {'id': 'srv-a', 'name': 'dev-linux', 'connected': true, 'paired': true},
        ],
        'replicas': [
          {
            'id': 'rep-1',
            'serverId': 'srv-a',
            'folderId': 'f-1',
            'name': 'api-core',
            'path': '/data/pool/replicas/rep-1',
            'state': 'ready',
            'epoch': 1,
            'createdAt': 1000,
            'clonedAt': 2000,
            'checkedAt': 3000,
            'serverName': 'dev-linux',
            'sourceEpoch': 1,
            'remoteHead': '1111111222222222',
            'branch': 'main',
            'head': '1111111222222222',
            'hasUpdate': true,
            'error': null,
            'needsConfirmation': false,
            'latestPush': {
              'stream': 'st-1',
              'replicaId': 'rep-1',
              'tx': 'tx-1',
              'state': 'synced',
              'message': '已写回「dev-linux」的目录',
              'createdAt': 2500,
              'updatedAt': 2600,
              'commit': 'abcdef1234567890',
              'items': 2,
              'resolution': null,
            },
          },
        ],
      });

      expect(list.writable, isTrue);
      expect(list.servers.single.name, 'dev-linux');
      final rep = list.replicas.single;
      expect(rep.isCloned, isTrue);
      expect(rep.isReady, isTrue);
      expect(rep.hasUpdate, isTrue);
      expect(rep.branch, 'main');
      expect(rep.latestPush?.state, 'synced');
      expect(rep.latestPush?.items, 2);

      final avail = PoolAvailableShare.fromJson({
        'id': 'f-2',
        'name': 'docs',
        'state': 'blocked',
        'epoch': 3,
        'head': '9999999888888888',
      });
      expect(avail.id, 'f-2');
      expect(avail.state, 'blocked');
      expect(avail.epoch, 3);
    });

    test('effectiveReplicaState 依來源清單與錯誤即時推算衝突、斷線、撤銷與重建', () {
      const cloned = PoolReplica(
        id: 'r1',
        serverId: 'srv-a',
        folderId: 'f1',
        name: 'docs',
        path: '/p/r1',
        state: 'ready',
        epoch: 1,
        clonedAt: 1000,
      );
      const server = PoolSourceServer(id: 'srv-a', name: 'dev-linux', connected: true, paired: true);

      // 來源正常在清單中
      expect(
        effectiveReplicaState(
          cloned,
          server: server,
          available: const [PoolAvailableShare(id: 'f1', name: 'docs', state: 'active', epoch: 1)],
        ),
        'ready',
      );
      // 來源進入衝突封鎖
      expect(
        effectiveReplicaState(
          cloned,
          server: server,
          available: const [PoolAvailableShare(id: 'f1', name: 'docs', state: 'blocked', epoch: 1)],
        ),
        'blocked',
      );
      // 來源重建歷史（epoch 變化）
      expect(
        effectiveReplicaState(
          cloned,
          server: server,
          available: const [PoolAvailableShare(id: 'f1', name: 'docs', state: 'active', epoch: 2)],
        ),
        'rebuilt',
      );
      // 來源撤銷共享（不在清單中）
      expect(effectiveReplicaState(cloned, server: server, available: const []), 'revoked');
      // 來源停機無法連線：一般副本轉為 disconnected，但已撤銷與已封鎖的副本必須保留原狀態
      expect(effectiveReplicaState(cloned, server: server, availableErrorCode: 'server_unreachable'), 'disconnected');
      const revokedCloned = PoolReplica(
        id: 'r2',
        serverId: 'srv-a',
        folderId: 'f2',
        name: 'old-notes',
        path: '/p/r2',
        state: 'revoked',
        epoch: 1,
        clonedAt: 1000,
      );
      const blockedCloned = PoolReplica(
        id: 'r3',
        serverId: 'srv-a',
        folderId: 'f3',
        name: 'conflict-docs',
        path: '/p/r3',
        state: 'blocked',
        epoch: 1,
        clonedAt: 1000,
      );
      expect(effectiveReplicaState(revokedCloned, server: server, availableErrorCode: 'server_unreachable'), 'revoked');
      expect(effectiveReplicaState(blockedCloned, server: server, availableErrorCode: 'server_unreachable'), 'blocked');
      // 來源撤銷憑證
      expect(effectiveReplicaState(cloned, server: server, availableErrorCode: 'server_unauthorized'), 'revoked');
    });

    test('matchReplicaForPath、usableReplicasForNewSession 與 resolvePoolSessionSync', () {
      const rReady = PoolReplica(
        id: 'r1',
        serverId: 'srv-a',
        folderId: 'f1',
        name: 'api-core',
        path: '/data/pool/replicas/r1',
        state: 'ready',
        serverName: 'dev-linux',
        clonedAt: 1000,
        latestPush: PoolPush(
          stream: 's1',
          replicaId: 'r1',
          state: 'synced',
          commit: 'abcdef1234567890',
          items: 3,
          updatedAt: 2000,
        ),
      );
      const rUnclonedBlocked = PoolReplica(
        id: 'r2',
        serverId: 'srv-a',
        folderId: 'f2',
        name: 'blocked-new',
        path: '/data/pool/replicas/r2',
        state: 'blocked',
        serverName: 'dev-linux',
      );
      const rClonedOffline = PoolReplica(
        id: 'r3',
        serverId: 'srv-a',
        folderId: 'f3',
        name: 'offline-copy',
        path: '/data/pool/replicas/r3',
        state: 'disconnected',
        serverName: 'dev-linux',
        clonedAt: 1000,
      );

      // 工作目錄比對：完全相符、子目錄、尾斜線與一般專案
      expect(matchReplicaForPath(const [rReady, rClonedOffline], '/data/pool/replicas/r1')?.id, 'r1');
      expect(matchReplicaForPath(const [rReady, rClonedOffline], '/data/pool/replicas/r1/src/sub')?.id, 'r1');
      expect(matchReplicaForPath(const [rReady, rClonedOffline], '/data/pool/replicas/r1/')?.id, 'r1');
      expect(matchReplicaForPath(const [rReady, rClonedOffline], '/data/pool/replicas/r10'), isNull);
      expect(matchReplicaForPath(const [rReady, rClonedOffline], '/home/dev/normal-project'), isNull);

      // 新會話過濾：保留已取得（含離線）與可用的未取得，排除未取得且受阻／離線者
      final usable = usableReplicasForNewSession(const [rReady, rUnclonedBlocked, rClonedOffline]);
      expect(usable.map((u) => u.replica.id).toList(), ['r1', 'r3']);

      // 會話內同步狀態解析（已写回、结果待确认、连接已断开、A 端冲突、已撤销、拒绝原因）
      final synced = resolvePoolSessionSync(rReady);
      expect(synced.kind, PoolSessionSyncKind.synced);
      expect(synced.desktopLabel, '共享 · 已写回');
      expect(synced.mobileLabel, '已写回');
      expect(synced.semanticsLabel, '共享同步状态：已写回，点击查看详情');
      expect(synced.detail, contains('3 项改动'));
      expect(synced.detail, contains('abcdef1'));

      final unknown = resolvePoolSessionSync(
        rReady,
        pushes: const [PoolPush(stream: 's2', replicaId: 'r1', state: 'unknown', commit: '1234567890')],
      );
      expect(unknown.kind, PoolSessionSyncKind.unknown);
      expect(unknown.desktopLabel, '共享 · 结果待确认');
      expect(unknown.mobileLabel, '待确认');
      expect(unknown.canRecheckPush, isTrue);
      expect(unknown.detail, contains('不会自动重新推送'));

      final conflict = resolvePoolSessionSync(rReady, effectiveState: 'blocked');
      expect(conflict.kind, PoolSessionSyncKind.conflict);
      expect(conflict.isConflict, isTrue);
      expect(conflict.desktopLabel, '共享 · 来源有冲突');
      expect(conflict.mobileLabel, '来源有冲突');

      final disconnected = resolvePoolSessionSync(rClonedOffline);
      expect(disconnected.kind, PoolSessionSyncKind.disconnected);
      expect(disconnected.desktopLabel, '共享 · 连接已断开');
      expect(disconnected.mobileLabel, '已断开');
      expect(disconnected.detail, contains('仍可在此会话的本地副本中'));
      expect(disconnected.detail, isNot(contains('你')));

      // 離線時已記下推送：寫明等待；舊後端沒有這個欄位時不給這個做法。
      PoolReplica offline(Map<String, dynamic> extra) => PoolReplica.fromJson({
        'id': 'r',
        'serverName': 'dev-linux',
        'state': 'disconnected',
        'clonedAt': 1,
        'head': 'c1',
        'sourceChanged': false,
        'local': {'dirty': 0, 'ahead': 1, 'behind': 0, 'canFastForward': false},
        ...extra,
      });
      expect(poolCanQueuePush(offline(const {})), isFalse);
      expect(poolCanQueuePush(offline(const {'queuedPush': null})), isTrue);
      expect(poolCanQueuePush(offline(const {'queuedPush': null, 'hasUpdate': true})), isFalse);
      const waiting = {
        'queuedPush': {'commit': 'c1', 'branch': 'main', 'createdAt': 1, 'error': null},
      };
      expect(poolCanQueuePush(offline(waiting)), isFalse);
      expect(poolCanQueuePush(offline({...waiting, 'head': 'c2'})), isTrue);
      expect(resolvePoolSessionSync(offline(waiting)).mobileLabel, '等待推送');

      final rejected = resolvePoolSessionSync(
        rReady,
        pushes: const [PoolPush(stream: 's3', replicaId: 'r1', state: 'not_received', message: '不允许符号链接：evil-link')],
      );
      expect(rejected.kind, PoolSessionSyncKind.rejected);
      expect(rejected.detail, contains('不允许符号链接：evil-link'));
      expect(rejected.detail, contains('来源目录与提交未改动'));
    });

    test('副本與推送文案、A 端衝突原因轉寫與相對時間「前」字正確', () {
      expect(poolReplicaStateLabel('not_cloned'), '尚未取得');
      expect(poolReplicaStateLabel('ready'), '已取得');
      expect(poolReplicaStateLabel('blocked'), '来源有待处理的冲突');
      expect(poolReplicaStateLabel('disconnected'), '连接已断开');
      expect(poolReplicaStateLabel('revoked'), '已撤销访问');
      expect(poolReplicaStateLabel('rebuilt'), '共享历史已重建');

      expect(poolPushStateLabel('synced'), '已写回');
      expect(poolPushStateLabel('unknown'), '结果待确认');
      expect(
        poolPushStateLabel('resolved', serverName: 'dev-linux', resolution: 'keep_a'),
        '「dev-linux」已处理冲突，有文件保留了自己的版本',
      );
      expect(poolPushStateLabel('resolved', serverName: 'dev-linux', resolution: 'restore'), '「dev-linux」撤销了这次推送');

      // A 端衝突原因：不露出自身名稱與給推送方的「请拉取后再推送」，預設保留檔名、includePath:false 只留短原因
      expect(poolConflictReasonLabel('「dev-linux」上的文件已变化：hello.txt，请拉取后再推送'), '本机文件已被修改：hello.txt');
      expect(poolConflictReasonLabel('「dev-linux」上的文件已变化：hello.txt，请拉取后再推送', includePath: false), '本机文件已被修改');
      expect(poolConflictReasonLabel('「dev-linux」上的文件已变化'), '本机文件已被修改');
      expect(poolConflictReasonLabel('「dev-linux」上的路径不是目录：sub'), '本机路径不是目录：sub');
      expect(poolConflictReasonLabel('「dev-linux」上的路径不是目录：sub', includePath: false), '本机路径不是目录');
      expect(poolConflictReasonLabel('磁盘空间不足，请拉取后再推送'), '磁盘空间不足');

      // formatPoolTime：過去七日補「前」字，「刚刚」與未來時間不補「前」
      final base = DateTime(2026, 12, 18, 12, 0, 0);
      final baseMs = base.millisecondsSinceEpoch;
      withClock(Clock.fixed(base), () {
        expect(formatPoolTime(baseMs - 10 * 1000), '刚刚');
        expect(formatPoolTime(baseMs - 2 * 60 * 1000), '2分钟前');
        expect(formatPoolTime(baseMs - 3 * 60 * 60 * 1000), '3小时前');
        expect(formatPoolTime(baseMs - 2 * 24 * 60 * 60 * 1000), '2天前');
        // 未來時間（保留期限）不應出現「前」
        expect(formatPoolTime(baseMs + 30 * 24 * 60 * 60 * 1000), isNot(contains('前')));
      });
    });
  });

  group('規則驗證、文案與設定能力過濾', () {
    test('驗證共享名稱、排除規則與檔案大小格式化', () {
      expect(validatePoolShareName(''), isNotNull);
      expect(validatePoolShareName('line1\nline2'), isNotNull);
      expect(validatePoolShareName('a' * 61), isNotNull);
      expect(validatePoolShareName('docs'), isNull);

      expect(validatePoolExcludeRule('../secret'), isNotNull);
      expect(validatePoolExcludeRule('a/./b'), isNotNull);
      expect(validatePoolExcludeRule('secrets/'), isNull);

      final combined = combinePoolExcludes(
        presets: const ['node_modules/', '*.log'],
        customText: 'secrets/\n*.log\n\n',
      );
      expect(combined.error, isNull);
      expect(combined.rules, ['node_modules/', '*.log', 'secrets/']);

      expect(formatPoolBytes(0), '0 B');
      expect(formatPoolBytes(512), '512 B');
      expect(formatPoolBytes(1536), '1.5 KB');
      expect(formatPoolBytes(2 * 1024 * 1024), '2.0 MB');
    });

    test('共享資料夾狀態與處理方式文案核對', () {
      expect(poolShareStateLabel('active'), '共享中');
      expect(poolShareStateLabel('paused'), '已暂停共享');
      expect(poolShareStateLabel('blocked'), '有待处理的写回冲突');
      expect(poolShareStateLabel('missing'), '找不到共享的目录');

      expect(poolTxStateLabel('prepared'), '正在检查');
      expect(poolTxStateLabel('accepted'), '已收下，等待写回');
      expect(poolTxStateLabel('applying'), '正在写回');
      expect(poolTxStateLabel('synced'), '已写回');
      expect(poolTxStateLabel('aborted'), '未收下');
      expect(poolTxStateLabel('recovery_required'), '写回已停止，等待处理');
      expect(poolTxStateLabel('resolved'), '已处理');

      expect(poolResolutionLabel('apply_b', peerName: 'mac-studio'), '采用「mac-studio」的版本');
    });

    test('capabilities.kernelPool 控制設定分類、順序與目標解析', () {
      expect(sectionOrderFor(kernelPool: false), isNot(contains(SectionId.sharedFolders)));
      expect(sectionOrderFor(kernelPool: true), contains(SectionId.sharedFolders));

      final kernelCats = settingCategoriesFor(kernelPool: true)
          .firstWhere((c) => c.id == SettingCategoryId.kernel)
          .sections;
      expect(kernelCats.indexOf(SectionId.sharedFolders), kernelCats.indexOf(SectionId.memory) + 1);

      expect(resolveSettingTarget('shared-folders', kernelPool: false), isNull);
      expect(
        resolveSettingTarget('shared-folders', kernelPool: true),
        const SettingSectionTarget(SectionId.sharedFolders, itemId: 'shared-folders'),
      );
      expect(withKernelPoolSetting(false).containsKey(SectionId.sharedFolders), isFalse);
      expect(withKernelPoolSetting(true).containsKey(SectionId.sharedFolders), isTrue);
    });
  });

  group('B 端一鍵更新與推送', () {
    PoolReplica replica({
      Object? local = const {'dirty': 0, 'ahead': 0, 'behind': 0, 'canFastForward': true},
      bool withLocal = true,
      bool? sourceChanged = false,
      bool hasUpdate = false,
      String state = 'ready',
      int? clonedAt = 1000,
      bool needsConfirmation = false,
      String path = '/data/pool/replicas/r1',
    }) => PoolReplica.fromJson({
      'id': 'r1',
      'serverId': 'srv-a',
      'folderId': 'f1',
      'name': 'api-core',
      'path': path,
      'state': state,
      'clonedAt': clonedAt,
      'serverName': 'dev-linux',
      'remoteHead': 'abc',
      'hasUpdate': hasUpdate,
      'needsConfirmation': needsConfirmation,
      if (withLocal) 'local': local,
      'sourceChanged': ?sourceChanged,
    });

    test('解析 local 與 sourceChanged；舊後端兩個欄位都沒有時不支援一鍵更新', () {
      final fresh = replica(
        local: const {'dirty': 2, 'ahead': 1, 'behind': 3, 'canFastForward': false},
        hasUpdate: true,
        sourceChanged: true,
      );
      expect(fresh.quickSync, isTrue);
      expect(fresh.sourceChanged, isTrue);
      expect(fresh.local!.dirty, 2);
      expect(fresh.local!.ahead, 1);
      expect(fresh.local!.behind, 3);
      expect(fresh.local!.canFastForward, isFalse);
      expect(fresh.local!.hasLocalChanges, isTrue);
      // 新後端：尚未取得或讀不到時 local 是 null，仍算支援。
      expect(replica(local: null).quickSync, isTrue);
      expect(replica(local: null).local, isNull);
      // 舊後端：沒有 local 也沒有 sourceChanged。
      final old = replica(withLocal: false, sourceChanged: null, hasUpdate: true);
      expect(old.quickSync, isFalse);
      expect(old.local, isNull);
    });

    test('本地狀態的文字：未提交的改動、領先、落後或來源有新版本，都沒有時與來源一致', () {
      expect(
        poolLocalStatusLines(
          replica(local: const {'dirty': 3, 'ahead': 2, 'behind': 4, 'canFastForward': false}, hasUpdate: true),
        ),
        ['本地有 3 个未提交的改动', '领先来源 2 个提交', '落后来源 4 个提交'],
      );
      // 還不知道幾個提交：只寫來源有新版本。
      expect(
        poolLocalStatusLines(
          replica(
            local: const {'dirty': 1, 'ahead': 0, 'behind': 0, 'canFastForward': true},
            hasUpdate: true,
            sourceChanged: true,
          ),
        ),
        ['本地有 1 个未提交的改动', '来源有新版本'],
      );
      expect(poolLocalStatusLines(replica()), ['与来源一致']);
      expect(poolLocalStatusLines(replica(local: null, hasUpdate: true)), ['无法读取本地状态，可能未在追踪的分支上', '来源有新版本']);
      // 舊後端與尚未取得：不顯示這一列。
      expect(poolLocalStatusLines(replica(withLocal: false, sourceChanged: null, hasUpdate: true)), isEmpty);
      expect(poolLocalStatusLines(replica(clonedAt: null, state: 'not_cloned', local: null)), isEmpty);
    });

    test('推送摘要；本地有未推送的提交、來源又有新版本時算分叉，只有單純落後才能一鍵更新', () {
      expect(poolPushSummary(const PoolReplicaLocal(dirty: 3, ahead: 2)), '3 个未提交的文件、2 个未推送的提交');
      expect(poolPushSummary(const PoolReplicaLocal(ahead: 1)), '1 个未推送的提交');
      expect(poolPushSummary(const PoolReplicaLocal(dirty: 4)), '4 个未提交的文件');
      expect(poolPushSummary(const PoolReplicaLocal()), isNull);
      expect(poolPushSummary(null), isNull);

      expect(poolDiverged(replica(local: const {'ahead': 1, 'behind': 2, 'canFastForward': false})), isTrue);
      // 還不知道落後幾個提交、只知道來源有新版本：本地有提交就算分叉（推送同樣會被擋下）。
      expect(
        poolDiverged(replica(local: const {'ahead': 1, 'behind': 0}, hasUpdate: true, sourceChanged: true)),
        isTrue,
      );
      // 單純落後（未提交的改動不算提交）、只有本地提交而來源沒有新版本、讀不到本地狀態、舊後端：都不算分叉。
      expect(
        poolDiverged(replica(local: const {'dirty': 2, 'behind': 2, 'canFastForward': true}, hasUpdate: true)),
        isFalse,
      );
      expect(poolDiverged(replica(local: const {'ahead': 1, 'behind': 0})), isFalse);
      expect(poolDiverged(replica(local: null, hasUpdate: true)), isFalse);
      expect(poolDiverged(replica(withLocal: false, sourceChanged: null, hasUpdate: true)), isFalse);
    });

    test('更新結果：改動 N 個文件、已是最新、三種 409 都到會話處理（分叉不指向推送），其他錯誤照原因', () {
      final updated = PoolUpdateResult.fromJson({
        'replica': {'id': 'r1', 'serverId': 's', 'folderId': 'f', 'name': 'n', 'path': '/p', 'state': 'ready'},
        'result': 'updated',
        'files': 3,
      });
      expect(updated.replica?.id, 'r1');
      expect(poolUpdateOutcome(updated).text, '已更新到最新，改动 3 个文件');
      expect(poolUpdateOutcome(updated).ok, isTrue);
      expect(poolUpdateOutcome(PoolUpdateResult.fromJson({'result': 'up_to_date', 'files': 0})).text, '已是最新');

      final dirty = poolUpdateErrorOutcome(const ApiError('本地有未提交的改动与更新冲突', 409, {'code': 'dirty'}));
      expect(dirty.tone, PoolOutcomeTone.warning);
      expect(dirty.title, '无法更新到最新');
      expect(dirty.text, '本地有未提交的改动与更新冲突');
      expect(dirty.needsGit, isTrue);
      expect(dirty.guide, '请在该副本的会话或右侧栏「Git」中提交或暂存本地改动后再更新。');
      final diverged = poolUpdateErrorOutcome(const ApiError('本地有尚未推送的提交', 409, {'code': 'diverged'}));
      expect(diverged.needsGit, isTrue);
      expect(diverged.title, '无法更新到最新');
      expect(diverged.text, poolDivergedText);
      expect(diverged.text, contains('git pull --rebase'));
      expect(diverged.guide, isNull);
      final detached = poolUpdateErrorOutcome(const ApiError('本地副本不在追踪的分支上', 409, {'code': 'detached'}));
      expect(detached.needsGit, isTrue);
      expect(detached.text, '本地副本不在追踪的分支上');
      expect(detached.guide, contains('切换回追踪的分支后再更新'));
      final other = poolUpdateErrorOutcome(const ApiError('与来源的连接已断开', 409, {'code': 'server_disconnected'}));
      expect(other.tone, PoolOutcomeTone.error);
      expect(other.title, '更新失败');
      expect(other.text, '与来源的连接已断开');
      expect(other.needsGit, isFalse);
    });

    test('推送結果：已寫回、正在寫回、寫回衝突、未收下、待確認；409 的 nothing、behind、detached', () {
      PoolPushResult pushed(String state, {String? message, int? items, bool committed = false}) =>
          PoolPushResult.fromJson({
            'committed': committed,
            'push': {
              'stream': 'st',
              'replicaId': 'r1',
              'state': state,
              'message': ?message,
              'items': ?items,
              'commit': 'abcdef1234',
            },
          });
      final synced = poolPushOutcome(pushed('synced', items: 2, committed: true), serverName: 'dev-linux');
      expect(synced.ok, isTrue);
      expect(synced.text, '已推送并写回「dev-linux」（2 项改动）');
      expect(poolPushOutcome(pushed('applying'), serverName: 'dev-linux').text, '已推送，「dev-linux」已收下，正在写回。');
      final conflict = poolPushOutcome(pushed('conflict'), serverName: 'dev-linux');
      expect(conflict.tone, PoolOutcomeTone.warning);
      expect(conflict.title, '「dev-linux」有待处理的写回冲突');
      expect(conflict.text, contains('请前往「dev-linux」处理冲突'));
      final rejected = poolPushOutcome(pushed('not_received', message: '包含符号链接 link.txt'), serverName: 'dev-linux');
      expect(rejected.tone, PoolOutcomeTone.error);
      expect(rejected.title, '「dev-linux」未收下这次推送');
      expect(rejected.text, '包含符号链接 link.txt。来源目录与提交未改动。');
      expect(poolPushOutcome(pushed('unknown'), serverName: 'dev-linux').title, '结果待确认');
      expect(poolPushOutcome(const PoolPushResult(), serverName: 'dev-linux').title, '结果待确认');

      final nothing = poolPushErrorOutcome(const ApiError('没有可推送的改动', 409, {'code': 'nothing'}));
      expect(nothing.tone, PoolOutcomeTone.neutral);
      expect(nothing.text, '没有可推送的改动');
      expect(nothing.needsGit, isFalse);
      // behind：推送帶著本地提交，本地其實已分叉，不指向「更新到最新」，也不照「请先更新」的原文寫。
      final behind = poolPushErrorOutcome(const ApiError('来源有新版本，请先更新', 409, {'code': 'behind'}));
      expect(behind.title, '无法推送');
      expect(behind.text, poolDivergedText);
      expect(behind.needsGit, isTrue);
      final detachedPush = poolPushErrorOutcome(const ApiError('不在分支上', 409, {'code': 'detached'}));
      expect(detachedPush.needsGit, isTrue);
      expect(detachedPush.guide, contains('切换回追踪的分支后再推送'));
      expect(poolPushErrorOutcome(const ApiError('来源执行内核忙碌', 409, {'code': 'busy'})).title, '推送失败');
    });

    test('會話提示：工作目錄對到副本、新後端、可寫入、不經中轉、正常同步且有新版本時才顯示', () {
      final ready = replica(hasUpdate: true, sourceChanged: true);
      expect(poolUpdateHintShown(ready, relay: false, writable: true), isTrue);
      expect(poolUpdateHintShown(null, relay: false, writable: true), isFalse);
      expect(poolUpdateHintShown(ready, relay: true, writable: true), isFalse);
      expect(poolUpdateHintShown(ready, relay: false, writable: false), isFalse);
      expect(poolUpdateHintShown(replica(), relay: false, writable: true), isFalse);
      expect(
        poolUpdateHintShown(
          replica(withLocal: false, sourceChanged: null, hasUpdate: true),
          relay: false,
          writable: true,
        ),
        isFalse,
      );
      expect(poolUpdateHintShown(ready, relay: false, writable: true, effectiveState: 'blocked'), isFalse);
      expect(
        poolUpdateHintShown(replica(hasUpdate: true, needsConfirmation: true), relay: false, writable: true),
        isFalse,
      );
      // 忽略的版本：來源再有新版本時換一個鍵。
      expect(poolUpdateHintKey(ready), isNot(poolUpdateHintKey(replica(hasUpdate: true, sourceChanged: false))));
      // 可更新時浮層的說明改寫可更新到最新版本。
      expect(resolvePoolSessionSync(ready, canUpdate: true).detail, '「dev-linux」上的共享文件夹有新版本，可更新到最新版本。');
      expect(resolvePoolSessionSync(ready).detail, '来源「dev-linux」有新版本，可在会话或同步详情中检查拉取。');
      // 已分叉：寫要先在會話中合併（不論能不能一鍵更新）。
      expect(
        resolvePoolSessionSync(
          replica(local: const {'ahead': 2, 'behind': 1}, hasUpdate: true),
          canUpdate: true,
        ).detail,
        '「dev-linux」上的共享文件夹有新版本。$poolDivergedText',
      );
    });

    test('「已写回」「已同步」只描述現在一致：來源有新版本、暫停、重建或讀不到改動狀態時先顯示那些狀態', () {
      const synced = [PoolPush(stream: 's1', replicaId: 'r1', state: 'synced', commit: 'abcdef1234567890', items: 3)];
      expect(resolvePoolSessionSync(replica(), pushes: synced).kind, PoolSessionSyncKind.synced);

      // 上一次寫回成功之後來源又有新版本：不再說已写回。
      final behind = resolvePoolSessionSync(replica(hasUpdate: true, sourceChanged: true), pushes: synced);
      expect(behind.kind, PoolSessionSyncKind.behind);
      expect(behind.desktopLabel, '共享 · 有新版本');
      expect(behind.mobileLabel, '有新版本');
      final ownerBehind = resolvePoolSessionSync(
        replica(hasUpdate: true, sourceChanged: true),
        pushes: synced,
        localOwner: true,
      );
      expect(ownerBehind.desktopLabel, '本机有更新');
      expect(ownerBehind.detail, '本机目录有新改动，可在会话中拉取同步。');

      for (final (state, label) in [('paused', '共享 · 已暂停'), ('missing', '共享 · 找不到目录'), ('disabled', '共享 · 未开启')]) {
        final paused = resolvePoolSessionSync(replica(), effectiveState: state, pushes: synced);
        expect(paused.kind, PoolSessionSyncKind.paused, reason: state);
        expect(paused.desktopLabel, label);
        expect(paused.detail, contains('无法拉取或推送'));
      }
      // 暫停時本地還有改動：改動已保留，不顯示成可推送的「改动未推送」。
      final pausedDirty = resolvePoolSessionSync(
        replica(local: const {'dirty': 2, 'ahead': 0, 'behind': 0}),
        effectiveState: 'paused',
      );
      expect(pausedDirty.kind, PoolSessionSyncKind.paused);
      expect(pausedDirty.detail, endsWith('本地副本的改动已保留。'));

      final rebuilt = resolvePoolSessionSync(replica(), effectiveState: 'rebuilt', pushes: synced);
      expect(rebuilt.kind, PoolSessionSyncKind.rebuilt);
      expect(rebuilt.desktopLabel, '共享 · 需重新取得');
      expect(rebuilt.headline, '共享历史已重建');

      // 新後端讀不到改動狀態（local 是 null）：不能當成沒有改動。
      final unchecked = resolvePoolSessionSync(replica(local: null), pushes: synced);
      expect(unchecked.kind, PoolSessionSyncKind.unchecked);
      expect(unchecked.desktopLabel, '共享 · 状态未知');
      expect(unchecked.detail, contains('无法确认是否有尚未推送的改动'));
      // 舊後端本來就沒有 local：照舊顯示寫回結果。
      expect(
        resolvePoolSessionSync(replica(withLocal: false, sourceChanged: null), pushes: synced).kind,
        PoolSessionSyncKind.synced,
      );
    });

    test('一鍵推送只在明確可推送的狀態給：未推送改動或對方確認未收下，且沒有待查詢結果的推送', () {
      final dirty = replica(local: const {'dirty': 1, 'ahead': 0, 'behind': 0});
      expect(poolSyncAllowsPush(resolvePoolSessionSync(dirty)), isTrue);
      expect(
        poolSyncAllowsPush(
          resolvePoolSessionSync(
            dirty,
            pushes: const [PoolPush(stream: 's1', replicaId: 'r1', state: 'not_received', message: '来源有新版本')],
          ),
        ),
        isTrue,
      );
      for (final push in ['unknown', 'applying', 'conflict']) {
        final pushes = [PoolPush(stream: 's1', replicaId: 'r1', state: push)];
        expect(poolSyncAllowsPush(resolvePoolSessionSync(dirty, pushes: pushes)), isFalse, reason: push);
      }
      for (final state in [
        'cloning',
        'disconnected',
        'blocked',
        'revoked',
        'paused',
        'missing',
        'disabled',
        'rebuilt',
      ]) {
        expect(poolSyncAllowsPush(resolvePoolSessionSync(dirty, effectiveState: state)), isFalse, reason: state);
      }
      // 較早的一次推送結果還待查詢時也不給。
      final pending = resolvePoolSessionSync(
        dirty,
        pushes: const [
          PoolPush(stream: 's2', replicaId: 'r1', state: 'not_received'),
          PoolPush(stream: 's1', replicaId: 'r1', state: 'unknown'),
        ],
      );
      expect(pending.kind, PoolSessionSyncKind.rejected);
      expect(poolSyncAllowsPush(pending), isFalse);
      expect(poolSyncAllowsPush(resolvePoolSessionSync(replica(local: null))), isFalse);
      expect(poolSyncAllowsPush(null), isFalse);
    });

    test('路徑先正規化再比對：重複的斜線、「.」與「..」、結尾的斜線', () {
      expect(normalizePoolPath('/data//pool/./replicas/r1/'), '/data/pool/replicas/r1');
      expect(normalizePoolPath('/data/pool/replicas/x/../r1'), '/data/pool/replicas/r1');
      expect(normalizePoolPath('/'), '/');
      expect(normalizePoolPath('/..'), '/');
      final target = replica(path: '/data/pool//replicas/r1/');
      expect(matchReplicaForPath([target], '/data/pool/replicas/r1')?.id, 'r1');
      expect(matchReplicaForPath([target], '/data//pool/replicas/r1/./src')?.id, 'r1');
      expect(matchReplicaForPath([target], '/data/pool/replicas/r1/../r10'), isNull);
      expect(matchReplicaForPath([target], '/data/pool/replicas/r10'), isNull);
    });

    test('Windows 的副本路徑：分隔符兩種都認、不分大小寫，磁碟根目錄不算副本', () {
      final target = replica(path: r'C:\Users\me\Tap-Code\replicas\r1');
      expect(matchReplicaForPath([target], r'c:\users\me\tap-code\replicas\r1')?.id, 'r1');
      expect(matchReplicaForPath([target], r'C:\Users\me\Tap-Code\replicas\r1\src')?.id, 'r1');
      expect(matchReplicaForPath([target], 'C:/Users/me/Tap-Code/replicas/r1/src')?.id, 'r1');
      expect(matchReplicaForPath([target], r'C:\Users\me\Tap-Code\replicas\r10'), isNull);
      expect(matchReplicaForPath([replica(path: r'D:\')], r'D:\code'), isNull);

      expect(defaultShareNameForPath(r'D:\code\site'), 'site');
      expect(defaultShareNameForPath(r'D:\code\site\'), 'site');
      expect(defaultShareNameForPath('D:/code/site'), 'site');
      expect(defaultShareNameForPath(r'D:\'), '');
      expect(defaultShareNameForPath('/home/me/site/'), 'site');
    });

    test('副本頁「打开会话」挑工作目錄在副本裡的會話：先挑還在跑的，再挑最新的', () {
      Session session(
        String id, {
        required int createdAt,
        String status = 'exited',
        String? directory,
        int? hiddenAt,
      }) => Session.fromJson({
        'id': id,
        'projectId': '',
        'title': id,
        'agent': 'claude',
        'createdAt': createdAt,
        'status': status,
        'directory': ?directory,
        'hiddenAt': ?hiddenAt,
      });
      final target = replica();
      final sessions = [
        session('old', createdAt: 1, directory: '/data/pool/replicas/r1'),
        session('newer', createdAt: 5, directory: '/data/pool/replicas/r1/src'),
        session('other', createdAt: 9, status: 'running', directory: '/home/dev/app'),
        session('hidden', createdAt: 10, status: 'running', directory: '/data/pool/replicas/r1', hiddenAt: 11),
      ];
      String? pathOf(Session s) => s.directory;
      expect(poolReplicaSession(target, sessions, pathOf)?.id, 'newer');
      expect(
        poolReplicaSession(target, [
          ...sessions,
          session('live', createdAt: 2, status: 'running', directory: '/data/pool/replicas/r1'),
        ], pathOf)?.id,
        'live',
      );
      expect(poolReplicaSession(target, [sessions[2]], pathOf), isNull);
    });
  });

  group('開新會話前檢查副本', () {
    test('解析後端的檢查結果；認不得的狀態與舊後端不顯示提示', () {
      final updated = PoolPresync.tryParse({'state': 'updated', 'files': 3});
      expect(updated?.kind, PoolPresyncKind.updated);
      expect(updated?.files, 3);
      final kept = PoolPresync.tryParse({'state': 'local_changes', 'dirty': 2, 'ahead': 1, 'behind': 4});
      expect((kept?.kind, kept?.dirty, kept?.ahead, kept?.behind), (PoolPresyncKind.localChanges, 2, 1, 4));
      expect(PoolPresync.tryParse({'state': 'busy', 'behind': 1})?.kind, PoolPresyncKind.busy);
      expect(PoolPresync.tryParse({'state': 'offline'})?.kind, PoolPresyncKind.offline);
      expect(PoolPresync.tryParse({'state': 'unknown'})?.kind, PoolPresyncKind.unknown);
      expect(PoolPresync.tryParse({'state': 'up_to_date'})?.kind, PoolPresyncKind.upToDate);
      expect(PoolPresync.tryParse({'state': 'rewound'}), isNull);
      expect(PoolPresync.tryParse(null), isNull);
      expect(PoolPresync.tryParse('updated'), isNull);

      final remote = PoolRemoteExecuteResult.fromJson({
        'replicaId': 'r1',
        'session': {'id': 's1', 'projectId': 'p1', 'agent': 'claude', 'createdAt': 1, 'status': 'running'},
        'presync': {'state': 'busy', 'behind': 2},
      });
      expect((remote.presync?.kind, remote.presync?.behind), (PoolPresyncKind.busy, 2));
      final fresh = PoolRemoteExecuteResult.fromJson({
        'replicaId': 'r1',
        'session': {'id': 's1', 'projectId': 'p1', 'agent': 'claude', 'createdAt': 1, 'status': 'running'},
      });
      expect(fresh.presync, isNull);
    });

    test('有更新、或該更新卻沒更新時才提示；一致或只有自己的改動時不打擾', () {
      expect(poolPresyncNotice(null), isNull);
      expect(poolPresyncNotice(const PoolPresync(PoolPresyncKind.upToDate)), isNull);
      expect(poolPresyncNotice(const PoolPresync(PoolPresyncKind.localChanges, dirty: 1)), isNull);

      final updated = poolPresyncNotice(const PoolPresync(PoolPresyncKind.updated, files: 2))!;
      expect(updated.title, '副本已更新到最新版本');
      expect(updated.note, '开始前取得了来源的新版本，2 个文件有改动。');
      expect(updated.success, isTrue);
      expect(poolPresyncNotice(const PoolPresync(PoolPresyncKind.updated))!.note, '开始前取得了来源的新版本。');

      final kept = poolPresyncNotice(const PoolPresync(PoolPresyncKind.localChanges, dirty: 1, behind: 1))!;
      expect(kept.title, '副本未自动更新');
      expect(kept.note, contains('已保留'));
      expect(kept.success, isFalse);

      final busy = poolPresyncNotice(const PoolPresync(PoolPresyncKind.busy, behind: 1))!;
      expect(busy.title, '副本未自动更新');
      expect(busy.note, contains('另有会话正在使用这个副本'));
      expect(poolPresyncNotice(const PoolPresync(PoolPresyncKind.offline))!.title, '暂时连不上来源');
      expect(poolPresyncNotice(const PoolPresync(PoolPresyncKind.unknown))!.title, '无法确认副本是否最新');
    });
  });

  group('推送前确认', () {
    test('解析推送前的改動；按鈕、摘要與數量照有沒有未提交的改動寫', () {
      final preview = PoolPushPreview.fromJson({
        'files': [
          {'path': 'src/a.dart', 'change': 'modified'},
          {'path': 'config/credentials.json', 'change': 'added'},
          {'path': 'secret-old.txt', 'change': 'deleted'},
        ],
        'total': 5,
        'added': 2,
        'modified': 2,
        'deleted': 1,
        'conflicted': 0,
        'ahead': 2,
        'otherSessions': 1,
        'fingerprint': 'abc',
      });
      expect(preview.files.map((f) => '${f.changeLabel} ${f.path}'), [
        '修改 src/a.dart',
        '新增 config/credentials.json',
        '删除 secret-old.txt',
      ]);
      expect((preview.total, preview.ahead, preview.otherSessions, preview.fingerprint), (5, 2, 1, 'abc'));
      expect(preview.canPush, isTrue);
      expect(poolPushActionLabel(preview), '提交全部修改并推送');
      expect(poolPushConfirmSummary(preview, target: 'dev-linux'), '将提交以下 5 个文件的改动，连同已有的 2 个本地提交，并推送到「dev-linux」。');
      expect(poolPushCounts(preview), '新增 2 · 修改 2 · 删除 1');
      // 刪掉的檔不會帶出內容，不算疑似敏感。
      expect(preview.sensitive, ['config/credentials.json']);

      const onlyCommits = PoolPushPreview(ahead: 3, fingerprint: 'x');
      expect(poolPushActionLabel(onlyCommits), '推送提交');
      expect(poolPushConfirmSummary(onlyCommits, target: '本机'), '没有未提交的改动，将把已有的 3 个本地提交推送到「本机」。');
      expect(poolPushCounts(onlyCommits), '');
      expect(onlyCommits.canPush, isTrue);

      expect(const PoolPushPreview().canPush, isFalse);
      expect(poolPushConfirmSummary(const PoolPushPreview(), target: '本机'), '没有可推送的改动。');
      const conflicted = PoolPushPreview(total: 1, conflicted: 1);
      expect(conflicted.canPush, isFalse);
      expect(poolPushCounts(conflicted), '冲突 1');
    });

    test('推送 409：改動有變化時請重新確認；有未解決的衝突時引導到會話或「Git」', () {
      final changed = poolPushErrorOutcome(const ApiError('要提交的改动在确认后有变化，请重新确认后再推送', 409, {'code': 'changed'}));
      expect(changed.title, '改动有变化，未推送');
      expect(changed.text, '要提交的改动在确认后有变化，请重新确认后再推送');
      final conflicted = poolPushErrorOutcome(const ApiError('有尚未解决冲突的文件，请先在会话中解决后再推送', 409, {'code': 'conflicted'}));
      expect(conflicted.title, '无法推送');
      expect(conflicted.needsGit, isTrue);
      expect(conflicted.guide, '请在该副本的会话或右侧栏「Git」中解决冲突后再推送。');
    });
  });

  group('按分支同步：分支資訊、來源切換、來源暫停與無共同歷史', () {
    test('PoolShare 與 PoolAvailableShare 解析 branch、versioned 與 syncState（舊版省略時不顯示本地）', () {
      final nonGit = PoolShare.fromJson({
        'id': 's1',
        'name': 'notes',
        'path': '/srv/notes',
        'state': 'active',
        'branch': 'main',
        'versioned': false,
        'syncState': 'active',
      });
      expect(nonGit.branch, 'main');
      expect(nonGit.versioned, isFalse);
      expect(nonGit.isUnversioned, isTrue);
      expect(nonGit.isSourcePaused, isFalse);

      final gitMain = PoolShare.fromJson({
        'id': 's2',
        'name': 'repo',
        'path': '/srv/repo',
        'state': 'active',
        'branch': 'main',
        'versioned': true,
        'syncState': 'active',
      });
      expect(gitMain.isUnversioned, isFalse);

      final legacy = PoolShare.fromJson({'id': 's3', 'name': 'old', 'path': '/srv/old', 'state': 'active'});
      expect(legacy.branch, isNull);
      expect(legacy.versioned, isNull);
      expect(legacy.isUnversioned, isFalse);
      expect(legacy.isSourcePaused, isFalse);

      final detached = PoolShare.fromJson({
        'id': 's4',
        'name': 'det',
        'path': '/srv/det',
        'state': 'active',
        'versioned': true,
        'syncState': 'paused_detached',
      });
      expect(detached.isSourcePaused, isTrue);

      final rebase = PoolAvailableShare.fromJson({
        'id': 'a1',
        'name': 'reb',
        'state': 'active',
        'versioned': true,
        'syncState': 'paused_rebase',
      });
      expect(rebase.isSourcePaused, isTrue);
      expect(rebase.isUnversioned, isFalse);

      // paused_no_git 明確指出找不到 .git；不認得的 paused_* 狀態寫「「A」已暂停同步」／「本机已暂停同步」。
      final noGit = PoolShare.fromJson({
        'id': 's5',
        'name': 'nogit',
        'path': '/srv/nogit',
        'state': 'active',
        'syncState': 'paused_no_git',
      });
      final futurePaused = PoolAvailableShare.fromJson({
        'id': 'a2',
        'name': 'fut',
        'state': 'active',
        'syncState': 'paused_future',
      });
      expect(noGit.isSourcePaused, isTrue);
      expect(futurePaused.isSourcePaused, isTrue);
      expect(isPoolSyncPausedNoGit(noGit.syncState), isTrue);
      expect(isPoolSyncPausedNoGit(futurePaused.syncState), isFalse);
      expect(poolSourcePausedText('dev-linux', syncState: noGit.syncState), '「dev-linux」未找到原 Git 仓库，已暂停同步');
      expect(poolSourcePausedText('', localOwner: true, syncState: noGit.syncState), '本机未找到原 Git 仓库，已暂停同步');
      expect(poolSourcePausedText('', syncState: noGit.syncState), '未找到原 Git 仓库，已暂停同步');
      expect(poolSourcePausedText('dev-linux', syncState: futurePaused.syncState), '「dev-linux」已暂停同步');
      expect(poolSourcePausedText('', localOwner: true, syncState: futurePaused.syncState), '本机已暂停同步');
      expect(poolSourcePausedText('', syncState: futurePaused.syncState), '来源已暂停同步');
      expect(poolSourcePausedText('dev-linux', syncState: futurePaused.syncState), isNot(contains('不在任何分支上')));
      expect(poolSourcePausedText('dev-linux', syncState: 'paused_detached'), '「dev-linux」当前不在任何分支上，已暂停同步');
      expect(poolSourcePausedText('dev-linux', syncState: 'paused_rebase'), '「dev-linux」当前不在任何分支上，已暂停同步');
      expect(poolSourcePausedText('dev-linux'), '「dev-linux」当前不在任何分支上，已暂停同步');
    });

    test('PoolReplica 解析來源分支、來源暫停與 local.unrelated；使用者自建分支不提示來源切換', () {
      final switched = PoolReplica.fromJson({
        'id': 'r1',
        'serverId': 'srv-a',
        'folderId': 'f1',
        'name': 'app',
        'path': '/rep/r1',
        'state': 'ready',
        'serverName': 'dev-linux',
        'clonedAt': 1000,
        'branch': 'feature-a',
        'sourceBranch': 'feature-b',
        'sourceVersioned': true,
        'sourcePaused': false,
        'hasUpdate': true,
        'sourceChanged': false,
        'local': {'dirty': 0, 'ahead': 0, 'behind': 0, 'canFastForward': false, 'unrelated': false},
      });
      expect(poolSourceBranchSwitched(switched), isTrue);
      expect(poolUpdateHintShown(switched, relay: false, writable: true), isFalse);
      final switchedSync = resolvePoolSessionSync(switched);
      expect(switchedSync.kind, PoolSessionSyncKind.sourceSwitched);
      expect(switchedSync.desktopLabel, '来源已切换到 feature-b');
      expect(switchedSync.mobileLabel, '来源已切换');
      expect(switchedSync.headline, '来源已切换到 feature-b');
      expect(switchedSync.detail, '本地副本当前在 feature-a，可切换到 feature-b 以继续同步。');
      expect(switchedSync.switchTargetBranch, 'feature-b');
      expect(poolSyncAllowsPush(switchedSync), isFalse);

      // 有未提交的檔案時，提示先提交或清理未提交改動再切換。
      final switchedDirty = PoolReplica.fromJson({
        'id': 'r1',
        'serverId': 'srv-a',
        'folderId': 'f1',
        'name': 'app',
        'path': '/rep/r1',
        'state': 'ready',
        'serverName': 'dev-linux',
        'clonedAt': 1000,
        'branch': 'feature-a',
        'sourceBranch': 'feature-b',
        'sourceVersioned': true,
        'sourcePaused': false,
        'sourceChanged': false,
        'local': {'dirty': 2, 'ahead': 0, 'behind': 0, 'canFastForward': false, 'unrelated': false},
      });
      final dirtySync = resolvePoolSessionSync(switchedDirty);
      expect(dirtySync.kind, PoolSessionSyncKind.sourceSwitched);
      expect(dirtySync.detail, contains('请先提交或清理未提交改动后再切换到 feature-b'));
      expect(dirtySync.switchTargetBranch, 'feature-b');

      // 只有未推送的提交（dirty=0、ahead>0）時，說明提交會留在原分支、可直接切換，不說要清理未提交改動。
      final switchedAheadOnly = PoolReplica.fromJson({
        'id': 'r1',
        'serverId': 'srv-a',
        'folderId': 'f1',
        'name': 'app',
        'path': '/rep/r1',
        'state': 'ready',
        'serverName': 'dev-linux',
        'clonedAt': 1000,
        'branch': 'feature-a',
        'sourceBranch': 'feature-b',
        'sourceVersioned': true,
        'sourcePaused': false,
        'sourceChanged': false,
        'local': {'dirty': 0, 'ahead': 2, 'behind': 0, 'canFastForward': false, 'unrelated': false},
      });
      final aheadSync = resolvePoolSessionSync(switchedAheadOnly);
      expect(aheadSync.kind, PoolSessionSyncKind.sourceSwitched);
      expect(aheadSync.detail, '本地副本当前在 feature-a，有 2 个提交尚未推送。切换后这些提交会保留在 feature-a。');
      expect(aheadSync.detail, isNot(contains('请先提交或清理未提交改动')));
      expect(aheadSync.switchTargetBranch, 'feature-b');

      // 使用者在 B 自建分支：後端 local 為 null 或 branchFromSource == false，不提示來源切換。
      final selfBranchLocalNull = PoolReplica.fromJson({
        'id': 'r2',
        'serverId': 'srv-a',
        'folderId': 'f1',
        'name': 'app',
        'path': '/rep/r2',
        'state': 'ready',
        'serverName': 'dev-linux',
        'clonedAt': 1000,
        'branch': 'my-experiment',
        'sourceBranch': 'main',
        'sourceChanged': false,
        'local': null,
      });
      expect(poolSourceBranchSwitched(selfBranchLocalNull), isFalse);
      expect(resolvePoolSessionSync(selfBranchLocalNull).kind, PoolSessionSyncKind.unchecked);

      final selfBranchExplicit = PoolReplica.fromJson({
        'id': 'r3',
        'serverId': 'srv-a',
        'folderId': 'f1',
        'name': 'app',
        'path': '/rep/r3',
        'state': 'ready',
        'serverName': 'dev-linux',
        'clonedAt': 1000,
        'branch': 'my-experiment',
        'sourceBranch': 'main',
        'branchFromSource': false,
        'sourceChanged': false,
        'local': {'dirty': 0, 'ahead': 0, 'behind': 0, 'canFastForward': false, 'unrelated': false},
      });
      expect(poolSourceBranchSwitched(selfBranchExplicit), isFalse);
      expect(resolvePoolSessionSync(selfBranchExplicit).kind, PoolSessionSyncKind.ready);
    });

    test('來源暫停（sourcePaused 或 localShare.isSourcePaused）顯示暫停文案且停用推送與更新', () {
      final paused = PoolReplica.fromJson({
        'id': 'r-p',
        'serverId': 'srv-a',
        'folderId': 'f1',
        'name': 'app',
        'path': '/rep/p',
        'state': 'ready',
        'serverName': 'dev-linux',
        'clonedAt': 1000,
        'branch': 'main',
        'sourceBranch': 'main',
        'sourcePaused': true,
        'hasUpdate': true,
        'sourceChanged': true,
        'local': {'dirty': 1, 'ahead': 1, 'behind': 0, 'canFastForward': false, 'unrelated': false},
      });
      expect(poolSourceBranchSwitched(paused), isFalse);
      expect(poolUpdateHintShown(paused, relay: false, writable: true), isFalse);
      final sync = resolvePoolSessionSync(paused);
      expect(sync.kind, PoolSessionSyncKind.sourcePaused);
      expect(sync.headline, '「dev-linux」当前不在任何分支上，已暂停同步');
      expect(poolSyncAllowsPush(sync), isFalse);

      // 主導端 A 檢視遠端會話，由 localShare.syncState 偵測暫停。
      final localSharePaused = PoolShare.fromJson({
        'id': 'f1',
        'name': 'app',
        'path': '/srv/app',
        'state': 'active',
        'syncState': 'paused_rebase',
      });
      final activeReplica = PoolReplica.fromJson({
        'id': 'r-p2',
        'serverId': 'srv-a',
        'folderId': 'f1',
        'name': 'app',
        'path': '/rep/p2',
        'state': 'ready',
        'serverName': 'dev-linux',
        'clonedAt': 1000,
        'branch': 'main',
        'sourceBranch': 'main',
        'sourcePaused': false,
        'sourceChanged': false,
        'local': {'dirty': 0, 'ahead': 0, 'behind': 0, 'canFastForward': false, 'unrelated': false},
      });
      final ownerSync = resolvePoolSessionSync(activeReplica, localOwner: true, localShare: localSharePaused);
      expect(ownerSync.kind, PoolSessionSyncKind.sourcePaused);
      expect(ownerSync.headline, '本机当前不在任何分支上，已暂停同步');

      // B 端副本帶 sourceState: paused_no_git（找不到 .git）與 paused_other（未知暫停原因）。
      final replicaNoGit = PoolReplica.fromJson({
        'id': 'r-nogit',
        'serverId': 'srv-a',
        'folderId': 'f1',
        'name': 'app',
        'path': '/rep/nogit',
        'state': 'ready',
        'serverName': 'dev-linux',
        'clonedAt': 1000,
        'branch': 'main',
        'sourceBranch': 'main',
        'sourcePaused': true,
        'sourceState': 'paused_no_git',
        'sourceChanged': false,
        'local': {'dirty': 0, 'ahead': 0, 'behind': 0, 'canFastForward': false, 'unrelated': false},
      });
      expect(replicaNoGit.sourceState, 'paused_no_git');
      expect(replicaNoGit.isSourcePaused, isTrue);
      final noGitSync = resolvePoolSessionSync(replicaNoGit);
      expect(noGitSync.kind, PoolSessionSyncKind.sourcePaused);
      expect(noGitSync.headline, '「dev-linux」未找到原 Git 仓库，已暂停同步');
      expect(noGitSync.semanticsStatus, '「dev-linux」未找到原 Git 仓库，已暂停同步');
      expect(noGitSync.detail, contains('找不到 .git'));
      expect(noGitSync.detail, isNot(contains('游离状态')));

      final replicaOther = PoolReplica.fromJson({
        'id': 'r-other',
        'serverId': 'srv-a',
        'folderId': 'f1',
        'name': 'app',
        'path': '/rep/other',
        'state': 'ready',
        'serverName': 'dev-linux',
        'clonedAt': 1000,
        'branch': 'main',
        'sourceBranch': 'main',
        'sourcePaused': true,
        'sourceState': 'paused_other',
        'sourceChanged': false,
        'local': {'dirty': 0, 'ahead': 0, 'behind': 0, 'canFastForward': false, 'unrelated': false},
      });
      final otherSync = resolvePoolSessionSync(replicaOther);
      expect(otherSync.kind, PoolSessionSyncKind.sourcePaused);
      expect(otherSync.headline, '「dev-linux」已暂停同步');
      expect(otherSync.detail, isNot(contains('游离状态')));

      // 主導端 A 檢視遠端會話，localShare.syncState 為 paused_no_git。
      final localShareNoGit = PoolShare.fromJson({
        'id': 'f1',
        'name': 'app',
        'path': '/srv/app',
        'state': 'active',
        'syncState': 'paused_no_git',
      });
      final ownerNoGitSync = resolvePoolSessionSync(activeReplica, localOwner: true, localShare: localShareNoGit);
      expect(ownerNoGitSync.kind, PoolSessionSyncKind.sourcePaused);
      expect(ownerNoGitSync.headline, '本机未找到原 Git 仓库，已暂停同步');
      expect(ownerNoGitSync.detail, contains('找不到 .git'));
    });

    test('未使用 Git 的共享加入 Git：同在 main 不提示切換，改為 trunk 提示切換且不再為非 Git', () {
      final adoptedMain = PoolReplica.fromJson({
        'id': 'r-adopt-main',
        'serverId': 'srv-a',
        'folderId': 'f1',
        'name': 'notes',
        'path': '/rep/notes',
        'state': 'ready',
        'serverName': 'dev-linux',
        'clonedAt': 1000,
        'branch': 'main',
        'sourceBranch': 'main',
        'sourceVersioned': true,
        'sourcePaused': false,
        'branchFromSource': true,
        'sourceChanged': false,
        'local': {'dirty': 0, 'ahead': 0, 'behind': 0, 'canFastForward': false, 'unrelated': false},
      });
      expect(adoptedMain.isSourceUnversioned, isFalse);
      expect(poolSourceBranchSwitched(adoptedMain), isFalse);
      expect(resolvePoolSessionSync(adoptedMain).kind, PoolSessionSyncKind.ready);

      final adoptedTrunk = PoolReplica.fromJson({
        'id': 'r-adopt-trunk',
        'serverId': 'srv-a',
        'folderId': 'f1',
        'name': 'notes',
        'path': '/rep/notes',
        'state': 'ready',
        'serverName': 'dev-linux',
        'clonedAt': 1000,
        'branch': 'main',
        'sourceBranch': 'trunk',
        'sourceVersioned': true,
        'sourcePaused': false,
        'branchFromSource': true,
        'sourceChanged': false,
        'local': {'dirty': 0, 'ahead': 0, 'behind': 0, 'canFastForward': false, 'unrelated': false},
      });
      expect(adoptedTrunk.isSourceUnversioned, isFalse);
      expect(poolSourceBranchSwitched(adoptedTrunk), isTrue);
      final sync = resolvePoolSessionSync(adoptedTrunk);
      expect(sync.kind, PoolSessionSyncKind.sourceSwitched);
      expect(sync.headline, '来源已切换到 trunk');
      expect(sync.switchTargetBranch, 'trunk');
    });

    test('local.unrelated 為 true 時不提示「合并」，改為引導切換到來源分支', () {
      final unrelated = PoolReplica.fromJson({
        'id': 'r-u',
        'serverId': 'srv-a',
        'folderId': 'f1',
        'name': 'app',
        'path': '/rep/u',
        'state': 'ready',
        'serverName': 'dev-linux',
        'clonedAt': 1000,
        'branch': 'main',
        'sourceBranch': 'main',
        'hasUpdate': true,
        'sourceChanged': false,
        'local': {'dirty': 0, 'ahead': 2, 'behind': 3, 'canFastForward': false, 'unrelated': true},
      });
      expect(poolDiverged(unrelated), isFalse);
      expect(poolUpdateHintShown(unrelated, relay: false, writable: true), isFalse);
      final sync = resolvePoolSessionSync(unrelated);
      expect(sync.kind, PoolSessionSyncKind.unrelated);
      expect(sync.detail, isNot(contains('合并')));
      expect(sync.detail, contains('切换到来源分支 main'));
      expect(sync.detail, contains('改名保留'));
      expect(sync.switchTargetBranch, 'main');
      expect(poolSyncAllowsPush(sync), isFalse);
      expect(poolLocalStatusLines(unrelated), contains('本地分支与来源没有共同历史'));
    });

    test('PoolPresync 解析 source_switched 與 source_paused；PoolSwitchResult 與結果文案', () {
      final sw = PoolPresync.tryParse({'state': 'source_switched', 'branch': 'feature-a', 'sourceBranch': 'feature-b'});
      expect((sw?.kind, sw?.branch, sw?.sourceBranch), (PoolPresyncKind.sourceSwitched, 'feature-a', 'feature-b'));
      expect(poolPresyncNotice(sw)?.title, '来源已切换到 feature-b');

      final sp = PoolPresync.tryParse({'state': 'source_paused'});
      expect(sp?.kind, PoolPresyncKind.sourcePaused);
      expect(poolPresyncNotice(sp)?.title, '来源已暂停同步');
      expect(poolPresyncNotice(sp)?.note, '已用现有的副本开始。');

      final archived = PoolSwitchResult.fromJson({
        'result': 'switched',
        'files': 3,
        'archivedBranch': 'main-old-1700000000',
      });
      expect(poolSwitchOutcome(archived, branch: 'main').text, contains('原分支的本地提交已保留在 main-old-1700000000'));
      final plain = PoolSwitchResult.fromJson({'result': 'switched', 'files': 2});
      expect(poolSwitchOutcome(plain, branch: 'feature-b').text, '已切换到分支 feature-b，改动 2 个文件');
    });

    test('PoolApi.switchReplica 與 remoteReplicaSwitch 呼叫正確路由並帶 branch 與 session', () async {
      final api = _FakePoolApi((method, path, body) => {'result': 'switched', 'files': 1});
      final pool = PoolApi(api);
      final direct = await pool.remoteReplicaSwitch('rep-1', branch: 'feature-b', session: 'sess-1');
      expect(direct.result, 'switched');
      expect(api.calls.last.$2, '/pool/replicas/rep-1/switch');
      expect(api.calls.last.$3, {'branch': 'feature-b', 'session': 'sess-1'});

      final remote = await pool.remoteReplicaSwitch('rep-1', serverId: 'srv-b', branch: 'feature-b', session: 'sess-2');
      expect(remote.result, 'switched');
      expect(api.calls.last.$2, '/pool/remote/srv-b/replicas/rep-1/switch');
      expect(api.calls.last.$3, {'branch': 'feature-b', 'session': 'sess-2'});
    });

    test('開新會話分支選擇：409 branch_choice 解析、冪等鍵規則、archivedBranch 提示與請求欄位', () async {
      final prompt = PoolBranchChoicePrompt.fromApiError(
        const ApiError('需要选择分支', 409, {
          'code': 'branch_choice',
          'branches': {'replica': 'feature-a', 'source': 'feature-b'},
        }),
      );
      expect(prompt?.replicaBranch, 'feature-a');
      expect(prompt?.sourceBranch, 'feature-b');
      expect(PoolBranchChoicePrompt.fromApiError(const ApiError('已变更', 409, {'code': 'changed'})), isNull);

      var seq = 0;
      String nextId() => 'key-${++seq}';
      final tracker = PoolExecuteKeyTracker();
      expect(tracker.resolve(null, nextId), 'key-1');
      expect(tracker.resolve(null, nextId), 'key-1');
      const follow = PoolBranchChoice(mode: 'follow', branch: 'feature-b');
      const keep = PoolBranchChoice(mode: 'keep', branch: 'feature-a');
      expect(tracker.resolve(follow, nextId), 'key-2');
      expect(tracker.resolve(follow, nextId), 'key-2');
      expect(tracker.resolve(keep, nextId), 'key-3');
      expect(tracker.resolve(keep, nextId), 'key-3');
      tracker.reset();
      expect(tracker.resolve(null, nextId), 'key-4');

      final api = _FakePoolApi(
        (method, path, body) => {
          'serverId': 'srv-b',
          'shareId': 'sh-1',
          'replicaId': 'rep-1',
          'remoteProjectId': 'rp-1',
          'session': {'id': 's1', 'projectId': 'rp-1', 'agent': 'claude', 'createdAt': 1, 'status': 'running'},
          'switch': {'result': 'switched', 'files': 2, 'archivedBranch': 'feature-b-old-1700000000'},
        },
      );
      final pool = PoolApi(api);
      final result = await pool.executeRemote(
        idempotencyKey: 'key-2',
        projectId: 'p1',
        serverId: 'srv-b',
        agent: 'claude',
        branchChoice: follow,
      );
      expect((api.calls.last.$3 as Map)['branchChoice'], {'mode': 'follow', 'branch': 'feature-b'});
      expect(result.switchResult?.archivedBranch, 'feature-b-old-1700000000');
      expect(result.archivedBranchNotice, '原分支的本地提交已保留在 feature-b-old-1700000000');
    });

    test('停下的寫回與放棄：文案、leftovers 區分 null、視圖分支優先順序、resolve 不帶 seen 與 abandon 接口', () async {
      expect(poolTxStateLabel('abandoned'), '已放弃写回');
      expect(poolResolutionLabel('abandoned'), '已放弃写回');
      expect(poolPushStateLabel('resolved', serverName: 'dev-linux', resolution: 'abandoned'), '已放弃写回');

      final nullLeftovers = PoolTransaction.fromJson({
        'id': 'tx-1',
        'shareId': 'sh-1',
        'state': 'recovery_required',
        'branch': 'feature-a',
        'source': {'branch': 'other', 'versioned': true, 'syncState': 'active'},
        'waiting': true,
        'abandonSeen': 'ab-seen-1',
        'leftovers': null,
      });
      expect(nullLeftovers.leftovers, isNull);
      expect(poolRecoveryViewMode(nullLeftovers), PoolRecoveryViewMode.pausedAbandon);

      final withLeftovers = PoolTransaction.fromJson({
        'id': 'tx-2',
        'shareId': 'sh-1',
        'state': 'recovery_required',
        'branch': 'feature-a',
        'source': {'branch': 'feature-a', 'versioned': true, 'syncState': 'active'},
        'waiting': true,
        'unfinished': 'apply_b',
        'artifactsPath': '/data/pool/shares/sh-1/recovery/tx-2',
        'leftovers': [
          {'path': 'a.txt', 'file': '.tap-pool-1.old', 'kind': 'original', 'occupied': false},
          {'path': 'b.txt', 'file': '.tap-pool-2.old', 'kind': 'original', 'occupied': true},
          {'path': 'c.txt', 'file': '.tap-pool-3.new', 'kind': 'incoming', 'occupied': false},
        ],
      });
      expect(poolRecoveryViewMode(withLeftovers), PoolRecoveryViewMode.canContinue);
      expect(withLeftovers.leftovers, hasLength(3));
      expect(withLeftovers.leftovers![0].describe(), 'a.txt 的原内容在 .tap-pool-1.old，原位置目前没有文件，请自行改回原来的名称。');
      expect(withLeftovers.leftovers![1].describe(), 'b.txt 的原内容在 .tap-pool-2.old。');
      expect(withLeftovers.leftovers![2].describe(), 'c.txt 尚未写入的新内容在 .tap-pool-3.new，确认不需要后可以删除。');

      final missingFolder = PoolTransaction.fromJson({
        'id': 'tx-3',
        'shareId': 'sh-1',
        'state': 'recovery_required',
        'branch': 'main',
        'abandonSeen': 'ab-seen-2',
        'reason': poolMissingFolderReason,
      });
      expect(poolRecoveryViewMode(missingFolder), PoolRecoveryViewMode.missingFolderAbandon);

      final reasonOnly = PoolTransaction.fromJson({
        'id': 'tx-4',
        'shareId': 'sh-1',
        'state': 'recovery_required',
        'branch': 'main',
        'reason': '无法读取共享文件夹',
      });
      expect(poolRecoveryViewMode(reasonOnly), PoolRecoveryViewMode.blockedReasonOnly);

      final normal = PoolTransaction.fromJson({
        'id': 'tx-5',
        'shareId': 'sh-1',
        'state': 'recovery_required',
        'branch': 'main',
        'seen': 'seen-5',
      });
      expect(poolRecoveryViewMode(normal), PoolRecoveryViewMode.normalConflict);

      final conflictOrAbandon = PoolTransaction.fromJson({
        'id': 'tx-6',
        'shareId': 'sh-1',
        'state': 'recovery_required',
        'branch': null,
        'source': {'branch': 'feature-x', 'versioned': true, 'syncState': 'active'},
        'seen': 'seen-6',
        'abandonSeen': 'ab-6',
      });
      expect(poolRecoveryViewMode(conflictOrAbandon), PoolRecoveryViewMode.conflictOrAbandon);

      final api = _FakePoolApi((method, path, body) {
        if (path.endsWith('/resolve')) {
          return {'id': 'tx-2', 'state': 'resolved', 'resolution': 'retry'};
        }
        if (path.endsWith('/abandon')) {
          return {'id': 'tx-1', 'state': 'abandoned', 'message': '已放弃这次写回，提交仍保留在共享历史中', 'leftovers': []};
        }
        return <String, dynamic>{};
      });
      final pool = PoolApi(api);
      await pool.resolveTransaction('sh-1', 'tx-2', action: 'retry');
      expect(api.calls.last.$2, '/pool/shares/sh-1/transactions/tx-2/resolve');
      expect(api.calls.last.$3, {'action': 'retry'});
      expect((api.calls.last.$3 as Map).containsKey('seen'), isFalse);

      final abandoned = await pool.abandonTransaction('sh-1', 'tx-1', seen: 'ab-seen-1');
      expect(api.calls.last.$2, '/pool/shares/sh-1/transactions/tx-1/abandon');
      expect(api.calls.last.$3, {'seen': 'ab-seen-1'});
      expect(abandoned.state, 'abandoned');
      expect(abandoned.leftovers, isEmpty);
    });

    test('舊副本封存確認：409 解析、ArchiveConfirm 序列化、冪等鍵輪換與封存報告提示', () async {
      final prompt = PoolArchivePrompt.fromApiError(
        const ApiError('需要确认封存旧副本', 409, {
          'code': 'archive_confirmation_required',
          'epoch': 3,
          'archivePath': '/data/pool/replicas/rep-1.old-1700000001',
          'sessions': 0,
          'dirty': 2,
          'unpushed': [
            {'branch': 'feature-a', 'commits': 3},
          ],
          'unreadable': false,
        }),
      );
      expect(prompt, isNotNull);
      expect(prompt!.epoch, 3);
      expect(prompt.dirty, 2);
      expect(prompt.unpushed.single.branch, 'feature-a');
      expect(prompt.unpushed.single.commits, 3);
      expect(prompt.hasActiveSessions, isFalse);

      final confirm1 = prompt.toConfirm();
      expect(confirm1.toJson(), {
        'epoch': 3,
        'sessions': 0,
        'dirty': 2,
        'unpushed': [
          {'branch': 'feature-a', 'commits': 3},
        ],
      });

      var seq = 0;
      String nextId() => 'ak-${++seq}';
      final tracker = PoolExecuteKeyTracker();
      expect(tracker.resolve(null, nextId), 'ak-1');
      // 確認封存換新鍵；同一次確認重試沿用；數字變了再換新鍵。
      expect(tracker.resolve(null, nextId, archiveConfirm: confirm1), 'ak-2');
      expect(tracker.resolve(null, nextId, archiveConfirm: confirm1), 'ak-2');
      const confirm2 = PoolArchiveConfirm(
        epoch: 3,
        sessions: 0,
        dirty: 4,
        unpushed: [PoolUnpushedBranch(branch: 'feature-a', commits: 3)],
      );
      expect(tracker.resolve(null, nextId, archiveConfirm: confirm2), 'ak-3');

      final report = PoolArchiveReport.tryParse({
        'archivePath': '/data/pool/replicas/rep-1.old-1700000001',
        'archivedBranch': 'feature-a',
        'archivedTotal': 3,
      });
      expect(report?.noticeText(), '旧副本已保留在 /data/pool/replicas/rep-1.old-1700000001（分支 feature-a，共 3 个未推送提交）');

      final api = _FakePoolApi((method, path, body) {
        if (path.endsWith('/clone')) {
          return {
            'id': 'rep-1',
            'serverId': 'srv-a',
            'folderId': 'f-1',
            'name': 'demo',
            'path': '/data/pool/replicas/rep-1',
            'state': 'ready',
            'epoch': 3,
            'clonedAt': 2000,
            'archivePath': '/data/pool/replicas/rep-1.old-1700000001',
            'archivedBranch': 'feature-a',
            'archivedTotal': 3,
          };
        }
        return <String, dynamic>{};
      });
      final cloned = await PoolApi(api).cloneReplica('rep-1', archiveConfirm: confirm1);
      expect((api.calls.last.$3 as Map)['archiveConfirm'], confirm1.toJson());
      expect(cloned.archived?.archivePath, '/data/pool/replicas/rep-1.old-1700000001');
    });

    test('側欄共享狀態優先序：冲突 > 需重取／缺目录／已撤销 > 已暂停 > 无共同历史／分支不同 > 未写回／未推送／待确认', () {
      PoolReplica makeReplica({
        String state = 'ready',
        bool? sourcePaused,
        String? sourceState,
        String? branch = 'main',
        String? sourceBranch = 'main',
        bool? branchFromSource = true,
        bool hasUpdate = false,
        Map<String, Object?>? local = const {
          'dirty': 0,
          'ahead': 0,
          'behind': 0,
          'canFastForward': false,
          'unrelated': false,
        },
        Map<String, Object?>? latestPush,
      }) => PoolReplica.fromJson({
        'id': 'r-1',
        'serverId': 'srv-a',
        'folderId': 's-1',
        'name': 'demo',
        'path': '/rep/demo',
        'state': state,
        'serverName': 'dev-linux',
        'clonedAt': 1000,
        'branch': branch,
        'sourceBranch': sourceBranch,
        'branchFromSource': branchFromSource,
        'sourcePaused': sourcePaused,
        'sourceState': sourceState,
        'hasUpdate': hasUpdate,
        'sourceChanged': false,
        'local': local,
        'latestPush': latestPush,
      });

      final activeShare = PoolShare.fromJson({
        'id': 's-1',
        'name': 'demo',
        'path': '/srv/demo',
        'state': 'active',
        'branch': 'main',
      });
      final blockedShare = PoolShare.fromJson({
        'id': 's-1',
        'name': 'demo',
        'path': '/srv/demo',
        'state': 'blocked',
        'blockedTx': 'tx-1',
      });
      final missingShare = PoolShare.fromJson({'id': 's-1', 'name': 'demo', 'path': '/srv/demo', 'state': 'missing'});
      final noGitShare = PoolShare.fromJson({
        'id': 's-1',
        'name': 'demo',
        'path': '/srv/demo',
        'state': 'active',
        'syncState': 'paused_no_git',
      });

      expect(poolShareSidebarBadge(activeShare), isNull);
      expect(poolShareSidebarBadge(blockedShare)?.label, '冲突');
      expect(poolShareSidebarBadge(blockedShare)?.priority, 1);
      expect(poolShareSidebarBadge(missingShare)?.label, '缺目录');
      expect(poolShareSidebarBadge(missingShare)?.priority, 2);
      expect(poolShareSidebarBadge(noGitShare)?.label, '已暂停');
      expect(poolShareSidebarBadge(noGitShare)?.semantics, '未找到原 Git 仓库，已暂停同步');
      expect(poolShareSidebarBadge(noGitShare)?.priority, 3);

      // 同時有衝突、重建、暫停、分支不同與未推送時，衝突永遠排第 1。
      final busyReplica = makeReplica(
        state: 'rebuilt',
        sourcePaused: true,
        sourceState: 'paused_no_git',
        branch: 'feature-a',
        sourceBranch: 'main',
        local: const {'dirty': 2, 'ahead': 1, 'behind': 0, 'canFastForward': false, 'unrelated': true},
      );
      expect(poolReplicaSidebarBadge(busyReplica, localOwner: true, localShare: blockedShare)?.label, '冲突');
      expect(poolReplicaSidebarBadge(busyReplica)?.label, '需重取');
      expect(
        poolReplicaSidebarBadge(
          makeReplica(
            sourcePaused: true,
            sourceState: 'paused_no_git',
            branch: 'feature-a',
            sourceBranch: 'main',
            local: const {'dirty': 1, 'ahead': 0, 'behind': 0, 'canFastForward': false, 'unrelated': false},
          ),
        )?.label,
        '已暂停',
      );
      expect(
        poolReplicaSidebarBadge(
          makeReplica(
            branch: 'main',
            sourceBranch: 'trunk',
            local: const {'dirty': 2, 'ahead': 0, 'behind': 0, 'canFastForward': false, 'unrelated': true},
          ),
        )?.label,
        '无共同历史',
      );
      expect(
        poolReplicaSidebarBadge(
          makeReplica(
            branch: 'main',
            sourceBranch: 'trunk',
            local: const {'dirty': 2, 'ahead': 0, 'behind': 0, 'canFastForward': false, 'unrelated': false},
          ),
        )?.label,
        '分支不同',
      );
      expect(
        poolReplicaSidebarBadge(
          makeReplica(local: const {'dirty': 1, 'ahead': 0, 'behind': 0, 'canFastForward': false, 'unrelated': false}),
          localOwner: true,
        )?.label,
        '未写回',
      );
      expect(
        poolReplicaSidebarBadge(
          makeReplica(local: const {'dirty': 0, 'ahead': 2, 'behind': 0, 'canFastForward': false, 'unrelated': false}),
          localOwner: false,
        )?.label,
        '未推送',
      );
      expect(
        poolReplicaSidebarBadge(
          makeReplica(latestPush: const {'stream': 'st-1', 'replicaId': 'r-1', 'state': 'unknown'}),
        )?.label,
        '待确认',
      );
      // 單純正常同步或只有 hasUpdate 不加第二記號。
      expect(poolReplicaSidebarBadge(makeReplica(hasUpdate: true)), isNull);
      expect(
        poolPickHighestBadge([null, poolShareSidebarBadge(noGitShare), poolShareSidebarBadge(blockedShare)])?.label,
        '冲突',
      );
    });

    test('PoolShareIndex、PoolReplicaIndex、poolReplicaSessions、poolLocalProjectSession 與 PoolLocalGitSummary', () {
      final share = PoolShare.fromJson({'id': 'sh-1', 'name': 'repo', 'path': '/srv/repo/', 'state': 'active'});
      final shareIdx = PoolShareIndex.fromShares([share]);
      expect(shareIdx.byShareId('sh-1')?.id, 'sh-1');
      expect(shareIdx.matchPath('/srv/repo')?.id, 'sh-1');
      expect(shareIdx.matchPath('/srv/other'), isNull);

      final rep = PoolReplica.fromJson({
        'id': 'rep-1',
        'serverId': 'srv-a',
        'folderId': 'sh-1',
        'name': 'repo',
        'path': '/data/pool/replicas/rep-1/',
        'state': 'ready',
        'serverName': 'dev-linux',
      });
      final repIdx = PoolReplicaIndex.fromReplicas([rep]);
      expect(repIdx.matchPath('/data/pool/replicas/rep-1')?.id, 'rep-1');
      expect(repIdx.matchPath('/data/pool/replicas/rep-1/sub')?.id, 'rep-1');

      final sRunning = Session.fromJson({
        'id': 's-run',
        'projectId': 'p-rep',
        'agent': 'claude',
        'status': 'running',
        'title': '运行中',
        'createdAt': 100,
        'poolReplicaId': 'rep-1',
      });
      final sEndedNew = Session.fromJson({
        'id': 's-end-new',
        'projectId': 'p-rep',
        'agent': 'claude',
        'status': 'exited',
        'title': '已结束新',
        'createdAt': 300,
      });
      final sHidden = Session.fromJson({
        'id': 's-hid',
        'projectId': 'p-rep',
        'agent': 'claude',
        'status': 'running',
        'title': '隐藏',
        'createdAt': 400,
        'hiddenAt': 500,
        'poolReplicaId': 'rep-1',
      });
      final sLocal = Session.fromJson({
        'id': 's-local',
        'projectId': 'p-a',
        'agent': 'claude',
        'status': 'running',
        'title': '本机会话',
        'createdAt': 200,
      });
      final sRemote = Session.fromJson({
        'id': 's-rem',
        'projectId': 'p-rep',
        'server': 'srv-b',
        'ownerProjectId': 'p-a',
        'agent': 'claude',
        'status': 'running',
        'title': '远端会话',
        'createdAt': 500,
      });

      expect(repIdx.matchSession(sRunning, null)?.id, 'rep-1');
      final list = poolReplicaSessions(rep, [
        sEndedNew,
        sHidden,
        sRunning,
      ], (s) => s.projectId == 'p-rep' ? '/data/pool/replicas/rep-1' : null);
      expect(list.map((s) => s.id).toList(), ['s-run', 's-end-new']);
      expect(poolLocalProjectSession('p-a', [sRemote, sLocal])?.id, 's-local');

      // 恢復接續合併：四筆依序接續只剩最新一筆，不同對話、執行中舊筆、隱藏最新筆與無 agentSessionId 終端皆符合 visibleSessions 規則。
      Session mkSession(
        String id, {
        required int createdAt,
        String status = 'exited',
        String agent = 'claude',
        String projectId = 'p-rep',
        String? replicaId = 'rep-1',
        String? replaces,
        String? agentSessionId,
        int? hiddenAt,
      }) => Session.fromJson({
        'id': id,
        'projectId': projectId,
        'agent': agent,
        'status': status,
        'title': id,
        'createdAt': createdAt,
        'poolReplicaId': ?replicaId,
        'replaces': ?replaces,
        'agentSessionId': ?agentSessionId,
        'hiddenAt': ?hiddenAt,
      });

      final chain = [
        mkSession('c1', createdAt: 10, agentSessionId: 'cli-1'),
        mkSession('c2', createdAt: 20, replaces: 'c1', agentSessionId: 'cli-1'),
        mkSession('c3', createdAt: 30, replaces: 'c2', agentSessionId: 'cli-1'),
        mkSession('c4', createdAt: 40, replaces: 'c3', agentSessionId: 'cli-1'),
      ];
      expect(poolReplicaSessions(rep, chain, (_) => null).map((s) => s.id).toList(), ['c4']);
      expect(poolReplicaSession(rep, chain, (_) => null)?.id, 'c4');
      expect(poolLocalProjectSession('p-rep', chain)?.id, 'c4');

      // 兩個不同的對話仍是兩筆。
      final twoConvs = [...chain, mkSession('d1', createdAt: 25, agentSessionId: 'cli-2')];
      expect(poolReplicaSessions(rep, twoConvs, (_) => null).map((s) => s.id).toList(), ['c4', 'd1']);

      // 同一對話較舊的那筆仍在執行時兩筆都留，且執行中的排在前。
      final olderRunning = [
        mkSession('r1', createdAt: 10, status: 'running', agentSessionId: 'cli-run'),
        mkSession('r2', createdAt: 20, status: 'exited', replaces: 'r1', agentSessionId: 'cli-run'),
      ];
      expect(poolReplicaSessions(rep, olderRunning, (_) => null).map((s) => s.id).toList(), ['r1', 'r2']);

      // 最新一筆已隱藏時，舊的不冒出來（且先在全部會話上合併，即使最新一筆不在該副本內也不會讓舊筆冒出）。
      final hiddenLatest = [
        mkSession('h1', createdAt: 10, agentSessionId: 'cli-hid'),
        mkSession('h2', createdAt: 20, replaces: 'h1', agentSessionId: 'cli-hid', hiddenAt: 25),
      ];
      expect(poolReplicaSessions(rep, hiddenLatest, (_) => null), isEmpty);
      expect(poolReplicaSession(rep, hiddenLatest, (_) => null), isNull);
      expect(poolLocalProjectSession('p-rep', hiddenLatest), isNull);

      final hiddenElsewhere = [
        mkSession('e1', createdAt: 10, agentSessionId: 'cli-else'),
        mkSession('e2', createdAt: 20, replicaId: null, replaces: 'e1', agentSessionId: 'cli-else', hiddenAt: 25),
      ];
      expect(poolReplicaSessions(rep, hiddenElsewhere, (_) => null), isEmpty);

      // 沒有 agentSessionId 的終端會話不互相合併。
      final terminals = [
        mkSession('t1', createdAt: 10, agent: 'terminal'),
        mkSession('t2', createdAt: 20, agent: 'terminal'),
      ];
      expect(poolReplicaSessions(rep, terminals, (_) => null).map((s) => s.id).toList(), ['t2', 't1']);

      expect(PoolLocalGitSummary.tryParse(null), isNull);
      expect(poolLocalGitDirtyText(PoolLocalGitSummary.tryParse(const {'repo': false})), isNull);
      expect(
        poolLocalGitDirtyText(
          PoolLocalGitSummary.tryParse(const {'repo': true, 'branch': 'main', 'files': <Object>[]}),
        ),
        '无未提交的改动',
      );
      final dirty = PoolLocalGitSummary.tryParse(const {
        'repo': true,
        'branch': 'main',
        'files': [
          {'path': 'a.dart'},
          {'path': 'b.dart'},
        ],
        'truncated': true,
        'operation': {
          'kind': 'rebase',
          'subject': 'main',
          'step': [1, 3],
        },
      });
      expect(dirty?.branch, 'main');
      expect(dirty?.operation?.kind, 'rebase');
      expect(dirty?.operation?.subject, 'main');
      expect(dirty?.operation?.step, (1, 3));
      expect(poolLocalGitDirtyText(dirty), '2+ 个未提交的改动');

      // 舊格式／字串形式的 operation 不應拋錯，按物件解析時回傳 null；merge 物件正常解析。
      final merging = PoolLocalGitSummary.tryParse(const {
        'repo': true,
        'branch': 'feature',
        'files': <Object>[],
        'operation': {'kind': 'merge', 'subject': 'main'},
      });
      expect(merging?.operation?.kind, 'merge');
      final stringOp = PoolLocalGitSummary.tryParse(const {
        'repo': true,
        'branch': 'main',
        'files': <Object>[],
        'operation': 'rebase',
      });
      expect(stringOp?.operation, isNull);

      // PoolReplicaIndex.mergeSingle：只更新單一副本並保留其餘，刪除與舊後端回傳多筆皆正確。
      final rep2 = PoolReplica.fromJson(const {
        'id': 'rep-2',
        'serverId': 'srv-a',
        'folderId': 'sh-2',
        'name': 'other',
        'path': '/data/pool/replicas/rep-2',
        'state': 'ready',
        'serverName': 'dev-linux',
        'clonedAt': 1000,
      });
      final idxBoth = PoolReplicaIndex.fromReplicas([rep, rep2]);
      final repUpdated = PoolReplica.fromJson(const {
        'id': 'rep-1',
        'serverId': 'srv-a',
        'folderId': 'sh-1',
        'name': 'tap-code',
        'path': '/data/pool/replicas/rep-1',
        'state': 'ready',
        'serverName': 'dev-linux',
        'clonedAt': 1000,
        'local': {'dirty': 2, 'ahead': 0, 'behind': 0, 'canFastForward': false, 'unrelated': false},
      });
      final merged = idxBoth.mergeSingle('rep-1', [repUpdated]);
      expect(merged.byId['rep-1']?.local?.dirty, 2);
      expect(merged.byId['rep-2']?.name, 'other');
      final removed = merged.mergeSingle('rep-1', const []);
      expect(removed.byId['rep-1'], isNull);
      expect(removed.byId['rep-2']?.name, 'other');
    });

    test('本機切換分支門檻、衝突解析、被忽略檔案摘要與 API 逾時', () async {
      final share = PoolShare.fromJson(const {
        'id': 'sh-1',
        'name': 'tap-code',
        'path': '/work/tap-code',
        'state': 'active',
        'branch': 'main',
        'versioned': true,
        'peers': ['peer-b'],
      });
      final unversionedShare = PoolShare.fromJson(const {
        'id': 'sh-2',
        'name': 'notes',
        'path': '/work/notes',
        'state': 'active',
        'branch': 'main',
        'versioned': false,
        'peers': ['peer-b'],
      });
      final replica = PoolReplica.fromJson(const {
        'id': 'rep-1',
        'serverId': 'srv-a',
        'folderId': 'sh-1',
        'name': 'tap-code',
        'path': '/b/rep-1',
        'state': 'ready',
        'serverName': 'dev-linux',
        'clonedAt': 1000,
        'branch': 'main',
        'sourceBranch': 'main',
        'sourceVersioned': true,
      });

      // 能力門檻：只有 localOwner + kernelPoolSourceCheckout + 直連可寫 + Git 資料夾才顯示。
      expect(
        poolCanShowSourceCheckout(
          localOwner: true,
          capabilityEnabled: true,
          localDirectWritable: true,
          localShare: share,
          replica: replica,
        ),
        isTrue,
      );
      expect(
        poolCanShowSourceCheckout(
          localOwner: true,
          capabilityEnabled: false,
          localDirectWritable: true,
          localShare: share,
          replica: replica,
        ),
        isFalse,
      );
      expect(
        poolCanShowSourceCheckout(
          localOwner: true,
          capabilityEnabled: true,
          localDirectWritable: false,
          localShare: share,
          replica: replica,
        ),
        isFalse,
      );
      expect(
        poolCanShowSourceCheckout(
          localOwner: false,
          capabilityEnabled: true,
          localDirectWritable: true,
          localShare: share,
          replica: replica,
        ),
        isFalse,
      );
      expect(
        poolCanShowSourceCheckout(
          localOwner: true,
          capabilityEnabled: true,
          localDirectWritable: true,
          localShare: unversionedShare,
          replica: replica,
        ),
        isFalse,
      );
      expect(
        poolCanShowSourceCheckout(
          localOwner: true,
          capabilityEnabled: true,
          localDirectWritable: true,
          localShare: share,
          localGit: const PoolLocalGitSummary(isRepo: false, dirtyCount: 0),
          replica: replica,
        ),
        isFalse,
      );

      // 執行中的本機非 worktree 會話清單（排除已結束、隱藏、遠端、獨立 worktree）。
      final titles = poolRunningLocalProjectSessionTitles('p-a', [
        Session.fromJson({
          'id': 's1',
          'projectId': 'p-a',
          'agent': 'claude',
          'status': 'running',
          'title': '主会话',
          'createdAt': 1,
        }),
        Session.fromJson({
          'id': 's2',
          'projectId': 'p-a',
          'agent': 'claude',
          'status': 'exited',
          'title': '已结束',
          'createdAt': 2,
        }),
        Session.fromJson({
          'id': 's3',
          'projectId': 'p-a',
          'server': 'srv-b',
          'agent': 'claude',
          'status': 'running',
          'title': '远端',
          'createdAt': 3,
        }),
        Session.fromJson({
          'id': 's4',
          'projectId': 'p-a',
          'agent': 'claude',
          'status': 'running',
          'title': '工作树会话',
          'worktree': {'name': 'wt1', 'path': '/work/wt1', 'branch': 'feat', 'base': 'main', 'baseCommit': 'abc'},
          'createdAt': 4,
        }),
      ]);
      expect(titles, ['主会话']);

      // 409 衝突結構化解析。
      final sessConflict = PoolSourceCheckoutConflict.tryParse(
        const ApiError('本机有 1 个会话正在此文件夹运行', 409, {
          'code': 'sessions_running',
          'error': '本机有 1 个会话正在此文件夹运行',
          'count': 1,
          'sessions': [
            {'id': 's1', 'title': '本地重构'},
          ],
        }),
      );
      expect(sessConflict?.code, 'sessions_running');
      expect(sessConflict?.sessions.single.title, '本地重构');

      final blockedWaiting = PoolSourceCheckoutConflict.tryParse(
        const ApiError('写回已暂停，正在等待本机切换回 main', 409, {'code': 'blocked', 'waiting': 'main'}),
      );
      expect(blockedWaiting?.waiting, 'main');

      final ignored = PoolSourceCheckoutConflict.tryParse(
        const ApiError('切换会覆盖本机被忽略的文件', 409, {
          'code': 'ignored_conflict',
          'count': 8,
          'files': ['a.log', 'b.log', 'c.log', 'd.log', 'e.log', 'f.log'],
        }),
      );
      final sum = poolSourceCheckoutIgnoredSummary(ignored!.files, ignored.count);
      expect(sum.shown, ['a.log', 'b.log', 'c.log', 'd.log', 'e.log']);
      expect(sum.remaining, 3);
      expect(sum.total, 8);
      expect(PoolSourceCheckoutConflict.tryParse(const ApiError('not conflict', 500, {'code': 'internal'})), isNull);

      // PoolApi 驗證逾時與請求內容（checkout 使用 poolLongTimeout，與「同步到远程」相同）。
      Duration? seenWait;
      Object? seenBody;
      String? seenPath;
      final fakeApi = _CheckoutFakeApi(
        onGet: (path) {
          seenPath = path;
          return {
            'current': 'main',
            'head': 'abc1234',
            'local': [
              {'name': 'main', 'current': true, 'subject': 'init'},
              {'name': 'feature', 'current': false, 'worktree': '/tmp/wt'},
            ],
          };
        },
        onPost: (path, body, wait) {
          seenPath = path;
          seenBody = body;
          seenWait = wait;
          return {'branch': 'feature', 'changed': true, 'message': '本机已切换到 feature 分支'};
        },
      );
      final branches = await PoolApi(fakeApi).listShareBranches('sh-1');
      expect(seenPath, '/pool/shares/sh-1/git/branches');
      expect(branches.current, 'main');
      expect(branches.local[1].inOtherWorktree, isTrue);

      final res = await PoolApi(fakeApi).checkoutShareBranch('sh-1', branch: 'feature', confirm: true);
      expect(seenPath, '/pool/shares/sh-1/git/checkout');
      expect(seenBody, {'branch': 'feature', 'confirm': true});
      expect(seenWait, poolLongTimeout);
      expect(res.changed, isTrue);
      expect(res.branch, 'feature');
    });
  });
}

class _CheckoutFakeApi extends Api {
  _CheckoutFakeApi({required this.onGet, required this.onPost}) : super('http://fake', 't');

  final Map<String, dynamic> Function(String path) onGet;
  final Map<String, dynamic> Function(String path, Object? body, Duration wait) onPost;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async => onGet(path) as T;

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async => onPost(path, body, wait) as T;
}
