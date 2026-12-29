// 一台伺服器的事件連線（/api/v1/events）：會話清單、專案、附屬終端與正在看的對話由後端即時推送。
// 對應 web/src/workspaceEvents.ts：登入（auth）、清單（sessions）、單一會話（session）、只是又有輸出（output，
// 50 毫秒內的併成一批）、專案（projects）、附屬終端（shells／shell）、跟隨的對話與 git（transcript、git…）。
// 斷線後照 web/src/wake.ts 的 backoff 重連（1、2、4…秒，最多 30 秒）；App 回到前景時馬上重連或送 ping 探測。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;

import '../platform/platform.dart';
import 'api.dart';
import 'json_isolate.dart';
import 'models.dart';
import 'transport.dart';

/// 單則事件訊框超過此字元數時交由常駐背景 Isolate 解碼，避免 1.5 MB 對話頁或大型清單卡住 UI 執行緒。
const _asyncJsonChars = 48 * 1024;

/// 連線的狀態。denied：這台裝置在那台的登入失效了；disconnected：使用者主動斷開了那台。
enum Link { connecting, online, offline, denied, disconnected }

class EventHandlers {
  const EventHandlers({
    required this.sessions,
    required this.session,
    required this.output,
    required this.projects,
    required this.link,
    required this.unauthorized,
    this.shells,
    this.other,
  });

  /// 整份會話清單（連上時、清單變了時）。
  final void Function(List<Session> list) sessions;

  /// 一個會話變了（新開的也是）。
  final void Function(Session session) session;

  /// 這一陣又有輸出的會話與最後輸出的時間。
  final void Function(Map<String, int> batch) output;
  final void Function(List<Project> list) projects;
  final void Function(Link link, [String? reason]) link;

  /// 這台裝置的憑據失效：要重新登入。
  final void Function() unauthorized;

  /// 附屬終端：整份（`replace` 是 true）或一個。
  final void Function(List<Session> list, {required bool replace})? shells;

  /// 其他種類（transcript、git、usage、quota、plugins…），交給要它的地方。
  final void Function(Map<String, dynamic> message)? other;
}

/// 重連的間隔：1、2、4、8、16、30 秒（web/src/wake.ts 的 backoff）。
Duration backoff(int attempt) {
  final ms = 1000 * (1 << (attempt < 5 ? attempt : 5));
  return Duration(milliseconds: ms > 30000 ? 30000 : ms);
}

/// 事件連線的網址：http → ws、https → wss。`base` 是路徑的前綴（連上的其他伺服器經本機後端轉過去，見 api.dart）。
Uri eventsUrl(String address, [String base = '/api/v1']) {
  final uri = Uri.parse(address);
  return uri.replace(scheme: uri.scheme == 'https' ? 'wss' : 'ws', path: '$base/events');
}

class Events {
  Events(
    this.address,
    this.token,
    this.on, {
    this.base = '/api/v1',
    ServerTransport? transport,
    JsonDecodeWorker? jsonWorker,
  }) : transport = transport ?? ServerTransport.standard,
       _jsonWorker = jsonWorker ?? JsonDecodeWorker.instance {
    _connect();
    // 在眼前時每 15 秒再報一次：手機鎖屏時來不及說「不在眼前」，後端過一會兒就不再算它。
    _heartbeat = Timer.periodic(const Duration(seconds: 15), (_) {
      if (_visible) report();
    });
  }

  @visibleForTesting
  static const int asyncJsonThresholdChars = _asyncJsonChars;

  final String address;
  final String token;
  final EventHandlers on;

  /// 路徑的前綴（見 [eventsUrl]）。其他伺服器的也帶本機的憑據：本機後端認過之後換成那台發的。
  final String base;

  /// 連到那台的方式（跟這台的 Api 同一個）。
  final ServerTransport transport;
  final JsonDecodeWorker _jsonWorker;

  TapSocket? _socket;
  Inflater? _inflater;
  int _socketEpoch = 0;
  int _pendingAsyncMessages = 0;
  Future<void> _decodeChain = Future<void>.value();
  var _disposed = false;
  var _fatal = false;
  var _attempts = 0;
  Timer? _retry;
  Timer? _probe;
  Timer? _outputTimer;
  late final Timer _heartbeat;
  final _pendingOutput = <String, int>{};
  var _visible = true;
  String? _viewing;

  /// 登入通過、能送訊息了沒（follow、unfollow 要等這個）。
  bool get ready => _ready;
  var _ready = false;

  /// 能送訊息時通知（跟隨的對話要重新登記）。
  final _readyListeners = <void Function()>[];
  void onReady(void Function() listener) => _readyListeners.add(listener);

  Future<void> _connect() => SocketClosures.track(_open());

  /// 正在連（握手還沒完成）。
  var _opening = false;

  void _closeInflater() {
    final inflater = _inflater;
    _inflater = null;
    if (inflater != null) closeInflater(inflater);
  }

  Future<void> _open() async {
    // 正在連時不再開一條（回到前景的 wake、重連的計時器）：兩條都連上時後到的蓋掉先到的 `_socket`，先到的那條沒人關，在後端
    // 一直算成一個頁面（登入時已報在眼前，後端每 2 秒 ping、它照回 pong），導致 45 秒內所有通知都不會送出
    // （App 剛打開時工作區頁選會話就會呼叫 wake）。
    if (_disposed || _fatal || _opening) return;
    _retry?.cancel();
    on.link(Link.connecting);
    final TapSocket socket;
    _opening = true;
    try {
      socket = await transport.socket(eventsUrl(address, base).toString(), Api.timeout);
    } catch (error) {
      _opening = false;
      // 連線層立即阻擋（不支援、指紋不符、要登入…）：重連也一樣，不再重試，照代碼的文案顯示（換了路徑或工作區才重新連）。
      if (error is TransportError && error.blocking) {
        _fatal = true;
        on.link(Link.offline, error.message);
        return;
      }
      _closed(null);
      return;
    }
    _opening = false;
    if (_disposed) {
      await socket.close();
      return;
    }
    _closeInflater();
    final inflater = createInflater();
    _inflater = inflater;
    final epoch = ++_socketEpoch;
    _pendingAsyncMessages = 0;
    _decodeChain = Future<void>.value();
    _socket = socket;
    // `teamSlim`：推送的團隊摘要不帶成員的角色說明與評語，打開成員詳情時才讀；舊的執行內核略過這個欄位。
    socket.add(jsonEncode({'type': 'auth', 'token': token, 'teamSlim': true, if (inflater != null) 'deflate': true}));
    report();
    socket.messages.listen(
      (data) {
        if (_disposed || _socket != socket) return;
        if (data is List<int> && inflater != null && data.isNotEmpty && data[0] == packedMark) {
          try {
            data = inflater.inflate(asBytes(data));
          } catch (_) {
            socket.close();
            return;
          }
        }
        if (data is String) _handle(socket, epoch, data);
      },
      onDone: () => _closed(socket),
      onError: (_) => _closed(socket),
      cancelOnError: true,
    );
  }

  void _handle(TapSocket socket, int epoch, String data) {
    if (_disposed || _socket != socket) return;
    if (_pendingAsyncMessages == 0 && (kIsWeb || data.length < _asyncJsonChars)) {
      final Object? decoded;
      try {
        decoded = jsonDecode(data);
      } on FormatException {
        return;
      }
      _dispatch(socket, decoded);
      return;
    }
    // 大型訊框交由背景 Isolate 解碼；一旦有非同步訊息在途，後續小訊框也排入同一條佇列，保證嚴格 FIFO 順序不超車。
    _pendingAsyncMessages++;
    final decodeFuture = data.length >= _asyncJsonChars ? _jsonWorker.decodeString(data) : null;
    _decodeChain = _decodeChain.then((_) async {
      try {
        if (_disposed || _socket != socket || _socketEpoch != epoch) return;
        final Object? decoded;
        if (decodeFuture != null) {
          decoded = await decodeFuture;
        } else {
          try {
            decoded = jsonDecode(data);
          } on FormatException {
            return;
          }
        }
        if (_disposed || _socket != socket || _socketEpoch != epoch) return;
        _dispatch(socket, decoded);
      } catch (_) {
        // 單則解碼異常不中斷後續訊息鏈。
      } finally {
        if (_socketEpoch == epoch && _pendingAsyncMessages > 0) {
          _pendingAsyncMessages--;
        }
      }
    });
  }

  void _dispatch(TapSocket socket, Object? decoded) {
    if (_disposed || _socket != socket) return;
    if (decoded is! Map) return;
    final message = decoded.cast<String, dynamic>();
    List<Json> list(String key) => [
      if (message[key] is List)
        for (final item in message[key] as List)
          if (item is Map) item.cast<String, dynamic>(),
    ];
    switch (message['type']) {
      case 'sessions':
        on.sessions([for (final item in list('sessions')) Session.fromJson(item)]);
        on.link(Link.online);
        _attempts = 0;
        if (!_ready) {
          _ready = true;
          for (final listener in _readyListeners) {
            listener();
          }
        }
      case 'session':
        if (message['session'] is Map) on.session(Session.fromJson((message['session'] as Map).cast()));
      case 'output':
        final id = message['id'];
        final at = message['at'];
        if (id is String && at is num) {
          _pendingOutput[id] = at.toInt();
          _outputTimer ??= Timer(const Duration(milliseconds: 50), _flushOutput);
        }
      case 'shells':
        on.shells?.call([for (final item in list('shells')) Session.fromJson(item)], replace: true);
      case 'shell':
        if (message['session'] is Map) {
          on.shells?.call([Session.fromJson((message['session'] as Map).cast())], replace: false);
        }
      case 'projects':
        if (message['projects'] is List) on.projects([for (final item in list('projects')) Project.fromJson(item)]);
      case 'pong':
        _probe?.cancel();
      case 'error':
        switch (message['code']) {
          case 'unauthorized':
            _fatal = true;
            on.unauthorized();
          case 'server_unauthorized':
            _fatal = true;
            on.link(Link.denied, message['message'] as String?);
          case 'server_disconnected':
            _fatal = true;
            on.link(Link.disconnected, message['message'] as String?);
          case 'server_offline':
            on.link(Link.offline, message['message'] as String?);
        }
      default:
        on.other?.call(message);
    }
  }

  void _flushOutput() {
    _outputTimer = null;
    if (_disposed || _pendingOutput.isEmpty) return;
    final batch = Map<String, int>.of(_pendingOutput);
    _pendingOutput.clear();
    on.output(batch);
  }

  void _closed(TapSocket? socket) {
    if (_disposed || (socket != null && _socket != socket)) return;
    _socket = null;
    _socketEpoch++;
    _pendingAsyncMessages = 0;
    _decodeChain = Future<void>.value();
    _closeInflater();
    _probe?.cancel();
    _ready = false;
    if (_fatal) return;
    on.link(Link.offline);
    _retry = Timer(backoff(_attempts++), _connect);
  }

  /// 送一則訊息（follow、unfollow…）；還沒連上時不送，連上後由 onReady 重新登記。
  void send(Map<String, Object?> message) {
    final socket = _socket;
    if (socket == null || !_ready) return;
    try {
      socket.add(jsonEncode(message));
    } catch (_) {
      // 連線正在關閉：重連後會重新登記。
    }
  }

  /// App 在不在眼前、正在看哪個會話：任何一台裝置的頁面在眼前時，後端不推送系統通知。
  void report({bool? visible, String? viewing}) {
    if (visible != null) _visible = visible;
    if (viewing != null) _viewing = viewing.isEmpty ? null : viewing;
    final socket = _socket;
    if (socket == null) return;
    try {
      socket.add(jsonEncode({'type': 'visible', 'visible': _visible, 'session': _viewing}));
    } catch (_) {}
  }

  /// App 回到前景：斷著的馬上重連，連著的送 ping，4 秒沒回就當斷了（web/src/wake.ts 的 probe）。
  void wake() {
    if (_fatal || _disposed) return;
    final socket = _socket;
    if (socket == null) {
      _attempts = 0;
      _connect();
      return;
    }
    _probe?.cancel();
    _probe = Timer(const Duration(seconds: 4), () => socket.close());
    try {
      socket.add(jsonEncode({'type': 'ping'}));
    } catch (_) {
      socket.close();
    }
  }

  void close() {
    _disposed = true;
    _socketEpoch++;
    _pendingAsyncMessages = 0;
    _decodeChain = Future<void>.value();
    _retry?.cancel();
    _probe?.cancel();
    _outputTimer?.cancel();
    _heartbeat.cancel();
    _closeInflater();
    _socket?.close();
    _socket = null;
  }
}
