// iOS 開發版應用內直連自建 HTTPS 簽名服務更新的純邏輯、安全約束、完整狀態流轉與手機淺／深色截圖測試。
import 'dart:async' show Completer;
import 'dart:convert';
import 'dart:io' show Directory, File, Platform;
import 'dart:ui' as ui;

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart' show TapGestureRecognizer;
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:tap_code/logic/ios_signer_update.dart';
import 'package:tap_code/logic/ios_update_source.dart';
import 'package:tap_code/logic/update.dart' show ClientRelease;
import 'package:tap_code/pages/settings/settings.dart' show SettingsScroll;
import 'package:tap_code/pages/settings/update_page.dart';
import 'package:tap_code/platform/open_url.dart' show urlLauncher;
import 'package:tap_code/state/direct_client_updater.dart';
import 'package:tap_code/state/notice_feeds.dart' show debugClientBuild, debugClientVersion;
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart' show UiScale;

import 'login_test.dart' show phone, wrap;
import 'settings_test.dart' show tapText;
import 'test_now.dart';

class _MockHttpClient extends http.BaseClient {
  _MockHttpClient(this._handler);

  final Future<http.StreamedResponse> Function(http.BaseRequest request) _handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) => _handler(request);
}

http.StreamedResponse _jsonResp(
  http.BaseRequest req,
  Object body, {
  int status = 200,
  Map<String, String> headers = const {},
}) => http.StreamedResponse(
  Stream.value(utf8.encode(jsonEncode(body))),
  status,
  headers: {'content-type': 'application/json; charset=utf-8', ...headers},
  request: req,
);

ClientRelease _devIpaRelease(String version, int build) => ClientRelease(
  platform: 'ios',
  build: build,
  version: version,
  channel: 'dev',
  name: 'Tap-Code-$version-ios-unsigned.ipa',
  url: 'https://github.com/example/tap-code/releases/download/app-$version/Tap-Code-$version-ios-unsigned.ipa',
  page: 'https://github.com/example/tap-code/releases/tag/app-$version',
);

List<Uri> _setupEnv({
  TargetPlatform platform = TargetPlatform.iOS,
  bool isWeb = false,
  String ownVersion = 'dev-0.0.31',
  String build = '450',
  bool launchResult = true,
  Future<http.StreamedResponse> Function(http.BaseRequest req)? onHttp,
}) {
  DirectClientUpdater.debugReset();
  debugDefaultTargetPlatformOverride = platform;
  debugClientAboutIsWeb = isWeb;
  debugClientBuild = build;
  debugClientVersion = ownVersion;

  final prevLauncher = urlLauncher;
  final prevProber = debugIosSigningSourceProber;
  final prevHttp = IosSignerClient.debugHttpClientFactory;
  final launched = <Uri>[];

  urlLauncher = (uri) async {
    launched.add(uri);
    return launchResult;
  };
  debugIosSigningSourceProber = (_) async => IosSigningSourceProbeResult.available;
  if (onHttp != null) {
    IosSignerClient.debugHttpClientFactory = () => _MockHttpClient(onHttp);
  }

  addTearDown(() {
    DirectClientUpdater.debugReset();
    debugDefaultTargetPlatformOverride = null;
    debugClientAboutIsWeb = null;
    debugClientBuild = null;
    debugClientVersion = null;
    urlLauncher = prevLauncher;
    debugIosSigningSourceProber = prevProber;
    IosSignerClient.debugHttpClientFactory = prevHttp;
  });

  return launched;
}

Future<void> _pumpAbout(
  WidgetTester tester, {
  required Prefs prefs,
  required Servers servers,
  Brightness brightness = Brightness.light,
}) async {
  await phone(tester);
  await tester.pumpWidget(
    wrap(
      SettingsScroll(
        child: ClientAboutPage(prefs: prefs, servers: servers, standalone: true),
      ),
      brightness,
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 200));
}

Future<void> _enterInput(WidgetTester tester, Key boxKey, String value) async {
  final field = find.descendant(of: find.byKey(boxKey), matching: find.byType(CupertinoTextField));
  await tester.ensureVisible(field);
  await tester.enterText(field, value);
  await tester.pump();
}

void main() {
  group('純邏輯與安全約束', () {
    test('formatIosSignerCurrentVersion：補齊 app- 前綴，已有前綴時不重複', () {
      expect(formatIosSignerCurrentVersion(''), isNull);
      expect(formatIosSignerCurrentVersion('dev-0.0.31'), 'app-dev-0.0.31');
      expect(formatIosSignerCurrentVersion('app-dev-0.0.31'), 'app-dev-0.0.31');
    });

    test('formatIosSignerPhase：服務的每個階段都有自己的說明，未知階段不顯示原文代碼', () {
      final texts = [
        for (final phase in const ['queue', 'preparing', 'downloading', 'signing', 'packaging', 'uploading'])
          formatIosSignerPhase(phase),
      ];
      expect(texts.toSet().length, texts.length);
      expect(texts, everyElement(isNot(matches(RegExp('[a-z]')))));
      expect(formatIosSignerPhase('new_phase'), isNot(contains('new_phase')));
      expect(formatIosSignerPhase('queue', estimatedSeconds: 30), endsWith('（预计约 30 秒）'));
    });

    test('normalizeIosSignerBaseUrl：只接受 HTTPS，拒絕 HTTP、帳密、查詢參數與片段並去掉尾斜線', () {
      expect(normalizeIosSignerBaseUrl('https://sign.example.com/').toString(), 'https://sign.example.com');
      expect(
        normalizeIosSignerBaseUrl('https://Sign.Example.com:8443/sub/').toString(),
        'https://sign.example.com:8443/sub',
      );
      expect(
        () => normalizeIosSignerBaseUrl('http://sign.example.com'),
        throwsA(isA<IosSignerException>().having((e) => e.kind, 'kind', IosSignerErrorKind.address)),
      );
      expect(
        () => normalizeIosSignerBaseUrl('https://user:pass@sign.example.com'),
        throwsA(isA<IosSignerException>().having((e) => e.kind, 'kind', IosSignerErrorKind.address)),
      );
      expect(
        () => normalizeIosSignerBaseUrl('https://sign.example.com?token=1'),
        throwsA(isA<IosSignerException>().having((e) => e.kind, 'kind', IosSignerErrorKind.address)),
      );
    });

    test('validateIosInstallUrl：只接受 itms-services:// 且清單網址必須是同一個服務的 HTTPS 主機與連接埠', () {
      final base = normalizeIosSignerBaseUrl('https://sign.example.com');
      const valid =
          'itms-services://?action=download-manifest&url=https%3A%2F%2Fsign.example.com%2Fv2%2Fmanifest%2Fabc.plist';
      expect(validateIosInstallUrl(valid, serviceBaseUri: base).scheme, 'itms-services');

      // 非 itms-services 協定拒絕。
      expect(
        () => validateIosInstallUrl('https://sign.example.com/v2/manifest/abc.plist', serviceBaseUri: base),
        throwsA(isA<IosSignerException>()),
      );
      // 清單主機不同拒絕。
      expect(
        () => validateIosInstallUrl(
          'itms-services://?action=download-manifest&url=https%3A%2F%2Fother.example.com%2Fabc.plist',
          serviceBaseUri: base,
        ),
        throwsA(isA<IosSignerException>()),
      );
      // 清單降級為 HTTP 拒絕。
      expect(
        () => validateIosInstallUrl(
          'itms-services://?action=download-manifest&url=http%3A%2F%2Fsign.example.com%2Fabc.plist',
          serviceBaseUri: base,
        ),
        throwsA(isA<IosSignerException>()),
      );
      // 連接埠不同拒絕。
      expect(
        () => validateIosInstallUrl(
          'itms-services://?action=download-manifest&url=https%3A%2F%2Fsign.example.com%3A8443%2Fabc.plist',
          serviceBaseUri: base,
        ),
        throwsA(isA<IosSignerException>()),
      );
    });

    test('跨主機重新導向時拒絕跟隨，絕不把訪問權杖送到其他主機', () async {
      final seenHostsWithAuth = <String>[];
      final prev = IosSignerClient.debugHttpClientFactory;
      addTearDown(() => IosSignerClient.debugHttpClientFactory = prev);

      IosSignerClient.debugHttpClientFactory = () => _MockHttpClient((req) async {
        if (req.headers.containsKey('Authorization')) {
          seenHostsWithAuth.add(req.url.host);
        }
        if (req.url.path == '/health') {
          return _jsonResp(req, {
            'ok': true,
            'contract': 'v2',
            'capabilities': ['install'],
          });
        }
        if (req.url.path == '/v2/projects') {
          return _jsonResp(
            req,
            const {},
            status: 302,
            headers: const {'location': 'https://evil.example.org/v2/projects'},
          );
        }
        return _jsonResp(req, {'error': 'unexpected'}, status: 500);
      });

      await expectLater(
        () => IosSignerClient.verifySetup(rawUrl: 'https://sign.example.com', rawToken: 'sec_tok_123'),
        throwsA(isA<IosSignerException>().having((e) => e.kind, 'kind', IosSignerErrorKind.address)),
      );
      expect(seenHostsWithAuth, ['sign.example.com']);
    });

    test('已知的失敗代碼改寫成說明，未知的代碼顯示服務訊息且去除權杖', () async {
      const secret = 'sec_tok_456';
      final prev = IosSignerClient.debugHttpClientFactory;
      addTearDown(() => IosSignerClient.debugHttpClientFactory = prev);
      var status = 200;
      var body = const <String, Object?>{};
      IosSignerClient.debugHttpClientFactory = () =>
          _MockHttpClient((req) async => _jsonResp(req, body, status: status));
      Future<IosSignerInstallResult> request() => IosSignerClient.checkOrInstall(
        baseUrl: 'https://sign.example.com',
        token: secret,
        projectId: 'tap-dev',
        ownVersion: 'dev-0.0.31',
        start: true,
      );
      Matcher failsWith(Matcher message) =>
          throwsA(isA<IosSignerException>().having((e) => e.message, 'message', message));

      body = const {'state': 'failed', 'code': 'source_unavailable', 'message': 'GitHub asset unavailable: HTTP 401'};
      expect((await request()).message, iosSignerFailureText('source_unavailable'));
      body = const {'state': 'failed', 'code': 'signing_failed', 'message': 'codesign rejected $secret'};
      expect((await request()).message, 'codesign rejected ***');

      status = 409;
      body = const {'error': 'no_published_version', 'message': 'project has no published version'};
      await expectLater(request, failsWith(equals(iosSignerFailureText('no_published_version')!)));
      status = 500;
      body = const {'error': 'unexpected', 'message': 'internal $secret'};
      await expectLater(request, failsWith(equals('internal ***')));
      body = const {'error': 'unexpected'};
      await expectLater(request, failsWith(contains('HTTP 500')));
    });
  });

  group('顯示條件：非 iOS 或非開發版建置時完全不出現', () {
    testWidgets('iOS 正式版、iOS 預覽版（即使使用者切換選單到開發版）、Android 開發版、網頁版均不顯示', (tester) async {
      // 1. iOS 預覽版建置，但使用者把選單切到 dev：App 自身不是 dev，不顯示。
      _setupEnv(platform: TargetPlatform.iOS, ownVersion: 'pre-0.1.9');
      var prefs = Prefs.memory({
        'clientDevEnabled': true,
        'clientDevRepo': 'example/tap-code',
        'clientUpdateChannel': 'dev',
      });
      var servers = Servers(MemoryStore(null, null, 'ghp_dev'));
      await servers.load();
      await _pumpAbout(tester, prefs: prefs, servers: servers);
      expect(find.byKey(const ValueKey('ios-signer-pane')), findsNothing);
      expect(find.text('设置签名服务'), findsNothing);
      servers.dispose();
      prefs.dispose();

      // 2. iOS 正式版建置：不顯示。
      _setupEnv(platform: TargetPlatform.iOS, ownVersion: '0.2');
      prefs = Prefs.memory({'clientUpdateChannel': 'stable'});
      servers = Servers(MemoryStore());
      await servers.load();
      await _pumpAbout(tester, prefs: prefs, servers: servers);
      expect(find.byKey(const ValueKey('ios-signer-pane')), findsNothing);
      servers.dispose();
      prefs.dispose();

      // 3. Android 開發版建置：不顯示。
      _setupEnv(platform: TargetPlatform.android, ownVersion: 'dev-0.0.31');
      prefs = Prefs.memory({'clientUpdateChannel': 'dev'});
      servers = Servers(MemoryStore());
      await servers.load();
      await _pumpAbout(tester, prefs: prefs, servers: servers);
      expect(find.byKey(const ValueKey('ios-signer-pane')), findsNothing);
      servers.dispose();
      prefs.dispose();

      // 4. iOS 網頁版（開發版版本號）：不顯示。
      _setupEnv(platform: TargetPlatform.iOS, isWeb: true, ownVersion: 'dev-0.0.31');
      expect(
        isIosDevInAppUpdateSupported(isWeb: true, platform: TargetPlatform.iOS, ownVersion: 'dev-0.0.31'),
        isFalse,
      );

      // 5. iOS 開發版建置（即使選單切去看預覽版）：依 App 自身頻道仍顯示。
      _setupEnv(platform: TargetPlatform.iOS, ownVersion: 'dev-0.0.31');
      prefs = Prefs.memory({'clientUpdateChannel': 'preview'});
      servers = Servers(MemoryStore());
      await servers.load();
      await _pumpAbout(tester, prefs: prefs, servers: servers);
      expect(find.byKey(const ValueKey('ios-signer-pane')), findsOneWidget);
      expect(find.byKey(const ValueKey('ios-signer-setup-btn')), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      servers.dispose();
      prefs.dispose();
    });
  });

  group('設定簽名服務：推入頁、位址錯誤、權杖錯誤、離線、服務過舊、專案選擇、憑據隔離與清除設置', () {
    testWidgets('未設定時開啟右側推入頁；分別提示位址、網路、服務過舊與權杖問題，錯誤訊息不洩漏權杖', (tester) async {
      const secret = 'secret_client_token_999';
      var mode = 'not_signer';
      final hosts = <String>[];
      _setupEnv(
        ownVersion: 'dev-0.0.31',
        onHttp: (req) async {
          hosts.add(req.url.host);
          if (mode == 'offline') throw Exception('network down $secret');
          if (req.url.path == '/health') {
            if (mode == 'not_signer') return _jsonResp(req, {'hello': 'world'});
            if (mode == 'old_signer') return _jsonResp(req, {'ok': true, 'contract': 'v2', 'capabilities': const []});
            return _jsonResp(req, {
              'ok': true,
              'contract': 'v2',
              'capabilities': ['install', 'builds'],
            });
          }
          if (req.url.path == '/v2/projects') {
            if (mode == 'bad_token') return _jsonResp(req, {'error': 'unauthorized $secret'}, status: 401);
            return _jsonResp(req, {
              'projects': [
                {'id': 'tap-dev', 'name': 'Tap Code Dev', 'bundle_id': 'com.tap-code.ios'},
              ],
            });
          }
          if (req.url.path == '/v2/projects/tap-dev/install') {
            return _jsonResp(req, {
              'state': 'up_to_date',
              'order': 'same',
              'target': {'version_id': 'v31', 'version': 'app-dev-0.0.31', 'size': 42000000},
            });
          }
          return _jsonResp(req, {'error': 'not_found'}, status: 404);
        },
      );

      final prefs = Prefs.memory({'clientUpdateChannel': 'dev'});
      final store = MemoryStore();
      final servers = Servers(store);
      await servers.load();

      await _pumpAbout(tester, prefs: prefs, servers: servers);
      expect(find.byKey(const ValueKey('ios-signer-setup-btn')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('ios-signer-setup-btn')));
      await tester.pumpAndSettle();
      // 手機採用右側推入整頁（頂欄帶左上角「返回」），不使用底部彈層。
      expect(find.bySemanticsLabel('返回'), findsOneWidget);

      // 1. HTTP 非 HTTPS 位址：本地立即攔截並指出位址問題。
      await _enterInput(tester, const ValueKey('ios-signer-url-input'), 'http://sign.example.com');
      await _enterInput(tester, const ValueKey('ios-signer-token-input'), secret);
      await tester.tap(find.byKey(const ValueKey('ios-signer-save-btn')));
      await tester.pumpAndSettle();
      expect(find.textContaining('服务地址有误：签名服务地址必须使用 HTTPS'), findsOneWidget);

      // 2. HTTPS 位址但不是簽名服務。
      await _enterInput(tester, const ValueKey('ios-signer-url-input'), 'https://sign.example.com/');
      await tester.tap(find.byKey(const ValueKey('ios-signer-save-btn')));
      await tester.pumpAndSettle();
      expect(find.textContaining('服务地址有误：该地址不是受支持的签名服务'), findsOneWidget);

      // 3. 離線／網路失敗（且不洩漏例外裡的 secret）。
      mode = 'offline';
      await tester.tap(find.byKey(const ValueKey('ios-signer-save-btn')));
      await tester.pumpAndSettle();
      final errText1 = tester.widget<Text>(
        find.descendant(of: find.byKey(const ValueKey('ios-signer-setup-error')), matching: find.byType(Text)),
      );
      expect(errText1.data, contains('网络连接问题'));
      expect(errText1.data, isNot(contains(secret)));

      // 4. 服務過舊（缺少 install 能力）。
      mode = 'old_signer';
      await tester.tap(find.byKey(const ValueKey('ios-signer-save-btn')));
      await tester.pumpAndSettle();
      expect(find.text('签名服务版本过旧，请先更新'), findsOneWidget);

      // 5. 權杖無效（401）。
      mode = 'bad_token';
      await tester.tap(find.byKey(const ValueKey('ios-signer-save-btn')));
      await tester.pumpAndSettle();
      final errText2 = tester.widget<Text>(
        find.descendant(of: find.byKey(const ValueKey('ios-signer-setup-error')), matching: find.byType(Text)),
      );
      expect(errText2.data, contains('访问令牌有误'));
      expect(errText2.data, isNot(contains(secret)));
      expect(await store.loadIosSignerToken(), isNull);

      // 6. 唯一 com.tap-code.ios 專案：自動選定並儲存，權杖只存 ServerStore、不進 Prefs，畫面不回顯權杖。
      mode = 'ok';
      await tester.tap(find.byKey(const ValueKey('ios-signer-save-btn')));
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('返回'), findsNothing);
      expect(prefs.iosSignerUrl, 'https://sign.example.com');
      expect(prefs.iosSignerProjectId, 'tap-dev');
      expect(jsonEncode(prefs.debugValues()), isNot(contains(secret)));
      expect(await store.loadIosSignerToken(), secret);
      expect(find.textContaining(secret), findsNothing);
      expect(find.text('当前已是最新开发版（app-dev-0.0.31）'), findsOneWidget);

      // 重新打開「更改设置」時，權杖輸入框為空，不回顯已存權杖。
      await tester.tap(find.byKey(const ValueKey('ios-signer-edit-btn')));
      await tester.pumpAndSettle();
      final tokenField = tester.widget<CupertinoTextField>(
        find.descendant(
          of: find.byKey(const ValueKey('ios-signer-token-input')),
          matching: find.byType(CupertinoTextField),
        ),
      );
      expect(tokenField.controller?.text, isEmpty);

      // 換成其他主機但沒有重新輸入權杖：不送出任何請求，提示重新輸入。
      final sentBefore = hosts.length;
      await _enterInput(tester, const ValueKey('ios-signer-url-input'), 'https://other.example.com');
      await tester.tap(find.byKey(const ValueKey('ios-signer-save-btn')));
      await tester.pumpAndSettle();
      expect(find.text('访问令牌有误：服务地址已更改，请重新输入访问令牌'), findsOneWidget);
      expect(hosts.length, sentBefore);
      expect(hosts, everyElement('sign.example.com'));
      expect(prefs.iosSignerUrl, 'https://sign.example.com');
      await tester.tap(find.byKey(const ValueKey('ios-signer-cancel-btn')));
      await tester.pumpAndSettle();

      // 7. 「清除设置」：同時清掉 Prefs 與系統憑據庫權杖，回到未設定狀態。
      await tester.tap(find.byKey(const ValueKey('ios-signer-clear-btn')));
      await tester.pumpAndSettle();
      expect(prefs.iosSignerUrl, isEmpty);
      expect(prefs.iosSignerProjectId, isEmpty);
      expect(await store.loadIosSignerToken(), isNull);
      expect(find.byKey(const ValueKey('ios-signer-setup-btn')), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      servers.dispose();
      prefs.dispose();
    });

    testWidgets('沒有或有多個 com.tap-code.ios 專案時列出清單供使用者選擇並記住選擇', (tester) async {
      _setupEnv(
        ownVersion: 'dev-0.0.31',
        onHttp: (req) async {
          if (req.url.path == '/health') {
            return _jsonResp(req, {
              'ok': true,
              'contract': 'v2',
              'capabilities': ['install'],
            });
          }
          if (req.url.path == '/v2/projects') {
            return _jsonResp(req, {
              'projects': [
                {'id': 'tap-a', 'name': 'Tap Alpha', 'bundle_id': 'com.tap-code.ios'},
                {'id': 'tap-b', 'name': 'Tap Beta', 'bundle_id': 'com.tap-code.ios'},
              ],
            });
          }
          if (req.url.path == '/v2/projects/tap-b/install') {
            return _jsonResp(req, {
              'state': 'up_to_date',
              'order': 'same',
              'target': {'version_id': 'v31', 'version': 'app-dev-0.0.31', 'size': 40000000},
            });
          }
          return _jsonResp(req, {'error': 'unexpected'}, status: 404);
        },
      );

      final prefs = Prefs.memory({'clientUpdateChannel': 'dev'});
      final servers = Servers(MemoryStore());
      await servers.load();

      await _pumpAbout(tester, prefs: prefs, servers: servers);
      await tester.tap(find.byKey(const ValueKey('ios-signer-setup-btn')));
      await tester.pumpAndSettle();

      await _enterInput(tester, const ValueKey('ios-signer-url-input'), 'https://sign.example.com');
      await _enterInput(tester, const ValueKey('ios-signer-token-input'), 'tok_multi');
      await tester.tap(find.byKey(const ValueKey('ios-signer-save-btn')));
      await tester.pumpAndSettle();

      // 停留在設定頁列出兩個專案供選擇。
      expect(find.text('选择签名项目'), findsOneWidget);
      expect(find.byKey(const ValueKey('ios-signer-project-tap-a')), findsOneWidget);
      expect(find.byKey(const ValueKey('ios-signer-project-tap-b')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('ios-signer-project-tap-b')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('ios-signer-confirm-project-btn')));
      await tester.pumpAndSettle();

      expect(prefs.iosSignerProjectId, 'tap-b');
      expect(prefs.iosSignerProjectName, 'Tap Beta');
      expect(find.textContaining('sign.example.com · Tap Beta'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      servers.dispose();
      prefs.dispose();
    });
  });

  group('更新、輪詢、離開與接續、失敗重試、提前簽好與安裝連結校驗', () {
    testWidgets('完整狀態流轉：送完整 app-dev-* 標籤且不帶識別碼或鑰匙圈群組；每 5 秒輪詢、離開停止、回來接續；每次按安裝重新取連結並校驗主機', (tester) async {
      final installBodies = <Map<String, dynamic>>[];
      var serverState = 'available';
      var installSeq = 0;
      var badInstallHost = false;

      final launched = _setupEnv(
        ownVersion: 'dev-0.0.31',
        onHttp: (req) async {
          if (req.url.path == '/health') {
            return _jsonResp(req, {
              'ok': true,
              'contract': 'v2',
              'capabilities': ['install'],
            });
          }
          if (req.url.path == '/v2/projects/tap-dev/install') {
            final decoded = jsonDecode(req is http.Request ? req.body : '{}') as Map<String, dynamic>;
            installBodies.add(decoded);
            if (decoded['start'] == true && serverState == 'available') {
              serverState = 'preparing';
            }
            if (serverState == 'available') {
              return _jsonResp(req, {
                'state': 'available',
                'order': 'newer',
                'target': {
                  'version_id': 'v32',
                  'version': 'app-dev-0.0.32',
                  'published_at': '2026-12-30T14:20:00Z',
                  'size': 45088768,
                  'notes': '修正终端选字与移动端对话缩影布局。',
                },
              });
            }
            if (serverState == 'preparing') {
              return _jsonResp(req, {
                'state': 'preparing',
                'order': 'newer',
                'job_id': 'job_1',
                'phase': 'signing',
                'estimated_seconds': 25,
                'target': {
                  'version_id': 'v32',
                  'version': 'app-dev-0.0.32',
                  'published_at': '2026-12-30T14:20:00Z',
                  'size': 45088768,
                  'notes': '修正终端选字与移动端对话缩影布局。',
                },
              });
            }
            if (serverState == 'failed') {
              return _jsonResp(req, {
                'state': 'failed',
                'order': 'newer',
                'code': 'runner_failed',
                'message': '描述文件已过期，请在签名服务控制台更新',
                'target': {'version_id': 'v32', 'version': 'app-dev-0.0.32', 'size': 45088768},
              });
            }
            installSeq++;
            final manifestHost = badInstallHost ? 'other.example.org' : 'sign.example.com';
            final manifestUrl = Uri.encodeQueryComponent('https://$manifestHost/v2/manifest/v32-$installSeq.plist');
            return _jsonResp(req, {
              'state': 'ready',
              'order': 'newer',
              'install_url': 'itms-services://?action=download-manifest&url=$manifestUrl',
              'expires_at': '2026-12-30T14:35:00Z',
              'target': {
                'version_id': 'v32',
                'version': 'app-dev-0.0.32',
                'published_at': '2026-12-30T14:20:00Z',
                'size': 45088768,
                'notes': '修正终端选字与移动端对话缩影布局。',
              },
            });
          }
          return _jsonResp(req, {'error': 'not_found'}, status: 404);
        },
      );

      final prefs = Prefs.memory({
        'clientUpdateChannel': 'dev',
        'iosSignerUrl': 'https://sign.example.com',
        'iosSignerProjectId': 'tap-dev',
        'iosSignerProjectName': 'Tap Code',
      });
      final servers = Servers(MemoryStore(null, null, null, 'tok_live'));
      await servers.load();

      await _pumpAbout(tester, prefs: prefs, servers: servers);

      // 1. 檢查更新：確認送出完整標籤 app-dev-0.0.31 且不帶任何識別碼或鑰匙圈群組欄位。
      expect(installBodies, hasLength(1));
      expect(installBodies.single, {'current_version': 'app-dev-0.0.31', 'start': false});
      expect(installBodies.single.keys, unorderedEquals(['current_version', 'start']));
      expect(find.text('目标版本 app-dev-0.0.32'), findsOneWidget);
      expect(find.text('修正终端选字与移动端对话缩影布局。'), findsOneWidget);
      expect(find.byKey(const ValueKey('ios-signer-update-btn')), findsOneWidget);

      // 2. 點擊「更新」進入簽名中，每 5 秒輪詢一次。
      await tester.tap(find.byKey(const ValueKey('ios-signer-update-btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(installBodies.last, {'current_version': 'app-dev-0.0.31', 'start': true});
      expect(find.byKey(const ValueKey('ios-signer-preparing-row')), findsOneWidget);
      expect(find.textContaining('正在签名安装包…（预计约 25 秒）'), findsOneWidget);

      final countBeforePoll = installBodies.length;
      await tester.pump(const Duration(seconds: 5));
      await tester.pump(const Duration(milliseconds: 100));
      expect(installBodies.length, countBeforePoll + 1);

      // 3. 離開至背景（paused）：輪詢立即停止，經過 15 秒也不發請求；回到前景（resumed）立即接續查詢。
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      final countWhilePaused = installBodies.length;
      await tester.pump(const Duration(seconds: 15));
      expect(installBodies.length, countWhilePaused);

      // 在背景期間簽名失敗，回到前景時立即查出失敗並顯示「重试签名」。
      serverState = 'failed';
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(installBodies.length, countWhilePaused + 1);
      expect(find.text('描述文件已过期，请在签名服务控制台更新'), findsOneWidget);
      expect(find.byKey(const ValueKey('ios-signer-retry-sign-btn')), findsOneWidget);

      // 4. 點「重试签名」→ 服務完成簽名回 ready：顯示系統將關閉 App 的事前說明與「安装」按鈕。
      serverState = 'ready';
      await tester.tap(find.byKey(const ValueKey('ios-signer-retry-sign-btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byKey(const ValueKey('ios-signer-close-app-note')), findsOneWidget);
      expect(find.textContaining('系统会自动关闭当前应用'), findsOneWidget);
      expect(find.byKey(const ValueKey('ios-signer-install-btn')), findsOneWidget);
      expect(installSeq, 1);

      // 5. 若安裝連結的主機與簽名服務不一致，拒絕開啟。
      badInstallHost = true;
      await tester.tap(find.byKey(const ValueKey('ios-signer-install-btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(launched, isEmpty);
      expect(find.textContaining('安装链接中的主机与当前签名服务不一致'), findsOneWidget);

      // 6. 每次按「安装」都先重新呼叫接口換取新的短效連結（序號遞增），校驗通過後開啟。
      badInstallHost = false;
      await tapText(tester, '重新检查');
      await tester.pump(const Duration(milliseconds: 100));
      final seqBeforeInstallTap = installSeq;

      await tester.tap(find.byKey(const ValueKey('ios-signer-install-btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(installSeq, seqBeforeInstallTap + 1);
      expect(launched, hasLength(1));
      expect(launched.single.scheme, 'itms-services');
      expect(launched.single.queryParameters['url'], 'https://sign.example.com/v2/manifest/v32-$installSeq.plist');

      await tester.pumpWidget(const SizedBox());
      servers.dispose();
      prefs.dispose();
    });

    testWidgets('服務已提前簽好時直接進入「安装」；已設定的服務降級缺少 install 能力時提示版本過舊', (tester) async {
      var hasInstallCap = true;
      _setupEnv(
        ownVersion: 'dev-0.0.31',
        onHttp: (req) async {
          if (req.url.path == '/health') {
            return _jsonResp(req, {
              'ok': true,
              'contract': 'v2',
              'capabilities': hasInstallCap ? ['install'] : const <String>[],
            });
          }
          if (req.url.path == '/v2/projects/tap-dev/install') {
            final manifest = Uri.encodeQueryComponent('https://sign.example.com/v2/manifest/pre-signed.plist');
            return _jsonResp(req, {
              'state': 'ready',
              'order': 'newer',
              'install_url': 'itms-services://?action=download-manifest&url=$manifest',
              'target': {
                'version_id': 'v33',
                'version': 'app-dev-0.0.33',
                'published_at': '2026-12-30T15:00:00Z',
                'size': 44100000,
                'notes': '服务端自动签名就绪，无需等待。',
              },
            });
          }
          return _jsonResp(req, {'error': 'not_found'}, status: 404);
        },
      );

      final prefs = Prefs.memory({
        'clientUpdateChannel': 'dev',
        'iosSignerUrl': 'https://sign.example.com',
        'iosSignerProjectId': 'tap-dev',
        'iosSignerProjectName': 'Tap Code',
      });
      final servers = Servers(MemoryStore(null, null, null, 'tok_presigned'));
      await servers.load();

      await _pumpAbout(tester, prefs: prefs, servers: servers);
      // 提前簽好：一打開即顯示「已签名就绪」與「安装」，不需先點「更新」。
      expect(find.text('已签名就绪'), findsOneWidget);
      expect(find.byKey(const ValueKey('ios-signer-install-btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('ios-signer-close-app-note')), findsOneWidget);

      // 服務缺少 install 能力時提示「签名服务版本过旧，请先更新」。
      hasInstallCap = false;
      await tester.tap(find.byKey(const ValueKey('ios-signer-check-btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('签名服务版本过旧，请先更新'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      servers.dispose();
      prefs.dispose();
    });

    testWidgets('手動點擊檢查帶 sync: true 並顯示「正在同步…」與「刚刚已同步」；開啟頁面自動檢查、定時輪詢、更新與安裝均不帶 sync', (tester) async {
      final installBodies = <Map<String, dynamic>>[];
      Completer<void>? manualGate;
      var serverState = 'available';
      final syncedAt = DateTime.now().toUtc().toIso8601String();

      _setupEnv(
        ownVersion: 'dev-0.0.31',
        onHttp: (req) async {
          if (req.url.path == '/health') {
            return _jsonResp(req, {
              'ok': true,
              'contract': 'v2',
              'capabilities': ['install', 'builds', 'install-sync'],
            });
          }
          if (req.url.path == '/v2/projects/tap-dev/install') {
            final decoded = jsonDecode(req is http.Request ? req.body : '{}') as Map<String, dynamic>;
            installBodies.add(decoded);
            if (manualGate != null) {
              await manualGate.future;
            }
            if (decoded['start'] == true && serverState == 'available') {
              serverState = 'preparing';
            }
            final syncPayload = decoded['sync'] == true ? {'status': 'synced', 'at': syncedAt} : null;
            if (serverState == 'preparing') {
              return _jsonResp(req, {
                'state': 'preparing',
                'order': 'newer',
                'job_id': 'job_sync_1',
                'phase': 'signing',
                'target': {
                  'version_id': 'v32',
                  'version': 'app-dev-0.0.32',
                  'published_at': '2026-12-31T10:20:00Z',
                  'size': 45088768,
                },
                'sync': ?syncPayload,
              });
            }
            if (serverState == 'ready') {
              final manifest = Uri.encodeQueryComponent('https://sign.example.com/v2/manifest/v32.plist');
              return _jsonResp(req, {
                'state': 'ready',
                'order': 'newer',
                'install_url': 'itms-services://?action=download-manifest&url=$manifest',
                'target': {
                  'version_id': 'v32',
                  'version': 'app-dev-0.0.32',
                  'published_at': '2026-12-31T10:20:00Z',
                  'size': 45088768,
                },
                'sync': ?syncPayload,
              });
            }
            return _jsonResp(req, {
              'state': 'available',
              'order': 'newer',
              'target': {
                'version_id': 'v32',
                'version': 'app-dev-0.0.32',
                'published_at': '2026-12-31T10:20:00Z',
                'size': 45088768,
              },
              'sync': ?syncPayload,
            });
          }
          return _jsonResp(req, {'error': 'not_found'}, status: 404);
        },
      );

      final prefs = Prefs.memory({
        'clientUpdateChannel': 'dev',
        'iosSignerUrl': 'https://sign.example.com',
        'iosSignerProjectId': 'tap-dev',
        'iosSignerProjectName': 'Tap Code',
      });
      final servers = Servers(MemoryStore(null, null, null, 'tok_sync'));
      await servers.load();

      await _pumpAbout(tester, prefs: prefs, servers: servers);

      // 1. 開啟頁面的自動檢查：不帶 sync，亦不顯示舊版服務延遲提示。
      expect(installBodies, hasLength(1));
      expect(installBodies.single.containsKey('sync'), isFalse);
      expect(find.byKey(const ValueKey('ios-signer-legacy-sync-note')), findsNothing);

      // 2. 手動點擊「重新检查」：請求帶 sync: true；期間按鈕顯示「正在同步…」並停用（連點不會發出第二次請求）。
      manualGate = Completer<void>();
      await tester.tap(find.byKey(const ValueKey('ios-signer-check-btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('正在同步…'), findsOneWidget);
      expect(installBodies, hasLength(2));
      expect(installBodies.last, {'current_version': 'app-dev-0.0.31', 'start': false, 'sync': true});

      // 停用期間再點一次不會多送請求。
      await tester.tap(find.byKey(const ValueKey('ios-signer-check-btn')), warnIfMissed: false);
      await tester.pump();
      expect(installBodies, hasLength(2));

      manualGate.complete();
      manualGate = null;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('正在同步…'), findsNothing);
      expect(find.textContaining('刚刚已同步'), findsOneWidget);

      // 3. 點擊「更新」（start: true）不帶 sync。
      await tester.tap(find.byKey(const ValueKey('ios-signer-update-btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(installBodies.last, {'current_version': 'app-dev-0.0.31', 'start': true});
      expect(installBodies.last.containsKey('sync'), isFalse);

      // 4. 5 秒定時輪詢進度不帶 sync。
      serverState = 'ready';
      await tester.pump(const Duration(seconds: 5));
      await tester.pump(const Duration(milliseconds: 100));
      expect(installBodies.last, {'current_version': 'app-dev-0.0.31', 'start': false});
      expect(installBodies.last.containsKey('sync'), isFalse);

      // 5. 點擊「安装」不帶 sync。
      await tester.tap(find.byKey(const ValueKey('ios-signer-install-btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(installBodies.last, {'current_version': 'app-dev-0.0.31', 'start': true});
      expect(installBodies.last.containsKey('sync'), isFalse);

      await tester.pumpWidget(const SizedBox());
      servers.dispose();
      prefs.dispose();
    });

    testWidgets('舊版簽名服務未宣告 install-sync 時不送 sync 欄位，並顯示 15 分鐘延遲提示；同步失敗時保留版本資訊並顯示原因', (tester) async {
      var advertiseInstallSync = false;
      var syncCode = 'token_forbidden';
      final installBodies = <Map<String, dynamic>>[];

      _setupEnv(
        ownVersion: 'dev-0.0.31',
        onHttp: (req) async {
          if (req.url.path == '/health') {
            return _jsonResp(req, {
              'ok': true,
              'contract': 'v2',
              'capabilities': advertiseInstallSync ? ['install', 'builds', 'install-sync'] : ['install'],
            });
          }
          if (req.url.path == '/v2/projects/tap-dev/install') {
            final decoded = jsonDecode(req is http.Request ? req.body : '{}') as Map<String, dynamic>;
            installBodies.add(decoded);
            if (!advertiseInstallSync && decoded.containsKey('sync')) {
              return _jsonResp(req, {'error': 'unexpected_field', 'field': 'sync'}, status: 400);
            }
            return _jsonResp(req, {
              'state': 'available',
              'order': 'newer',
              'target': {
                'version_id': 'v32',
                'version': 'app-dev-0.0.32',
                'published_at': '2026-12-31T10:20:00Z',
                'size': 45088768,
                'notes': '支持检查时同步与更新日志排版。',
              },
              if (decoded['sync'] == true) 'sync': {'status': 'failed', 'at': '2026-12-31T10:30:00Z', 'code': syncCode},
            });
          }
          return _jsonResp(req, {'error': 'not_found'}, status: 404);
        },
      );

      final prefs = Prefs.memory({
        'clientUpdateChannel': 'dev',
        'iosSignerUrl': 'https://sign.example.com',
        'iosSignerProjectId': 'tap-dev',
        'iosSignerProjectName': 'Tap Code',
      });
      final servers = Servers(MemoryStore(null, null, null, 'tok_legacy'));
      await servers.load();

      await _pumpAbout(tester, prefs: prefs, servers: servers);

      // 1. 舊服務：自動檢查與手動點擊「重新检查」均不送 sync，不會觸發 400，且顯示延遲提示。
      expect(find.text('签名服务版本较旧，新版本可能延迟约 15 分钟显示'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('ios-signer-check-btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(installBodies, hasLength(2));
      expect(installBodies.every((b) => !b.containsKey('sync')), isTrue);
      expect(find.text('目标版本 app-dev-0.0.32'), findsOneWidget);

      // 2. 服務升級支援 install-sync，但同步 GitHub 失敗：保留目標版本與「更新」按鈕，另顯示對應中文原因。
      advertiseInstallSync = true;
      syncCode = 'token_forbidden';
      await tester.tap(find.byKey(const ValueKey('ios-signer-check-btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(installBodies.last['sync'], isTrue);
      expect(find.byKey(const ValueKey('ios-signer-legacy-sync-note')), findsNothing);
      expect(find.text('目标版本 app-dev-0.0.32'), findsOneWidget);
      expect(find.byKey(const ValueKey('ios-signer-update-btn')), findsOneWidget);
      expect(find.text('同步 GitHub 失败：服务端 GitHub 访问令牌无效或权限不足'), findsOneWidget);

      // 驗證各固定錯誤碼皆對應平實書面中文、不含英文代碼。
      for (final code in const [
        'token_missing',
        'token_forbidden',
        'repository_not_found',
        'rate_limited',
        'timeout',
        'other',
      ]) {
        final msg = iosSignerSyncFailureText(code);
        expect(msg, startsWith('同步 GitHub 失败：'));
        expect(msg, isNot(contains(code)));
      }

      await tester.pumpWidget(const SizedBox());
      servers.dispose();
      prefs.dispose();
    });

    testWidgets('更新日誌排版：中英文切換與 prefs.changelogLang 同步、無英文時隱藏切換、長說明預設收合、HTML 與非 https 連結不生效', (tester) async {
      const bilingualMaliciousNotes = '''
### Changelog

## dev-0.0.32 · Dec 31
- Trigger **immediate GitHub sync** via `install-sync` ([guide](https://github.com/tapaixx/Tap-Code))
- Blocked [script](javascript:alert(1)), [plain](http://evil.example/x), ![pixel](https://evil.example/p.png), and <script>alert(1)</script>

### 更新日志

## dev-0.0.32 · 12月31日
- 检查更新时立即触发 **GitHub 同步**（`install-sync`），参见[文档](https://github.com/tapaixx/Tap-Code)
- 已拦截 [脚本链接](javascript:alert(1))、[明文链接](http://evil.example/x)、[安装协议](itms-services://?action=download-manifest)、![追踪图片](https://evil.example/p.png) 与 <img src=x onerror=alert(1)>
- 第三项改进说明
- 第四项改进说明
- 第五项折叠说明
- 第六项折叠说明
''';
      var currentNotes = bilingualMaliciousNotes;

      final launched = _setupEnv(
        ownVersion: 'dev-0.0.31',
        onHttp: (req) async {
          if (req.url.path == '/health') {
            return _jsonResp(req, {
              'ok': true,
              'contract': 'v2',
              'capabilities': ['install', 'builds', 'install-sync'],
            });
          }
          if (req.url.path == '/v2/projects/tap-dev/install') {
            return _jsonResp(req, {
              'state': 'available',
              'order': 'newer',
              'target': {
                'version_id': 'v32',
                'version': 'app-dev-0.0.32',
                'published_at': '2026-12-31T10:20:00Z',
                'size': 45088768,
                'notes': currentNotes,
              },
            });
          }
          return _jsonResp(req, {'error': 'not_found'}, status: 404);
        },
      );

      final prefs = Prefs.memory({
        'clientUpdateChannel': 'dev',
        'iosSignerUrl': 'https://sign.example.com',
        'iosSignerProjectId': 'tap-dev',
        'iosSignerProjectName': 'Tap Code',
      });
      final servers = Servers(MemoryStore(null, null, null, 'tok_notes'));
      await servers.load();

      await _pumpAbout(tester, prefs: prefs, servers: servers);

      // 1. 顯示日期、中英文切換與長說明預設收合（第 5、6 項先收起，「更新」按鈕在手機可視範圍內）。
      expect(find.text('更新日志 · 12月31日'), findsOneWidget);
      expect(find.text('中文'), findsOneWidget);
      expect(find.text('English'), findsOneWidget);
      expect(find.text('展开全部更新说明（共 6 项）'), findsOneWidget);
      expect(find.textContaining('第五项折叠说明', findRichText: true), findsNothing);
      final paneRect = tester.getRect(find.byKey(const ValueKey('ios-signer-pane')));
      final updateBtnRect = tester.getRect(find.byKey(const ValueKey('ios-signer-update-btn')));
      expect(updateBtnRect.bottom - paneRect.top, lessThanOrEqualTo(460));

      // 2. 驗證不可信內容：整個日誌區塊不含任何 Image 元件；只有唯一合法的 https://github.com/tapaixx/Tap-Code 具點擊辨識器。
      final notesScope = find.byKey(const ValueKey('ios-signer-release-notes'));
      expect(find.descendant(of: notesScope, matching: find.byType(Image)), findsNothing);
      final richTexts = tester.widgetList<RichText>(find.descendant(of: notesScope, matching: find.byType(RichText)));
      final activeLinks = <TextSpan>[];
      for (final rt in richTexts) {
        rt.text.visitChildren((span) {
          if (span is TextSpan && span.recognizer != null) activeLinks.add(span);
          return true;
        });
      }
      expect(activeLinks.map((s) => s.text).toList(), ['文档']);
      (activeLinks.single.recognizer! as TapGestureRecognizer).onTap!();
      await tester.pump();
      expect(launched, [Uri.parse('https://github.com/tapaixx/Tap-Code')]);

      // 展開後可見全部 6 項，再點可收起。
      await tapText(tester, '展开全部更新说明（共 6 项）');
      expect(find.textContaining('第六项折叠说明', findRichText: true), findsOneWidget);
      await tapText(tester, '收起更新说明');
      expect(find.textContaining('第六项折叠说明', findRichText: true), findsNothing);

      // 3. 切換至 English：與 prefs.changelogLang 同步更新。
      await tapText(tester, 'English');
      expect(prefs.changelogLang, 'en');
      expect(find.text('更新日志 · Dec 31'), findsOneWidget);
      expect(find.textContaining('immediate GitHub sync', findRichText: true), findsOneWidget);

      // 外部（原本的更新日誌區塊）更改 prefs.changelogLang 時亦同步切回中文。
      prefs.changelogLang = 'zh';
      await tester.pump();
      expect(find.text('更新日志 · 12月31日'), findsOneWidget);

      // 4. 沒有英文段落時，不顯示「中文／English」切換。
      currentNotes = '## dev-0.0.32 · 12月31日\n- 仅有中文更新说明，不包含英文段落';
      await tester.tap(find.byKey(const ValueKey('ios-signer-check-btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('更新日志 · 12月31日'), findsOneWidget);
      expect(find.text('English'), findsNothing);

      await tester.pumpWidget(const SizedBox());
      servers.dispose();
      prefs.dispose();
    });
  });

  if (Platform.environment['EXPORT_IOS_SIGNER_SHOTS'] == '1') {
    group('匯出手機淺色與深色截圖', () {
      final outDir = Platform.environment['IOS_SIGNER_SHOTS_DIR'] ?? 'build/ios-signer-shots';

      const bilingualSampleNotes = '''
### Changelog

## dev-0.0.32 · Dec 31
- Trigger **immediate GitHub sync** on manual check (`install-sync`)
- Format release notes with inline Markdown and [release guide](https://github.com/tapaixx/Tap-Code)
- Retain up to 16,000 characters so bilingual sections stay complete

### 更新日志

## dev-0.0.32 · 12月31日
- 点击检查更新时立即触发 **GitHub 同步**（`install-sync`）
- 更新说明改用日志排版，支持行内格式与[发布指南](https://github.com/tapaixx/Tap-Code)
- 保留完整双语发布说明，不再截断中文段落
''';

      Future<void> saveShot(WidgetTester tester, GlobalKey key, String filename) async {
        final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final image = await tester.runAsync(() => boundary.toImage(pixelRatio: 2.0));
        final data = await tester.runAsync(() => image!.toByteData(format: ui.ImageByteFormat.png));
        image!.dispose();
        final dir = Directory(outDir);
        if (!dir.existsSync()) dir.createSync(recursive: true);
        File('$outDir/$filename').writeAsBytesSync(data!.buffer.asUint8List());
      }

      Future<void> captureScene(
        WidgetTester tester, {
        required Brightness brightness,
        required String filename,
        bool supportsInstallSync = true,
        String lang = 'zh',
        bool holdManualSync = false,
        bool triggerManualSync = false,
        Map<String, dynamic>? syncOverride,
      }) async {
        Completer<void>? gate;
        final nowIso = DateTime.now().toUtc().toIso8601String();
        _setupEnv(
          ownVersion: 'dev-0.0.31',
          onHttp: (req) async {
            if (req.url.path == '/health') {
              return _jsonResp(req, {
                'ok': true,
                'contract': 'v2',
                'capabilities': supportsInstallSync ? ['install', 'builds', 'install-sync'] : ['install'],
              });
            }
            if (req.url.path.endsWith('/install')) {
              final decoded = jsonDecode(req is http.Request ? req.body : '{}') as Map<String, dynamic>;
              if (gate != null) {
                await gate.future;
              }
              return _jsonResp(req, {
                'state': 'available',
                'order': 'newer',
                'target': {
                  'version_id': 'v32',
                  'version': 'app-dev-0.0.32',
                  'published_at': '2026-12-31T10:20:00Z',
                  'size': 45088768,
                  'notes': bilingualSampleNotes,
                },
                if (decoded['sync'] == true) 'sync': syncOverride ?? {'status': 'synced', 'at': nowIso},
              });
            }
            return _jsonResp(req, {'error': 'not_found'}, status: 404);
          },
        );

        DirectClientUpdater.debugSeedChannel(
          'dev',
          DirectClientChannelSnapshot(
            channel: 'dev',
            repo: 'example/tap-code',
            checkedAt: testNow,
            clients: {'ios': _devIpaRelease('dev-0.0.32', 455)},
          ),
        );

        final prefs = Prefs.memory({
          'clientDevEnabled': true,
          'clientDevRepo': 'example/tap-code',
          'clientUpdateChannel': 'dev',
          'changelogLang': lang == 'en' ? 'en' : null,
          'iosSignerUrl': 'https://sign.example.com',
          'iosSignerProjectId': 'tap-code-dev',
          'iosSignerProjectName': 'Tap Code 开发版',
        });
        final servers = Servers(MemoryStore(null, null, 'ghp_dev', 'tok_preview'));
        await servers.load();

        tester.view.devicePixelRatio = 2.0;
        tester.view.physicalSize = const Size(390 * 2, 844 * 2);
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final rootKey = GlobalKey();
        await tester.pumpWidget(
          RepaintBoundary(
            key: rootKey,
            child: wrap(
              UiScale(
                touch: true,
                child: Builder(
                  builder: (context) => ColoredBox(
                    color: TapTheme.colorsOf(context).bg,
                    child: SettingsScroll(
                      child: ClientAboutPage(prefs: prefs, servers: servers, standalone: true),
                    ),
                  ),
                ),
              ),
              brightness,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        await tester.ensureVisible(find.byKey(const ValueKey('ios-signer-pane')));
        await tester.pump(const Duration(milliseconds: 100));

        if (holdManualSync) {
          gate = Completer<void>();
          await tester.tap(find.byKey(const ValueKey('ios-signer-check-btn')));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 80));
        } else if (triggerManualSync) {
          await tester.tap(find.byKey(const ValueKey('ios-signer-check-btn')));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 150));
        }

        await saveShot(tester, rootKey, filename);
        if (gate != null && !gate.isCompleted) {
          gate.complete();
          await tester.pump();
        }
        await tester.pumpWidget(const SizedBox());
        servers.dispose();
        prefs.dispose();
      }

      for (final brightness in Brightness.values) {
        final tone = brightness == Brightness.light ? 'light' : 'dark';

        testWidgets('截圖 1：手動檢查同步中（$tone）', (tester) async {
          await captureScene(
            tester,
            brightness: brightness,
            filename: '01-syncing-phone-$tone.png',
            holdManualSync: true,
          );
        });

        testWidgets('截圖 2：有新版本且顯示中文日誌排版（$tone）', (tester) async {
          await captureScene(
            tester,
            brightness: brightness,
            filename: '02-available-zh-phone-$tone.png',
            lang: 'zh',
            triggerManualSync: true,
          );
        });

        testWidgets('截圖 3：有新版本且切換為英文日誌排版（$tone）', (tester) async {
          await captureScene(
            tester,
            brightness: brightness,
            filename: '03-available-en-phone-$tone.png',
            lang: 'en',
            triggerManualSync: true,
          );
        });

        testWidgets('截圖 4：同步失敗但保留現有版本資訊與原因（$tone）', (tester) async {
          await captureScene(
            tester,
            brightness: brightness,
            filename: '04-sync-failed-phone-$tone.png',
            triggerManualSync: true,
            syncOverride: const {'status': 'failed', 'at': '2026-12-31T10:30:00Z', 'code': 'token_forbidden'},
          );
        });

        testWidgets('截圖 5：舊版簽名服務顯示延遲提示（$tone）', (tester) async {
          await captureScene(
            tester,
            brightness: brightness,
            filename: '05-legacy-service-phone-$tone.png',
            supportsInstallSync: false,
          );
        });
      }
    });
  }
}
