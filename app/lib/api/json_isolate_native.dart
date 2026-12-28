// 原生端常駐單一背景 Isolate 解碼大型 JSON 訊框（如 1.5 MB 的對話紀錄頁或大型會話清單）：
// - 延遲啟動：首次遇到大型訊框才建立 Isolate，平時與小型測試零開銷。
// - 單調遞增請求編號：以 SendPort／RawReceivePort 順序回傳解碼結果；閒置時設 keepIsolateAlive = false 不阻擋程序結束。
// - 容錯與自癒：格式錯誤在工作 Isolate 內捕捉並回傳 null（不終止 Isolate）；若 Isolate 意外退出，自動清理並在下次請求重建。
import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:flutter/foundation.dart' show visibleForTesting;

const _crashSignal = '__tap_debug_crash_worker__';

void _jsonWorkerEntrypoint(SendPort mainPort) {
  final commandPort = RawReceivePort();
  commandPort.handler = (Object? message) {
    if (identical(message, _crashSignal) || message == _crashSignal) {
      commandPort.close();
      Isolate.current.kill(priority: Isolate.immediate);
      return;
    }
    if (message is (int, String)) {
      final (id, source) = message;
      Object? decoded;
      try {
        decoded = jsonDecode(source);
      } on FormatException {
        decoded = null;
      } catch (_) {
        decoded = null;
      }
      mainPort.send((id, decoded));
    }
  };
  mainPort.send(commandPort.sendPort);
}

typedef _PendingDecode = ({Completer<Object?> completer, String source, bool retried});

class JsonDecodeWorker {
  JsonDecodeWorker();

  static final JsonDecodeWorker instance = JsonDecodeWorker();

  Isolate? _isolate;
  SendPort? _sendPort;
  RawReceivePort? _receivePort;
  RawReceivePort? _errorPort;
  RawReceivePort? _exitPort;
  Future<SendPort?>? _spawning;

  int _generation = 0;
  int _spawnCount = 0;
  int _nextRequestId = 0;
  final _pending = <int, _PendingDecode>{};

  bool get isRunning => _sendPort != null;

  @visibleForTesting
  int get spawnCount => _spawnCount;

  void _syncKeepAlive() {
    final keepAlive = _pending.isNotEmpty || _spawning != null;
    _receivePort?.keepIsolateAlive = keepAlive;
    _errorPort?.keepIsolateAlive = keepAlive;
    _exitPort?.keepIsolateAlive = keepAlive;
  }

  Future<SendPort?> _ensureSendPort() {
    final existing = _sendPort;
    if (existing != null) return Future<SendPort?>.value(existing);
    final inflight = _spawning;
    if (inflight != null) return inflight;
    final future = _spawn();
    _spawning = future;
    _syncKeepAlive();
    return future;
  }

  Future<SendPort?> _spawn() async {
    final gen = ++_generation;
    final receivePort = RawReceivePort(null, 'tap-json-decode-reply');
    final errorPort = RawReceivePort(null, 'tap-json-decode-error');
    final exitPort = RawReceivePort(null, 'tap-json-decode-exit');
    final handshake = Completer<SendPort?>();

    _receivePort = receivePort;
    _errorPort = errorPort;
    _exitPort = exitPort;
    _syncKeepAlive();

    receivePort.handler = (Object? message) {
      if (gen != _generation) return;
      if (!handshake.isCompleted && message is SendPort) {
        _sendPort = message;
        handshake.complete(message);
        return;
      }
      if (message is (int, Object?)) {
        final (id, decoded) = message;
        final pending = _pending.remove(id);
        _syncKeepAlive();
        pending?.completer.complete(decoded);
      }
    };

    void onWorkerDied(Object? _) {
      if (!handshake.isCompleted) handshake.complete(null);
      _teardownGeneration(gen, retryPending: true);
    }

    errorPort.handler = onWorkerDied;
    exitPort.handler = onWorkerDied;

    try {
      final isolate = await Isolate.spawn<SendPort>(
        _jsonWorkerEntrypoint,
        receivePort.sendPort,
        onError: errorPort.sendPort,
        onExit: exitPort.sendPort,
        errorsAreFatal: true,
        debugName: 'tap-json-decode',
      );
      if (gen != _generation) {
        isolate.kill(priority: Isolate.immediate);
        if (!handshake.isCompleted) handshake.complete(null);
        return null;
      }
      _isolate = isolate;
      _spawnCount++;
      return await handshake.future;
    } catch (_) {
      if (!handshake.isCompleted) handshake.complete(null);
      _teardownGeneration(gen, retryPending: false);
      return null;
    } finally {
      if (gen == _generation) {
        _spawning = null;
        _syncKeepAlive();
      }
    }
  }

  void _teardownGeneration(int gen, {required bool retryPending}) {
    if (gen != _generation) return;
    _generation++;
    final isolate = _isolate;
    final receivePort = _receivePort;
    final errorPort = _errorPort;
    final exitPort = _exitPort;
    _isolate = null;
    _sendPort = null;
    _spawning = null;
    _receivePort = null;
    _errorPort = null;
    _exitPort = null;
    receivePort?.close();
    errorPort?.close();
    exitPort?.close();
    isolate?.kill(priority: Isolate.immediate);

    if (_pending.isEmpty) return;
    final orphaned = [..._pending.values];
    _pending.clear();
    for (final item in orphaned) {
      if (item.completer.isCompleted) continue;
      if (retryPending && !item.retried) {
        unawaited(_retryOnce(item.source, item.completer));
      } else {
        item.completer.complete(null);
      }
    }
  }

  Future<void> _retryOnce(String source, Completer<Object?> target) async {
    final port = await _ensureSendPort();
    if (target.isCompleted) return;
    if (port == null) {
      Object? fallback;
      try {
        fallback = jsonDecode(source);
      } on FormatException {
        fallback = null;
      } catch (_) {
        fallback = null;
      }
      target.complete(fallback);
      return;
    }
    final id = ++_nextRequestId;
    _pending[id] = (completer: target, source: source, retried: true);
    _syncKeepAlive();
    port.send((id, source));
  }

  Future<Object?> decodeString(String source) async {
    var port = _sendPort ?? await _ensureSendPort();
    if (port == null) {
      port = await _ensureSendPort();
      if (port == null) {
        try {
          return jsonDecode(source);
        } on FormatException {
          return null;
        } catch (_) {
          return null;
        }
      }
    }
    final id = ++_nextRequestId;
    final completer = Completer<Object?>();
    _pending[id] = (completer: completer, source: source, retried: false);
    _syncKeepAlive();
    port.send((id, source));
    return completer.future;
  }

  @visibleForTesting
  Future<void> debugCrashWorker() async {
    final port = _sendPort;
    if (port == null) return;
    final gen = _generation;
    port.send(_crashSignal);
    for (var i = 0; i < 100 && _generation == gen; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  void dispose() {
    _teardownGeneration(_generation, retryPending: false);
  }
}
