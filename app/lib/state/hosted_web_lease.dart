// macOS 與 Windows 桌面客戶端執行期間向本機執行內核維持的隨附網頁端租約（`/api/v1/system/hosted-web/lease`，
// 協定見 server/src/app_site.rs 的 hosted_web_lease）：
// - 僅於桌面原生端且 `resolveBundledWebDirectory() != null` 時啟用；每台執行內核（以 backendId 判斷）只開一條。
// - 連上後先送 hello，執行內核回挑戰（本機校驗檔的位置與它的證明）。讀得到校驗檔、證明也對，才確定對方是這台機器上、
//   同一個使用者的執行內核，這時才送網頁包的位置；經 SSH 轉發到別台的「回環」位址拿不出證明，收不到本機路徑。
// - 掛上後每 20 秒送 ping。暫時的錯誤（連不上、執行內核重啟、閒置逾時）照退避重連；永久的錯誤（不支援、無權限、
//   網頁包不合格、不在本機）停止自動重試，很久才再試一次。狀態寫進 [HostedWebLeaseManager.status]，「本机执行内核」顯示一行。
// - 客戶端退出或銷毀時立即關閉連線（強制終止時亦由作業系統關閉 TCP 連線，使內核即時卸載網頁介面）。
import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../logic/compat.dart' show effectiveClientApiLevel, effectiveMinCoreLevel;
import '../logic/pair_link.dart' show isLoopbackHost;
import '../platform/platform.dart';
import 'notice_feeds.dart' show ownClientBuild, ownClientVersion;
import 'servers.dart';

typedef HostedWebSocketConnector = Future<TapSocket> Function(
  String url,
  Duration timeout, {
  Map<String, String>? headers,
});

/// 讀本機校驗檔的內容；讀不到時是 null。
typedef HostedWebKeyReader = Future<String?> Function(String path);

/// 租約協定版本（與執行內核的 `LEASE_PROTOCOL` 一致）。
const hostedWebLeaseProtocol = 2;

/// 執行內核本機校驗檔的檔名（與執行內核的 `LEASE_KEY_FILE` 一致）。
const hostedWebLeaseKeyFile = 'hosted-web-lease.key';

/// 租約雙方的證明：`HMAC-SHA256(校驗檔內容, "tap-code-lease-<角色>\n<用戶端亂數>\n<執行內核亂數>")` 的小寫十六進位。
String hostedWebLeaseProof(String secret, String role, String clientNonce, String serverNonce) => Hmac(
  sha256,
  utf8.encode(secret.trim()),
).convert(utf8.encode('tap-code-lease-$role\n$clientNonce\n$serverNonce')).toString();

enum HostedWebLeasePhase {
  /// 正在連線或握手。
  connecting,

  /// 正在提供網頁端。
  serving,

  /// 已登記，但執行內核有其他來源優先（例如自帶的網頁端），暫不提供。
  standby,

  /// 暫時的錯誤，稍後自動重試。
  retrying,

  /// 永久的錯誤，停止自動重試（很久才再試一次）。
  stopped,
}

@immutable
class HostedWebLeaseStatus {
  const HostedWebLeaseStatus(this.phase, {this.code, this.message});

  final HostedWebLeasePhase phase;

  /// 錯誤代碼：執行內核回的 `code`，或用戶端自己判斷的 `unsupported`、`unauthorized`、`forbidden`、`not_local`、
  /// `backend_mismatch`、`network`、`closed`、`timeout`。
  final String? code;

  /// 給使用者看的原因。
  final String? message;

  /// 「本机执行内核」裡「网页端」那一行。
  String get summary => switch (phase) {
    HostedWebLeasePhase.serving => '已提供，关闭客户端后停止',
    HostedWebLeasePhase.standby => '执行内核已通过其他方式提供网页端',
    HostedWebLeasePhase.connecting => '正在连接',
    HostedWebLeasePhase.retrying => '未提供：${message ?? '连接已中断'}，正在重试',
    HostedWebLeasePhase.stopped => '未提供：${message ?? '已停止'}',
  };

  @override
  bool operator ==(Object other) =>
      other is HostedWebLeaseStatus && other.phase == phase && other.code == code && other.message == message;

  @override
  int get hashCode => Object.hash(phase, code, message);

  @override
  String toString() => 'HostedWebLeaseStatus($phase, $code, $message)';
}

/// 不會自己好的錯誤：停止自動重試，等很久或使用者操作後再試。
const _permanentCodes = {
  'unsupported',
  'unauthorized',
  'forbidden',
  'loopback_direct_required',
  'not_local',
  'backend_mismatch',
  'local_proof_required',
  'local_proof_failed',
  'local_proof_unavailable',
  'bundle_invalid',
  'bundle_incompatible',
  'credential_revoked',
  'request_invalid',
};

String _messageFor(String code, String? serverMessage) {
  final fromServer = serverMessage?.trim();
  return switch (code) {
    'unsupported' => '执行内核版本不支持由客户端提供网页端，请更新执行内核',
    'unauthorized' => '访问凭据无效，请重新登录本机执行内核',
    'forbidden' || 'loopback_direct_required' => '仅限本机客户端直接连接',
    'not_local' => '所连接的执行内核不在本机',
    'backend_mismatch' => '所连接的执行内核与已保存的记录不符',
    'network' => '无法连接执行内核',
    'closed' => '连接已中断',
    'timeout' => '执行内核未响应',
    _ when fromServer != null && fromServer.isNotEmpty => fromServer,
    _ => '连接已中断',
  };
}

bool _validNonce(String nonce) => nonce.length >= 32 && nonce.length <= 128 && RegExp(r'^[0-9a-f]+$').hasMatch(nonce);

/// 校驗檔的位置只收本機磁碟上的絕對路徑：POSIX 路徑、Windows 的磁碟機路徑與它的 `\\?\C:\…` 寫法。網路路徑
/// （`\\主機\共用\…`）一律不讀：讀它會連到對方指定的主機，也證明不了執行內核在本機。
bool _isLocalAbsolutePath(String path) =>
    (path.startsWith('/') && !path.startsWith('//')) || RegExp(r'^(\\\\\?\\)?[A-Za-z]:[\\/]').hasMatch(path);

bool _sameText(String a, String b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
  }
  return diff == 0;
}

String _randomHex(int bytes) {
  final random = Random.secure();
  return List.generate(bytes, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
}

class HostedWebLeaseManager {
  HostedWebLeaseManager({
    HostedWebSocketConnector? connector,
    String? Function()? bundleDirResolver,
    HostedWebKeyReader? keyReader,
    this.pingInterval = const Duration(seconds: 20),
    this.connectTimeout = const Duration(seconds: 10),
    this.reconnectDelays = const [
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 5),
      Duration(seconds: 10),
      Duration(seconds: 30),
      Duration(seconds: 60),
    ],
    this.permanentRetryDelay = const Duration(minutes: 10),
  }) : _connector = connector ?? connectSocket,
       _bundleDirResolver = bundleDirResolver ?? resolveBundledWebDirectory,
       _keyReader = keyReader ?? readSmallLocalTextFile;

  static HostedWebLeaseManager _instance = HostedWebLeaseManager();
  static HostedWebLeaseManager get instance => _instance;

  @visibleForTesting
  static Future<void> debugReset([HostedWebLeaseManager? replacement]) async {
    await _instance.dispose();
    _instance = replacement ?? HostedWebLeaseManager();
  }

  final HostedWebSocketConnector _connector;
  final String? Function() _bundleDirResolver;
  final HostedWebKeyReader _keyReader;
  final Duration pingInterval;
  final Duration connectTimeout;

  /// 暫時的錯誤照這個順序退避（用完後一直用最後一個）；成功掛上才從頭算。
  final List<Duration> reconnectDelays;

  /// 永久的錯誤隔多久才再試一次。
  final Duration permanentRetryDelay;

  Servers? _servers;
  var _disposed = false;
  final Map<String, _ServerLeaseWorker> _workers = {};
  final _status = ValueNotifier<HostedWebLeaseStatus?>(null);

  /// 所有租約合起來的狀態（有一條在提供就算在提供）；沒有啟用（沒有隨附網頁端或沒有本機執行內核）時是 null。
  ValueListenable<HostedWebLeaseStatus?> get status => _status;

  /// 測試直接設定合起來的狀態（不經租約連線）。
  @visibleForTesting
  set debugStatus(HostedWebLeaseStatus? value) => _status.value = value;

  /// 目前活躍中的本機伺服器租約數量（供測試與診斷檢視）。
  @visibleForTesting
  int get activeWorkerCount => _workers.length;

  /// 每條租約的狀態（鍵是 backendId）。
  @visibleForTesting
  Map<String, HostedWebLeaseStatus> get workerStatuses => {
    for (final MapEntry(:key, :value) in _workers.entries) key: value.status,
  };

  /// 開始監看本機已保存／已連接伺服器並自動維持網頁端掛載租約。
  void watch(Servers servers) {
    if (_disposed) return;
    if (identical(_servers, servers)) {
      _sync();
      return;
    }
    _servers?.removeListener(_sync);
    _servers = servers..addListener(_sync);
    _sync();
  }

  /// 立即重試停下來或等待重試中的租約（例如剛更新、重啟本機執行內核之後）。
  void retryNow() {
    if (_disposed) return;
    for (final worker in _workers.values) {
      worker.retryNow();
    }
  }

  void _sync() {
    if (_disposed) return;
    final bundleDir = !isWebApp ? _bundleDirResolver() : null;
    final servers = _servers;
    if (bundleDir == null || bundleDir.isEmpty || servers == null) {
      unawaited(_closeAllWorkers());
      return;
    }

    // 每台執行內核（backendId）只開一條：同一台用 127.0.0.1、localhost、[::1] 記了幾筆時，優先採用目前選中的那一筆。
    final desired = <String, ({String wsUrl, String token})>{};
    final activeId = servers.active?.id;
    final ordered = [...servers.list.where((s) => s.id == activeId), ...servers.list.where((s) => s.id != activeId)];

    for (final server in ordered) {
      final token = server.token.trim();
      final rawAddress = server.connectAddress.trim();
      if (token.isEmpty || rawAddress.isEmpty || !isLoopbackHost(rawAddress)) continue;
      final wsUrl = _buildLeaseWsUrl(rawAddress);
      if (wsUrl == null) continue;
      final key = server.id.trim().isNotEmpty ? server.id.trim() : wsUrl;
      desired.putIfAbsent(key, () => (wsUrl: wsUrl, token: token));
    }

    final staleKeys = [
      for (final key in _workers.keys)
        if (!desired.containsKey(key)) key,
    ];
    for (final key in staleKeys) {
      final removed = _workers.remove(key);
      if (removed != null) unawaited(removed.close());
    }

    for (final MapEntry(:key, :value) in desired.entries) {
      final existing = _workers[key];
      if (existing != null &&
          existing.wsUrl == value.wsUrl &&
          existing.token == value.token &&
          existing.bundleDir == bundleDir) {
        continue;
      }
      if (existing != null) {
        unawaited(existing.close());
      }
      final worker = _ServerLeaseWorker(
        wsUrl: value.wsUrl,
        token: value.token,
        backendId: key == value.wsUrl ? '' : key,
        bundleDir: bundleDir,
        connector: _connector,
        keyReader: _keyReader,
        pingInterval: pingInterval,
        connectTimeout: connectTimeout,
        reconnectDelays: reconnectDelays,
        permanentRetryDelay: permanentRetryDelay,
        onStatus: _publish,
      );
      _workers[key] = worker;
      worker.start();
    }
    _publish();
  }

  void _publish() {
    if (_disposed || _workers.isEmpty) {
      _status.value = null;
      return;
    }
    final statuses = [for (final worker in _workers.values) worker.status];
    for (final phase in const [
      HostedWebLeasePhase.serving,
      HostedWebLeasePhase.standby,
      HostedWebLeasePhase.connecting,
      HostedWebLeasePhase.retrying,
      HostedWebLeasePhase.stopped,
    ]) {
      final found = statuses.where((s) => s.phase == phase).firstOrNull;
      if (found != null) {
        _status.value = found;
        return;
      }
    }
  }

  static String? _buildLeaseWsUrl(String rawAddress) {
    final uri = Uri.tryParse(rawAddress);
    if (uri == null || uri.host.isEmpty) return null;
    final wsScheme = switch (uri.scheme.toLowerCase()) {
      'https' || 'wss' => 'wss',
      'http' || 'ws' => 'ws',
      _ => null,
    };
    if (wsScheme == null) return null;
    var basePath = uri.path;
    while (basePath.endsWith('/')) {
      basePath = basePath.substring(0, basePath.length - 1);
    }
    return uri
        .replace(scheme: wsScheme, path: '$basePath/api/v1/system/hosted-web/lease', query: null, fragment: null)
        .toString();
  }

  Future<void> _closeAllWorkers() async {
    if (_workers.isEmpty) {
      _publish();
      return;
    }
    final closing = _workers.values.toList();
    _workers.clear();
    _publish();
    await Future.wait([for (final w in closing) w.close()]);
  }

  /// 停止所有租約連線並解除伺服器清單監聽。
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _servers?.removeListener(_sync);
    _servers = null;
    await _closeAllWorkers();
    _status.value = null;
  }
}

class _ServerLeaseWorker {
  _ServerLeaseWorker({
    required this.wsUrl,
    required this.token,
    required this.backendId,
    required this.bundleDir,
    required this.connector,
    required this.keyReader,
    required this.pingInterval,
    required this.connectTimeout,
    required this.reconnectDelays,
    required this.permanentRetryDelay,
    required this.onStatus,
  });

  final String wsUrl;
  final String token;

  /// 已保存的那筆記錄的 backendId；挑戰帶的跟它不同就不掛（空字串時不比）。
  final String backendId;
  final String bundleDir;
  final HostedWebSocketConnector connector;
  final HostedWebKeyReader keyReader;
  final Duration pingInterval;
  final Duration connectTimeout;
  final List<Duration> reconnectDelays;
  final Duration permanentRetryDelay;
  final VoidCallback onStatus;

  HostedWebLeaseStatus status = const HostedWebLeaseStatus(HostedWebLeasePhase.connecting);

  TapSocket? _socket;
  StreamSubscription<Object>? _sub;
  Timer? _pingTimer;
  Timer? _retryTimer;
  Timer? _handshakeTimer;
  var _closed = false;
  var _connecting = false;
  var _attempt = 0;
  var _generation = 0;
  String _clientNonce = '';
  var _challenged = false;

  void start() {
    if (_closed) return;
    unawaited(_connect());
  }

  void retryNow() {
    if (_closed || _connecting || _socket != null) return;
    if (status.phase != HostedWebLeasePhase.retrying && status.phase != HostedWebLeasePhase.stopped) return;
    _retryTimer?.cancel();
    _retryTimer = null;
    unawaited(_connect());
  }

  void _setStatus(HostedWebLeaseStatus next) {
    if (next == status) return;
    status = next;
    debugPrint('网页端租约 $wsUrl：${next.summary}');
    onStatus();
  }

  Future<void> _connect() async {
    if (_closed) return;
    _retryTimer?.cancel();
    _retryTimer = null;
    final generation = ++_generation;
    _connecting = true;
    _setStatus(const HostedWebLeaseStatus(HostedWebLeasePhase.connecting));

    TapSocket socket;
    try {
      socket = await connector(wsUrl, connectTimeout, headers: {'Authorization': 'Bearer $token'});
    } catch (error) {
      if (_closed || generation != _generation) return;
      _connecting = false;
      final httpStatus = socketHandshakeStatus(error);
      _fail(switch (httpStatus) {
        401 => 'unauthorized',
        403 => 'forbidden',
        // 舊版執行內核沒有這個接口（404），或回了一般頁面（未升級成 WebSocket）。
        final code? when code < 500 => 'unsupported',
        _ => 'network',
      }, null);
      return;
    }
    _connecting = false;
    if (_closed || generation != _generation) {
      await socket.close();
      return;
    }

    _socket = socket;
    _challenged = false;
    _clientNonce = _randomHex(32);
    _sub = socket.messages.listen(
      (message) => _onMessage(socket, message),
      onError: (Object _) => _onDone(socket),
      onDone: () => _onDone(socket),
      cancelOnError: true,
    );
    try {
      socket.add(jsonEncode({'type': 'hello', 'protocol': hostedWebLeaseProtocol, 'nonce': _clientNonce}));
    } catch (_) {
      await _end(socket, 'network', null);
      return;
    }
    _handshakeTimer = Timer(connectTimeout, () {
      if (identical(_socket, socket) && status.phase == HostedWebLeasePhase.connecting) {
        unawaited(_end(socket, 'timeout', null));
      }
    });
  }

  void _onMessage(TapSocket socket, Object raw) {
    if (_closed || !identical(_socket, socket) || raw is! String) return;
    final Map<String, dynamic> message;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      message = decoded.cast<String, dynamic>();
    } on FormatException {
      return;
    }
    switch (message['type']) {
      case 'challenge':
        unawaited(_answer(socket, message));
      case 'mounted':
        _handshakeTimer?.cancel();
        _attempt = 0;
        _setStatus(
          HostedWebLeaseStatus(message['active'] == false ? HostedWebLeasePhase.standby : HostedWebLeasePhase.serving),
        );
        _startPing(socket);
      case 'state':
        if (status.phase == HostedWebLeasePhase.serving || status.phase == HostedWebLeasePhase.standby) {
          _setStatus(
            HostedWebLeaseStatus(message['active'] == true ? HostedWebLeasePhase.serving : HostedWebLeasePhase.standby),
          );
        }
      case 'error':
        final code = (message['code'] as String?)?.trim() ?? '';
        final text = message['message'] as String?;
        // 協定第 1 版的執行內核不認得 hello，回沒有代碼的「请求格式有误」。
        final effective = code.isNotEmpty ? code : (_challenged ? 'closed' : 'unsupported');
        unawaited(_end(socket, effective, text));
      default:
        break;
    }
  }

  /// 核對執行內核的證明；對了才送網頁包的位置與自己的證明。
  Future<void> _answer(TapSocket socket, Map<String, dynamic> challenge) async {
    if (_challenged) return;
    _challenged = true;
    final keyFile = challenge['keyFile'];
    final serverNonce = challenge['nonce'];
    final proof = challenge['proof'];
    final reported = challenge['backendId'];
    if (keyFile is! String || serverNonce is! String || proof is! String || !_validNonce(serverNonce)) {
      await _end(socket, 'not_local', null);
      return;
    }
    if (backendId.isNotEmpty && reported is String && reported.isNotEmpty && reported != backendId) {
      await _end(socket, 'backend_mismatch', null);
      return;
    }
    final name = keyFile.split(RegExp(r'[\\/]')).last;
    if (name != hostedWebLeaseKeyFile || !_isLocalAbsolutePath(keyFile)) {
      await _end(socket, 'not_local', null);
      return;
    }
    final secret = (await keyReader(keyFile))?.trim() ?? '';
    if (_closed || !identical(_socket, socket)) return;
    if (secret.isEmpty || !_sameText(hostedWebLeaseProof(secret, 'server', _clientNonce, serverNonce), proof)) {
      await _end(socket, 'not_local', null);
      return;
    }
    try {
      socket.add(
        jsonEncode({
          'type': 'mount',
          'protocol': hostedWebLeaseProtocol,
          'proof': hostedWebLeaseProof(secret, 'client', _clientNonce, serverNonce),
          'bundleDir': bundleDir,
          'clientVersion': ownClientVersion,
          'clientBuild': ownClientBuild,
          'clientApiLevel': effectiveClientApiLevel,
          'minCoreLevel': effectiveMinCoreLevel,
        }),
      );
    } catch (_) {
      await _end(socket, 'network', null);
    }
  }

  void _startPing(TapSocket socket) {
    _pingTimer?.cancel();
    _pingTimer = Timer.periodic(pingInterval, (_) {
      if (_closed || !identical(_socket, socket)) return;
      try {
        socket.add(jsonEncode(const {'type': 'ping'}));
      } catch (_) {}
    });
  }

  /// 這條連線不再用：清掉計時器與監聽（不等它們收完）。
  void _detach() {
    _pingTimer?.cancel();
    _pingTimer = null;
    _handshakeTimer?.cancel();
    _handshakeTimer = null;
    final sub = _sub;
    _sub = null;
    _socket = null;
    if (sub != null) unawaited(sub.cancel());
  }

  /// 照錯誤代碼結束這條連線並排下一次重試。
  Future<void> _end(TapSocket socket, String code, String? message) async {
    if (!identical(_socket, socket)) return;
    _detach();
    _fail(code, message);
    try {
      await socket.close();
    } catch (_) {}
  }

  void _onDone(TapSocket socket) {
    if (!identical(_socket, socket)) return;
    _detach();
    // 執行內核關了連線（重啟、閒置逾時……）：暫時的錯誤，照退避重連。
    _fail('closed', null);
  }

  void _fail(String code, String? message) {
    if (_closed) return;
    final permanent = _permanentCodes.contains(code);
    _setStatus(
      HostedWebLeaseStatus(
        permanent ? HostedWebLeasePhase.stopped : HostedWebLeasePhase.retrying,
        code: code,
        message: _messageFor(code, message),
      ),
    );
    _retryTimer?.cancel();
    final Duration delay;
    if (permanent) {
      delay = permanentRetryDelay;
    } else {
      delay = reconnectDelays.isEmpty
          ? const Duration(seconds: 2)
          : reconnectDelays[_attempt.clamp(0, reconnectDelays.length - 1)];
      _attempt++;
    }
    _retryTimer = Timer(delay, () {
      _retryTimer = null;
      unawaited(_connect());
    });
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _retryTimer?.cancel();
    _retryTimer = null;
    final socket = _socket;
    _detach();
    if (socket != null) {
      try {
        await socket.close();
      } catch (_) {}
    }
  }
}
