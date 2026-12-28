// 網頁與 Wasm 端不支援 Isolate.spawn，維持相同介面在當前執行緒安全解碼。
import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;

class JsonDecodeWorker {
  JsonDecodeWorker();

  static final JsonDecodeWorker instance = JsonDecodeWorker();

  bool get isRunning => false;

  @visibleForTesting
  int get spawnCount => 0;

  Future<Object?> decodeString(String source) async {
    try {
      return jsonDecode(source);
    } on FormatException {
      return null;
    } catch (_) {
      return null;
    }
  }

  @visibleForTesting
  Future<void> debugCrashWorker() async {}

  void dispose() {}
}
