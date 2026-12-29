// 未登录（LoginPage）、服务器离线、版本不兼容时的客户端独立更新入口，
// Linux 独立网页客户端更新（`/system/web-update/*`）整合测试（桌面随附网页租约见 hosted_web_lease_test.dart）。
import 'dart:async';

import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/events.dart' show Link;
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/backend_info.dart';
import 'package:tap_code/logic/update.dart' show ClientRelease;
import 'package:tap_code/pages/login.dart';
import 'package:tap_code/pages/session/topbar.dart' show UpdateDot;
import 'package:tap_code/pages/settings/settings.dart';
import 'package:tap_code/pages/settings/update_page.dart';
import 'package:tap_code/pages/workspace.dart';
import 'package:tap_code/platform/open_url.dart' show urlLauncher;
import 'package:tap_code/platform/platform.dart' show debugBundledWebDirectory;
import 'package:tap_code/state/direct_client_updater.dart';
import 'package:tap_code/state/hosted_web_lease.dart';
import 'package:tap_code/state/notice_feeds.dart' show debugClientBuild, debugClientVersion;
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/web_update_feed.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'login_test.dart' show phone, wrap;
import 'settings_test.dart' show FakeApi, tapText;
import 'test_now.dart';

class _OfflineSpace extends ServerSpace {
  _OfflineSpace(this.fake, super.server);

  final FakeApi fake;

  @override
  Api get api => fake;

  @override
  Future<void> refresh() async {}
}

class _SingleWorkspace extends Workspace {
  _SingleWorkspace(super.servers, this.root);

  final _OfflineSpace root;

  ServerSpace get local => root;

  @override
  List<ServerSpace> get spaces => [root];

  @override
  List<ServerSpace> get relays => const [];

  @override
  List<ServerSpace> get directs => const [];

  @override
  List<Session> get sessions => const [];

  @override
  Future<void> reloadServers() async {}
}

class _WebOriginFakeApi extends FakeApi {
  _WebOriginFakeApi(this.origin, this.basePath, this._handler);

  final String origin;
  final String basePath;
  final Object? Function(String method, String path, Object? body) _handler;

  @override
  String get address => origin;

  @override
  String get base => basePath;

  @override
  Object? Function(String method, String path, Object? body)? get extra => _handler;
}

Widget _desktopApp(Widget home) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: Brightness.light),
  builder: (context, child) => UiScale(
    touch: false,
    child: TapThemeScope(brightness: Brightness.light, child: child!),
  ),
  home: home,
);

/// 網頁版「版本与更新」的測試環境：工作區那台與頁面同源，所有請求都由 [handler] 回應。
class _WebEnv {
  _WebEnv._(this.handler, this.servers, this.space, this.workspace, this.prefs, this.controller);

  final Object? Function(String method, String path, Object? body) handler;
  final Servers servers;
  final _OfflineSpace space;
  final _SingleWorkspace workspace;
  final Prefs prefs;
  final SettingsController controller;

  static Future<_WebEnv> open(Server root, Object? Function(String method, String path, Object? body) handler) async {
    final servers = Servers(MemoryStore([root]));
    await servers.load();
    final api = _WebOriginFakeApi(root.connectAddress, '/api/v1', handler);
    final space = _OfflineSpace(api, root)
      ..loaded = true
      ..link = Link.online
      ..info = BackendInfo.fromJson((handler('GET', '/info', null)! as Map).cast<String, dynamic>());
    final workspace = _SingleWorkspace(servers, space);
    final prefs = Prefs.memory();
    final controller = SettingsController(workspace: workspace, prefs: prefs, servers: servers, touch: false);
    return _WebEnv._(handler, servers, space, workspace, prefs, controller);
  }

  /// [webOriginApi] 沒給時照正式環境的樣子每次建一個新的同源 Api（測試裡換成假的，回應同一個 [handler]）。
  Widget page(Uri pageUri, {Api Function(String origin, String base, Server root)? webOriginApi}) => _desktopApp(
    SettingsScope(
      controller: controller,
      child: SingleChildScrollView(
        child: UpdatePage(
          webAppOverride: true,
          pageUriOverride: pageUri,
          webOriginApi: webOriginApi ?? (origin, base, _) => _WebOriginFakeApi(origin, base, handler),
        ),
      ),
    ),
  );

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    controller.dispose();
    workspace.dispose();
    space.dispose();
    servers.dispose();
    prefs.dispose();
  }
}

Map<String, Object?> _standaloneInfo(String backendId) => {
  'backendId': backendId,
  'host': 'linux-prod',
  'version': '0.1',
  'webMode': 'standalone',
  'capabilities': {'standaloneWebUpdate': true},
  'agents': const [],
};

Map<String, Object?> _coreStatus({Map<String, Object?>? installed, Map<String, Object?>? latest, Object? download}) => {
  'available': true,
  'channel': 'stable',
  'dev': {'enabled': false, 'repo': '', 'hasToken': false},
  'installed': installed ?? {'version': '0.1', 'channel': 'stable'},
  'check': {'checkedAt': testNow},
  'latest': latest ?? {'version': '0.1', 'channel': 'stable', 'newer': false},
  'download': download ?? {'state': 'idle'},
};

Map<String, Object?> _webStatus({
  Map<String, Object?>? latest,
  Map<String, Object?>? download,
  Map<String, Object?>? rollback,
}) => {
  'available': true,
  'webMode': 'standalone',
  'channel': 'stable',
  'dev': {'enabled': false, 'repo': '', 'hasToken': false},
  'installed': {'version': '0.1', 'channel': 'stable', 'build': '410'},
  'check': {'checkedAt': testNow, 'checking': false},
  'latest': latest,
  'download': download ?? {'state': 'idle'},
  'rollback': rollback,
};

void main() {
  tearDown(() async {
    DirectClientUpdater.debugReset();
    WebUpdateFeed.debugOnReload = null;
    debugBundledWebDirectory = null;
    await HostedWebLeaseManager.debugReset();
    debugDefaultTargetPlatformOverride = null;
    debugClientBuild = null;
    debugClientVersion = null;
  });

  group('未登录、服务器离线与版本不兼容时的独立客户端更新入口', () {
    testWidgets('LoginPage 未登录时显示客户端更新入口与新版圆点，不依赖任何内核即可配置开发源、切换频道与下载', (tester) async {
      await phone(tester);
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      debugClientBuild = '430';
      debugClientVersion = 'pre-0.1.3';

      final previousLauncher = urlLauncher;
      final launchedUrls = <Uri>[];
      urlLauncher = (uri) async {
        launchedUrls.add(uri);
        return true;
      };
      addTearDown(() => urlLauncher = previousLauncher);

      final store = MemoryStore();
      final servers = Servers(store);
      await servers.load();
      final prefs = Prefs.memory();

      const previewIpa = ClientRelease(
        platform: 'ios',
        build: 440,
        version: 'pre-0.1.4',
        channel: 'preview',
        name: 'Tap-Code-pre-0.1.4-ios-unsigned.ipa',
        size: 6291456,
        url: 'https://github.com/tapaixx/Tap-Code/releases/download/app-pre-0.1.4/Tap-Code-pre-0.1.4-ios-unsigned.ipa',
        sha256Url: 'https://github.com/tapaixx/Tap-Code/releases/download/app-pre-0.1.4/Tap-Code-pre-0.1.4-ios-unsigned.ipa.sha256',
      );
      const devIpa = ClientRelease(
        platform: 'ios',
        build: 460,
        version: 'dev-0.2.1',
        channel: 'dev',
        name: 'Tap-Code-dev-0.2.1-ios-unsigned.ipa',
        size: 6500000,
        url: 'https://github.com/example/tap-code/releases/download/app-dev-0.2.1/Tap-Code-dev-0.2.1-ios-unsigned.ipa',
        sha256Url: 'https://github.com/example/tap-code/releases/download/app-dev-0.2.1/Tap-Code-dev-0.2.1-ios-unsigned.ipa.sha256',
      );

      DirectClientUpdater.instance.attach(prefs: prefs, servers: servers);
      DirectClientUpdater.debugSeedChannel(
        'preview',
        DirectClientChannelSnapshot(
          channel: 'preview',
          checkedAt: DateTime.now().millisecondsSinceEpoch,
          clients: const {'ios': previewIpa},
        ),
      );
      DirectClientUpdater.debugSetFetcher(({required channel, required repo, token}) async {
        if (channel == 'preview') {
          return (releases: const <dynamic>[], metaByVersion: const <String, Map<String, dynamic>>{});
        }
        expect(channel, 'dev');
        expect(repo, 'example/tap-code');
        expect(token, 'ghp_login_page_token');
        return (
          releases: [
            {
              'tag_name': 'app-dev-0.2.1',
              'draft': false,
              'published_at': '2026-12-21T08:00:00Z',
              'html_url': 'https://github.com/example/tap-code/releases/tag/app-dev-0.2.1',
              'body': '### 更新日志\n- 未登录直连更新测试',
              'assets': [
                {
                  'id': 1,
                  'name': devIpa.name,
                  'size': devIpa.size,
                  'label': '${devIpa.name} (build 460)',
                  'browser_download_url': devIpa.url,
                },
                {'id': 2, 'name': '${devIpa.name}.sha256', 'size': 64, 'browser_download_url': devIpa.sha256Url},
              ],
            },
          ],
          metaByVersion: const <String, Map<String, dynamic>>{},
        );
      });

      await tester.pumpWidget(
        wrap(
          LoginPage(onConnect: (_, _) {}, message: '当前客户端版本不兼容，请更新客户端后重试', servers: servers, prefs: prefs),
          Brightness.light,
        ),
      );
      await tester.pumpAndSettle();

      // 1. 登录页底部显示「客户端更新」卡片、有新版本提示与蓝点，版本不兼容错误下方同时显示快捷入口「检查客户端更新」。
      expect(find.text('客户端更新'), findsOneWidget);
      expect(find.text('有新版本 预览版 pre-0.1.4'), findsOneWidget);
      expect(find.byType(UpdateDot), findsOneWidget);
      expect(find.text('检查客户端更新'), findsOneWidget);

      // 2. 点击「客户端更新」打开独立面板（不显示任何「执行内核更新」区块）。
      await tapText(tester, '客户端更新');
      expect(find.byKey(const ValueKey('update-tab:core')), findsNothing);
      expect(find.text('客户端有新版本 预览版 pre-0.1.4'), findsOneWidget);

      // 3. 在未登录面板直接开启本机客户端开发环境并保存令牌至钥匙串，自动切换至开发版并检出 dev-0.2.1。
      await tapText(tester, '启用开发环境');
      await tester.enterText(
        find.descendant(of: find.bySemanticsLabel('私有仓库地址'), matching: find.byType(EditableText)),
        'example/tap-code',
      );
      await tester.enterText(
        find.descendant(of: find.bySemanticsLabel('GitHub 访问令牌'), matching: find.byType(EditableText)),
        'ghp_login_page_token',
      );
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      await tapText(tester, '保存配置');

      expect(await store.loadClientDevToken(), 'ghp_login_page_token');
      expect(prefs.clientUpdateChannel, 'dev');
      expect(find.text('令牌已保存'), findsOneWidget);
      expect(find.text('切换客户端至 开发版 0.2.1'), findsOneWidget);

      await tapText(tester, '切换频道');
      await tapText(tester, '确认下载');
      expect(launchedUrls.single.toString(), devIpa.url);
    });

    testWidgets('WorkspacePage 主服务器完全离线（无法连接）或版本不兼容阻断时均可打开客户端更新自救', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      debugClientBuild = '430';
      debugClientVersion = '0.1';

      final previousLauncher = urlLauncher;
      final launchedUrls = <Uri>[];
      urlLauncher = (uri) async {
        launchedUrls.add(uri);
        return true;
      };
      addTearDown(() => urlLauncher = previousLauncher);

      const androidRelease = ClientRelease(
        platform: 'android',
        build: 450,
        version: '0.2',
        channel: 'stable',
        name: 'Tap-Code-0.2-android-arm64.apk',
        size: 24000000,
        url: 'https://github.com/tapaixx/Tap-Code/releases/download/app-0.2/Tap-Code-0.2-android-arm64.apk',
        sha256Url:
            'https://github.com/tapaixx/Tap-Code/releases/download/app-0.2/Tap-Code-0.2-android-arm64.apk.sha256',
      );
      DirectClientUpdater.debugSeedChannel(
        'stable',
        DirectClientChannelSnapshot(channel: 'stable', checkedAt: testNow, clients: const {'android': androidRelease}),
      );

      final servers = Servers(
        MemoryStore([const Server(id: 's-off', name: '主力机', address: 'http://10.0.0.9:3001', token: 'tok')]),
      );
      await servers.load();
      final fakeApi = FakeApi();
      final space = _OfflineSpace(fakeApi, servers.list.single)
        ..loaded = false
        ..link = Link.disconnected
        ..linkReason = '无法连接该网址的执行内核';
      final workspace = _SingleWorkspace(servers, space);
      final prefs = Prefs.memory();

      // 1. 主工作区完全离线（「无法连接「主力机」」）：提供「客户端更新」按钮并可独立完成下载。
      await tester.pumpWidget(_desktopApp(WorkspacePage(workspace: workspace, prefs: prefs)));
      await tester.pumpAndSettle();

      expect(find.text('无法连接「主力机」'), findsOneWidget);
      expect(find.text('客户端更新'), findsOneWidget);
      await tester.tap(find.text('客户端更新'));
      await tester.pumpAndSettle();

      expect(find.text('客户端有新版本 正式版 0.2'), findsOneWidget);
      await tapText(tester, '下载');
      expect(launchedUrls.map((u) => '$u'), [androidRelease.url]);

      // 关闭独立客户端更新对话框，模拟服务器恢复连线但版本过高导致客户端被阻断。
      await tester.tap(find.bySemanticsLabel('关闭'));
      await tester.pumpAndSettle();

      space
        ..link = Link.online
        ..info = BackendInfo.fromJson({
          'backendId': 's-off',
          'host': '主力机',
          'version': '0.9',
          'compat': {'coreApiLevel': 9, 'minClientLevel': 9, 'minClientVersion': '0.9', 'channel': 'stable'},
          'agents': const [],
          'capabilities': const {},
        });
      workspace.notifyListeners();
      await tester.pumpAndSettle();

      expect(find.text('需要更新或切换客户端'), findsOneWidget);
      await tester.tap(find.text('前往更新客户端'));
      await tester.pumpAndSettle();

      // 打开统一「版本与更新」页，顶部客户端更新卡片仍由 DirectClientUpdater 独立驱动。
      expect(find.text('客户端有新版本 正式版 0.2'), findsOneWidget);
      // 帶著設定項跳過來會高亮 1.5 秒：讓計時走完。
      await tester.pump(const Duration(milliseconds: 1600));

      await tester.pumpWidget(const SizedBox());
      workspace.dispose();
      space.dispose();
      servers.dispose();
      prefs.dispose();
    });
  });

  group('Linux 独立网页客户端更新与桌面随附网页模式', () {
    testWidgets('Linux 网页端顶部「网页客户端更新」独立驱动 /system/web-update/*，与下方执行内核频道及开发源完全隔离', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      var webChannel = 'stable';
      var webDevEnabled = false;
      var webDevRepo = '';
      var webHasToken = false;
      var webChecked = false;
      var webDownloadState = 'idle';
      var webReceived = 0;
      var webPolls = 0;
      var webApplied = false;
      var reloadTriggered = 0;
      WebUpdateFeed.debugOnReload = () => reloadTriggered++;

      Map<String, Object?> webStatus() => {
        'available': true,
        'webMode': 'standalone',
        'channel': webChannel,
        'dev': {'enabled': webDevEnabled, 'repo': webDevRepo, 'hasToken': webHasToken},
        'installed': {
          'version': webApplied ? 'dev-0.2.1' : '0.1',
          'channel': webApplied ? 'dev' : 'stable',
          'build': webApplied ? '520' : '410',
        },
        'check': {'checkedAt': webChecked ? testNow : null, 'checking': false},
        'latest': webChecked
            ? {
                'version': webChannel == 'dev' ? 'dev-0.2.1' : '0.2',
                'channel': webChannel,
                'size': 20971520,
                'newer': !webApplied,
                'channelSwitch': webChannel != 'stable' && !webApplied,
                'compatible': true,
                'blocked': false,
                'releaseNotesZh': '## dev-0.2.1 · 12月21日\n- 独立网页端免重启热切换',
                'releaseNotesEn': '## dev-0.2.1 · Dec 21\n- Zero-restart standalone web hot swap',
              }
            : null,
        'readyVersion': webDownloadState == 'ready' ? 'dev-0.2.1' : null,
        'download': {
          'state': webDownloadState,
          'version': 'dev-0.2.1',
          'received': webReceived,
          'total': 20971520,
          'restart': false,
        },
      };

      const rootServer = Server(id: 'b-linux', name: 'Linux服务器', address: 'https://linux.example.com', token: 'tok');
      final servers = Servers(MemoryStore([rootServer]));
      await servers.load();

      late _WebOriginFakeApi originApi;
      originApi = _WebOriginFakeApi('https://linux.example.com', '/api/v1', (method, path, body) {
        switch ((method, path)) {
          case ('GET', '/info'):
            return {
              'backendId': 'b-linux',
              'host': 'linux-prod',
              'version': '0.1',
              'webMode': 'standalone',
              'capabilities': {'standaloneWebUpdate': true},
              'agents': const [],
            };
          case ('GET', '/system/update'):
            return {
              'available': true,
              'channel': 'stable',
              'dev': {'enabled': false, 'repo': '', 'hasToken': false},
              'installed': {'version': '0.1', 'channel': 'stable'},
              'check': {'checkedAt': testNow},
              'latest': {'version': '0.1', 'channel': 'stable', 'newer': false},
              'download': {'state': 'idle'},
            };
          case ('GET', '/system/web-update'):
            if (webDownloadState == 'running') {
              webPolls++;
              webReceived = 20971520;
              webDownloadState = 'ready';
            }
            return webStatus();
          case ('PUT', '/system/web-update/dev'):
            final map = (body! as Map).cast<String, Object?>();
            webDevEnabled = map['enabled'] == true;
            webDevRepo = '${map['repo'] ?? ''}';
            if ((map['token'] as String?)?.isNotEmpty ?? false) webHasToken = true;
            return webStatus();
          case ('PUT', '/system/web-update/channel'):
            final map = (body! as Map).cast<String, Object?>();
            webChannel = '${map['channel']}';
            webChecked = true;
            return webStatus();
          case ('POST', '/system/web-update/check'):
            webChecked = true;
            return webStatus();
          case ('POST', '/system/web-update/fetch'):
            webDownloadState = 'running';
            webReceived = 10485760;
            return webStatus();
          case ('POST', '/system/web-update/apply'):
            webApplied = true;
            webDownloadState = 'idle';
            return webStatus();
        }
        return null;
      });

      final space = _OfflineSpace(originApi, rootServer)
        ..loaded = true
        ..link = Link.online
        ..info = BackendInfo.fromJson(originApi.extra!('GET', '/info', null)! as Map<String, dynamic>);
      final workspace = _SingleWorkspace(servers, space);
      final prefs = Prefs.memory();
      final controller = SettingsController(workspace: workspace, prefs: prefs, servers: servers, touch: false);

      await tester.pumpWidget(
        _desktopApp(
          SettingsScope(
            controller: controller,
            child: SingleChildScrollView(
              child: UpdatePage(
                webAppOverride: true,
                pageUriOverride: Uri.parse('https://linux.example.com/#/settings'),
                webOriginApi: (_, _, _) => originApi,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('网页客户端更新'), findsOneWidget);
      expect(find.byKey(const ValueKey('update-tab:core')), findsOneWidget);

      // 1. 开启网页客户端自己的「启用开发环境」（ValueKey('web-dev-switch')），不影响下方执行内核的开发环境。
      await tester.tap(find.byKey(const ValueKey('web-dev-switch')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(of: find.bySemanticsLabel('私有仓库地址'), matching: find.byType(EditableText)),
        'example/tap-code-web',
      );
      await tester.enterText(
        find.descendant(of: find.bySemanticsLabel('GitHub 访问令牌'), matching: find.byType(EditableText)),
        'ghp_web_only_token',
      );
      await tapText(tester, '保存配置');

      expect(webDevEnabled, isTrue);
      expect(webChannel, 'dev');
      expect(
        originApi.requests.where((r) => r.$2 == '/system/update/dev' || r.$2 == '/system/update/channel'),
        isEmpty,
      );

      // 2. 点击「下载并切换」触发 POST /system/web-update/fetch，经 1 秒进度轮询切换至就绪状态。
      expect(find.text('切换网页客户端至 开发版 0.2.1'), findsOneWidget);
      await tapText(tester, '下载并切换');
      expect(find.textContaining('正在下载'), findsOneWidget);

      await tester.pump(const Duration(milliseconds: 1100));
      await tester.pumpAndSettle();
      expect(webPolls, greaterThanOrEqualTo(1));
      expect(find.text('应用并刷新页面'), findsOneWidget);

      // 3. 点击「应用并刷新页面」调用 POST /system/web-update/apply 并立即触发页面重新加载，不调用任何执行内核重启接口。
      await tapText(tester, '应用并刷新页面');
      expect(webApplied, isTrue);
      expect(reloadTriggered, 1);
      expect(
        originApi.requests.where((r) => r.$2 == '/system/update/apply' || r.$2 == '/system/service/restart'),
        isEmpty,
      );

      await tester.pumpWidget(const SizedBox());
      controller.dispose();
      workspace.dispose();
      space.dispose();
      servers.dispose();
      prefs.dispose();
    });

    testWidgets('桌面客户端随附网页模式（webMode == hosted）展示同步更新与关闭即停说明卡片', (tester) async {
      const rootServer = Server(id: 'b-mac', name: 'Mac本机', address: 'http://127.0.0.1:3001', token: 'tok');
      final servers = Servers(MemoryStore([rootServer]));
      await servers.load();
      final fakeApi = _WebOriginFakeApi('http://127.0.0.1:3001', '/api/v1', (method, path, _) {
        if (path == '/info') {
          return {
            'backendId': 'b-mac',
            'host': 'macbook',
            'version': '0.2',
            'webMode': 'hosted',
            'agents': const [],
            'capabilities': const {},
          };
        }
        if (path == '/system/update') {
          return {
            'available': false,
            'reason': '桌面平台无需配置脚本更新',
            'download': {'state': 'idle'},
          };
        }
        return null;
      });
      final space = _OfflineSpace(fakeApi, rootServer)
        ..loaded = true
        ..link = Link.online
        ..info = BackendInfo.fromJson(fakeApi.extra!('GET', '/info', null)! as Map<String, dynamic>);
      final workspace = _SingleWorkspace(servers, space);
      final prefs = Prefs.memory();
      final controller = SettingsController(workspace: workspace, prefs: prefs, servers: servers, touch: false);

      await tester.pumpWidget(
        _desktopApp(
          SettingsScope(
            controller: controller,
            child: SingleChildScrollView(
              child: UpdatePage(
                webAppOverride: true,
                pageUriOverride: Uri.parse('http://127.0.0.1:3001/#/settings'),
                webOriginApi: (_, _, _) => fakeApi,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('网页客户端（桌面随附）'), findsOneWidget);
      expect(find.text('当前网页端由所连接电脑上正在运行的 Tap Code 桌面客户端随附提供，随桌面客户端同步更新；关闭桌面客户端后网页访问将停止。'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      controller.dispose();
      workspace.dispose();
      space.dispose();
      servers.dispose();
      prefs.dispose();
    });
  });

  group('网页客户端更新：共用状态、不支持的连接、回到上一版与旧的组合布局', () {
    testWidgets('每次都新建 Api 的正式路径：重建多次只读取一次，下载请求进行中不能再按，进度轮询只有一条', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      var statusReads = 0;
      var fetchPosts = 0;
      var downloadState = 'idle';
      var polls = 0;
      final fetchGate = Completer<Object?>();
      Map<String, Object?> status() => _webStatus(
        latest: {'version': '0.2', 'channel': 'stable', 'size': 4194304, 'newer': true, 'compatible': true},
        download: {'state': downloadState, 'version': '0.2', 'received': 1048576, 'total': 4194304},
      );
      Object? handler(String method, String path, Object? body) {
        switch ((method, path)) {
          case ('GET', '/info'):
            return _standaloneInfo('b-linux');
          case ('GET', '/system/update'):
            return _coreStatus();
          case ('GET', '/system/web-update'):
            statusReads++;
            if (downloadState == 'running' && ++polls >= 3) downloadState = 'ready';
            return status();
          case ('POST', '/system/web-update/fetch'):
            fetchPosts++;
            return fetchGate.future;
        }
        return null;
      }

      const root = Server(id: 'b-linux', name: 'Linux服务器', address: 'https://linux.example.com', token: 'tok');
      final env = await _WebEnv.open(root, handler);
      var apisMade = 0;
      // 照正式環境每次都建一個新的 Api（不是固定同一個），共用的狀態不能跟著換。
      Widget page() => env.page(
        Uri.parse('https://linux.example.com/#/settings'),
        webOriginApi: (origin, base, _) {
          apisMade++;
          return _WebOriginFakeApi(origin, base, handler);
        },
      );

      await tester.pumpWidget(page());
      await tester.pumpAndSettle();
      expect(find.text('网页客户端 正式版 0.2'), findsOneWidget);
      expect(statusReads, 1);
      expect(apisMade, 1);

      // 1. 重建畫面、整頁換掉再打開：沿用同一份狀態與同一個 Api，不回到「正在读取」、不再讀取。
      for (var i = 0; i < 3; i++) {
        env.controller.notifyListeners();
        await tester.pump();
        await tester.pumpWidget(page());
        await tester.pump();
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(page());
      await tester.pumpAndSettle();
      expect(find.text('正在读取网页客户端版本…'), findsNothing);
      expect(statusReads, 1);
      expect(apisMade, 1);

      // 2. 「下载更新」的請求還沒回應時再按不會再送一次。
      await tester.tap(find.text('下载更新'));
      await tester.pump();
      await tester.tap(find.text('下载更新'));
      await tester.pump();
      expect(fetchPosts, 1);

      downloadState = 'running';
      fetchGate.complete(status());
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('正在下载'), findsOneWidget);

      // 3. 下載中重建畫面：每秒只讀一次進度，就緒後停止。
      for (var i = 0; i < 3; i++) {
        env.controller.notifyListeners();
        await tester.pumpWidget(page());
      }
      await tester.pump(const Duration(seconds: 1));
      expect(statusReads, 2);
      await tester.pump(const Duration(seconds: 1));
      expect(statusReads, 3);
      await tester.pump(const Duration(seconds: 1));
      expect(statusReads, 4);
      await tester.pump(const Duration(seconds: 3));
      expect(statusReads, 4);
      await tester.pumpAndSettle();
      expect(find.text('应用并刷新页面'), findsOneWidget);
      expect(apisMade, 1);

      await env.close(tester);
    });

    testWidgets('只读或经中转的凭据、附近连接：直接说明不支持，不显示读取失败与「重新读取」', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      var statusReads = 0;
      Object? handler(String method, String path, Object? body) {
        switch ((method, path)) {
          case ('GET', '/info'):
            return _standaloneInfo('b-linux');
          case ('GET', '/system/update'):
            return _coreStatus();
          case ('GET', '/system/web-update'):
            statusReads++;
            throw const ApiError('网页客户端更新仅限直接连接操作', 403, {
              'code': 'direct_connection_required',
              'error': '网页客户端更新仅限直接连接操作',
            });
        }
        return null;
      }

      // 1. 後端回 direct_connection_required：寫說明，不顯示錯誤與「重新读取」，也不一直重試。
      const root = Server(id: 'b-linux', name: 'Linux服务器', address: 'https://linux.example.com', token: 'readonly');
      final env = await _WebEnv.open(root, handler);
      await tester.pumpWidget(env.page(Uri.parse('https://linux.example.com/#/settings')));
      await tester.pumpAndSettle();
      expect(find.text('当前连接不支持更新网页客户端。请使用可管理的访问凭据，通过直接连接打开此页面。'), findsOneWidget);
      expect(find.textContaining('读取网页客户端更新状态失败'), findsNothing);
      expect(find.text('重新读取'), findsNothing);
      await tester.pump(const Duration(minutes: 11));
      expect(statusReads, 1);
      await env.close(tester);

      // 2. 經附近連接：不讀狀態，直接寫說明。
      const nearbyRoute = NearbyServerRoute(
        serviceId: 'lan-svc-1',
        verifiedName: 'tap-lan',
        spkiSha256: 'deadbeef',
        lastAddress: 'https://192.168.1.20:3001',
      );
      final nearby = Server(
        id: 'b-lan',
        name: '局域网主机',
        address: '',
        token: 't',
        routes: [nearbyRoute],
        activeRouteKey: nearbyRoute.key,
      );
      statusReads = 0;
      final lan = await _WebEnv.open(nearby, (method, path, body) {
        if (path == '/info') return _standaloneInfo('b-lan');
        return handler(method, path, body);
      });
      await tester.pumpWidget(lan.page(Uri.parse('https://192.168.1.20:3001/#/settings')));
      await tester.pumpAndSettle();
      expect(find.text('当前通过附近连接访问，不支持更新网页客户端。请使用直接连接或 tailnet 访问。'), findsOneWidget);
      expect(find.text('重新读取'), findsNothing);
      expect(statusReads, 0);
      await lan.close(tester);
    });

    testWidgets('回到上一版：确认后调用 rollback 并刷新页面；不兼容时写明原因不可点击；后端不接受的换频道不显示「下载并切换」', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      var reloads = 0;
      WebUpdateFeed.debugOnReload = () => reloads++;
      var rollbackPosts = 0;
      var compatible = true;
      Object? handler(String method, String path, Object? body) {
        switch ((method, path)) {
          case ('GET', '/info'):
            return _standaloneInfo('b-linux');
          case ('GET', '/system/update'):
            return _coreStatus();
          case ('GET', '/system/web-update'):
            return _webStatus(
              // 舊後端可能只寫 channelSwitch、不寫 newer：後端不接受下載，頁面也不提供。
              latest: {
                'version': '0.2',
                'channel': 'stable',
                'newer': false,
                'channelSwitch': true,
                'compatible': true,
              },
              rollback: {
                'version': 'pre-0.1.5',
                'channel': 'preview',
                'compatible': compatible,
                'blockedReason': compatible ? null : '网页客户端 pre-0.1.5 需要执行内核 0.3 或更新版本',
              },
            );
          case ('POST', '/system/web-update/rollback'):
            rollbackPosts++;
            return _webStatus();
        }
        return null;
      }

      const root = Server(id: 'b-linux', name: 'Linux服务器', address: 'https://linux.example.com', token: 'tok');
      final env = await _WebEnv.open(root, handler);
      await tester.pumpWidget(env.page(Uri.parse('https://linux.example.com/#/settings')));
      await tester.pumpAndSettle();

      expect(find.text('下载并切换'), findsNothing);
      expect(find.textContaining('切换网页客户端至'), findsNothing);
      expect(find.text('回到上一版网页客户端'), findsOneWidget);

      final button = find.byKey(const ValueKey('web-rollback'));
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pump();
      expect(find.text('确定换回'), findsOneWidget);
      expect(rollbackPosts, 0);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(rollbackPosts, 1);
      expect(reloads, 1);
      await env.close(tester);

      // 不相容：寫原因，按鈕不能按。
      compatible = false;
      final blocked = await _WebEnv.open(
        const Server(id: 'b-linux2', name: 'Linux服务器', address: 'https://linux.example.com', token: 'tok2'),
        (method, path, body) => path == '/info' ? _standaloneInfo('b-linux2') : handler(method, path, body),
      );
      await tester.pumpWidget(blocked.page(Uri.parse('https://linux.example.com/#/settings')));
      await tester.pumpAndSettle();
      expect(find.text('网页客户端 pre-0.1.5 需要执行内核 0.3 或更新版本'), findsOneWidget);
      await tester.ensureVisible(find.byKey(const ValueKey('web-rollback')));
      await tester.tap(find.byKey(const ValueKey('web-rollback')));
      await tester.pump();
      expect(find.text('确定换回'), findsNothing);
      expect(rollbackPosts, 1);
      await blocked.close(tester);
    });

    testWidgets('旧的组合布局只有网页版有新版：执行内核区显示网页版的下载、失败与应用', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final posts = <String>[];
      var download = <String, Object?>{'state': 'failed', 'version': '0.2', 'error': '连接中断'};
      Object? handler(String method, String path, Object? body) {
        switch ((method, path)) {
          case ('GET', '/info'):
            // 舊的組合佈局：沒有獨立的網頁端更新。
            return {
              'backendId': 'b-old',
              'host': 'linux-old',
              'version': '0.1',
              'agents': const [],
              'capabilities': const {},
            };
          case ('GET', '/system/update'):
            return _coreStatus(
              installed: {'version': '0.1', 'channel': 'stable', 'webVersion': '0.1'},
              latest: {
                'version': '0.1',
                'channel': 'stable',
                'newer': false,
                'webClient': {'version': '0.2', 'newer': true},
              },
              download: download,
            );
          case ('POST', '/system/update/download'):
            posts.add(path);
            download = {'state': 'ready', 'version': '0.2', 'web': '0.2', 'restart': false};
            return handler('GET', '/system/update', null);
          case ('POST', '/system/update/apply'):
            posts.add(path);
            return _coreStatus(
              installed: {'version': '0.1', 'channel': 'stable', 'webVersion': '0.2'},
              latest: {
                'version': '0.1',
                'channel': 'stable',
                'newer': false,
                'webClient': {'version': '0.2', 'newer': false},
              },
            );
        }
        return null;
      }

      const root = Server(id: 'b-old', name: '旧服务器', address: 'https://old.example.com', token: 'tok');
      final env = await _WebEnv.open(root, handler);
      await tester.pumpWidget(env.page(Uri.parse('https://old.example.com/#/settings')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('update-tab:core')));
      await tester.pumpAndSettle();

      expect(find.text('执行内核没有变化，只更换网页客户端，不会重启执行内核。'), findsOneWidget);
      expect(find.text('上次下载没有完成：连接中断'), findsOneWidget);
      await tapText(tester, '下载更新');
      expect(posts, ['/system/update/download']);
      expect(find.textContaining('已下载网页客户端'), findsOneWidget);
      await tapText(tester, '应用');
      expect(posts, ['/system/update/download', '/system/update/apply']);
      await env.close(tester);
    });
  });
}
