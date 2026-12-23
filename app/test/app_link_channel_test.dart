// 原生交來的 tapcode:// 網址（lib/platform/app_link_channel.dart，平台通道 `tap-code/links`）：iOS、macOS、Android 才接；
// 接上時先拿走原生排著的（`take`，冷啟動時點的那一則），之後原生每呼叫一次 `open` 收一個；格式不對的呼叫、舊的殼沒有這個
// 通道、原生回錯誤都不當掉。原生那邊是假的：照 android/app/src/main/kotlin/com/tapcode/client/AppLinks.kt 與
// ios/Runner/AppDelegate.swift 的 AppLinks，`take` 回排著的網址清單。
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/platform/app_link_channel.dart';

const _channel = MethodChannel('tap-code/links');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  /// Dart 呼叫原生的紀錄。
  late List<MethodCall> sent;

  /// 原生那邊排著、等 Dart `take` 的網址。
  late List<String> waiting;

  /// 原生的 `take` 回錯誤。
  PlatformException? failure;

  setUp(() {
    sent = [];
    waiting = [];
    failure = null;
    messenger.setMockMethodCallHandler(_channel, (call) async {
      sent.add(call);
      if (call.method != 'take') throw MissingPluginException();
      if (failure case final error?) throw error;
      final out = List<String>.of(waiting);
      waiting.clear();
      return out;
    });
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(_channel, null);
    _channel.setMethodCallHandler(null);
  });

  /// 原生呼叫 Dart：[method] 帶 [arguments]。
  Future<void> native(String method, [Object? arguments]) async {
    await messenger.handlePlatformMessage(
      _channel.name,
      const StandardMethodCodec().encodeMethodCall(MethodCall(method, arguments)),
      (_) {},
    );
  }

  test('iOS、macOS、Android 接網址，其他平台不接', () {
    final expected = {
      TargetPlatform.android: true,
      TargetPlatform.iOS: true,
      TargetPlatform.macOS: true,
      TargetPlatform.windows: false,
      TargetPlatform.linux: false,
      TargetPlatform.fuchsia: false,
    };
    for (final MapEntry(key: platform, value: supported) in expected.entries) {
      debugDefaultTargetPlatformOverride = platform;
      expect(AppLinkChannel.supported, supported, reason: '$platform');
    }
  });

  test('Android：先拿走冷啟動時排著的網址，之後每次 open 收一個', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    waiting.addAll(['tapcode://session/s1?server=srv-a', 'tapcode://session/s2?server=srv-b']);
    final got = <String>[];

    await AppLinkChannel.listen(got.add);

    expect(sent.map((call) => call.method), ['take']);
    expect(got, ['tapcode://session/s1?server=srv-a', 'tapcode://session/s2?server=srv-b']);
    expect(waiting, isEmpty);

    await native('open', 'tapcode://session/s3?server=srv-a');
    expect(got.last, 'tapcode://session/s3?server=srv-a');
    expect(got, hasLength(3));
    // 只拿一次：之後的網址都由原生主動送來。
    expect(sent, hasLength(1));
  });

  test('Android：原生送來格式不對的呼叫不收', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final got = <String>[];
    await AppLinkChannel.listen(got.add);

    await native('open');
    await native('open', 42);
    await native('open', ['tapcode://session/s1']);
    await native('launch', 'tapcode://session/s1');
    expect(got, isEmpty);

    await native('open', 'tapcode://session/s1');
    expect(got, ['tapcode://session/s1']);
  });

  test('Android：沒有排著的網址時什麼都不收', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final got = <String>[];
    await AppLinkChannel.listen(got.add);
    expect(sent.map((call) => call.method), ['take']);
    expect(got, isEmpty);
  });

  test('舊的殼沒有這個通道：不當掉，之後原生送來的仍照收', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    messenger.setMockMethodCallHandler(_channel, null);
    final got = <String>[];

    await AppLinkChannel.listen(got.add);
    expect(got, isEmpty);

    await native('open', 'tapcode://session/s1');
    expect(got, ['tapcode://session/s1']);
  });

  test('原生的 take 回錯誤：記下原因、不當掉', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    failure = PlatformException(code: 'broken');
    final printed = <String?>[];
    final previous = debugPrint;
    debugPrint = (message, {wrapWidth}) => printed.add(message);
    final got = <String>[];
    try {
      await AppLinkChannel.listen(got.add);
    } finally {
      debugPrint = previous;
    }
    expect(got, isEmpty);
    expect(printed.single, contains('读取启动时的链接失败'));
  });

  test('不接網址的平台不碰通道', () async {
    for (final platform in [TargetPlatform.windows, TargetPlatform.linux]) {
      debugDefaultTargetPlatformOverride = platform;
      await AppLinkChannel.listen((_) => fail('$platform 不該收到網址'));
    }
    expect(sent, isEmpty);
  });
}
