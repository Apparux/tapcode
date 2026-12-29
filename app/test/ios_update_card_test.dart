// iOS 用戶端更新卡片（SideStore / AltStore 訂閱來源與 .ipa 下載）及共用發佈頁連結的邏輯與介面測試；
// 設定 EXPORT_IOS_UPDATE_SHOTS=1 時匯出 390×844 手機淺色／深色截圖至 .tap-code/preview/ios-update/。
import 'dart:async' show Completer;
import 'dart:convert';
import 'dart:io' show Directory, File, Platform;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart' show MethodCall, SystemChannels;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:tap_code/logic/github_client_releases.dart' show clientReleasePageUrl;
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

http.StreamedResponse _resp(http.BaseRequest request, String body, {int status = 200}) =>
    http.StreamedResponse(Stream.value(utf8.encode(body)), status, request: request);

ClientRelease _ipaRelease(String version, int build, {String channel = 'preview', String? repo}) {
  final r = repo ?? (channel == 'dev' ? 'example/tap-code' : 'tapaixx/Tap-Code');
  final name = 'Tap-Code-$version-ios-unsigned.ipa';
  return ClientRelease(
    platform: 'ios',
    build: build,
    version: version,
    channel: channel,
    name: name,
    url: 'https://github.com/$r/releases/download/app-$version/$name',
    page: 'https://github.com/$r/releases/tag/app-$version',
  );
}

({List<Uri> urls, List<String> copied}) _setupIos({
  String version = 'pre-0.1.9',
  String build = '430',
  bool launchResult = true,
  Future<IosSigningSourceProbeResult> Function(Uri uri)? prober,
}) {
  DirectClientUpdater.debugReset();
  debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
  debugClientAboutIsWeb = false;
  debugClientBuild = build;
  debugClientVersion = version;

  final prevLauncher = urlLauncher;
  final prevProber = debugIosSigningSourceProber;
  final urls = <Uri>[];
  final copied = <String>[];

  urlLauncher = (uri) async {
    urls.add(uri);
    return launchResult;
  };
  debugIosSigningSourceProber = prober ?? (_) async => IosSigningSourceProbeResult.available;

  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (
    MethodCall call,
  ) async {
    if (call.method == 'Clipboard.setData') {
      final args = call.arguments as Map<Object?, Object?>?;
      final text = args?['text'];
      if (text is String) copied.add(text);
    }
    return null;
  });

  addTearDown(() {
    DirectClientUpdater.debugReset();
    debugDefaultTargetPlatformOverride = null;
    debugClientAboutIsWeb = null;
    debugClientBuild = null;
    debugClientVersion = null;
    urlLauncher = prevLauncher;
    debugIosSigningSourceProber = prevProber;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    );
  });

  return (urls: urls, copied: copied);
}

Future<void> _pumpIosAbout(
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
  await tester.pumpAndSettle();
}

void main() {
  group('ios_update_source 與 clientReleasePageUrl 邏輯', () {
    test('來源網址依頻道分檔，SideStore 與 AltStore 兩個協定皆正確進行 URI 編碼', () {
      const stableUrl = 'https://raw.githubusercontent.com/tapaixx/Tap-Code/main/ios-source.json';
      const previewUrl = 'https://raw.githubusercontent.com/tapaixx/Tap-Code/main/ios-source-preview.json';
      expect(iosSigningSourceUrlForChannel('stable'), stableUrl);
      expect(iosSigningSourceUrlForChannel('preview'), previewUrl);
      expect(iosSigningSourceUrlForChannel('dev'), isNull);

      expect(
        iosSigningSourceSubscribeUrl(IosSigningTool.sideStore, stableUrl),
        'sidestore://source?url=https%3A%2F%2Fraw.githubusercontent.com%2Ftapaixx%2FTap-Code%2Fmain%2Fios-source.json',
      );
      expect(
        iosSigningSourceSubscribeUrl(IosSigningTool.altStore, stableUrl),
        'altstore://source?url=https%3A%2F%2Fraw.githubusercontent.com%2Ftapaixx%2FTap-Code%2Fmain%2Fios-source.json',
      );
      expect(
        iosSigningSourceSubscribeUrl(IosSigningTool.sideStore, previewUrl),
        'sidestore://source?url=https%3A%2F%2Fraw.githubusercontent.com%2Ftapaixx%2FTap-Code%2Fmain%2Fios-source-preview.json',
      );
      expect(
        iosSigningSourceSubscribeUrl(IosSigningTool.altStore, previewUrl),
        'altstore://source?url=https%3A%2F%2Fraw.githubusercontent.com%2Ftapaixx%2FTap-Code%2Fmain%2Fios-source-preview.json',
      );
    });

    test('resolveIosSigningSourceMode：開發版一律不含來源，其餘依探測狀態', () {
      expect(
        resolveIosSigningSourceMode(channel: 'dev', status: IosSigningSourceStatus.available),
        IosSigningSourceMode.devExcluded,
      );
      expect(
        resolveIosSigningSourceMode(channel: 'dev', status: IosSigningSourceStatus.notFound),
        IosSigningSourceMode.devExcluded,
      );
      expect(
        resolveIosSigningSourceMode(channel: 'preview', status: IosSigningSourceStatus.available),
        IosSigningSourceMode.available,
      );
      expect(
        resolveIosSigningSourceMode(channel: 'stable', status: IosSigningSourceStatus.notFound),
        IosSigningSourceMode.notFound,
      );
      expect(
        resolveIosSigningSourceMode(channel: 'stable', status: IosSigningSourceStatus.unreachable),
        IosSigningSourceMode.unreachable,
      );
      expect(
        resolveIosSigningSourceMode(channel: 'preview', status: IosSigningSourceStatus.checking),
        IosSigningSourceMode.checking,
      );
    });

    test('probeIosSigningSource：照頻道請求對應來源檔，200 回傳 available、404 回傳 notFound、其他異常回傳 unreachable', () async {
      final prevFactory = debugIosSigningSourceHttpClientFactory;
      final prevProber = debugIosSigningSourceProber;
      addTearDown(() {
        debugIosSigningSourceHttpClientFactory = prevFactory;
        debugIosSigningSourceProber = prevProber;
      });
      debugIosSigningSourceProber = null;

      final requested = <Uri>[];
      debugIosSigningSourceHttpClientFactory = () => _MockHttpClient((req) async {
        requested.add(req.url);
        return _resp(req, jsonEncode({'name': 'Tap Code', 'apps': <Object?>[]}));
      });
      expect(await probeIosSigningSource(channel: 'stable'), IosSigningSourceProbeResult.available);
      expect(await probeIosSigningSource(channel: 'preview'), IosSigningSourceProbeResult.available);
      expect(await probeIosSigningSource(channel: 'dev'), IosSigningSourceProbeResult.notFound);
      expect(requested.map((u) => '$u'), [
        'https://raw.githubusercontent.com/tapaixx/Tap-Code/main/ios-source.json',
        'https://raw.githubusercontent.com/tapaixx/Tap-Code/main/ios-source-preview.json',
      ]);

      debugIosSigningSourceHttpClientFactory = () =>
          _MockHttpClient((req) async => _resp(req, 'Not Found', status: 404));
      expect(await probeIosSigningSource(channel: 'stable'), IosSigningSourceProbeResult.notFound);

      debugIosSigningSourceHttpClientFactory = () =>
          _MockHttpClient((req) async => _resp(req, 'Server Error', status: 502));
      expect(await probeIosSigningSource(channel: 'stable'), IosSigningSourceProbeResult.unreachable);

      debugIosSigningSourceHttpClientFactory = () => _MockHttpClient((req) async => _resp(req, 'not-json'));
      expect(await probeIosSigningSource(channel: 'preview'), IosSigningSourceProbeResult.unreachable);

      debugIosSigningSourceHttpClientFactory = () =>
          _MockHttpClient((req) async => _resp(req, jsonEncode({'name': 'Tap Code'})));
      expect(await probeIosSigningSource(channel: 'preview'), IosSigningSourceProbeResult.unreachable);

      debugIosSigningSourceHttpClientFactory = () => _MockHttpClient((req) async => throw Exception('offline'));
      expect(await probeIosSigningSource(channel: 'stable'), IosSigningSourceProbeResult.unreachable);
    });

    test('clientReleasePageUrl：新版本、已是最新、尚未檢查／查詢失敗照本機版本推算、未知版本退回清單，絕不落到 core-*', () {
      expect(
        clientReleasePageUrl(
          release: _ipaRelease('pre-0.2.1', 440, channel: 'preview'),
          ownVersion: 'pre-0.1.9',
        ),
        'https://github.com/tapaixx/Tap-Code/releases/tag/app-pre-0.2.1',
      );
      expect(
        clientReleasePageUrl(
          release: _ipaRelease('dev-0.2.2', 445, channel: 'dev'),
          ownVersion: 'dev-0.2.1',
          devRepo: 'example/tap-code',
        ),
        'https://github.com/example/tap-code/releases/tag/app-dev-0.2.2',
      );
      expect(
        clientReleasePageUrl(
          release: const ClientRelease(
            platform: 'ios',
            build: 440,
            version: '0.2',
            channel: 'stable',
            name: 'Tap-Code-0.2-ios-unsigned.ipa',
            url: 'https://github.com/tapaixx/Tap-Code/releases/download/app-0.2/Tap-Code-0.2-ios-unsigned.ipa',
            page: 'https://github.com/tapaixx/Tap-Code/releases/tag/core-0.2',
          ),
          ownVersion: '0.1',
        ),
        'https://github.com/tapaixx/Tap-Code/releases/tag/app-0.2',
      );
      expect(
        clientReleasePageUrl(
          candidate: _ipaRelease('0.2', 440, channel: 'stable'),
          ownVersion: '0.2',
        ),
        'https://github.com/tapaixx/Tap-Code/releases/tag/app-0.2',
      );
      expect(
        clientReleasePageUrl(ownVersion: 'pre-0.1.9', snapHasError: true, devRepo: 'example/tap-code'),
        'https://github.com/tapaixx/Tap-Code/releases/tag/app-pre-0.1.9',
      );
      expect(
        clientReleasePageUrl(ownVersion: '0.2', snapHasError: true, devRepo: 'example/tap-code'),
        'https://github.com/tapaixx/Tap-Code/releases/tag/app-0.2',
      );
      expect(
        clientReleasePageUrl(ownVersion: 'dev-0.2.1', snapHasError: true, devRepo: 'example/tap-code'),
        'https://github.com/example/tap-code/releases/tag/app-dev-0.2.1',
      );
      expect(clientReleasePageUrl(ownVersion: ''), 'https://github.com/tapaixx/Tap-Code/releases');
      expect(clientReleasePageUrl(ownVersion: '0.1.0'), 'https://github.com/tapaixx/Tap-Code/releases');
      expect(clientReleasePageUrl(ownVersion: 'pre-0.1.9-local.1'), 'https://github.com/tapaixx/Tap-Code/releases');
    });
  });

  group('IosUpdateCard 介面行為', () {
    testWidgets('預覽版且來源可用：提供 SideStore 與 AltStore 兩個按鈕與複製按鈕，說明只寫預覽版並附獨立應用提醒', (tester) async {
      final previewUrl = iosSigningSourceUrlForChannel('preview')!;
      final probed = <Uri>[];
      final rec = _setupIos(
        version: 'pre-0.1.9',
        build: '430',
        prober: (uri) async {
          probed.add(uri);
          return IosSigningSourceProbeResult.available;
        },
      );
      final release = _ipaRelease('pre-0.2.1', 440, channel: 'preview');
      DirectClientUpdater.debugSeedChannel(
        'preview',
        DirectClientChannelSnapshot(channel: 'preview', checkedAt: testNow, clients: {'ios': release}),
      );
      final prefs = Prefs.memory({'clientUpdateChannel': 'preview'});
      final servers = Servers(MemoryStore());
      await servers.load();

      await _pumpIosAbout(tester, prefs: prefs, servers: servers);

      expect(probed.map((u) => '$u'), [previewUrl]);
      expect(find.text('通过签名工具更新'), findsOneWidget);
      expect(find.textContaining('订阅预览版更新来源'), findsOneWidget);
      expect(find.textContaining('已保存的服务器需重新添加'), findsOneWidget);
      expect(find.textContaining('含正式版与预览版'), findsNothing);
      expect(find.text('添加到 SideStore'), findsOneWidget);
      expect(find.text('添加到 AltStore'), findsOneWidget);
      expect(find.text('复制来源地址'), findsOneWidget);
      expect(find.text('下载安装包'), findsOneWidget);
      expect(find.text('客户端有新版本 预览版 pre-0.2.1'), findsOneWidget);

      await tapText(tester, '添加到 SideStore');
      expect(rec.urls.map((u) => '$u'), [iosSigningSourceSubscribeUrl(IosSigningTool.sideStore, previewUrl)]);
      expect(find.byKey(const ValueKey('ios-open-failed-box')), findsNothing);

      await tapText(tester, '添加到 AltStore');
      expect(rec.urls.map((u) => '$u'), [
        iosSigningSourceSubscribeUrl(IosSigningTool.sideStore, previewUrl),
        iosSigningSourceSubscribeUrl(IosSigningTool.altStore, previewUrl),
      ]);

      await tapText(tester, '复制来源地址');
      expect(rec.copied, [previewUrl]);
      expect(find.text('已复制来源地址'), findsOneWidget);

      await tapText(tester, '下载安装包');
      expect(rec.urls.last.toString(), release.url);

      await tester.pump(const Duration(seconds: 4));
      await tester.pumpWidget(const SizedBox());
      servers.dispose();
      prefs.dispose();
    });

    testWidgets('切換頻道時一律重新探測：預覽版可用切到正式版尚未發佈時，正確改為「尚未发布正式版来源」', (tester) async {
      final probed = <String>[];
      final stableUrl = iosSigningSourceUrlForChannel('stable')!;
      final previewUrl = iosSigningSourceUrlForChannel('preview')!;
      _setupIos(
        version: 'pre-0.1.9',
        build: '430',
        prober: (uri) async {
          probed.add('$uri');
          return '$uri' == previewUrl ? IosSigningSourceProbeResult.available : IosSigningSourceProbeResult.notFound;
        },
      );
      final previewRelease = _ipaRelease('pre-0.2.1', 440, channel: 'preview');
      DirectClientUpdater.debugSeedChannel(
        'preview',
        DirectClientChannelSnapshot(channel: 'preview', checkedAt: testNow, clients: {'ios': previewRelease}),
      );
      DirectClientUpdater.debugSeedChannel(
        'stable',
        DirectClientChannelSnapshot(channel: 'stable', checkedAt: testNow, clients: const {}),
      );
      final prefs = Prefs.memory({'clientUpdateChannel': 'preview'});
      final servers = Servers(MemoryStore());
      await servers.load();

      await _pumpIosAbout(tester, prefs: prefs, servers: servers);
      expect(probed, [previewUrl]);
      expect(find.text('添加到 SideStore'), findsOneWidget);
      expect(find.text('添加到 AltStore'), findsOneWidget);

      await tapText(tester, '正式版');
      expect(probed, [previewUrl, stableUrl]);
      expect(find.text('尚未发布'), findsOneWidget);
      expect(find.textContaining('尚未发布正式版来源'), findsOneWidget);
      expect(find.text('添加到 SideStore'), findsNothing);
      expect(find.text('添加到 AltStore'), findsNothing);
      expect(find.text('复制来源地址'), findsNothing);

      await tester.pumpWidget(const SizedBox());
      servers.dispose();
      prefs.dispose();
    });

    testWidgets('未安裝對應簽名工具時只嘗試該工具並顯示對應提示，不自動嘗試另一個工具', (tester) async {
      final previewUrl = iosSigningSourceUrlForChannel('preview')!;
      final rec = _setupIos(version: 'pre-0.1.9', build: '430', launchResult: false);
      final release = _ipaRelease('pre-0.2.1', 440, channel: 'preview');
      DirectClientUpdater.debugSeedChannel(
        'preview',
        DirectClientChannelSnapshot(channel: 'preview', checkedAt: testNow, clients: {'ios': release}),
      );
      final prefs = Prefs.memory({'clientUpdateChannel': 'preview'});
      final servers = Servers(MemoryStore());
      await servers.load();

      await _pumpIosAbout(tester, prefs: prefs, servers: servers);

      await tapText(tester, '添加到 SideStore');
      expect(rec.urls.map((u) => '$u'), [iosSigningSourceSubscribeUrl(IosSigningTool.sideStore, previewUrl)]);
      expect(find.byKey(const ValueKey('ios-open-failed-box')), findsOneWidget);
      expect(find.text('未能打开 SideStore，请确认已安装，或复制来源地址后手动添加。'), findsOneWidget);
      expect(find.text(previewUrl), findsOneWidget);

      await tapText(tester, '添加到 AltStore');
      expect(rec.urls.map((u) => '$u'), [
        iosSigningSourceSubscribeUrl(IosSigningTool.sideStore, previewUrl),
        iosSigningSourceSubscribeUrl(IosSigningTool.altStore, previewUrl),
      ]);
      expect(find.text('未能打开 AltStore，请确认已安装，或复制来源地址后手动添加。'), findsOneWidget);

      await tapText(tester, '复制来源地址');
      expect(rec.copied, [previewUrl]);

      await tester.pump(const Duration(seconds: 4));
      await tester.pumpWidget(const SizedBox());
      servers.dispose();
      prefs.dispose();
    });

    testWidgets('開發版頻道：照實說明簽名工具來源不含開發版，保留「下载安装包」', (tester) async {
      var probeCalls = 0;
      final rec = _setupIos(
        version: 'dev-0.2.1',
        build: '430',
        prober: (_) async {
          probeCalls++;
          return IosSigningSourceProbeResult.available;
        },
      );
      final release = _ipaRelease('dev-0.2.2', 445, channel: 'dev');
      DirectClientUpdater.debugSeedChannel(
        'dev',
        DirectClientChannelSnapshot(channel: 'dev', checkedAt: testNow, clients: {'ios': release}),
      );
      final prefs = Prefs.memory({
        'clientDevEnabled': true,
        'clientDevRepo': 'example/tap-code',
        'clientUpdateChannel': 'dev',
      });
      final servers = Servers(MemoryStore(null, null, 'ghp_dev'));
      await servers.load();

      await _pumpIosAbout(tester, prefs: prefs, servers: servers);

      expect(probeCalls, 0);
      expect(find.text('不含开发版'), findsOneWidget);
      expect(find.textContaining('不包含开发版'), findsOneWidget);
      expect(find.text('添加到 SideStore'), findsNothing);
      expect(find.text('添加到 AltStore'), findsNothing);
      expect(find.text('复制来源地址'), findsNothing);
      expect(find.text('下载安装包'), findsOneWidget);

      await tapText(tester, '下载安装包');
      expect(rec.urls.map((u) => '$u'), [release.url]);

      await tester.pumpWidget(const SizedBox());
      servers.dispose();
      prefs.dispose();
    });

    testWidgets('來源檔連不上網路（非 404）：正式版亦顯示網路提示而非尚未發佈，重試成功後切回可用', (tester) async {
      var probeResult = IosSigningSourceProbeResult.unreachable;
      final rec = _setupIos(version: '0.1', build: '430', prober: (_) async => probeResult);
      final release = _ipaRelease('0.2', 440, channel: 'stable');
      DirectClientUpdater.debugSeedChannel(
        'stable',
        DirectClientChannelSnapshot(channel: 'stable', checkedAt: testNow, clients: {'ios': release}),
      );
      final prefs = Prefs.memory({'clientUpdateChannel': 'stable'});
      final servers = Servers(MemoryStore());
      await servers.load();

      await _pumpIosAbout(tester, prefs: prefs, servers: servers);

      expect(find.text('暂不可用'), findsOneWidget);
      expect(find.text('暂时无法读取来源，请检查网络连接后重试。'), findsOneWidget);
      expect(find.textContaining('尚未发布正式版来源'), findsNothing);
      expect(find.text('添加到 SideStore'), findsNothing);
      expect(find.text('添加到 AltStore'), findsNothing);
      expect(find.text('复制来源地址'), findsNothing);
      expect(find.text('重新检查来源'), findsOneWidget);
      expect(find.text('下载安装包'), findsOneWidget);

      await tapText(tester, '下载安装包');
      expect(rec.urls.map((u) => '$u'), [release.url]);

      probeResult = IosSigningSourceProbeResult.available;
      await tapText(tester, '重新检查来源');
      expect(find.text('添加到 SideStore'), findsOneWidget);
      expect(find.text('添加到 AltStore'), findsOneWidget);
      expect(find.text('复制来源地址'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      servers.dispose();
      prefs.dispose();
    });

    testWidgets('跨頻道切換：「切换频道」後出現「取消」與「确认下载」', (tester) async {
      final rec = _setupIos(version: '0.1', build: '430');
      final release = _ipaRelease('pre-0.2.1', 440, channel: 'preview');
      DirectClientUpdater.debugSeedChannel(
        'preview',
        DirectClientChannelSnapshot(channel: 'preview', checkedAt: testNow, clients: {'ios': release}),
      );
      final prefs = Prefs.memory({'clientUpdateChannel': 'preview'});
      final servers = Servers(MemoryStore());
      await servers.load();

      await _pumpIosAbout(tester, prefs: prefs, servers: servers);

      expect(find.text('切换频道'), findsOneWidget);
      await tapText(tester, '切换频道');
      expect(find.text('取消'), findsOneWidget);
      expect(find.text('确认下载'), findsOneWidget);

      await tapText(tester, '确认下载');
      expect(rec.urls.map((u) => '$u'), [release.url]);

      await tester.pumpWidget(const SizedBox());
      servers.dispose();
      prefs.dispose();
    });

    testWidgets('已是最新時仍可直接下載目前頻道最新 .ipa，按鈕文字區分且「前往发布页面」指向該用戶端版本頁', (tester) async {
      final rec = _setupIos(version: 'pre-0.2.1', build: '440');
      final current = _ipaRelease('pre-0.2.1', 440, channel: 'preview');
      DirectClientUpdater.debugSeedChannel(
        'preview',
        DirectClientChannelSnapshot(channel: 'preview', checkedAt: testNow, clients: {'ios': current}),
      );
      final prefs = Prefs.memory({'clientUpdateChannel': 'preview'});
      final servers = Servers(MemoryStore());
      await servers.load();

      await _pumpIosAbout(tester, prefs: prefs, servers: servers);

      expect(find.text('下载安装包'), findsNothing);
      expect(find.text('重新下载安装包'), findsOneWidget);
      await tapText(tester, '重新下载安装包');
      expect(rec.urls.map((u) => '$u'), [current.url]);

      await tapText(tester, '前往发布页面');
      expect(rec.urls.last.toString(), 'https://github.com/tapaixx/Tap-Code/releases/tag/app-pre-0.2.1');

      await tester.pumpWidget(const SizedBox());
      servers.dispose();
      prefs.dispose();
    });

    testWidgets('尚未檢查過時點擊「检查并下载安装包」：先顯示進行中狀態，查完直接打開 .ipa；未檢查時「前往发布页面」依本機版本推算', (tester) async {
      final rec = _setupIos(version: 'pre-0.1.9', build: '430');
      final prefs = Prefs.memory({'clientUpdateChannel': 'preview'});
      final servers = Servers(MemoryStore());
      await servers.load();

      await _pumpIosAbout(tester, prefs: prefs, servers: servers);

      await tapText(tester, '前往发布页面');
      expect(rec.urls.last.toString(), 'https://github.com/tapaixx/Tap-Code/releases/tag/app-pre-0.1.9');

      final completer = Completer<({List<dynamic> releases, Map<String, Map<String, dynamic>> metaByVersion})>();
      DirectClientUpdater.debugSetFetcher(({required channel, required repo, token}) => completer.future);

      expect(find.text('检查并下载安装包'), findsOneWidget);
      await tester.ensureVisible(find.text('检查并下载安装包'));
      await tester.tap(find.text('检查并下载安装包'));
      await tester.pump();

      expect(find.text('正在获取安装包…'), findsOneWidget);
      expect(find.text('正在检查最新版本…'), findsOneWidget);

      const ipaUrl =
          'https://github.com/tapaixx/Tap-Code/releases/download/app-pre-0.2.1/Tap-Code-pre-0.2.1-ios-unsigned.ipa';
      completer.complete((
        releases: [
          {
            'id': 440,
            'tag_name': 'app-pre-0.2.1',
            'draft': false,
            'prerelease': true,
            'html_url': 'https://github.com/tapaixx/Tap-Code/releases/tag/app-pre-0.2.1',
            'body': '',
            'assets': [
              {
                'id': 4401,
                'name': 'Tap-Code-pre-0.2.1-ios-unsigned.ipa',
                'size': 2048,
                'label': 'Tap-Code-pre-0.2.1-ios-unsigned.ipa (build 440)',
                'browser_download_url': ipaUrl,
              },
              {
                'id': 4402,
                'name': 'Tap-Code-pre-0.2.1-ios-unsigned.ipa.sha256',
                'size': 64,
                'browser_download_url': '$ipaUrl.sha256',
              },
            ],
          },
        ],
        metaByVersion: const <String, Map<String, dynamic>>{},
      ));
      await tester.pumpAndSettle();

      expect(rec.urls.last.toString(), ipaUrl);

      await tester.pumpWidget(const SizedBox());
      servers.dispose();
      prefs.dispose();
    });

    testWidgets('其他原生平台（Android）的「前往发布页面」亦共用 clientReleasePageUrl', (tester) async {
      DirectClientUpdater.debugReset();
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      debugClientAboutIsWeb = false;
      debugClientBuild = '430';
      debugClientVersion = '0.2';
      final prevLauncher = urlLauncher;
      final urls = <Uri>[];
      urlLauncher = (uri) async {
        urls.add(uri);
        return true;
      };
      addTearDown(() {
        DirectClientUpdater.debugReset();
        debugDefaultTargetPlatformOverride = null;
        debugClientAboutIsWeb = null;
        debugClientBuild = null;
        debugClientVersion = null;
        urlLauncher = prevLauncher;
      });
      final prefs = Prefs.memory({'clientUpdateChannel': 'stable'});
      final servers = Servers(MemoryStore());
      await servers.load();

      await _pumpIosAbout(tester, prefs: prefs, servers: servers);
      await tapText(tester, '前往发布页面');
      expect(urls.map((u) => '$u'), ['https://github.com/tapaixx/Tap-Code/releases/tag/app-0.2']);

      await tester.pumpWidget(const SizedBox());
      servers.dispose();
      prefs.dispose();
    });
  });

  if (Platform.environment['EXPORT_IOS_UPDATE_SHOTS'] == '1') {
    group('匯出手機截圖（淺色與深色）', () {
      const outDir = '../.tap-code/preview/ios-update';

      Future<void> capture(
        WidgetTester tester, {
        required String filename,
        required Brightness brightness,
        required String channel,
        required String ownVersion,
        required ClientRelease release,
        required bool sourceAvailable,
        Map<String, Object?> extraPrefs = const {},
      }) async {
        _setupIos(
          version: ownVersion,
          build: '430',
          prober: (_) async =>
              sourceAvailable ? IosSigningSourceProbeResult.available : IosSigningSourceProbeResult.notFound,
        );
        DirectClientUpdater.debugSeedChannel(
          channel,
          DirectClientChannelSnapshot(channel: channel, checkedAt: testNow, clients: {'ios': release}),
        );
        final prefs = Prefs.memory({'clientUpdateChannel': channel, ...extraPrefs});
        final servers = Servers(MemoryStore(null, null, channel == 'dev' ? 'ghp_dev' : null));
        await servers.load();

        tester.view.devicePixelRatio = 2.0;
        tester.view.physicalSize = const Size(390 * 2, 844 * 2);
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final key = GlobalKey();
        await tester.pumpWidget(
          wrap(
            UiScale(
              touch: true,
              child: Builder(
                builder: (context) {
                  final c = TapTheme.colorsOf(context);
                  return RepaintBoundary(
                    key: key,
                    child: ColoredBox(
                      color: c.bg,
                      child: SettingsScroll(
                        child: ClientAboutPage(prefs: prefs, servers: servers, standalone: true),
                      ),
                    ),
                  );
                },
              ),
            ),
            brightness,
          ),
        );
        await tester.pumpAndSettle();

        await tester.ensureVisible(find.byKey(const ValueKey('ios-update-ipa-option')));
        await tester.pumpAndSettle();

        final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final image = await tester.runAsync(() => boundary.toImage(pixelRatio: 2.0));
        final data = await tester.runAsync(() => image!.toByteData(format: ui.ImageByteFormat.png));
        image!.dispose();

        final dir = Directory(outDir);
        if (!dir.existsSync()) dir.createSync(recursive: true);
        File('$outDir/$filename').writeAsBytesSync(data!.buffer.asUint8List());

        await tester.pumpWidget(const SizedBox());
        servers.dispose();
        prefs.dispose();
      }

      for (final brightness in Brightness.values) {
        final tone = brightness == Brightness.light ? 'light' : 'dark';
        testWidgets('截圖：預覽版（$tone）', (tester) async {
          await capture(
            tester,
            filename: '01-preview-phone-$tone.png',
            brightness: brightness,
            channel: 'preview',
            ownVersion: 'pre-0.1.9',
            release: _ipaRelease('pre-0.2.1', 440, channel: 'preview'),
            sourceAvailable: true,
          );
        });

        testWidgets('截圖：開發版（$tone）', (tester) async {
          await capture(
            tester,
            filename: '02-dev-phone-$tone.png',
            brightness: brightness,
            channel: 'dev',
            ownVersion: 'dev-0.2.1',
            release: _ipaRelease('dev-0.2.2', 445, channel: 'dev'),
            sourceAvailable: true,
            extraPrefs: const {'clientDevEnabled': true, 'clientDevRepo': 'example/tap-code'},
          );
        });

        testWidgets('截圖：正式版尚未發佈／來源讀不到（$tone）', (tester) async {
          await capture(
            tester,
            filename: '03-source-unavailable-phone-$tone.png',
            brightness: brightness,
            channel: 'stable',
            ownVersion: '0.1',
            release: _ipaRelease('0.2', 440, channel: 'stable'),
            sourceAvailable: false,
          );
        });
      }
    });
  }
}
