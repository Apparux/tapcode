// 系統交來的 tapcode:// 網址經平台通道 `tap-code/links` 交給 Dart（iOS 的 ios/Runner/AppDelegate.swift、macOS 的
// macos/Runner/AppDelegate.swift、Android 的 android/app/src/main/kotlin/com/tapcode/client/AppLinks.kt 的 AppLinks）：
// 原生那邊在 Dart 準備好之前先排著，這裡用 `take` 一次拿走（冷啟動時點的那一則），之後每收到一個原生那邊就呼叫 `open`。
// 網頁版與其他平台沒有（網頁不能登記網址）。
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class AppLinkChannel {
  const AppLinkChannel._();

  static const _channel = MethodChannel('tap-code/links');

  static bool get supported =>
      !kIsWeb &&
      switch (defaultTargetPlatform) {
        TargetPlatform.iOS || TargetPlatform.macOS || TargetPlatform.android => true,
        _ => false,
      };

  /// 開始收網址：先接上 `open`，再拿走排著的那幾個。
  static Future<void> listen(void Function(String url) receive) async {
    if (!supported) return;
    _channel.setMethodCallHandler((call) async {
      final url = call.arguments;
      if (call.method == 'open' && url is String) receive(url);
    });
    try {
      final waiting = await _channel.invokeListMethod<String>('take');
      for (final url in waiting ?? const <String>[]) {
        receive(url);
      }
    } on MissingPluginException {
      // 原生那邊沒有這個通道（舊的殼）：不處理網址。
    } on PlatformException catch (error) {
      debugPrint('读取启动时的链接失败：$error');
    }
  }
}
