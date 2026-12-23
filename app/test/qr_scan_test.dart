// App 內掃碼登入（lib/pages/qr_scan.dart）：掃碼的一頁（假的相機）、掃到別的二維碼時的提示、相機不能用；登入頁
// 「用配对码登录」與設定「服务器」的添加、直接連接掃到後填好網址與配對碼接著配對。Linux 上沒有相機：掃碼換成
// debugPairScanner。
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_scanner/mobile_scanner.dart' show MobileScannerErrorCode;
import 'package:tap_code/logic/nearby_fingerprint.dart';
import 'package:tap_code/logic/pair_link.dart';
import 'package:tap_code/pages/login.dart';
import 'package:tap_code/pages/qr_scan.dart';
import 'package:tap_code/platform/connect_bridge.dart';
import 'package:tap_code/theme/theme.dart' show systemOverlayStyle;
import 'package:tap_code/ui/dark_screen.dart';

import 'direct_settings_test.dart' show openSavedServers, openServers;
import 'fake_connect_bridge.dart';
import 'login_test.dart' show phone, wrap;

const _code = '0123456789abcdef0123456789abcdef';
const _url = 'https://tap.example.com/#/pair/$_code';

/// 假的相機：一塊暗灰的畫面，把讀到內容與出錯的回呼交給測試。
class _Camera {
  ValueChanged<String>? code;
  ValueChanged<String>? problem;

  Widget build(BuildContext context, ValueChanged<String> onCode, ValueChanged<String> onProblem) {
    code = onCode;
    problem = onProblem;
    return const DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xff2a2f36), Color(0xff15181c)],
        ),
      ),
    );
  }
}

/// 一頁底下開著掃碼頁：[result] 收到它關上時傳回的。
Future<_Camera> _openScan(WidgetTester tester, List<PairLink?> result) async {
  final camera = _Camera();
  await phone(tester);
  await tester.pumpWidget(
    wrap(
      Builder(
        builder: (context) => Center(
          child: GestureDetector(
            onTap: () async {
              result.add(
                await Navigator.of(context)
                    .push<PairLink>(PageRouteBuilder(pageBuilder: (_, _, _) => QrScanPage(camera: camera.build))),
              );
            },
            child: const Text('打开'),
          ),
        ),
      ),
      Brightness.light,
    ),
  );
  await tester.tap(find.text('打开'));
  await tester.pumpAndSettle();
  return camera;
}

/// 換掉掃碼：記下打開過幾次，傳回 [link]。
List<int> _fakeScanner(PairLink? link) {
  final calls = <int>[];
  addTearDown(() => debugPairScanner = null);
  debugPairScanner = (context) async {
    calls.add(calls.length);
    return link;
  };
  return calls;
}

void main() {
  test('相機不能用的說明', () {
    expect(cameraProblem(MobileScannerErrorCode.permissionDenied, null), '无法使用相机。请在系统设置中允许 Tap-Code 访问相机。');
    expect(cameraProblem(MobileScannerErrorCode.unsupported, null), '此设备没有可用的相机。');
    expect(cameraProblem(MobileScannerErrorCode.genericError, 'busy'), '无法打开相机：busy');
    expect(cameraProblem(MobileScannerErrorCode.genericError, null), '无法打开相机。');
  });

  testWidgets('掃碼的一頁：取消、標題、對準的框與說明；別的二維碼提示一下接著掃，掃到配對網址就關上並傳回', (tester) async {
    final result = <PairLink?>[];
    final camera = await _openScan(tester, result);
    expect(find.text('扫描二维码'), findsOneWidget);
    expect(find.text('对准已登录设备上「扫码登录新设备」的二维码'), findsOneWidget);
    await expectLater(find.byType(QrScanPage), matchesGoldenFile('goldens/qr_scan.png'));
    camera.code!('https://example.com/');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('该二维码不是 Tap-Code 的配对二维码'), findsOneWidget);
    await expectLater(find.byType(QrScanPage), matchesGoldenFile('goldens/qr_scan_wrong.png'));
    // 2.4 秒後提示收起。
    await tester.pump(const Duration(milliseconds: 2500));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('该二维码不是 Tap-Code 的配对二维码'), findsNothing);
    expect(result, isEmpty);
    camera.code!(_url);
    // 同一格又讀到一次：只關一次。
    camera.code!(_url);
    await tester.pumpAndSettle();
    expect(result, [(address: 'https://tap.example.com', code: _code)]);
    expect(find.byType(QrScanPage), findsNothing);
  });

  testWidgets('深色全螢幕（掃碼、圖片標注）把系統狀態列換成淺色字', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(const DarkScreen(child: SizedBox.expand()), Brightness.light));
    final region = tester.widget<AnnotatedRegion<SystemUiOverlayStyle>>(
      find.byType(AnnotatedRegion<SystemUiOverlayStyle>).last,
    );
    expect(region.value, systemOverlayStyle(dark: true));
    expect(region.value.statusBarIconBrightness, Brightness.light);
  });

  testWidgets('取消：關上，什麼都不傳回', (tester) async {
    final result = <PairLink?>[];
    await _openScan(tester, result);
    await tester.tap(find.bySemanticsLabel('取消'));
    await tester.pumpAndSettle();
    expect(result, [null]);
  });

  testWidgets('相機不能用：寫明原因，「改为输入配对码」關上', (tester) async {
    final result = <PairLink?>[];
    final camera = await _openScan(tester, result);
    camera.problem!(cameraProblem(MobileScannerErrorCode.permissionDenied, null));
    await tester.pump();
    await tester.pump();
    expect(find.text('无法使用相机。请在系统设置中允许 Tap-Code 访问相机。'), findsOneWidget);
    expect(find.text('对准已登录设备上「扫码登录新设备」的二维码'), findsNothing);
    await expectLater(find.byType(QrScanPage), matchesGoldenFile('goldens/qr_scan_denied.png'));
    await tester.tap(find.bySemanticsLabel('改为输入配对码'));
    await tester.pumpAndSettle();
    expect(result, [null]);
  });

  testWidgets('登入頁：不能掃碼時沒有「扫描二维码」', (tester) async {
    await phone(tester);
    await tester.pumpWidget(wrap(LoginPage(onConnect: (_, _) {}), Brightness.light));
    await tester.pumpAndSettle();
    await tester.tap(find.text('用配对码登录'));
    await tester.pumpAndSettle();
    expect(find.text('扫描二维码'), findsNothing);
  });

  testWidgets('登入頁「用配对码登录」：掃到配對網址就填好網址、帶著配對碼接著配對；取消回到訪問憑據', (tester) async {
    final calls = _fakeScanner((address: 'https://tap.example.com', code: _code));
    await phone(tester);
    await tester.pumpWidget(wrap(LoginPage(onConnect: (_, _) {}), Brightness.light));
    await tester.pumpAndSettle();
    await tester.tap(find.text('用配对码登录'));
    await tester.pumpAndSettle();
    expect(find.text('扫描二维码'), findsOneWidget);
    await expectLater(find.byType(LoginPage), matchesGoldenFile('goldens/login_pair_scan_light.png'));
    await tester.tap(find.bySemanticsLabel('扫描二维码'));
    await tester.pump();
    expect(calls, [0]);
    final pairing = tester.widget<PairPhone>(find.byType(PairPhone));
    expect((pairing.address, pairing.code), ('https://tap.example.com', _code));
    // 測試的 HttpClient 一律回 400：認領失敗，寫出錯誤。
    await tester.pumpAndSettle();
    await tester.tap(find.text('改用访问凭据登录'));
    await tester.pumpAndSettle();
    expect(find.text('访问凭据'), findsOneWidget);
    expect(find.byType(PairPhone), findsNothing);
  });

  testWidgets('登入頁：掃碼取消時留在填配對碼的那一頁', (tester) async {
    _fakeScanner(null);
    await phone(tester);
    await tester.pumpWidget(wrap(LoginPage(onConnect: (_, _) {}), Brightness.light));
    await tester.pumpAndSettle();
    await tester.tap(find.text('用配对码登录'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('扫描二维码'));
    await tester.pumpAndSettle();
    expect(find.byType(PairPhone), findsNothing);
    expect(find.text('配对码'), findsOneWidget);
  });

  testWidgets('设置「添加服务器」：掃到就把網址與配對碼交給本機，接著核對數字', (tester) async {
    _fakeScanner((address: 'https://tap.example.com', code: _code));
    final opened = await openServers(tester);
    final api = opened.workspace.api;
    api.extra = (method, path, body) => switch ((method, path)) {
      ('POST', '/servers') => {
        'id': 'r9',
        'pairing': {'check': '4821', 'expiresAt': DateTime(2100).millisecondsSinceEpoch, 'by': 'nas02'},
      },
      ('GET', '/servers/r9') => {
        'id': 'r9',
        'name': 'nas02',
        'url': 'https://tap.example.com/',
        'state': 'pairing',
        'pairing': {'check': '4821', 'expiresAt': DateTime(2100).millisecondsSinceEpoch, 'by': 'nas02'},
      },
      ('DELETE', '/servers/r9/pairing') => <String, Object?>{},
      _ => null,
    };
    await tester.tap(find.bySemanticsLabel(RegExp(r'^添加服务器')));
    await tester.pumpAndSettle();
    // 等待確認時轉著圈：不用 pumpAndSettle。
    await tester.ensureVisible(find.text('扫描二维码'));
    await tester.tap(find.text('扫描二维码'));
    await tester.pump();
    await tester.pump();
    final post = api.requests.where((request) => request.$1 == 'POST' && request.$2 == '/servers').single;
    expect(post.$3, {'url': 'https://tap.example.com', 'code': _code});
    expect(find.bySemanticsLabel('核对数字 4821'), findsOneWidget);
    // 收掉那一頁：停止輪詢、取消這次配對。
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('设置「直接连接服务器」：掃到就填好網址，帶著配對碼接著配對', (tester) async {
    _fakeScanner((address: 'https://tap.example.com', code: _code));
    await openSavedServers(tester);
    await tester.tap(find.bySemanticsLabel(RegExp(r'^直接连接服务器')));
    await tester.pumpAndSettle();
    expect(find.text('扫描二维码'), findsOneWidget);
    await tester.ensureVisible(find.text('扫描二维码'));
    await tester.tap(find.text('扫描二维码'));
    await tester.pump();
    await tester.pump();
    final pairing = tester.widget<PairPhone>(find.byType(PairPhone));
    expect((pairing.address, pairing.code), ('https://tap.example.com', _code));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
  });

  group('版本化 App link（第 8.4 節 base64url JSON）掃碼整合', () {
    final pin = encodeSpkiSha256Base64Url(List<int>.generate(32, (i) => (i * 5 + 1) & 0xff));
    final fixedNow = DateTime.utc(2026, 12, 7, 12, 0);
    final futureMs = DateTime.utc(2100, 1, 1).millisecondsSinceEpoch;
    final pastMs = fixedNow.subtract(const Duration(seconds: 10)).millisecondsSinceEpoch;

    String appLink(Map<String, Object?> payload) {
      final encoded = base64UrlEncode(utf8.encode(jsonEncode(payload))).replaceAll('=', '');
      return 'tapcode://pair#$encoded';
    }

    testWidgets('掃到過期的 schemaVersion=1 App link 顯示「配对码已过期，请重新生成」且不關閉', (tester) async {
      final camera = _Camera();
      final got = <PairingAppLink>[];
      await phone(tester);
      await tester.pumpWidget(
        wrap(QrScanPage(camera: camera.build, appLinkOnly: true, now: fixedNow, onAppLink: got.add), Brightness.light),
      );
      camera.code!(
        appLink({
          'schemaVersion': 1,
          'backendId': 'srv-1',
          'route': 'nearby',
          'authority': '192.168.1.24:3443',
          'spkiSha256': pin,
          'code': _code,
          'expiresAt': pastMs,
        }),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('配对码已过期，请重新生成'), findsOneWidget);
      expect(got, isEmpty);
      await tester.pump(const Duration(milliseconds: 2500));
    });

    testWidgets('appLinkOnly 模式掃到合法 nearby App link 回傳完整 PairingAppLink，拒絕舊 QR 與超大 expiresAt', (tester) async {
      final camera = _Camera();
      final got = <PairingAppLink>[];
      await phone(tester);
      await tester.pumpWidget(
        wrap(QrScanPage(camera: camera.build, appLinkOnly: true, now: fixedNow, onAppLink: got.add), Brightness.light),
      );
      // 舊 QR 沒有 LAN pin，不得在附近掃碼入口放行。
      camera.code!(_url);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('该二维码不是 Tap-Code 的配对二维码'), findsOneWidget);
      expect(got, isEmpty);

      // 超大 expiresAt 不得拋出 RangeError，應回錯誤提示。
      camera.code!(
        appLink({
          'schemaVersion': 1,
          'backendId': 'srv-1',
          'route': 'nearby',
          'authority': '192.168.1.24:3443',
          'spkiSha256': pin,
          'code': _code,
          'expiresAt': 9000000000000000,
        }),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('该二维码不是 Tap-Code 的配对二维码'), findsOneWidget);
      expect(got, isEmpty);

      camera.code!(
        appLink({
          'schemaVersion': 1,
          'backendId': 'srv-1',
          'route': 'nearby',
          'authority': '192.168.1.24:3443',
          'spkiSha256': pin,
          'code': _code,
          'expiresAt': futureMs,
          'unknownOpt': 1,
        }),
      );
      await tester.pump();
      expect(got, hasLength(1));
      expect(got.single.route, PairingAppLinkRoute.nearby);
      expect(got.single.spkiSha256, pin);
      expect(got.single.code, _code);
      await tester.pump(const Duration(milliseconds: 2500));
    });

    testWidgets('正式版發佈閘門關閉時，舊 scanPairLink 入口不改文案、不降級、不拋例外且保留舊 QR', (tester) async {
      expect(connectBridge.capabilities.any, isFalse);
      final result = <PairLink?>[];
      final camera = await _openScan(tester, result);

      // 過期的新版 App link 在閘門關閉時仍維持原舊版提示，不洩漏新流程文案。
      camera.code!(
        appLink({
          'schemaVersion': 1,
          'backendId': 'srv-1',
          'route': 'nearby',
          'authority': '192.168.1.24:3443',
          'spkiSha256': pin,
          'code': _code,
          'expiresAt': pastMs,
        }),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(result, isEmpty);
      expect(find.text('该二维码不是 Tap-Code 的配对二维码'), findsOneWidget);
      expect(find.text('配对码已过期，请重新生成'), findsNothing);

      // 合法 nearby App link 與超大 expiresAt 都不降級也不拋例外。
      camera.code!(
        appLink({
          'schemaVersion': 1,
          'backendId': 'srv-1',
          'route': 'nearby',
          'authority': '192.168.1.24:3443',
          'spkiSha256': pin,
          'code': _code,
          'expiresAt': futureMs,
        }),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(result, isEmpty);
      expect(find.text('该二维码不是 Tap-Code 的配对二维码'), findsOneWidget);

      // 接著掃舊 QR 仍照常通過。
      camera.code!(_url);
      await tester.pumpAndSettle();
      expect(result, [(address: 'https://tap.example.com', code: _code)]);
    });

    testWidgets('能力開放但入口無 onAppLink 時，掃到合法 v1 連結顯示明確引導提示、不降級', (tester) async {
      addTearDown(() => debugConnectBridge = null);
      debugConnectBridge = FakeConnectBridge();
      final result = <PairLink?>[];
      final camera = await _openScan(tester, result);

      camera.code!(
        appLink({
          'schemaVersion': 1,
          'backendId': 'srv-1',
          'route': 'nearby',
          'authority': '192.168.1.24:3443',
          'spkiSha256': pin,
          'code': _code,
          'expiresAt': futureMs,
        }),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(result, isEmpty);
      expect(find.text('请在「附近服务器」或对应连接引导中扫描此二维码'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 2500));
    });
  });
}
