// 桌面隨附網頁端租約（HostedWebLeaseManager）：本機校驗握手、只對本機執行內核送路徑、每台執行內核一條、
// 永久與暫時錯誤的重試方式與狀態。
import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException, WebSocketException;

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/platform/platform.dart' show debugBundledWebDirectory;
import 'package:tap_code/platform/socket.dart' show TapSocket;
import 'package:tap_code/state/hosted_web_lease.dart';
import 'package:tap_code/state/notice_feeds.dart' show debugClientBuild, debugClientVersion;
import 'package:tap_code/state/servers.dart';

const _bundle = '/Applications/Tap Code.app/Contents/Resources/web-bundle';
const _keyFile = '/Users/me/.local/share/tap-code/data/hosted-web-lease.key';
const _localSecret = 'local-secret-0123456789abcdef';

class _FakeLeaseSocket implements TapSocket {
  _FakeLeaseSocket(this.onClient);

  final void Function(_FakeLeaseSocket socket, Map<String, dynamic> message) onClient;
  final _incoming = StreamController<Object>();
  final sent = <Map<String, dynamic>>[];
  var closed = false;

  @override
  Stream<Object> get messages => _incoming.stream;

  @override
  void add(Object data) {
    if (closed) throw StateError('socket already closed');
    final message = (jsonDecode(data as String) as Map).cast<String, dynamic>();
    sent.add(message);
    scheduleMicrotask(() => onClient(this, message));
  }

  void reply(Map<String, Object?> message) {
    if (!_incoming.isClosed) _incoming.add(jsonEncode(message));
  }

  Future<void> dropFromServer() async {
    if (!_incoming.isClosed) await _incoming.close();
  }

  @override
  Future<void> close() async {
    closed = true;
    if (!_incoming.isClosed) await _incoming.close();
  }
}

/// 模擬的執行內核：照協定第 2 版回挑戰、核對用戶端證明、回掛載結果。
class _FakeCore {
  _FakeCore({this.secret = _localSecret, this.keyFile = _keyFile, this.backendId = 'local-1'});

  String secret;
  String keyFile;
  String backendId;

  /// 協定第 1 版：不認得 hello。
  var legacy = false;

  /// 收到通過校驗的 mount 時回什麼（預設：正在提供）。
  Map<String, Object?> Function(Map<String, dynamic> mount) onMount = (_) => {'type': 'mounted', 'active': true};

  final connections = <({String url, Map<String, String>? headers, _FakeLeaseSocket socket})>[];
  final _nonces = <_FakeLeaseSocket, ({String client, String server})>{};
  var proofFailures = 0;

  _FakeLeaseSocket get last => connections.last.socket;

  Future<TapSocket> connect(String url, Duration timeout, {Map<String, String>? headers}) async {
    final socket = _FakeLeaseSocket(_handle);
    connections.add((url: url, headers: headers, socket: socket));
    return socket;
  }

  void _handle(_FakeLeaseSocket socket, Map<String, dynamic> message) {
    switch (message['type']) {
      case 'hello':
        if (legacy) {
          socket.reply({'type': 'error', 'message': '请求格式有误'});
          unawaited(socket.dropFromServer());
          return;
        }
        final client = message['nonce'] as String;
        const server = 'abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789';
        _nonces[socket] = (client: client, server: server);
        socket.reply({
          'type': 'challenge',
          'protocol': 2,
          'nonce': server,
          'keyFile': keyFile,
          'proof': hostedWebLeaseProof(secret, 'server', client, server),
          'backendId': backendId,
        });
      case 'mount':
        final nonces = _nonces[socket]!;
        if (message['proof'] != hostedWebLeaseProof(secret, 'client', nonces.client, nonces.server)) {
          proofFailures++;
          socket.reply({'type': 'error', 'code': 'local_proof_failed', 'message': '本机校验未通过'});
          unawaited(socket.dropFromServer());
          return;
        }
        final reply = onMount(message);
        socket.reply(reply);
        if (reply['type'] == 'error') unawaited(socket.dropFromServer());
      case 'ping':
        socket.reply({'type': 'pong'});
    }
  }
}

Future<String?> _localKey(String path) async => path == _keyFile ? _localSecret : null;

HostedWebLeaseManager _manager(
  _FakeCore core, {
  List<Duration> delays = const [Duration(milliseconds: 20)],
  Duration permanent = const Duration(hours: 1),
  HostedWebKeyReader keyReader = _localKey,
}) => HostedWebLeaseManager(
  connector: core.connect,
  keyReader: keyReader,
  pingInterval: const Duration(milliseconds: 35),
  connectTimeout: const Duration(seconds: 2),
  reconnectDelays: delays,
  permanentRetryDelay: permanent,
);

Future<Servers> _servers(List<Server> list) async {
  final servers = Servers(MemoryStore(list));
  await servers.load();
  return servers;
}

Future<void> _settle([int ms = 30]) => Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  setUp(() {
    debugBundledWebDirectory = _bundle;
    debugClientVersion = '0.2';
    debugClientBuild = '455';
  });

  tearDown(() async {
    debugBundledWebDirectory = null;
    debugClientVersion = null;
    debugClientBuild = null;
    await HostedWebLeaseManager.debugReset();
  });

  test('每台本机执行内核只开一条租约，先完成本机校验才发送网页包位置，断线自动重连', () async {
    final core = _FakeCore();
    final manager = _manager(core);
    final servers = await _servers(const [
      Server(id: 'local-1', name: '本机', address: 'http://127.0.0.1:3001', token: 'loopback-secret'),
      // 同一台执行内核用 localhost 另记一笔：不再另开一条。
      Server(id: 'local-1', name: '本机', address: 'http://localhost:3001', token: 'loopback-secret'),
      Server(id: 'remote-1', name: '远端', address: 'https://prod.example.com', token: 'remote-secret'),
    ]);

    manager.watch(servers);
    await _settle();

    expect(manager.activeWorkerCount, 1);
    expect(core.connections, hasLength(1));
    expect(core.connections.single.url, 'ws://127.0.0.1:3001/api/v1/system/hosted-web/lease');
    expect(core.connections.single.headers, {'Authorization': 'Bearer loopback-secret'});
    final sent = core.last.sent;
    // 第一则只有 hello 与随机数，不含任何本机路径。
    expect(sent.first.keys.toSet(), {'type', 'protocol', 'nonce'});
    expect(sent.first['type'], 'hello');
    expect(sent.first['protocol'], hostedWebLeaseProtocol);
    final mount = sent[1];
    expect(mount['type'], 'mount');
    expect(mount['bundleDir'], _bundle);
    expect(mount['clientVersion'], '0.2');
    expect(mount['clientBuild'], '455');
    expect(mount['clientApiLevel'], 1);
    expect(mount['minCoreLevel'], 1);
    expect(core.proofFailures, 0);
    expect(manager.status.value?.phase, HostedWebLeasePhase.serving);
    expect(manager.status.value?.summary, '已提供，关闭客户端后停止');

    // 定时心跳。
    await _settle(60);
    expect(core.last.sent.where((m) => m['type'] == 'ping'), isNotEmpty);

    // 执行内核重启断开连接：自动重连并重新完成校验与挂载。
    await core.last.dropFromServer();
    await _settle(80);
    expect(core.connections, hasLength(2));
    expect(core.last.sent.map((m) => m['type']).take(2), ['hello', 'mount']);
    expect(manager.status.value?.phase, HostedWebLeasePhase.serving);

    // 客户端退出：立即关闭租约。
    await manager.dispose();
    expect(core.last.closed, isTrue);
    expect(manager.activeWorkerCount, 0);
    expect(manager.status.value, isNull);
    servers.dispose();
  });

  test('经转发连到别台机器的执行内核拿不出本机证明：不发送网页包位置，也不反复重连', () async {
    // 远端执行内核的校验文件内容与本机不同（同一路径的另一台 Mac）。
    final core = _FakeCore(secret: 'remote-secret');
    final manager = _manager(core);
    final servers = await _servers(const [
      Server(id: 'local-1', name: '转发', address: 'http://127.0.0.1:3001', token: 'forwarded'),
    ]);
    manager.watch(servers);
    await _settle(120);

    expect(core.connections, hasLength(1), reason: '永久错误不再快速重试');
    expect(core.last.sent.map((m) => m['type']), ['hello']);
    expect(core.last.sent.any((m) => m.containsKey('bundleDir')), isFalse);
    expect(
      manager.status.value,
      const HostedWebLeaseStatus(HostedWebLeasePhase.stopped, code: 'not_local', message: '所连接的执行内核不在本机'),
    );
    expect(manager.status.value?.summary, '未提供：所连接的执行内核不在本机');

    // 校验文件名不对（试图让客户端读别的文件）：同样不读、不送。
    final reads = <String>[];
    final other = _FakeCore(keyFile: '/etc/passwd');
    final second = _manager(
      other,
      keyReader: (path) async {
        reads.add(path);
        return _localSecret;
      },
    );
    second.watch(servers);
    await _settle();
    expect(reads, isEmpty);
    expect(other.last.sent.map((m) => m['type']), ['hello']);
    expect(second.status.value?.code, 'not_local');

    // 校验文件在网络路径上：不读（读取会连到对方指定的主机）；Windows 磁盘路径的两种写法照常读取。
    for (final remote in [
      r'\\evil\share\hosted-web-lease.key',
      r'\\?\UNC\evil\share\hosted-web-lease.key',
      '//evil/share/hosted-web-lease.key',
      'hosted-web-lease.key',
    ]) {
      final core = _FakeCore(keyFile: remote);
      final manager = _manager(
        core,
        keyReader: (path) async {
          reads.add(path);
          return _localSecret;
        },
      );
      manager.watch(servers);
      await _settle();
      expect(reads, isEmpty, reason: remote);
      expect(core.last.sent.map((m) => m['type']), ['hello'], reason: remote);
      expect(manager.status.value?.code, 'not_local', reason: remote);
      await manager.dispose();
    }
    for (final local in [
      r'C:\Users\me\tap-code\hosted-web-lease.key',
      r'\\?\C:\Users\me\tap-code\hosted-web-lease.key',
    ]) {
      final core = _FakeCore(keyFile: local);
      final manager = _manager(core, keyReader: (path) async => path == local ? _localSecret : null);
      manager.watch(servers);
      await _settle();
      expect(core.last.sent.map((m) => m['type']), containsAllInOrder(['hello', 'mount']), reason: local);
      await manager.dispose();
    }

    // 挑战里的 backendId 与保存的记录不同：不挂。
    final mismatch = _FakeCore(backendId: 'someone-else');
    final third = _manager(mismatch);
    third.watch(servers);
    await _settle();
    expect(mismatch.last.sent.map((m) => m['type']), ['hello']);
    expect(third.status.value?.code, 'backend_mismatch');

    await manager.dispose();
    await second.dispose();
    await third.dispose();
    servers.dispose();
  });

  test('旧版执行内核、无权限、网页包不兼容属于永久错误：显示原因并停止快速重试，retryNow 立即再试', () async {
    final servers = await _servers(const [
      Server(id: 'local-1', name: '本机', address: 'http://127.0.0.1:3001', token: 'loopback-secret'),
    ]);

    // 协定第 1 版的执行内核：回没有代码的「请求格式有误」。
    final legacy = _FakeCore()..legacy = true;
    final a = _manager(legacy);
    a.watch(servers);
    await _settle(100);
    expect(legacy.connections, hasLength(1));
    expect(a.status.value?.code, 'unsupported');
    expect(a.status.value?.summary, '未提供：执行内核版本不支持由客户端提供网页端，请更新执行内核');
    expect(legacy.last.sent.any((m) => m.containsKey('bundleDir')), isFalse);

    // 握手被拒（401、404）：分别是凭据无效与不支持。
    for (final (status, code) in [(401, 'unauthorized'), (404, 'unsupported'), (403, 'forbidden')]) {
      var attempts = 0;
      final m = HostedWebLeaseManager(
        connector: (url, timeout, {headers}) async {
          attempts++;
          throw WebSocketException('not upgraded', status);
        },
        keyReader: _localKey,
        reconnectDelays: const [Duration(milliseconds: 10)],
        permanentRetryDelay: const Duration(hours: 1),
      );
      m.watch(servers);
      await _settle(80);
      expect(attempts, 1, reason: '$status');
      expect(m.status.value?.phase, HostedWebLeasePhase.stopped, reason: '$status');
      expect(m.status.value?.code, code, reason: '$status');
      await m.dispose();
    }

    // 网页包与执行内核不兼容：显示执行内核给的原因。
    final incompatible = _FakeCore()
      ..onMount = (_) => {'type': 'error', 'code': 'bundle_incompatible', 'message': '客户端附带的网页端需要更新版本的执行内核，请更新执行内核'};
    final b = _manager(incompatible);
    b.watch(servers);
    await _settle(100);
    expect(incompatible.connections, hasLength(1));
    expect(b.status.value?.summary, '未提供：客户端附带的网页端需要更新版本的执行内核，请更新执行内核');

    // 用户更新执行内核后：retryNow 立即重试并成功。
    incompatible.onMount = (_) => {'type': 'mounted', 'active': true};
    b.retryNow();
    await _settle();
    expect(incompatible.connections, hasLength(2));
    expect(b.status.value?.phase, HostedWebLeasePhase.serving);

    await a.dispose();
    await b.dispose();
    servers.dispose();
  });

  test('暂时性错误按退避重连，只有成功挂载后才从头计算', () async {
    final servers = await _servers(const [
      Server(id: 'local-1', name: '本机', address: 'http://127.0.0.1:3001', token: 'loopback-secret'),
    ]);
    final attempts = <DateTime>[];
    final manager = HostedWebLeaseManager(
      connector: (url, timeout, {headers}) async {
        attempts.add(DateTime.now());
        throw const SocketException('connection refused');
      },
      keyReader: _localKey,
      reconnectDelays: const [Duration(milliseconds: 20), Duration(milliseconds: 80), Duration(milliseconds: 320)],
      permanentRetryDelay: const Duration(hours: 1),
    );
    manager.watch(servers);
    await _settle(220);
    // t≈0、20、100 各一次，下一次要到 420ms：每秒重连的旧行为会有十次以上。
    expect(attempts.length, inInclusiveRange(2, 4));
    expect(manager.status.value?.phase, HostedWebLeasePhase.retrying);
    expect(manager.status.value?.summary, '未提供：无法连接执行内核，正在重试');
    await manager.dispose();

    // 连上后执行内核立刻断开（未挂载）：同样逐次拉长，不会因为连上过就归零。
    final core = _FakeCore()..legacy = false;
    core.onMount = (_) => {'type': 'error', 'code': 'internal', 'message': '挂载网页端失败'};
    final flaky = _manager(
      core,
      delays: const [Duration(milliseconds: 20), Duration(milliseconds: 80), Duration(milliseconds: 320)],
    );
    flaky.watch(servers);
    await _settle(220);
    expect(core.connections.length, inInclusiveRange(2, 4));
    await flaky.dispose();
    servers.dispose();
  });

  test('其他来源优先时为待命状态，执行内核通知接手后改为正在提供', () async {
    final core = _FakeCore()..onMount = (_) => {'type': 'mounted', 'active': false};
    final manager = _manager(core);
    final servers = await _servers(const [
      Server(id: 'local-1', name: '本机', address: 'http://127.0.0.1:3001', token: 'loopback-secret'),
    ]);
    manager.watch(servers);
    await _settle();
    expect(manager.status.value?.phase, HostedWebLeasePhase.standby);
    expect(manager.status.value?.summary, '执行内核已通过其他方式提供网页端');
    core.last.reply({'type': 'state', 'active': true});
    await _settle(10);
    expect(manager.status.value?.phase, HostedWebLeasePhase.serving);
    expect(manager.workerStatuses.keys, ['local-1']);
    await manager.dispose();
    servers.dispose();
  });

  test('没有随附网页端或没有本机执行内核时不启用，状态为空', () async {
    debugBundledWebDirectory = '';
    final core = _FakeCore();
    final manager = _manager(core);
    final servers = await _servers(const [
      Server(id: 'local-1', name: '本机', address: 'http://127.0.0.1:3001', token: 'loopback-secret'),
    ]);
    manager.watch(servers);
    await _settle();
    expect(core.connections, isEmpty);
    expect(manager.status.value, isNull);
    await manager.dispose();
    servers.dispose();
  });
}
