// 朗讀一段文字（設定「连接方式」的「朗读指纹」）：
// - iOS、macOS、Android：平台通道 `tap-code/speech`，原生那邊用系統的語音合成（ios/Runner/AppDelegate.swift、
//   macos/Runner/AppDelegate.swift、android/app/src/main/kotlin/com/tapcode/client/Speech.kt 的 Speech），不經網路。
//   `speak` 帶 `{text, language, id}`；念完或被停下時原生那邊呼叫 Dart 的 `done`（參數是那一次的 id）。Android 第一次念時
//   要等系統的文字轉語音引擎建好，沒有引擎或沒有中文語音時原生回錯誤。
// - 網頁版：瀏覽器的 speechSynthesis（speech_web.dart），念完或出錯時同樣回報。
// 每次 [Speech.speak] 有自己的編號：換念下一段時，上一段被停下的回報不算（不然按鈕會在新的一段念到一半時變回「朗读指纹」）。
// 沒有語音合成（舊的殼、瀏覽器不支援）時 [Speech.speak] 傳回 false，畫面照實寫無法朗讀。
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'speech_none.dart' if (dart.library.js_interop) 'speech_web.dart' as browser;

class Speech {
  const Speech._();

  static const _channel = MethodChannel('tap-code/speech');

  /// 測試換成假的（記下念了什麼）；念完用 [debugFinish] 模擬。
  @visibleForTesting
  static Future<bool> Function(String text)? debugSpeak;

  static final _done = StreamController<void>.broadcast(sync: true);
  static var _next = 0;
  static int? _current;
  static var _listening = false;

  /// 正在念的那一段念完了（或被停下）。
  static Stream<void> get done => _done.stream;

  static bool get _native =>
      !kIsWeb &&
      switch (defaultTargetPlatform) {
        TargetPlatform.iOS || TargetPlatform.macOS || TargetPlatform.android => true,
        _ => false,
      };

  static void _finished(int id) {
    if (id != _current) return;
    _current = null;
    _done.add(null);
  }

  /// 測試用：正在念的那一段念完了。
  @visibleForTesting
  static void debugFinish() {
    if (_current case final id?) _finished(id);
  }

  /// 用簡體中文的語音念 [text]（先停掉正在念的）。念不了時傳回 false。
  static Future<bool> speak(String text) async {
    final id = ++_next;
    _current = id;
    if (debugSpeak case final fake?) return fake(text);
    if (kIsWeb) return browser.speak(text, () => _finished(id));
    if (!_native) return false;
    if (!_listening) {
      _listening = true;
      _channel.setMethodCallHandler((call) async {
        if (call.method == 'done' && call.arguments is int) _finished(call.arguments as int);
      });
    }
    try {
      await _channel.invokeMethod<void>('speak', {'text': text, 'language': 'zh-CN', 'id': id});
      return true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  static Future<void> stop() async {
    _current = null;
    if (debugSpeak != null) return;
    if (kIsWeb) return browser.stop();
    if (!_native) return;
    try {
      await _channel.invokeMethod<void>('stop');
    } on MissingPluginException {
      // 舊的殼沒有這個通道：本來就沒在念。
    } on PlatformException {
      // 同上。
    }
  }
}
