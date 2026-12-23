// macOS 的系統通知經平台通道 `tap-code/notify` 交給原生那一層（macos/Runner/AppDelegate.swift 的 SystemNotices，用
// UNUserNotificationCenter）：問、要通知權限，顯示一則通知（與程序坞圖示上的數字），點擊通知、按下通知上的「允许」「拒绝」時原生那邊
// 呼叫 `tap`。Dart 接上之前點的（點通知打開 App 的那一次）原生那邊先排著，這裡用 `take` 一次拿走。只有 macOS 版有；iOS 在背景會
// 被暫停、連不住通知串流，網頁版用 Web Push（state/web_push.dart）。
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 系統通知的原生那一層（測試換成假的）。權限是 default（還沒問過）、denied、granted（含 macOS 的「提供時不打擾」）。
abstract class NoticePlatform {
  /// 現在的通知權限。
  Future<String> permission();

  /// 向系統要權限（還沒問過時跳出「“Tap Code”想给你发送通知」），傳回之後的權限。
  Future<String> request();

  /// 顯示一則（[id] 一樣的取代舊的）；[actions] 時帶「允许」「拒绝」兩個按鈕。[badge] 是程序坞圖示上的數字（0 拿掉，null 不動）。
  /// 系統不給顯示時傳回原因。
  Future<String?> show({
    required String id,
    required String title,
    required String body,
    required Map<String, String> info,
    bool actions = false,
    int? badge,
  });

  /// 開始收點擊通知、按下按鈕（[tap] 收到的是平台通道的格式，見 logic/push_notice.dart 的 NoticeTap.fromChannel），先拿走排著的。
  Future<void> listen(void Function(Object? tap) tap);
}

class NoticeChannel implements NoticePlatform {
  const NoticeChannel();

  static const _channel = MethodChannel('tap-code/notify');

  static bool get supported => !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;

  @override
  Future<String> permission() async => await _channel.invokeMethod<String>('permission') ?? 'default';

  @override
  Future<String> request() async => await _channel.invokeMethod<String>('request') ?? 'default';

  @override
  Future<String?> show({
    required String id,
    required String title,
    required String body,
    required Map<String, String> info,
    bool actions = false,
    int? badge,
  }) => _channel.invokeMethod<String>('show', {
    'id': id,
    'title': title,
    'body': body,
    'info': info,
    'actions': actions,
    'badge': ?badge,
  });

  @override
  Future<void> listen(void Function(Object? tap) tap) async {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'tap') tap(call.arguments);
    });
    try {
      for (final waiting in await _channel.invokeListMethod<Object?>('take') ?? const <Object?>[]) {
        tap(waiting);
      }
    } on MissingPluginException {
      // 原生那邊沒有這個通道（舊的殼）。
    }
  }
}
