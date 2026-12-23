// 網頁版的「系统通知」與「测试推送」（lib/pages/settings/notify_setting.dart，照 web/src/NotifySetting.tsx 的 BrowserNotifySetting）：
// 打開時先要權限（點按的當下），給了才訂閱、交給後端；開著時多一列「测试推送」，寫推送服務的結果；拒絕、不支援、不能推送時寫明
// 原因、不能打開；關掉時取消訂閱。瀏覽器與後端是假的（PushAccess）。macOS 版用同一段：權限問系統，字照舊的托管 App。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/pages/settings/notify_setting.dart';
import 'package:tap_code/platform/notice_channel.dart';
import 'package:tap_code/state/desktop_notices.dart';
import 'package:tap_code/state/web_push.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;

class _Browser {
  var supported = true;
  var permission = 'default';
  String? unavailable;
  var answer = 'granted';
  Object? failure;
  PushTest result = (ok: true, status: null, reason: null);
  final calls = <String>[];

  PushAccess get access => PushAccess(
    supported: () => supported,
    permission: () => permission,
    request: () async {
      calls.add('request');
      permission = answer;
      return answer;
    },
    unavailable: () => unavailable,
    subscribe: () async {
      calls.add('subscribe');
      if (failure case final error?) throw error;
    },
    unsubscribe: () async => calls.add('unsubscribe'),
    test: () async {
      calls.add('test');
      return result;
    },
  );
}

/// macOS 的系統通知（原生那一層）：只看權限。
class _System implements NoticePlatform {
  var status = 'default';
  var answer = 'granted';
  var requests = 0;

  @override
  Future<String> permission() async => status;

  @override
  Future<String> request() async {
    requests += 1;
    return status = answer;
  }

  @override
  Future<String?> show({
    required String id,
    required String title,
    required String body,
    required Map<String, String> info,
    bool actions = false,
    int? badge,
  }) async => null;

  @override
  Future<void> listen(void Function(Object? tap) tap) async {}
}

/// 「测试通知」的後端：通知串流還沒有 App 連著時照後端回原因。
class _TestApi extends Api {
  _TestApi() : super('http://fake');

  final bodies = <String>[];

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    bodies.add('$path ${jsonEncode(body)}');
    return <String, dynamic>{'ok': false, 'reason': 'Tap-Code 应用尚未连接通知，请稍后再试'} as T;
  }
}

/// 一份開關的狀態（設定頁的偏好）。
Future<ValueNotifier<bool>> _open(WidgetTester tester, _Browser browser, {bool enabled = false}) =>
    _openWith(tester, browser.access, enabled: enabled);

Future<ValueNotifier<bool>> _openWith(WidgetTester tester, PushAccess access, {bool enabled = false}) async {
  final on = ValueNotifier(enabled);
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans),
      builder: (context, child) => UiScale(
        touch: true,
        child: TapThemeScope(brightness: Brightness.light, child: child!),
      ),
      home: ColoredBox(
        color: Colors.white,
        child: ValueListenableBuilder(
          valueListenable: on,
          builder: (context, value, _) =>
              WebNotifySetting(access: access, enabled: value, onChange: (next) => on.value = next),
        ),
      ),
    ),
  );
  await tester.pump();
  return on;
}

void main() {
  testWidgets('打開：先要權限，給了才訂閱；開著時「测试推送」寫推送服務的結果；關掉時取消訂閱', (tester) async {
    final browser = _Browser();
    final on = await _open(tester, browser);
    expect(find.text('等你确认、一轮完成时提醒你；页面关着、手机锁屏也会收到。'), findsOneWidget);
    expect(find.text('测试推送'), findsNothing);
    await tester.tap(find.text('系统通知'));
    await tester.pumpAndSettle();
    expect(browser.calls, ['request', 'subscribe']);
    expect(on.value, isTrue);
    expect(find.text('推一条测试通知到这台设备'), findsOneWidget);

    browser.result = (ok: false, status: 403, reason: 'BadJwtToken');
    await tester.tap(find.text('发送'));
    await tester.pumpAndSettle();
    expect(find.text('推送服务没有接受（403）：BadJwtToken'), findsOneWidget);
    browser.result = (ok: true, status: null, reason: null);
    await tester.tap(find.text('发送'));
    await tester.pumpAndSettle();
    expect(find.text('已发送，几秒内会收到'), findsOneWidget);

    await tester.tap(find.text('系统通知'));
    await tester.pumpAndSettle();
    expect(on.value, isFalse);
    expect(browser.calls.last, 'unsubscribe');
    expect(find.text('测试推送'), findsNothing);
  });

  testWidgets('拒絕了權限：不訂閱，寫要到瀏覽器的網站設定允許，開關不能再點', (tester) async {
    final browser = _Browser()..answer = 'denied';
    final on = await _open(tester, browser);
    await tester.tap(find.text('系统通知'));
    await tester.pumpAndSettle();
    expect(browser.calls, ['request']);
    expect(on.value, isFalse);
    expect(find.text('通知权限已被浏览器拒绝，请在浏览器的网站设置中允许。'), findsOneWidget);
    await tester.tap(find.text('系统通知'));
    await tester.pumpAndSettle();
    expect(browser.calls, ['request']);
  });

  testWidgets('訂閱失敗：寫原因，開關照樣是開的（下次打開頁面再試）', (tester) async {
    final browser = _Browser()
      ..permission = 'granted'
      ..failure = StateError('通知服务没有就绪');
    await _open(tester, browser);
    await tester.tap(find.text('系统通知'));
    await tester.pumpAndSettle();
    expect(browser.calls, ['subscribe']);
    expect(find.text('推送订阅失败：通知服务没有就绪'), findsOneWidget);
  });

  testWidgets('不支援、頁面關著時不能推送：寫明原因，不能打開', (tester) async {
    final safari = _Browser()..supported = false;
    await _open(tester, safari);
    expect(find.text('此浏览器不支持系统通知；iPhone 需先添加到主屏幕。'), findsOneWidget);
    await tester.tap(find.text('系统通知'));
    await tester.pumpAndSettle();
    expect(safari.calls, isEmpty);

    final plain = _Browser()..unavailable = '需要 HTTPS 才能在页面关着时推送';
    await _open(tester, plain);
    expect(find.text('此浏览器无法接收系统通知：需要 HTTPS 才能在页面关着时推送。'), findsOneWidget);
    await tester.tap(find.text('系统通知'));
    await tester.pumpAndSettle();
    expect(plain.calls, isEmpty);
  });

  testWidgets('macOS 版：打開時向系統要權限，字照托管 App；「测试通知」送到通知串流；系統設定裡關掉權限後照實寫', (tester) async {
    final system = _System();
    final notices = DesktopNotices(platform: system, supported: true);
    await notices.refresh();
    final api = _TestApi();
    final on = await _openWith(tester, PushAccess.desktop(api, notices));
    expect(find.text('等你确认、一轮完成时提醒你；窗口不在前台时也会收到，关闭窗口后不再提醒。'), findsOneWidget);
    await tester.tap(find.text('系统通知'));
    await tester.pumpAndSettle();
    expect(system.requests, 1);
    expect(on.value, isTrue);
    expect(find.text('测试通知'), findsOneWidget);
    expect(find.text('发送一条测试通知到此应用'), findsOneWidget);
    await tester.tap(find.text('发送'));
    await tester.pumpAndSettle();
    expect(api.bodies, ['/push/test {"local":true}']);
    expect(find.text('Tap-Code 应用尚未连接通知，请稍后再试'), findsOneWidget);

    // 在「系统设置 → 通知」裡關掉（回到前景時重讀）：開關關上、不能點，寫要到系統設定允許。
    system.status = 'denied';
    await notices.refresh();
    await tester.pumpAndSettle();
    expect(find.text('通知权限已被拒绝，请在「系统设置 → 通知 → Tap Code」中允许。'), findsOneWidget);
    expect(find.text('测试通知'), findsNothing);
    await tester.tap(find.text('系统通知'));
    await tester.pumpAndSettle();
    expect(system.requests, 1);
    notices.reset();
  });
}
