// Android 用戶端「设置 → 版本与更新」在應用內下載並由系統確認安裝的狀態機與介面測試：
// 涵蓋無 `.sig` 的正式 Android 發佈結構、下載進度、「安装未知应用」權限引導與返回免重下、五項核對失敗攔截、
// 背景／鎖屏／網路／空間不足／系統安裝取消重試、權杖遮罩與 iOS 行為不變。
// 設環境變數 TAP_ANDROID_SELF_UPDATE_SHOTS=<目錄> 並加 --update-goldens 時，另存手機 390×844 淺／深色四種狀態截圖。
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:tap_code/logic/settings_nav.dart' show SectionId;
import 'package:tap_code/logic/update.dart' show ClientRelease;
import 'package:tap_code/pages/sidebar_notices.dart' show SettingsUpdateHint;
import 'package:tap_code/platform/open_url.dart' show urlLauncher;
import 'package:tap_code/platform/self_update.dart';
import 'package:tap_code/state/direct_client_updater.dart';
import 'package:tap_code/state/notice_feeds.dart' show debugClientBuild, debugClientVersion;
import 'package:tap_code/state/self_update.dart';
import 'package:tap_code/state/servers.dart' show MemoryStore;
import 'package:tap_code/theme/theme.dart' show TapThemeScope;
import 'package:tap_code/ui/controls.dart' show TapButton;

import 'settings_test.dart' show open, tapText;
import 'test_now.dart';
import 'text_cache_reset.dart' show clearTextCaches;

const _apkName = 'Tap-Code-pre-0.1.4-android-arm64.apk';
const _apkUrl = 'https://github.com/tapaixx/Tap-Code/releases/download/app-pre-0.1.4/$_apkName';
const _apkShaUrl = '$_apkUrl.sha256';
const _ipaName = 'Tap-Code-pre-0.1.4-ios-unsigned.ipa';
const _ipaUrl = 'https://github.com/tapaixx/Tap-Code/releases/download/app-pre-0.1.4/$_ipaName';
const _releasePage = 'https://github.com/tapaixx/Tap-Code/releases/tag/app-pre-0.1.4';
const _apkSize = 23068672; // 22.0 MB

/// 真實 Android 發佈結構：只有 `.apk` 與 `.apk.sha256`，不含 `.sig`。
Object? Function(String, String, Object?) _seedReleases({
  bool withSha = true,
  int build = 440,
  String channel = 'preview',
}) {
  final ver = channel == 'stable' ? '0.2' : 'pre-0.1.4';
  final clients = <String, ClientRelease>{
    'android': ClientRelease(
      platform: 'android',
      build: build,
      version: ver,
      channel: channel,
      name: _apkName,
      size: _apkSize,
      url: _apkUrl,
      sha256Url: withSha ? _apkShaUrl : null,
      page: _releasePage,
    ),
    'ios': ClientRelease(
      platform: 'ios',
      build: build,
      version: ver,
      channel: channel,
      name: _ipaName,
      size: 6291456,
      url: _ipaUrl,
      sha256Url: '$_ipaUrl.sha256',
      page: _releasePage,
    ),
  };
  DirectClientUpdater.debugSeedChannel(
    channel,
    DirectClientChannelSnapshot(channel: channel, checkedAt: testNow, clients: clients, pageUrl: _releasePage),
  );
  return (method, path, body) => null;
}

class _FakeAndroidSelfUpdate {
  _FakeAndroidSelfUpdate() {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SelfUpdateChannel.androidChannel, _handle);
    messenger.setMockMethodCallHandler(SelfUpdateChannel.defaultChannel, (call) async {
      macCalls.add(call);
      return null;
    });
  }

  final calls = <MethodCall>[];
  final macCalls = <MethodCall>[];
  Map<String, Object?> preflightReply = {
    'supported': true,
    'canAutoUpdate': true,
    'ownBuild': 439,
    'appPath': '/data/app/com.tapcode.client/base.apk',
  };
  Map<String, Object?> stateReply = {'phase': 'idle'};
  bool openSettingsResult = true;

  Future<Object?> _handle(MethodCall call) async {
    calls.add(call);
    switch (call.method) {
      case 'preflight':
        return preflightReply;
      case 'getState':
        return stateReply;
      case 'getLastError':
      case 'clearLastError':
        return null;
      case 'startUpdate':
        stateReply = {
          'phase': 'downloading',
          'build': 440,
          'version': 'pre-0.1.4',
          'name': _apkName,
          'receivedBytes': 0,
          'totalBytes': _apkSize,
          'canOpenInstaller': false,
          'canRetry': false,
        };
        return stateReply;
      case 'cancel':
      case 'discardStaged':
        stateReply = {'phase': 'idle'};
        return stateReply;
      case 'openInstallSettings':
        return openSettingsResult;
      default:
        return false;
    }
  }

  Future<void> emitState(WidgetTester tester, Map<String, Object?> payload) async {
    stateReply = payload;
    final encoded = const StandardMethodCodec().encodeMethodCall(MethodCall('stateChanged', payload));
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
      SelfUpdateChannel.androidChannelName,
      encoded,
      (_) {},
    );
    await tester.pump();
  }

  void dispose() {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SelfUpdateChannel.androidChannel, null);
    messenger.setMockMethodCallHandler(SelfUpdateChannel.defaultChannel, null);
  }
}

List<Uri> _setupPlatform(TargetPlatform platform, {String build = '439', String version = 'pre-0.1.3'}) {
  DirectClientUpdater.debugReset();
  debugDefaultTargetPlatformOverride = platform;
  debugClientBuild = build;
  debugClientVersion = version;
  SelfUpdateController.debugReset();
  final previous = urlLauncher;
  final urls = <Uri>[];
  urlLauncher = (uri) async {
    urls.add(uri);
    return true;
  };
  addTearDown(() {
    DirectClientUpdater.debugReset();
    SelfUpdateController.debugReset();
    debugDefaultTargetPlatformOverride = null;
    debugClientBuild = null;
    debugClientVersion = null;
    urlLauncher = previous;
  });
  return urls;
}

Future<void> _setPhone390x844(WidgetTester tester) async {
  tester.view.devicePixelRatio = 2.0;
  tester.view.physicalSize = const Size(390 * 2.0, 844 * 2.0);
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

Future<void> _scrollCardIntoView(WidgetTester tester) async {
  final target = find.textContaining('客户端有新版本');
  if (target.evaluate().isNotEmpty) {
    await Scrollable.ensureVisible(target.first.evaluate().single, alignment: 0.28);
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  testWidgets('Android 应用内更新完整流程：无 .sig 可更新 → 下载进度 → 校验 → 需允许安装未知应用（返回免重新下载）→ 系统安装确认', (tester) async {
    await _setPhone390x844(tester);
    final urls = _setupPlatform(TargetPlatform.android);
    final native = _FakeAndroidSelfUpdate();
    addTearDown(native.dispose);

    await open(tester, desktop: false, section: SectionId.about, extra: _seedReleases());

    expect(native.macCalls, isEmpty);
    expect(find.text('客户端有新版本 预览版 pre-0.1.4'), findsOneWidget);
    expect(find.text('更新'), findsOneWidget);
    expect(find.text('前往发布页面'), findsOneWidget);
    expect(find.text('将在应用内下载并校验安装包，完成后调起系统安装确认；覆盖安装后已保存的服务器与设置将保留。'), findsOneWidget);

    // 點擊「更新」啟動原生下載（sigUrl 為空字串，sha256Url 完整傳入）。
    await tapText(tester, '更新');
    final startCall = native.calls.where((c) => c.method == 'startUpdate').single;
    final args = startCall.arguments as Map;
    expect(args['url'], _apkUrl);
    expect(args['sha256Url'], _apkShaUrl);
    expect(args['sigUrl'], isEmpty);
    expect(args['size'], _apkSize);

    // 下載進度 11.0 MB / 22.0 MB
    await native.emitState(tester, {
      'phase': 'downloading',
      'build': 440,
      'version': 'pre-0.1.4',
      'name': _apkName,
      'receivedBytes': 11534336,
      'totalBytes': _apkSize,
    });
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('正在下载 11.0 MB / 22.0 MB'), findsOneWidget);
    expect(find.text('取消'), findsOneWidget);

    // 核對階段
    await native.emitState(tester, {
      'phase': 'verifying',
      'build': 440,
      'version': 'pre-0.1.4',
      'name': _apkName,
      'receivedBytes': _apkSize,
      'totalBytes': _apkSize,
    });
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('正在校验安装包…'), findsOneWidget);
    expect(find.text('正在核对文件大小、校验码、应用标识与签名证书。'), findsOneWidget);

    // 尚未允許「安装未知应用」：先說明並提供「前往系统设置」，返回後直接進入系統安裝確認，不重新呼叫 startUpdate。
    await native.emitState(tester, {
      'phase': 'permissionRequired',
      'build': 440,
      'version': 'pre-0.1.4',
      'name': _apkName,
      'receivedBytes': _apkSize,
      'totalBytes': _apkSize,
    });
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('安装包已下载并校验通过。首次在应用内更新需在系统设置中允许「Tap Code」安装未知应用，开启后返回即可继续安装，无需重新下载。'), findsOneWidget);
    expect(find.text('前往系统设置'), findsOneWidget);
    expect(find.widgetWithText(TapButton, '继续安装'), findsOneWidget);
    expect(find.text('取消'), findsOneWidget);
    expect(find.text('前往发布页面'), findsOneWidget);

    await tapText(tester, '前往系统设置');
    expect(native.calls.where((c) => c.method == 'openInstallSettings'), hasLength(1));
    expect(native.calls.where((c) => c.method == 'startUpdate'), hasLength(1));

    // 模擬使用者於系統設定開啟權限並返回 App，原生直接推進至系統安裝確認。
    await native.emitState(tester, {
      'phase': 'staging',
      'build': 440,
      'version': 'pre-0.1.4',
      'name': _apkName,
      'receivedBytes': _apkSize,
      'totalBytes': _apkSize,
      'message': '请在系统安装界面确认安装…',
    });
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('请在系统安装界面确认安装…'), findsOneWidget);
    expect(find.text('确认安装后系统将覆盖更新应用，已保存的服务器与设置将保留。'), findsOneWidget);
    expect(native.calls.where((c) => c.method == 'startUpdate'), hasLength(1));
    expect(urls, isEmpty);
  });

  testWidgets('五项安装前核对与非 HTTPS 拦截：均说明原因、不提供「仍要安装／打开安装包」、保留「前往发布页面」，且隐藏敏感令牌', (tester) async {
    await _setPhone390x844(tester);
    final urls = _setupPlatform(TargetPlatform.android);
    final native = _FakeAndroidSelfUpdate();
    addTearDown(native.dispose);

    await open(tester, desktop: false, section: SectionId.about, extra: _seedReleases());

    final securityFailures = <(String, String, bool)>[
      ('checksumMismatch', '安装包文件大小与发布信息不符，已删除损坏的文件。请重试，或前往发布页面手动下载。', true),
      ('checksumMismatch', '安装包 SHA-256 校验未通过，已删除损坏的文件。请重试，或前往发布页面手动下载。', true),
      ('bundleInvalid', '安装包应用标识与当前客户端不一致，已中止更新并删除文件。请前往发布页面核对版本。', false),
      ('bundleInvalid', '安装包构建号不高于当前已安装版本，已中止更新并删除文件。请前往发布页面核对版本。', false),
      ('signatureInvalid', '安装包签名证书与当前已安装客户端不一致，已中止更新并删除文件。请前往发布页面核对版本。', true),
      ('insecureUrl', '更新地址重定向至不受保护的非 HTTPS 连接，已中止更新。请前往发布页面手动下载。', false),
    ];

    for (final (code, msg, expectRetry) in securityFailures) {
      await native.emitState(tester, {
        'phase': 'failed',
        'build': 440,
        'version': 'pre-0.1.4',
        'name': _apkName,
        'errorCode': code,
        'message': msg,
        // 即使通道錯誤帶入 canOpenInstaller: true，安全攔截也絕不顯示開啟或仍要安裝入口。
        'canOpenInstaller': true,
        'canRetry': true,
      });
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text(msg), findsOneWidget, reason: code);
      expect(find.text('打开安装包'), findsNothing, reason: code);
      expect(find.textContaining('仍要安装'), findsNothing, reason: code);
      expect(find.text('前往发布页面'), findsOneWidget, reason: code);
      expect(find.text('重试'), expectRetry ? findsOneWidget : findsNothing, reason: code);
    }

    // 錯誤訊息若意外夾帶預簽名參數或 GitHub 權杖，介面層必須全數遮罩。
    await native.emitState(tester, {
      'phase': 'failed',
      'build': 440,
      'version': 'pre-0.1.4',
      'errorCode': 'downloadFailed',
      'message':
          '请求 https://release-assets.githubusercontent.com/pkg.apk?sp=r&sig=SecretQuerySig999 '
          'Bearer ghp_1234567890abcdefABCDEF 失败',
      'canRetry': true,
    });
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.textContaining('SecretQuerySig999'), findsNothing);
    expect(find.textContaining('ghp_1234567890abcdefABCDEF'), findsNothing);
    expect(find.text('前往发布页面'), findsOneWidget);

    await tapText(tester, '前往发布页面');
    expect(urls.map((u) => '$u'), [_releasePage]);
  });

  testWidgets('后台／锁屏中断、网络中断、空间不足与系统安装画面取消：各有明确结果并可点击「重试」；私有仓开发版重试重新换取短效地址', (tester) async {
    await _setPhone390x844(tester);
    _setupPlatform(TargetPlatform.android, build: '439', version: 'dev-0.1.3');
    final native = _FakeAndroidSelfUpdate();
    addTearDown(native.dispose);

    final store = MemoryStore();
    await store.saveClientDevToken('ghp_android_private_token_123456');

    var redirectBatch = 0;
    var reqCount = 0;
    DirectClientUpdater.debugSetHttpClientFactory(
      () => _FakeHttpClient((request) async {
        reqCount++;
        if ((reqCount - 1) % 2 == 0) redirectBatch++;
        final file = request.url.pathSegments.last == '201' ? 'app.apk' : 'app.apk.sha256';
        return http.StreamedResponse(
          const Stream.empty(),
          302,
          request: request,
          headers: {'location': 'https://release-assets.githubusercontent.com/s/$redirectBatch/$file?se=100'},
        );
      }),
    );

    final opened = await open(tester, desktop: false, section: SectionId.about);
    opened.prefs
      ..clientDevEnabled = true
      ..clientDevRepo = 'example/tap-code'
      ..clientUpdateChannel = 'dev';
    DirectClientUpdater.instance.attach(prefs: opened.prefs, store: store);
    await DirectClientUpdater.instance.reloadDevTokenState();
    DirectClientUpdater.debugSeedChannel(
      'dev',
      DirectClientChannelSnapshot(
        channel: 'dev',
        repo: 'example/tap-code',
        checkedAt: testNow,
        pageUrl: _releasePage,
        clients: {
          'android': const ClientRelease(
            platform: 'android',
            build: 440,
            version: 'dev-0.1.4',
            channel: 'dev',
            name: 'Tap-Code-dev-0.1.4-android-arm64.apk',
            size: _apkSize,
            url: _apkUrl,
            apiUrl: 'https://api.github.com/repos/example/tap-code/releases/assets/201',
            sha256Url: _apkShaUrl,
            sha256ApiUrl: 'https://api.github.com/repos/example/tap-code/releases/assets/202',
            page: _releasePage,
          ),
        },
      ),
    );
    await tester.pumpAndSettle();

    await tapText(tester, '更新');
    expect(redirectBatch, 1);

    final retryScenarios = <(String, String, int?)>[
      ('downloadFailed', '下载失败：应用处于后台或锁屏期间网络连接中断。可点击「重试」重新下载。', null),
      ('downloadFailed', '下载失败：网络连接中断。可点击「重试」重新下载。', null),
      ('insufficientSpace', '设备可用存储空间不足（需至少 112 MB），请清理空间后点击「重试」。', 117440512),
      ('cancelled', '已取消安装。可点击「重试」重新下载并安装。', null),
    ];

    var expectedStarts = 1;
    for (final (code, expectedMsg, reqBytes) in retryScenarios) {
      await native.emitState(tester, {
        'phase': 'failed',
        'build': 440,
        'version': 'dev-0.1.4',
        'errorCode': code,
        'message': expectedMsg,
        'requiredBytes': reqBytes,
        'canRetry': true,
      });
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text(expectedMsg), findsOneWidget, reason: code);
      expect(find.text('重试'), findsOneWidget, reason: code);
      expect(find.text('前往发布页面'), findsOneWidget, reason: code);

      await tapText(tester, '重试');
      expectedStarts++;
      expect(native.calls.where((c) => c.method == 'startUpdate'), hasLength(expectedStarts));
      final latestArgs = native.calls.where((c) => c.method == 'startUpdate').last.arguments as Map;
      expect(latestArgs['url'], 'https://release-assets.githubusercontent.com/s/$expectedStarts/app.apk?se=100');
    }
  });

  testWidgets('Android 11+ 授予「安装未知应用」后冷启动恢复：未查 GitHub 前侧栏、设置清单与更新页即显示「继续安装」且不重下', (tester) async {
    await _setPhone390x844(tester);
    _setupPlatform(TargetPlatform.android);
    final native = _FakeAndroidSelfUpdate()
      ..stateReply = {
        'phase': 'permissionRequired',
        'build': 440,
        'version': 'pre-0.1.4',
        'name': _apkName,
        'receivedBytes': _apkSize,
        'totalBytes': _apkSize,
      };
    addTearDown(native.dispose);

    // 1. 驗證側欄齒輪按鈕（SettingsUpdateHint）在未查詢 GitHub 時主動透過 getState 讀出待繼續安裝狀態。
    String? sidebarLabel;
    await tester.pumpWidget(
      TapThemeScope(
        brightness: Brightness.light,
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: SettingsUpdateHint(
            feed: null,
            builder: (label) {
              sidebarLabel = label;
              return Text(label);
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(native.calls.where((c) => c.method == 'getState'), isNotEmpty);
    expect(sidebarLabel, '设置（客户端更新可继续安装）');

    // 2. 冷啟動打開設定首頁（無任何 GitHub 快照）：「版本与更新」列副標即顯示「继续安装」。
    await tester.pumpWidget(const SizedBox());
    SelfUpdateController.debugReset();
    native.calls.clear();
    await open(tester, desktop: false);
    expect(find.textContaining('继续安装'), findsWidgets);

    // 3. 進入「版本与更新」：即使 release 為 null，仍顯示恢復的待繼續安裝卡片並可直接點擊「继续安装」，零重新下載。
    await tapText(tester, '版本与更新');
    await tester.pumpAndSettle();
    expect(find.text('客户端有新版本 预览版 pre-0.1.4'), findsOneWidget);
    final continueBtn = find.widgetWithText(TapButton, '继续安装');
    expect(continueBtn, findsOneWidget);
    await tester.ensureVisible(continueBtn);
    await tester.pump();
    await tester.tap(continueBtn);
    await tester.pumpAndSettle();
    expect(native.calls.where((c) => c.method == 'openInstallSettings'), hasLength(1));
    expect(native.calls.where((c) => c.method == 'startUpdate'), isEmpty);
  });

  testWidgets('跨频道切换至构建号更低的版本：下载前（preflight）即拒绝并说明需先卸载再安装，仅保留「前往发布页面」', (tester) async {
    await _setPhone390x844(tester);
    final urls = _setupPlatform(TargetPlatform.android, build: '500', version: 'dev-0.2.0');
    final native = _FakeAndroidSelfUpdate()
      ..preflightReply = {
        'supported': true,
        'canAutoUpdate': false,
        'ownBuild': 500,
        'appPath': '/data/app/com.tapcode.client/base.apk',
        'reasonCode': 'downgradeNotSupported',
        'message': 'Android 系统不支持直接覆盖安装构建号更低的版本。如需切换至该频道版本，请前往发布页面下载安装包，卸载当前应用后重新安装（卸载会清除本地保存的服务器与设置）。',
      };
    addTearDown(native.dispose);

    final opened = await open(
      tester,
      desktop: false,
      section: SectionId.about,
      extra: _seedReleases(build: 430, channel: 'stable'),
    );
    opened.prefs.clientUpdateChannel = 'stable';
    await tester.pumpAndSettle();

    expect(
      find.text('切换客户端至 正式版 0.1').evaluate().isNotEmpty || find.text('切换客户端至 正式版 0.2').evaluate().isNotEmpty,
      isTrue,
    );
    expect(find.textContaining('Android 系统不支持直接覆盖安装构建号更低的版本'), findsOneWidget);
    expect(find.text('更新'), findsNothing);
    expect(find.text('下载安装包'), findsNothing);
    expect(find.text('打开安装包'), findsNothing);
    expect(find.text('前往发布页面'), findsOneWidget);
    expect(native.calls.where((c) => c.method == 'startUpdate'), isEmpty);

    await tapText(tester, '前往发布页面');
    expect(urls.map((u) => '$u'), [_releasePage]);
  });

  testWidgets('iOS 行为维持不变：仍显示「下载安装包」并交给外部链接，不调用任何应用内自更新通道', (tester) async {
    await _setPhone390x844(tester);
    final urls = _setupPlatform(TargetPlatform.iOS);
    final native = _FakeAndroidSelfUpdate();
    addTearDown(native.dispose);

    await open(tester, desktop: false, section: SectionId.about, extra: _seedReleases());

    expect(native.calls, isEmpty);
    expect(native.macCalls, isEmpty);
    expect(find.text('更新'), findsNothing);
    expect(find.text('下载安装包'), findsOneWidget);

    await tapText(tester, '下载安装包');
    expect(urls.map((u) => '$u'), [_ipaUrl]);
  });

  final shotsDir = Platform.environment['TAP_ANDROID_SELF_UPDATE_SHOTS'];
  if (shotsDir != null && shotsDir.isNotEmpty) {
    for (final brightness in Brightness.values) {
      final themeName = brightness.name;
      testWidgets('Android 手机截图产出（$themeName）', (tester) async {
        await clearTextCaches();
        await _setPhone390x844(tester);
        _setupPlatform(TargetPlatform.android);
        final native = _FakeAndroidSelfUpdate();
        addTearDown(native.dispose);

        Future<void> capture(String fileName) async {
          await _scrollCardIntoView(tester);
          await expectLater(find.byType(Navigator), matchesGoldenFile('$shotsDir/${fileName}_phone_$themeName.png'));
        }

        await open(tester, desktop: false, brightness: brightness, section: SectionId.about, extra: _seedReleases());

        // 1. 可更新
        await capture('01_available');

        // 2. 下載中
        await native.emitState(tester, {
          'phase': 'downloading',
          'build': 440,
          'version': 'pre-0.1.4',
          'name': _apkName,
          'receivedBytes': 11534336,
          'totalBytes': _apkSize,
        });
        await tester.pump(const Duration(milliseconds: 300));
        await capture('02_downloading');

        // 3. 需要允許安裝
        await native.emitState(tester, {
          'phase': 'permissionRequired',
          'build': 440,
          'version': 'pre-0.1.4',
          'name': _apkName,
          'receivedBytes': _apkSize,
          'totalBytes': _apkSize,
        });
        await tester.pump(const Duration(milliseconds: 100));
        await capture('03_permission_required');

        // 4. 核對失敗
        await native.emitState(tester, {
          'phase': 'failed',
          'build': 440,
          'version': 'pre-0.1.4',
          'name': _apkName,
          'errorCode': 'signatureInvalid',
          'message': '安装包签名证书与当前已安装客户端不一致，已中止更新并删除文件。请前往发布页面核对版本。',
          'canOpenInstaller': false,
          'canRetry': true,
        });
        await tester.pump(const Duration(milliseconds: 100));
        await capture('04_verify_failed');
      });
    }
  }
}

class _FakeHttpClient extends http.BaseClient {
  _FakeHttpClient(this._send);

  final Future<http.StreamedResponse> Function(http.BaseRequest request) _send;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) => _send(request);
}
